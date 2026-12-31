#!/usr/bin/env bash
set -euo pipefail

# Live proof of the server lock (#74), of a lost database connection (#276), of a frozen
# PostgreSQL (#291), of messages whose outcome was not known (#329) and of a slow migration (#327)
# with headless clients (docs/testing-harness.md) and servers of its own:
#
#   1. turns:     a server started while another one runs on the same database says that it waits,
#                 and starts once the first is stopped (a restart that overlaps). That server is
#                 killed, and the next one starts at once: PostgreSQL gave the lock back.
#   2. refusal:   ann and ben are connected. A second server on the same database (on another UDP
#                 port, so only the lock can stop it) exits with status 1 and a [Startup] line
#                 that names the database. While it waits, deploy/sql/make-admin.sql makes ann an
#                 admin and messages go through: nothing but the server takes the lock.
#   3. sessions:  PostgreSQL ends the server's sessions (pg_terminate_backend) and takes no new
#                 ones, while the insert of a message of ann's is under way (a trigger holds it).
#                 ann is told by its ID that nobody knows yet whether it was stored, and the server
#                 never runs it again. Her next messages are refused as never sent and are not
#                 stored; ben is made an admin in the database meanwhile. Once PostgreSQL takes
#                 connections again the same server process holds the lock again, tells ann that
#                 the message was not stored, which gives her its text back, sends messages, and
#                 tells ben of his role.
#   4. outage:    PostgreSQL is stopped for a few seconds. A message, a direct message and an
#                 upload are refused, cat's sign-in is refused and tried again. ann also writes to
#                 dot, whose key nobody has fetched yet: that is refused too, and the message
#                 waits. PostgreSQL starts: that message goes out encrypted with no further command
#                 (#285), cat gets in by herself, and all three work, still without a server
#                 restart. The log has one line for each loss and one for each return.
#   5. frozen:    the processes of PostgreSQL are stopped (SIGSTOP), so its host answers and it does
#                 not. The server waits 8 s for a statement (HAYCHAT_DATABASE_STATEMENT_SECONDS). A
#                 message sent into a freeze of 2 s arrives after it. In a longer one the message
#                 under way is given up as unknown, the one behind it is refused, and later ones at
#                 once; PostgreSQL thaws, and the same server process sends messages again. Then
#                 only the server's own session is stopped: the server opens a new one, which waits
#                 for the lock until the old one goes on and ends. Whatever became of the messages
#                 that were given up is settled once the server is back and does not change after:
#                 one that was stored reaches fay, once and without her asking for the history, and
#                 leaves eve's draft empty; one that was not is back in eve's draft, and fay never
#                 hears of it. The same with an encrypted direct message, with one to an encrypted
#                 room whose sender connects anew before the answer comes, and with an edit.
#   6. takeover:  on a database of its own a session waits for the lock when the server's
#                 sessions are ended, and gets it, as a second server would. The first one gives
#                 up after its bounded wait (60 s, which runs beside the other steps), says why
#                 and exits with status 1.
#   7. hung:      on another database of its own the server's session is stopped (SIGSTOP), so that
#                 PostgreSQL cannot end it, for longer than those 60 s (beside the other steps too).
#                 No second server is there, so this one stays, with its client: it refuses
#                 requests, says every minute what it waits for, and goes on once the session ends.
#   8. migration: on a database of its own one migration takes 20 s more (an event trigger waits in
#                 it), which is longer than the 16 s everything else at a start may take. The log
#                 says when it begins, that it is still running and when it is done, and the server
#                 starts (beside the other steps). On another database it takes 10 minutes: Ctrl+C
#                 ends the server at once with status 1, and SIGTERM ends it too. PostgreSQL undoes
#                 the migrations each time, nothing is left of them, and the next server starts.
#
# PostgreSQL is stopped and frozen only in a second cluster, which the proof makes in a temporary
# directory on the database host, runs on a port of its own and deletes again; never in the
# cluster HAYCHAT_DATABASE_* names, which the other proofs use. It does that through
# COPY ... TO PROGRAM, so the database role must be a superuser (as in the throwaway PostgreSQL
# of ./dev.sh and CI) and the database host this one (the pod's containers share 127.0.0.1).
#
# dev/live-proof.sh --database (and --all) runs it and passes its server binary in
# HAYCHAT_SERVER_BIN; without it the proof builds the server. It needs bash, coreutils and psql,
# and free ports: UDP HAYCHAT_DATABASE_PROOF_PORT (default 12348) and the five after it, and TCP
# HAYCHAT_DATABASE_PROOF_PG_PORT (default 5433).
#
# Usage: dev/database-proof.sh

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
command_timeout_secs=30
smoke_label=database
ready_timeout_secs=${HAYCHAT_SERVER_READY_TIMEOUT_SECS:-60}
proof_port=${HAYCHAT_DATABASE_PROOF_PORT:-12348}
second_port=$((proof_port + 1))
takeover_port=$((proof_port + 2))
hung_port=$((proof_port + 3))
slow_port=$((proof_port + 4))
stopped_port=$((proof_port + 5))
server_address="127.0.0.1:$proof_port"
cluster_port=${HAYCHAT_DATABASE_PROOF_PG_PORT:-5433}

work_dir=$(mktemp -d -t haychat-database.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}
main_db=${HAYCHAT_DATABASE_NAME:-haychat}
db_user=${HAYCHAT_DATABASE_USER:-haychat}
takeover_db="haychat_dbproof_$run_tag"
hung_db="haychat_dbproof_hung_$run_tag"
hung_session="" # a stopped process of the HAYCHAT_DATABASE_* cluster
slow_db="haychat_dbproof_slow_$run_tag"
stopped_db="haychat_dbproof_stopped_$run_tag"
proof_db=haychat_proof
cluster_dir="/tmp/haychat-dbproof-$run_tag"
cluster_made=false
thief_pid=""

declare -A client_pid=()
declare -A client_fd=()
declare -A server_pids=()
own_dbs=() # made in the HAYCHAT_DATABASE_* cluster, dropped at the end
# By the scope of a freeze: its server, the session that held the lock, how many losses the server
# has logged with this one, and how often it had waited for a session of its own before.
declare -A freeze_server=()
declare -A freeze_session=()
declare -A freeze_losses=()
declare -A freeze_waits=()
behind_it="" # give_up

# DATABASE_UNAVAILABLE_MESSAGE, DATABASE_ANSWER_LOST_MESSAGE, DATABASE_SERVER_LOCK_KEY and the log
# lines of server/database_connection.odin.
UNAVAILABLE="The server cannot reach its database right now; try again in a moment"
ANSWER_LOST="The server lost its database connection before it knew whether this worked; "
ANSWER_LOST+="check before you try again"
# MESSAGE_OUTCOME_UNKNOWN_MESSAGE, MESSAGE_NOT_STORED_MESSAGE and MESSAGE_CHANGE_NOT_STORED_MESSAGE
# of common/protocol.odin.
NOT_KNOWN="The server does not know yet whether this message was stored; "
NOT_KNOWN+="it will appear in its conversation if it was"
NOT_STORED="This message was not stored; you can send it again"
CHANGE_NOT_STORED="This change was not stored; you can try it again"
LOCK_KEY=$((16#4861794368617402))
LOST_LINE="[Database] Lost the database connection"
BACK_LINE="[Database] Connected to the database again"
WAITING_LINE="[Database] Another HayChat server uses this database"
OWN_SESSION_LINE="[Database] The session this server lost still holds the server lock"
REFUSED_TEXT="another HayChat server is running on the database"
SLOW_MIGRATION="database migration 26 (message reports)"

# main_psql DATABASE ARGS...: psql against the HAYCHAT_DATABASE_* cluster.
main_psql() {
	local database=$1
	shift
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "$db_user" -d "$database" "$@"
}

# create_own_db DATABASE: a database in the HAYCHAT_DATABASE_* cluster.
create_own_db() {
	main_psql "$main_db" -c "CREATE DATABASE $1" || fail "could not create the database $1"
	own_dbs+=("$1")
}

# start_own_server NAME UDP_PORT DATABASE: a server on such a database.
start_own_server() {
	start_server "$1" "$2" "${HAYCHAT_DATABASE_URL:-localhost}" "${HAYCHAT_DATABASE_PORT:-5432}" \
		"$3"
}

# slow_migration DATABASE SECONDS: SLOW_MIGRATION takes that much longer there, as if it had many
# rows to work through: PostgreSQL waits once it has made the migration's table.
slow_migration() {
	main_psql "$1" >/dev/null <<SQL || fail "could not slow the migration down"
CREATE SCHEMA proof;
CREATE FUNCTION proof.wait() RETURNS event_trigger LANGUAGE plpgsql AS \$\$ BEGIN
	IF EXISTS (SELECT FROM pg_event_trigger_ddl_commands()
		WHERE object_identity = 'public.message_reports') THEN
		PERFORM pg_sleep($2);
	END IF;
END \$\$;
CREATE EVENT TRIGGER proof_wait ON ddl_command_end WHEN TAG IN ('CREATE TABLE')
	EXECUTE FUNCTION proof.wait();
SQL
}

# cluster_psql DATABASE ARGS...: psql against the proof's own cluster.
cluster_psql() {
	local database=$1
	shift
	psql -q -X -t -A -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$cluster_port" -U "$db_user" \
		-d "$database" "$@"
}

# on_database_host COMMAND: runs a shell command as PostgreSQL's own user where PostgreSQL runs.
# Its output goes to $cluster_dir.out there: a server that kept the pipe open would hold COPY.
on_database_host() {
	# It takes COPY's row first: a command that ends before PostgreSQL has written it, as kill
	# often does, would be reported as failed ("Broken pipe").
	main_psql "$main_db" \
		-v command="cat >/dev/null; { $1; } </dev/null >>$cluster_dir.out 2>&1" \
		<<<"COPY (SELECT 1) TO PROGRAM :'command'" >/dev/null
}

cluster_start() {
	on_database_host "pg_ctl -D $cluster_dir/data -l $cluster_dir/log -w -t 60 start"
}

cluster_stop() {
	on_database_host "pg_ctl -D $cluster_dir/data -m ${1:-fast} -w -t 60 stop"
}

# cluster_signal SIGNAL: signals every process of the proof's own cluster (STOP freezes it, CONT
# thaws it), the postmaster first, so that a stopped one starts no more of them.
cluster_signal() {
	on_database_host "main=\$(head -n 1 $cluster_dir/data/postmaster.pid) && kill -$1 \$main &&
		for process in \$(grep -l \"^PPid:[[:space:]]*\$main\\\$\" /proc/[0-9]*/status); do
			process=\${process#/proc/}; kill -$1 \${process%/status} || true
		done"
}

# server_log NAME: where a server's output goes.
server_log() {
	printf '%s\n' "$work_dir/server-$1.log"
}

# start_server NAME UDP_PORT PG_HOST PG_PORT DATABASE: starts a server in the background. Servers
# on one database share their files and identity, as one server's restarts do.
start_server() {
	local name=$1 port=$2 host=$3 pg_port=$4 database=$5 files="$work_dir/files-$5"
	mkdir -p "$files/storage" "$files/logs"
	# Made here: the background job may not have opened it yet when the first wait reads it.
	: >"$(server_log "$name")"
	env HAYCHAT_DATABASE_URL="$host" HAYCHAT_DATABASE_PORT="$pg_port" \
		HAYCHAT_DATABASE_NAME="$database" HAYCHAT_LISTEN_PORT="$port" \
		HAYCHAT_LOG_DIR="$files/logs" HAYCHAT_FILE_STORAGE_PATH="$files/storage" \
		HAYCHAT_ATTACHMENT_DIR="$files/attachments" \
		HAYCHAT_ATTACHMENT_MIN_FREE_BYTES=$((64 * 1024 * 1024)) \
		HAYCHAT_SERVER_IDENTITY_FILE="$files/storage/server_identity.json" \
		"$server_bin" >>"$(server_log "$name")" 2>&1 &
	server_pids[$name]=$!
}

# start_proof_server NAME [UDP_PORT]: a server on the proof's own cluster.
start_proof_server() {
	start_server "$1" "${2:-$proof_port}" 127.0.0.1 "$cluster_port" "$proof_db"
}

# log_lines NAME TEXT: on how many lines the server's output has TEXT.
log_lines() {
	local status=0
	grep -aFc -- "$2" "$(server_log "$1")" || status=$?
	# 1 is no match (0 is printed); anything else is a failure.
	((status <= 1)) || fail "could not read the output of server $1"
}

# wait_for_log NAME TEXT [COUNT]: waits until the server's output has TEXT on COUNT lines (1).
wait_for_log() {
	local name=$1 text=$2 count=${3:-1} alive found deadline=$((SECONDS + ready_timeout_secs))
	while true; do
		# Liveness first: what a server printed before it exited still counts.
		alive=1
		kill -0 "${server_pids[$name]}" 2>/dev/null || alive=0
		found=$(log_lines "$name" "$text") || exit 1
		((found < count)) || return 0
		((alive == 1)) || fail "server $name exited before it printed: $text"
		((SECONDS < deadline)) ||
			fail "server $name did not print within ${ready_timeout_secs}s: $text"
		sleep 0.1
	done
}

wait_server_ready() {
	wait_for_log "$1" "=== Server Running ==="
}

# expect_exit NAME STATUS SECONDS: waits until the server exits by itself, and checks its status.
expect_exit() {
	local name=$1 expected=$2 limit=$3 status=0 deadline
	deadline=$((SECONDS + limit))
	while kill -0 "${server_pids[$name]}" 2>/dev/null; do
		((SECONDS < deadline)) || fail "server $name did not exit within ${limit}s"
		sleep 0.1
	done
	wait "${server_pids[$name]}" || status=$?
	unset "server_pids[$name]"
	[[ $status -eq $expected ]] || fail "server $name exited with $status, expected $expected"
}

print_log() {
	echo "---- $1 ----" >&2
	cat "$2" >&2 || true
	echo "---- end $1 ----" >&2
}

on_exit() {
	local status=$? client name
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	for name in "${!server_pids[@]}"; do
		kill -KILL "${server_pids[$name]}" 2>/dev/null || true
	done
	[[ -z "$thief_pid" ]] || kill "$thief_pid" 2>/dev/null || true
	if [[ $status -ne 0 ]]; then
		print_client_output
		for name in "$work_dir"/server-*.log; do
			[[ -f "$name" ]] && print_log "${name##*/}" "$name"
		done
	fi
	if [[ "$cluster_made" == true ]]; then
		cluster_signal CONT 2>/dev/null || true
		cluster_stop immediate 2>/dev/null || true
		on_database_host "rm -rf $cluster_dir" || echo "could not delete $cluster_dir" >&2
		main_psql "$main_db" <<<"COPY (SELECT 1) TO PROGRAM 'rm -f $cluster_dir.out'" || true
	fi
	[[ -z "$hung_session" ]] || on_database_host "kill -CONT $hung_session" || true
	for name in "${own_dbs[@]}"; do
		main_psql "$main_db" -c "DROP DATABASE IF EXISTS $name WITH (FORCE)" ||
			echo "could not drop the database $name" >&2
	done
	rm -rf -- "$work_dir"
	exit "$status"
}
trap on_exit EXIT

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

lines() {
	wc -l <"$work_dir/$1.out"
}

# expect_event CLIENT REGEX START WHY: waits for a matching line after START and prints it.
expect_event() {
	local client=$1 pattern=$2 start=$3 why=$4 line
	line=$(wait_for_match "$client" "$pattern" "$start") || fail "$why"
	echo "    $client< $line"
}

# json_field LINE KEY: a string or number field of a JSON line.
json_field() {
	local line=$1 key=$2
	sed -nE "s/.*\"$key\":(\"([^\"]*)\"|([-0-9.e+]+)).*/\2\3/p" <<<"$line"
}

# expect_delivery FROM TEXT TO...: FROM's message in #general reaches every client named.
expect_delivery() {
	local from=$1 text=$2 client
	shift 2
	declare -A starts=()
	for client in "$@"; do
		starts[$client]=$(lines "$client")
	done
	expect_ok "$from" send 1 "$text"
	for client in "$@"; do
		expect_event "$client" \
			"^\\{\"event\":\"room_chat\",.*\"roomID\":1,.*\"content\":\"$text\"\\}$" \
			"${starts[$client]}" "client $client did not see \"$text\""
	done
}

# send_message CLIENT COMMAND...: a send, dm or dm-plain. Sets sent_id to the message's ID and
# sent_start to the line its answer comes after.
send_message() {
	local client=$1
	shift
	sent_start=$(lines "$client")
	expect_ok "$client" "$@"
	sent_id=$(json_field "$last_result" clientMessageID)
	[[ "$sent_id" =~ ^[0-9a-f]{32}$ ]] || fail "\`$*\` did not go out: $last_result"
}

# expect_refused CLIENT MESSAGE: the message send_message sent is refused by its ID with MESSAGE.
expect_refused() {
	expect_event "$1" \
		"^\\{\"event\":\"protocol_error\",.*\"message\":\"$2\",\"clientMessageID\":\"$sent_id\"" \
		"$sent_start" "message $sent_id was not refused by its ID with: $2"
}

# expect_send_refused CLIENT COMMAND...: a message sent while the database is away.
expect_send_refused() {
	send_message "$@"
	expect_refused "$1" "$UNAVAILABLE"
}

# heard CLIENT TEXT: how often the client was told of a new message with that text.
heard() {
	grep -cE "^\\{\"event\":\"(room_chat|direct_message)\",.*\"content\":\"$2\"" \
		"$work_dir/$1.out" || true
}

# expect_settled CLIENT READER WHERE TEXT STORED: the server knows by now what became of TEXT, which
# CLIENT sent to WHERE (as in `draft`). STORED 1: READER was told of it, and CLIENT has nothing in
# flight and not the text in its draft. 0: CLIENT has it back in its draft, and READER never heard.
expect_settled() {
	local client=$1 reader=$2 where=$3 text=$4 stored=$5 draft
	local deadline=$((SECONDS + command_timeout_secs))
	[[ "$stored" == [01] ]] || fail "\"$text\" is stored $stored times"
	[[ "$stored" == 0 ]] || expect_event "$reader" \
		"^\\{\"event\":\"(room_chat|direct_message)\",.*\"content\":\"$text\"" 0 \
		"$reader was not told of \"$text\", which is stored"
	while true; do
		draft=$(client_command "$client" draft "$where") || fail "client $client: no draft"
		[[ "$draft" == '{"ok":true,'* ]] || fail "client $client has no draft of $where: $draft"
		[[ "$draft" != *'"inFlight":0}' ]] || break
		((SECONDS < deadline)) || fail "\"$text\" is still in flight at $client: $draft"
		sleep 0.2
	done
	echo "    $client< $draft"
	draft=$(json_field "$draft" text)
	if [[ "$stored" == 1 ]]; then
		[[ "$draft" != *"$text"* ]] || fail "\"$text\" is stored and in $client's draft"
	else
		[[ "$draft" == *"$text"* ]] || fail "\"$text\" is neither stored nor in $client's draft"
	fi
	[[ $(heard "$reader" "$text") == "$stored" ]] ||
		fail "$reader heard of \"$text\" $(heard "$reader" "$text") times, and it is stored $stored"
}

# user_id CLIENT NICKNAME: the account's ID from the client's users.
user_id() {
	local client=$1 nickname=$2
	expect_ok "$client" users >&2
	[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$nickname\", ]] ||
		fail "client $client's users do not list $nickname"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# lock_holder [PSQL DATABASE]: the process ID of the HayChat session that holds the server lock in
# the database (the proof's own cluster's); one line for each, should there be more.
lock_holder() {
	"${1:-cluster_psql}" "${2:-$proof_db}" -c "SELECT a.pid \
		FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid \
		WHERE l.locktype = 'advisory' AND l.granted AND l.objsubid = 1 \
		AND ((l.classid::bigint << 32) | l.objid::bigint) = $LOCK_KEY \
		AND a.datname = current_database() AND a.application_name = 'haychat-server'"
}

# scope_psql SCOPE ARGS...: psql against the database that a freeze (below) is about.
scope_psql() {
	local scope=$1
	shift
	if [[ "$scope" == hung ]]; then
		main_psql "$hung_db" "$@"
	else
		cluster_psql "$proof_db" "$@"
	fi
}

# freeze SCOPE: PostgreSQL goes on listening and does not answer. SCOPE is cluster (every process of
# the proof's own one), session (there, only the server's session with the lock; the server is
# `frozen` for both) or hung (that session of the server `hung`, on its own database).
freeze() {
	local scope=$1 server=frozen holder=(lock_holder) session
	if [[ "$scope" == hung ]]; then
		server=hung
		holder=(lock_holder main_psql "$hung_db")
	fi
	session=$("${holder[@]}")
	[[ "$session" =~ ^[0-9]+$ ]] ||
		fail "expected the server to hold the lock, found: ${session:-none}"
	freeze_server[$scope]=$server
	freeze_session[$scope]=$session
	freeze_losses[$scope]=$(($(log_lines "$server" "$LOST_LINE") + 1))
	freeze_waits[$scope]=$(log_lines "$server" "$OWN_SESSION_LINE")
	if [[ "$scope" == cluster ]]; then
		cluster_signal STOP || fail "could not freeze the second PostgreSQL cluster"
		return
	fi
	[[ "$scope" != hung ]] || hung_session=$session
	on_database_host "kill -STOP $session" || fail "could not stop the server's session"
}

# thaw SCOPE: ends a freeze in which the server gave a request up, and waits for the server.
thaw() {
	local scope=$1
	# The server's old session first: it finds the statement in its socket and may well carry it
	# out, before anything can end it. What the proof checks after holds either way.
	on_database_host "kill -CONT ${freeze_session[$scope]}" ||
		fail "could not let the server's session go on"
	[[ "$scope" != hung ]] || hung_session=""
	if [[ "$scope" == cluster ]]; then
		sleep 1
		cluster_signal CONT || fail "could not thaw the second PostgreSQL cluster"
	fi
	wait_for_log "${freeze_server[$scope]}" "$BACK_LINE" "${freeze_losses[$scope]}"
}

# give_up SCOPE CLIENT TEXT COMMAND...: the freeze SCOPE begins, CLIENT runs COMMAND TEXT (a send,
# dm or msg-edit), and the server gives that request up: CLIENT is told that nobody knows what
# became of it. The freeze goes on. Sets given_text, and given_id for a message.
#
# The server gives up the request that it is at, and that may be one from just before: clients tell
# it by themselves what they have on their disk (ClientSyncMarks), some seconds after a message and
# without an answer or an event that the proof could wait for. CLIENT's request is then refused as
# never sent, which is right too. The server's log says which one it gave up. If it was another
# one, PostgreSQL goes on, and CLIENT tries again with another text, three times in all.
#
# behind_it: a function that runs once the request is on its way.
give_up() {
	local scope=$1 client=$2 text=$3 try server request answer start gave_up stored
	shift 3
	answer=$NOT_KNOWN
	case $1 in
	send) request=DatabasePostRoomChatMessageRequest ;;
	dm) request=DatabasePostDirectMessageRequest ;;
	msg-edit)
		request=DatabaseMessageChangeRequest
		answer=$ANSWER_LOST
		;;
	*) fail "give_up knows no $1" ;;
	esac
	for try in 1 2 3; do
		given_text=$text
		((try == 1)) || given_text="$text at try $try"
		freeze "$scope"
		server=${freeze_server[$scope]}
		start=$(lines "$client")
		asked_at=$SECONDS
		expect_ok "$client" "$@" "$given_text"
		given_id=$(json_field "$last_result" clientMessageID)
		[[ "$1" == msg-edit || "$given_id" =~ ^[0-9a-f]{32}$ ]] ||
			fail "\`$* $given_text\` did not go out: $last_result"
		[[ -z "$behind_it" ]] || "$behind_it"
		wait_for_log "$server" "$LOST_LINE" "${freeze_losses[$scope]}"
		gave_up=$(grep -aF "$LOST_LINE" "$(server_log "$server")" | tail -n 1)
		echo "    $gave_up"
		if [[ "$gave_up" == *"did not finish a $request within "* ]]; then
			expect_event "$client" "^\\{\"event\":\"protocol_error\",.*\"message\":\"$answer\",\"clientMessageID\":\"$given_id\"" \
				"$start" "$client was not told that nobody knows what became of \"$given_text\""
			return
		fi
		[[ "$gave_up" == *"did not finish a "* ]] ||
			fail "the server did not say what it gave up: $gave_up"
		expect_event "$client" "^\\{\"event\":\"protocol_error\",.*\"message\":\"$UNAVAILABLE\",\"clientMessageID\":\"$given_id\"" \
			"$start" "\"$given_text\", behind the request given up, was not refused as never sent"
		thaw "$scope"
		if [[ -n "$given_id" ]]; then
			stored=$(scope_psql "$scope" -c "SELECT (SELECT count(*) FROM chat_messages \
				WHERE client_message_id = decode('$given_id', 'hex')) + (SELECT count(*) \
				FROM direct_messages WHERE client_message_id = decode('$given_id', 'hex'))")
			[[ "$stored" == 0 ]] || fail "\"$given_text\" was refused as never sent, and stored"
		fi
		echo "    the server was at another request; once more"
		# What the clients ask for once the server is back.
		sleep 1
	done
	fail "the server gave up another request than $client's \"$text\" three times"
}

# end_server_sessions PSQL DATABASE: ends every session a HayChat server has in the database.
end_server_sessions() {
	"$1" "$2" -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity \
		WHERE datname = current_database() AND application_name = 'haychat-server'"
}

cd "$repo_dir"
command -v psql >/dev/null 2>&1 || fail "the database proof needs psql on PATH"
superuser=$(main_psql "$main_db" -c "SELECT rolsuper FROM pg_roles WHERE rolname = current_user")
[[ "$superuser" == t ]] ||
	fail "the database proof runs a second PostgreSQL and needs a superuser role"
server_bin=${HAYCHAT_SERVER_BIN:-}
if [[ -z "$server_bin" ]]; then
	echo "==> [database] building the server (HAYCHAT_SERVER_BIN is not set)"
	server_bin="$work_dir/haychat-server"
	odin build server -out:"$server_bin"
fi

echo "==> [database] 6. (begins first: its wait is 60 s) another session takes the lock over"
create_own_db "$takeover_db"
start_own_server takeover "$takeover_port" "$takeover_db"
wait_server_ready takeover
# PostgreSQL hands the lock to the session that already waits for it, before the server can ask.
main_psql "$takeover_db" -c "SELECT pg_advisory_lock($LOCK_KEY)" -c "SELECT pg_sleep(900)" \
	>/dev/null 2>&1 &
thief_pid=$!
deadline=$((SECONDS + command_timeout_secs))
until [[ $(main_psql "$takeover_db" -c "SELECT count(*) FROM pg_locks WHERE NOT granted \
	AND locktype = 'advisory' AND database = \
	(SELECT oid FROM pg_database WHERE datname = current_database())") == 1 ]]; do
	((SECONDS < deadline)) || fail "no session waits for the server lock"
	sleep 0.1
done
end_server_sessions main_psql "$takeover_db" >/dev/null
wait_for_log takeover "$LOST_LINE"
wait_for_log takeover "$WAITING_LINE"
grep -aF "$WAITING_LINE" "$(server_log takeover)" | sed 's/^/    /'

echo "==> [database] 8. (begins now too: it takes 20 s) an update with a slow migration"
create_own_db "$slow_db"
slow_migration "$slow_db" 20
start_own_server slow "$slow_port" "$slow_db"

echo "==> [database] building the client, and a PostgreSQL cluster that may stop"
odin build client -out:"$client_bin" &
client_build=$!
cluster_made=true
on_database_host "initdb -D $cluster_dir/data -U $db_user -A trust -E UTF8 --no-sync" ||
	fail "could not make a second PostgreSQL cluster"
main_psql "$main_db" -v settings="$(printf '%s\n' "port = $cluster_port" \
	"listen_addresses = '127.0.0.1'" "unix_socket_directories = ''" "fsync = off")" \
	-v command="cat >>$cluster_dir/data/postgresql.auto.conf" \
	<<<"COPY (SELECT unnest(string_to_array(:'settings', E'\n'))) TO PROGRAM :'command'" ||
	fail "could not configure the second PostgreSQL cluster"
cluster_start || fail "the second PostgreSQL cluster did not start"
cluster_psql postgres -c "CREATE DATABASE $proof_db" || fail "could not create $proof_db"
wait "$client_build" || fail "the client did not build"

echo "==> [database] 7. (begins now too: its wait is over 60 s) a session of the server's own hangs"
create_own_db "$hung_db"
HAYCHAT_DATABASE_STATEMENT_SECONDS=8 start_own_server hung "$hung_port" "$hung_db"
wait_server_ready hung
server_address="127.0.0.1:$hung_port" start_client ivy "db-ivy-$run_tag"
expect_connected ivy
expect_delivery ivy "before the session hung" ivy
give_up hung ivy "given to a session that hangs" send 1
ivy_text=$given_text

echo "==> [database] 1. two servers started against one database take turns"
start_proof_server first
wait_server_ready first
start_proof_server second
wait_for_log second "$WAITING_LINE"
kill -INT "${server_pids[first]}"
expect_exit first 0 20
wait_server_ready second
grep -aF "$WAITING_LINE" "$(server_log second)" | sed 's/^/    /'
echo "    the second server started once the first had stopped"
kill -KILL "${server_pids[second]}"
expect_exit second 137 20
start_proof_server main
wait_server_ready main
main_server_pid=${server_pids[main]}
echo "    the server after a killed one started"

echo "==> [database] 2. a second server on the same database is refused"
start_client ann "db-ann-$run_tag"
start_client ben "db-ben-$run_tag"
# dot only listens, so nobody fetches dot's key before step 4.
start_client dot "db-dot-$run_tag"
expect_connected ann
expect_connected ben
expect_connected dot
start_a=$(lines ann)
start_proof_server refused "$second_port"
wait_for_log refused "$WAITING_LINE"
HAYCHAT_DATABASE_URL=127.0.0.1 HAYCHAT_DATABASE_PORT=$cluster_port \
	HAYCHAT_DATABASE_NAME=$proof_db make_admin "db-ann-$run_tag"
expect_event ann '^\{"event":"account_updated",.*"isAdmin":true' "$start_a" \
	"ann did not hear that make-admin.sql made her an admin"
expect_delivery ann "while a second server waits" ann ben
expect_exit refused 1 30
refusal=$(grep -aF "[Startup]" "$(server_log refused)" || true)
refused_database="$db_user@127.0.0.1:$cluster_port/$proof_db"
[[ "$refusal" == *"$REFUSED_TEXT $refused_database, or "*"stop the other"*"restart Post"* ]] ||
	fail "the refused server did not say why: ${refusal:-no [Startup] line}"
echo "    $refusal"
expect_delivery ben "after it was refused" ann ben

echo "==> [database] 3. PostgreSQL ends the server's sessions"
start_b=$(lines ben)
waits_before=$(log_lines main "$WAITING_LINE")
# The insert counts itself in a sequence, which no rollback undoes, and then waits.
cluster_psql "$proof_db" >/dev/null <<'SQL' || fail "could not make the trigger that waits"
CREATE SEQUENCE proof_runs;
CREATE FUNCTION proof_wait() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
	PERFORM nextval('proof_runs');
	PERFORM pg_sleep(60);
	RETURN NEW;
END $$;
CREATE TRIGGER proof_wait BEFORE INSERT ON chat_messages FOR EACH ROW
	WHEN (NEW.content = 'lost message in flight') EXECUTE FUNCTION proof_wait();
SQL
runs="SELECT CASE WHEN is_called THEN last_value ELSE 0 END FROM proof_runs"
send_message ann send 1 "lost message in flight"
flight_id=$sent_id
flight_start=$sent_start
deadline=$((SECONDS + command_timeout_secs))
until [[ $(cluster_psql "$proof_db" -c "$runs") == 1 ]]; do
	((SECONDS < deadline)) || fail "ann's message did not reach PostgreSQL"
	sleep 0.1
done
# One session does all of it: once the database takes no connections, no other gets in.
cluster_psql "$proof_db" -c "UPDATE pg_database SET datallowconn = false \
	WHERE datname = current_database()" -c "SELECT count(pg_terminate_backend(pid)) \
	FROM pg_stat_activity WHERE datname = current_database() \
	AND application_name = 'haychat-server'" -v owner="db-ben-$run_tag" \
	-f deploy/sql/make-admin.sql >/dev/null || fail "could not end the server's sessions"
wait_for_log main "$LOST_LINE" 1
expect_refused ann "$NOT_KNOWN"
expect_ok ann draft 1
[[ "$last_result" == *'"text":"",'*'"inFlight":1}' ]] ||
	fail "ann may not have the text back while nobody knows whether it was stored: $last_result"
expect_send_refused ann send 1 "lost message one"
expect_send_refused ann send 1 "lost message two"
cluster_psql postgres -c "UPDATE pg_database SET datallowconn = true WHERE datname = '$proof_db'"
wait_for_log main "$BACK_LINE" 1
sent_id=$flight_id
sent_start=$flight_start
expect_refused ann "$NOT_STORED"
expect_settled ann ben 1 "lost message in flight" 0
expect_delivery ann "sent after the sessions were ended" ann ben
expect_event ben '^\{"event":"account_updated",.*"isAdmin":true' "$start_b" \
	"ben did not hear of the role he got while the server had no database"
held=$(lock_holder)
[[ "$held" =~ ^[0-9]+$ ]] || fail "expected the server to hold the lock again, found: ${held:-none}"
ran=$(cluster_psql "$proof_db" -c "$runs")
[[ "$ran" == 1 ]] || fail "the server ran the lost message's insert $ran times"
[[ $(log_lines main "$WAITING_LINE") == "$waits_before" ]] ||
	fail "the server took its own lost session for another server"

echo "==> [database] 4. PostgreSQL stops for a few seconds"
ben_id=$(user_id ann "db-ben-$run_tag")
dot_id=$(user_id ann "db-dot-$run_tag")
start_b=$(lines ben)
expect_ok ann dm "$ben_id" "before the outage"
expect_event ben '^\{"event":"direct_message",.*"content":"before the outage"' "$start_b" \
	"ben did not get ann's direct message"
head -c 200000 /dev/urandom >"$work_dir/upload.bin"
cluster_stop || fail "the second PostgreSQL cluster did not stop"
stopped_at=$SECONDS
wait_for_log main "$LOST_LINE" 2
expect_send_refused ann send 1 "lost message three"
expect_send_refused ben send 1 "lost message four"
expect_send_refused ann dm "$ben_id" "lost direct message"
start_a=$(lines ann)
expect_ok ann attach-upload 1 "$work_dir/upload.bin"
expect_event ann "^\\{\"event\":\"attachment_error\",.*\"error\":\"$UNAVAILABLE\"" "$start_a" \
	"ann's upload was not refused while the database was away"
# Encrypted or not at all: ann has no key of dot's yet and cannot get one now.
start_a=$(lines ann)
start_d=$(lines dot)
expect_ok ann dm "$dot_id" "waited for a key"
[[ "$last_result" == *'"queued":true'* ]] ||
	fail "ann's message to dot did not wait for dot's key: $last_result"
expect_event ann \
	"^\\{\"event\":\"protocol_error\",.*\"message\":\"$UNAVAILABLE\",\"clientMessageID\":\"\"" \
	"$start_a" "the request for dot's key was not refused while the database was away"
start_client cat "db-cat-$run_tag"
expect_event cat "^\\{\"event\":\"connect_failed\",.*$UNAVAILABLE.*\"retryable\":true" 0 \
	"cat's sign-in was not refused as something to try again"
((SECONDS - stopped_at >= 3)) || sleep $((3 - (SECONDS - stopped_at)))
cluster_start || fail "the second PostgreSQL cluster did not start again"
wait_for_log main "$BACK_LINE" 2
# Before anything else of ann's, because a new message would bring the next try forward.
expect_event ann \
	"^\\{\"event\":\"direct_queue\",.*\"peerUserID\":$dot_id,\"state\":\"sent\"" \
	"$start_a" "ann's message to dot still waits for dot's key after the outage"
expect_event dot '^\{"event":"direct_message",.*"encrypted":true,.*"content":"waited for a key"' \
	"$start_d" "dot did not get the message that waited for dot's key"
expect_connected cat
expect_delivery ann "sent after the outage" ann ben cat
start_b=$(lines ben)
expect_ok ann dm "$ben_id" "after the outage"
expect_event ben '^\{"event":"direct_message",.*"content":"after the outage"' "$start_b" \
	"ben did not get a direct message after the outage"
start_a=$(lines ann)
expect_ok ann attach-upload 1 "$work_dir/upload.bin"
expect_event ann '^\{"event":"attachment_done",.*"direction":"upload"' "$start_a" \
	"ann's upload did not work after the outage"

kill -0 "$main_server_pid" || fail "the server did not run through both outages"
lost_lines=$(log_lines main "$LOST_LINE")
back_lines=$(log_lines main "$BACK_LINE")
[[ "$lost_lines" == 2 && "$back_lines" == 2 ]] ||
	fail "expected 2 losses and 2 returns logged, found $lost_lines and $back_lines"
grep -aF -e "$LOST_LINE" -e "$BACK_LINE" "$(server_log main)" | sed 's/^/    /'
stored=$(cluster_psql "$proof_db" -c "SELECT count(*) FROM chat_messages \
	WHERE content LIKE 'lost message%'")
[[ "$stored" == 0 ]] || fail "$stored refused messages were stored"
stored=$(cluster_psql "$proof_db" -c "SELECT count(*), count(envelope) FROM direct_messages \
	WHERE recipient_user_id = $dot_id")
[[ "$stored" == "1|1" ]] ||
	fail "expected one direct message to dot, encrypted, found (all|encrypted) $stored"
stop_client dot
stop_client cat
stop_client ben
stop_client ann
kill -INT "$main_server_pid"
expect_exit main 0 20

echo "==> [database] 5. PostgreSQL freezes, and nobody closes the connection"
statement_secs=8
HAYCHAT_DATABASE_STATEMENT_SECONDS=$statement_secs start_proof_server frozen
wait_server_ready frozen
frozen_server_pid=${server_pids[frozen]}
start_client eve "db-eve-$run_tag"
start_client fay "db-fay-$run_tag"
expect_connected eve
expect_connected fay
expect_delivery eve "before it froze" eve fay

start_f=$(lines fay)
cluster_signal STOP || fail "could not freeze the second PostgreSQL cluster"
send_message eve send 1 "held for a moment"
sleep 2
! tail -n "+$((start_f + 1))" "$work_dir/fay.out" | grep -qF "held for a moment" ||
	fail "a message got through a frozen PostgreSQL"
cluster_signal CONT || fail "could not thaw the second PostgreSQL cluster"
expect_event fay '^\{"event":"room_chat",.*"content":"held for a moment"' "$start_f" \
	"fay did not get the message sent into a short freeze"
[[ $(log_lines frozen "$LOST_LINE") == 0 ]] || fail "the server gave up before its limit"
echo "    a freeze of 2 s only held the message up"

# fay_behind: a message of fay's, behind eve's in the server's queue. Sets waited.
fay_behind() {
	sleep 0.5
	expect_send_refused fay send 1 "refused behind it"
	waited=$((SECONDS - asked_at))
}
behind_it=fay_behind
give_up cluster eve "given up on" send 1
behind_it=""
frozen_text=$given_text
# A second less: SECONDS counts whole ones.
((waited >= statement_secs - 1)) || fail "the server gave up after ${waited}s"
asked_at=$SECONDS
expect_send_refused eve send 1 "refused while it is frozen"
((SECONDS - asked_at < statement_secs)) || fail "a later message waited as well"
thaw cluster
given_up="SELECT count(*) FROM chat_messages WHERE content = '$frozen_text'"
settled=$(cluster_psql "$proof_db" -c "$given_up")
expect_settled eve fay 1 "$frozen_text" "$settled"
expect_delivery eve "after the thaw" eve fay

give_up session eve "given to a hung session" send 1
hung_text=$given_text
hung=${freeze_session[session]}
wait_for_log frozen "$OWN_SESSION_LINE" $((freeze_waits[session] + 1))
expect_send_refused eve send 1 "refused while the old session holds the lock"
[[ $(lock_holder) == "$hung" ]] || fail "the hung session lost the lock before it ended"
[[ $(log_lines frozen "$BACK_LINE") == $((freeze_losses[session] - 1)) ]] ||
	fail "the server went on without the lock"
thaw session
hung_up="SELECT count(*) FROM chat_messages WHERE content = '$hung_text'"
hung_settled=$(cluster_psql "$proof_db" -c "$hung_up")
held=$(lock_holder)
[[ "$held" =~ ^[0-9]+$ && "$held" != "$hung" ]] ||
	fail "expected a new session to hold the lock, found: ${held:-none}"
expect_settled eve fay 1 "$hung_text" "$hung_settled"
expect_delivery eve "after the hung session" eve fay

# The history shows what was settled when the server came back.
[[ $(cluster_psql "$proof_db" -c "$given_up") == "$settled" &&
	$(cluster_psql "$proof_db" -c "$hung_up") == "$hung_settled" ]] ||
	fail "a statement was carried out after the server had its new session"
start_f=$(lines fay)
expect_ok fay history 1
page=$(wait_for_match fay '^\{"event":"room_history",.*"roomID":1,' "$start_f") ||
	fail "fay got no history"
[[ $(grep -oF "\"content\":\"$frozen_text\"" <<<"$page" | wc -l) == "$settled" &&
	$(grep -oF "\"content\":\"$hung_text\"" <<<"$page" | wc -l) == "$hung_settled" ]] ||
	fail "the history does not show what is stored ($settled and $hung_settled): $page"
echo "    messages given up and stored: $settled in the freeze, $hung_settled in the hung session"

start_e=$(lines eve)
HAYCHAT_DATABASE_URL=127.0.0.1 HAYCHAT_DATABASE_PORT=$cluster_port \
	HAYCHAT_DATABASE_NAME=$proof_db make_admin "db-eve-$run_tag"
expect_event eve '^\{"event":"account_updated",.*"isAdmin":true' "$start_e" \
	"eve did not hear that make-admin.sql made her an admin"
fay_id=$(user_id eve "db-fay-$run_tag")
start_e=$(lines eve)
expect_ok eve room-create "text,admin-invite,encrypted,managers=none" "sealed-$run_tag"
created=$(wait_for_match eve "^\\{\"event\":\"room_created\",.*\"name\":\"sealed-$run_tag\"" \
	"$start_e") || fail "eve could not make an encrypted room"
sealed_room=$(json_field "$created" roomID)
expect_event eve "^\\{\"event\":\"room_log\",.*\"roomID\":$sealed_room,\"status\":\"verified\"" \
	"$start_e" "eve did not verify the member log of the encrypted room"
start_f=$(lines fay)
expect_ok eve room-add "$sealed_room" "$fay_id"
expect_event fay \
	"^\\{\"event\":\"room_log\",.*\"roomID\":$sealed_room,.*\"logVersion\":2," "$start_f" \
	"fay did not verify the member log of the encrypted room"
expect_ok eve send "$sealed_room" "opens the chain"
expect_event fay '^\{"event":"room_(chat|opened)",.*"content":"opens the chain"' "$start_f" \
	"fay could not read eve's encrypted message"
start_f=$(lines fay)
expect_ok eve dm "$fay_id" "opens the conversation"
expect_event fay '^\{"event":"direct_message",.*"content":"opens the conversation"' "$start_f" \
	"fay did not get eve's direct message"

give_up cluster eve "sealed and given up on" dm "$fay_id"
direct_text=$given_text
thaw cluster
direct_settled=$(cluster_psql "$proof_db" -c "SELECT count(*) FROM direct_messages \
	WHERE encode(client_message_id, 'hex') = '$given_id' AND envelope IS NOT NULL")
expect_settled eve fay "@$fay_id" "$direct_text" "$direct_settled"

# This time eve's connection ends as well: fay hears of the message from the server all the same,
# and eve's client finds it, or that it is not there, in the history.
give_up cluster eve "sealed to the room and given up on" send "$sealed_room"
room_text=$given_text
start_e=$(lines eve)
expect_ok eve reconnect
expect_event eve "^\\{\"event\":\"connect_failed\",.*$UNAVAILABLE.*\"retryable\":true" "$start_e" \
	"eve's sign-in was not refused as something to try again"
thaw cluster
room_settled=$(cluster_psql "$proof_db" -c "SELECT count(*) FROM chat_messages \
	WHERE encode(client_message_id, 'hex') = '$given_id' AND sealed IS NOT NULL")
expect_event eve '^\{"event":"connected",' "$start_e" "eve did not get in again"
expect_settled eve fay "$sealed_room" "$room_text" "$room_settled"

edited_id=$(cluster_psql "$proof_db" -c "SELECT id FROM chat_messages \
	WHERE content = 'after the thaw'")
start_e=$(lines eve)
start_f=$(lines fay)
give_up cluster eve "edited and given up on" msg-edit 1 "$edited_id"
edit_text=$given_text
thaw cluster
edit_settled=$(cluster_psql "$proof_db" -c "SELECT count(*) FROM chat_message_edits \
	WHERE message_id = $edited_id")
if [[ "$edit_settled" == 1 ]]; then
	for client in eve fay; do
		start=$start_e
		[[ "$client" == eve ]] || start=$start_f
		expect_event "$client" \
			"^\\{\"event\":\"message_edited\",.*\"content\":\"$edit_text\"" "$start" \
			"$client was not told of the edit, which is stored"
	done
else
	expect_event eve \
		"^\\{\"event\":\"protocol_error\",.*\"message\":\"$CHANGE_NOT_STORED .message $edited_id" \
		"$start_e" "eve was not told that the edit was not stored"
fi
echo "    also given up and stored: $direct_settled direct message, $room_settled in the" \
	"encrypted room, $edit_settled edit"

# Nobody was told twice, later either.
expect_delivery eve "after everything" eve fay
for text in "$frozen_text:$settled" "$hung_text:$hung_settled" \
	"$direct_text:$direct_settled" "$room_text:$room_settled"; do
	[[ $(heard fay "${text%:*}") == "${text##*:}" ]] ||
		fail "fay heard of \"${text%:*}\" $(heard fay "${text%:*}") times"
done
stored=$(cluster_psql "$proof_db" -c "SELECT count(*) FROM chat_messages \
	WHERE content LIKE 'refused %'")
[[ "$stored" == 0 ]] || fail "$stored refused messages were stored"
kill -0 "$frozen_server_pid" || fail "the server did not run through the freezes"
stop_client fay
stop_client eve
kill -INT "$frozen_server_pid"
expect_exit frozen 0 20

echo "==> [database] 6. the server whose lock was taken over gives up"
expect_exit takeover 1 120
gave_up=$(grep -aF "[Main] Shutting down: " "$(server_log takeover)" || true)
[[ "$gave_up" == *"$REFUSED_TEXT"*"/$takeover_db, or "* ]] ||
	fail "the server did not say why it stopped: ${gave_up:-no line}"
echo "    $gave_up"

echo "==> [database] 7. the server whose own session hangs waits for it"
# The second one comes when the wait that would end the server for another one's session is over.
wait_for_log hung "$OWN_SESSION_LINE" $((freeze_waits[hung] + 2))
expect_send_refused ivy send 1 "refused after a minute"
[[ $(lock_holder main_psql "$hung_db") == "${freeze_session[hung]}" ]] ||
	fail "the hung session lost the lock before it ended"
[[ $(log_lines hung "$BACK_LINE") == $((freeze_losses[hung] - 1)) ]] ||
	fail "the server went on without the lock"
thaw hung
stored=$(main_psql "$hung_db" -c "SELECT count(*) FROM chat_messages \
	WHERE content = '$ivy_text'")
expect_settled ivy ivy 1 "$ivy_text" "$stored"
expect_delivery ivy "after a minute without a database" ivy
grep -aF -e "$LOST_LINE" -e "$OWN_SESSION_LINE" -e "$BACK_LINE" "$(server_log hung)" |
	sed 's/^/    /'
stop_client ivy
kill -INT "${server_pids[hung]}"
expect_exit hung 0 20
echo "==> [database] 8. a slow migration finishes, and one that is stopped leaves nothing"
wait_server_ready slow
for line in "Applying $SLOW_MIGRATION" "Still applying $SLOW_MIGRATION after 10s" \
	"Applied $SLOW_MIGRATION in "; do
	grep -aF "[Database] $line" "$(server_log slow)" | sed 's/^/    /' ||
		fail "the server did not log: $line"
done
kill -INT "${server_pids[slow]}"
expect_exit slow 0 20

create_own_db "$stopped_db"
slow_migration "$stopped_db" 600
# stop_migration SERVER SIGNAL STATUS: stops a server in the middle of the migration.
stop_migration() {
	local deadline
	start_own_server "$1" "$stopped_port" "$stopped_db"
	wait_for_log "$1" "[Database] Applying $SLOW_MIGRATION"
	deadline=$((SECONDS + command_timeout_secs))
	until [[ $(main_psql "$stopped_db" -c "SELECT count(*) FROM pg_stat_activity \
		WHERE datname = current_database() AND wait_event = 'PgSleep'") == 1 ]]; do
		((SECONDS < deadline)) || fail "server $1 is not in the middle of the migration"
		sleep 0.1
	done
	kill "-$2" "${server_pids[$1]}"
	expect_exit "$1" "$3" 5
}
stop_migration interrupted INT 1
grep -aF "[Startup] startup interrupted during $SLOW_MIGRATION" "$(server_log interrupted)" |
	sed 's/^/    /' || fail "the interrupted server did not say that it was migrating"
# This one can only get as far once PostgreSQL has given up the migration of the one before.
stop_migration terminated TERM 143
main_psql "$stopped_db" -c "DROP EVENT TRIGGER proof_wait"
left=$(main_psql "$stopped_db" -c "SELECT count(*) FROM pg_class \
	WHERE relnamespace = 'public'::regnamespace")
[[ "$left" == 0 ]] || fail "the stopped migrations left $left tables and indexes"
start_own_server after "$stopped_port" "$stopped_db"
wait_server_ready after
kill -INT "${server_pids[after]}"
expect_exit after 0 20
echo "    PostgreSQL undid the migrations of both, and the next server started"

echo "==> [database] passed"
