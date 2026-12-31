# shellcheck shell=bash
# The globals below are set by the sourcing script, and client_pid/client_fd are associative
# arrays declared there, which shellcheck cannot see from this file; last_result is read there.
# shellcheck disable=SC2154,SC2004,SC2034

# Helpers shared by the dev/*-proof.sh and *-smoke.sh scripts for driving headless clients
# (docs/testing-harness.md) from bash. Source it after setting:
#   repo_dir              the repository root (make_admin reads deploy/sql/make-admin.sql)
#   work_dir              scratch directory; client NAME writes NAME.out and NAME.err there
#   client_bin            the built client binary
#   server_address        HOST:PORT the clients connect to
#   command_timeout_secs  how long each wait may take
#   client_pid, client_fd associative arrays (declare -A), filled by start_client
# and optionally smoke_label (the tag in FAIL lines) and watched_pid, another process whose
# exit ends every wait early (ui-smoke.sh watches its GUI client this way).

# watched_process_alive: false, with a message, once $watched_pid has exited.
watched_process_alive() {
	if [[ -n "${watched_pid:-}" ]] && ! kill -0 "$watched_pid" 2>/dev/null; then
		echo "process $watched_pid exited while waiting" >&2
		return 1
	fi
	return 0
}

print_client_output() {
	local client
	for client in "${!client_pid[@]}"; do
		echo "---- client $client stdout ----" >&2
		cat "$work_dir/$client.out" >&2 || true
		echo "---- client $client stderr ----" >&2
		cat "$work_dir/$client.err" >&2 || true
	done
	echo "---- end client output ----" >&2
}

fail() {
	echo "==> [${smoke_label:-harness}] FAIL: $*" >&2
	exit 1
}

# start_client NAME NICKNAME [PROFILE]: starts a headless client with its own profile
# directory (profile-NAME, or profile-PROFILE to reuse another client's identity). Its stdin
# is a named pipe held open on a file descriptor, so the client keeps running between
# commands; closing it would be EOF, which the harness treats as quit.
start_client() {
	local client=$1 nickname=$2 profile=${3:-$1} fd
	mkfifo "$work_dir/$client.in"
	"$client_bin" --headless --name "$nickname" --server "$server_address" \
		--config-dir "$work_dir/profile-$profile" \
		--connect-timeout "$((command_timeout_secs * 1000))" \
		<"$work_dir/$client.in" >"$work_dir/$client.out" 2>"$work_dir/$client.err" &
	client_pid[$client]=$!
	exec {fd}>"$work_dir/$client.in"
	client_fd[$client]=$fd
}

# copy_profile FROM TO: copies profile-FROM to profile-TO, for a second client process of the same
# account, which becomes a device of its own once both have signed in (#86). A client locks its
# profile directory (#81), so two processes never share one; copy only a profile no client is
# running on.
copy_profile() {
	[[ ! -e "$work_dir/profile-$2" ]] || fail "profile $2 already exists"
	cp -r -- "$work_dir/profile-$1" "$work_dir/profile-$2" || fail "could not copy profile $1"
}

# terminate_client CLIENT [SECONDS]: sends SIGTERM to a running client, with its stdin still
# open, and fails unless it exits with code 0 within SECONDS (default 10). #36: the harness
# handles SIGTERM itself, also while SDL audio is open.
terminate_client() {
	local client=$1 limit=${2:-10} pid=${client_pid[$1]} fd=${client_fd[$1]} status=0 watchdog
	kill -TERM "$pid" || fail "could not send SIGTERM to client $client"
	# A zombie still answers kill -0, so wait for it, with a watchdog that kills it after
	# SECONDS.
	(
		sleep "$limit"
		kill -KILL "$pid" 2>/dev/null
	) >/dev/null 2>&1 &
	watchdog=$!
	wait "$pid" || status=$?
	kill "$watchdog" 2>/dev/null || true
	wait "$watchdog" 2>/dev/null || true
	exec {fd}>&-
	unset "client_pid[$client]"
	((status != 137)) || fail "client $client did not exit within ${limit}s of SIGTERM"
	((status == 0)) || fail "client $client exited with status $status after SIGTERM"
	grep -qF '[Info] SIGTERM received; exiting' "$work_dir/$client.err" ||
		fail "client $client did not say that SIGTERM stopped it"
}

# start_client_at NAME NICKNAME ADDRESS [OPTION...]: start_client for another server address,
# with extra harness options (for example --invite-code CODE --reason TEXT, or --register),
# always with its own profile directory profile-NAME.
start_client_at() {
	local client=$1 nickname=$2 address=$3 fd
	shift 3
	mkfifo "$work_dir/$client.in"
	"$client_bin" --headless --name "$nickname" --server "$address" \
		--config-dir "$work_dir/profile-$client" \
		--connect-timeout "$((command_timeout_secs * 1000))" "$@" \
		<"$work_dir/$client.in" >"$work_dir/$client.out" 2>"$work_dir/$client.err" &
	client_pid[$client]=$!
	exec {fd}>"$work_dir/$client.in"
	client_fd[$client]=$fd
}

# start_offline_client NAME PROFILE: a client that does not connect, for a profile that may
# still be empty.
start_offline_client() {
	local client=$1 profile=$2 fd
	mkfifo "$work_dir/$client.in"
	"$client_bin" --headless --offline --config-dir "$work_dir/profile-$profile" \
		<"$work_dir/$client.in" >"$work_dir/$client.out" 2>"$work_dir/$client.err" &
	client_pid[$client]=$!
	exec {fd}>"$work_dir/$client.in"
	client_fd[$client]=$fd
}

# wait_for_line CLIENT FIXED_TEXT [START_LINE]: waits until a complete stdout line after
# START_LINE contains FIXED_TEXT and prints it.
wait_for_line() {
	local client=$1 text=$2 start=${3:-0} line alive
	local deadline=$((SECONDS + command_timeout_secs))
	while ((SECONDS < deadline)); do
		# Liveness is read before the output: a client that answers and exits at once (quit)
		# must not be reported as exited when its answer is already in the file.
		alive=1
		kill -0 "${client_pid[$client]}" 2>/dev/null || alive=0
		line=$(tail -n "+$((start + 1))" "$work_dir/$client.out" | grep -F -- "$text" |
			grep -m1 '}$' || true)
		if [[ -n "$line" ]]; then
			printf '%s\n' "$line"
			return 0
		fi
		if ((alive == 0)); then
			echo "client $client exited while waiting for: $text" >&2
			return 1
		fi
		watched_process_alive || return 1
		sleep 0.1
	done
	echo "client $client timed out after ${command_timeout_secs}s waiting for: $text" >&2
	return 1
}

# wait_for_match CLIENT REGEX [START_LINE]: like wait_for_line, for an extended regex.
wait_for_match() {
	local client=$1 pattern=$2 start=${3:-0} line alive
	local deadline=$((SECONDS + command_timeout_secs))
	while ((SECONDS < deadline)); do
		# Liveness is read before the output: a client that answers and exits at once (quit)
		# must not be reported as exited when its answer is already in the file.
		alive=1
		kill -0 "${client_pid[$client]}" 2>/dev/null || alive=0
		line=$(tail -n "+$((start + 1))" "$work_dir/$client.out" | grep -E -m1 -- "$pattern" |
			grep '}$' || true)
		if [[ -n "$line" ]]; then
			printf '%s\n' "$line"
			return 0
		fi
		if ((alive == 0)); then
			echo "client $client exited while waiting for: $pattern" >&2
			return 1
		fi
		watched_process_alive || return 1
		sleep 0.1
	done
	echo "client $client timed out after ${command_timeout_secs}s waiting for: $pattern" >&2
	return 1
}

# client_command CLIENT COMMAND...: sends one command line and prints its result line. Results
# are the only lines that start with {"ok": and commands run in order, so the first result
# after the send belongs to this command.
client_command() {
	local client=$1
	shift
	local start
	start=$(wc -l <"$work_dir/$client.out")
	printf '%s\n' "$*" >&"${client_fd[$client]}"
	wait_for_line "$client" '{"ok":' "$start"
}

# expect_ok CLIENT COMMAND...: runs a command and fails unless it reports ok.
expect_ok() {
	local client=$1 result
	shift
	result=$(client_command "$client" "$@") || fail "client $client: no result for \`$*\`"
	echo "    $client> $*"
	echo "    $client< $result"
	[[ "$result" == '{"ok":true,'* ]] || fail "client $client: \`$*\` failed: $result"
	last_result=$result
}

# expect_connected CLIENT: waits for the first `connected` line. A retried attempt prints
# `connecting` and `connect_failed` lines before it; a failure that stops retrying (or the
# --connect-timeout) ends the client with exit code 2 after its last `connect_failed` line.
expect_connected() {
	local client=$1 line failure
	if ! line=$(wait_for_line "$client" '{"event":"connected",' 0); then
		failure=$(grep -F '{"event":"connect_failed",' "$work_dir/$client.out" | tail -n 1 || true)
		fail "client $client could not connect: ${failure:-no connect_failed line}"
	fi
	echo "    $client< $line"
}

# reconnect_client CLIENT: runs `reconnect` and waits for the `connected` line printed after
# it. A bare `wait connected` is not enough: it counts every `connected` event since the client
# started, and the first sign-in's (which expect_connected only reads) can still be counted, so
# it may return at once and the next command fails with "Not connected to the server". The
# last `wait connected 0` takes this session's event off the count, leaving it as it was.
reconnect_client() {
	local client=$1 start line
	start=$(wc -l <"$work_dir/$client.out")
	expect_ok "$client" reconnect
	line=$(wait_for_line "$client" '{"event":"connected",' "$start") ||
		fail "client $client did not connect again after \`reconnect\`"
	echo "    $client< $line"
	expect_ok "$client" wait connected 0
}

# make_admin NICKNAME: gives an existing account the admin role by running
# deploy/sql/make-admin.sql with psql against the database named by HAYCHAT_DATABASE_* (the
# same variables, and defaults, the server and dev/live-proof.sh use). The account must exist,
# so the client has to have connected once under that name. A connected client hears of the role
# at once (account_updated, #75); wait for that event before using it on the same session.
make_admin() {
	local nickname=$1
	command -v psql >/dev/null 2>&1 || fail "make_admin needs psql on PATH"
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
		-v owner="$nickname" -f "$repo_dir/deploy/sql/make-admin.sql" >/dev/null ||
		fail "could not make $nickname an admin"
	echo "    made $nickname an admin (deploy/sql/make-admin.sql)"
}

# digest_ids LINE LIST: the user IDs in one list of a user_key_digests line (protocol 43),
# comma-separated.
digest_ids() {
	[[ "$1" =~ \"$2\":\[([0-9,]*)\] ]] || fail "no $2 in $1"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# digest_has LINE LIST USER_ID...: every user is in that list of a user_key_digests line. An admin
# also pins the members of other encrypted rooms, whose logs it replays, so it can hold more.
digest_has() {
	local ids user
	ids=",$(digest_ids "$1" "$2"),"
	for user in "${@:3}"; do
		[[ "$ids" == *",$user,"* ]] || return 1
	done
}

stop_client() {
	local client=$1 status=0 fd=${client_fd[$1]}
	expect_ok "$client" quit
	exec {fd}>&-
	wait "${client_pid[$client]}" || status=$?
	unset "client_pid[$client]"
	[[ $status -eq 0 ]] || fail "client $client exited with status $status after quit"
}

# key_command CLIENT COMMAND PATH PASSPHRASE: key-export, key-import and their like, with the
# passphrase left out of what the script prints. Its result line is in last_result.
key_command() {
	local client=$1 command=$2 path=$3 passphrase=$4
	echo "    $client> $command $path (passphrase)"
	last_result=$(client_command "$client" "$command" "$path" "$passphrase") ||
		fail "client $client: no result for $command"
	echo "    $client< $last_result"
}

# secret_command CLIENT COMMAND PASSPHRASE: device-lock and device-passphrase, with the passphrase left
# out of what the script prints. Its result line is in last_result.
secret_command() {
	local client=$1 command=$2 passphrase=$3
	echo "    $client> $command (passphrase)"
	last_result=$(client_command "$client" "$command" "$passphrase") ||
		fail "client $client: no result for $command"
	echo "    $client< $last_result"
}

# protect_account CLIENT PASSPHRASE: the account gets its passphrase (#86), and the client has the
# account's key only behind that. On the way it gets a key of its own and signs in again.
protect_account() {
	local client=$1 _
	secret_command "$client" device-lock "$2"
	[[ "$last_result" == '{"ok":true,'* ]] || fail "client $client set no passphrase: $last_result"
	for _ in $(seq 1 100); do
		last_result=$(client_command "$client" device-status) || fail "client $client: no device-status"
		[[ "$last_result" != *'"isLocked":true'* ]] || break
		sleep 0.1
	done
	[[ "$last_result" == *'"isLocked":true'* ]] ||
		fail "client $client still has the account's key without the passphrase: $last_result"
	expect_ok "$client" wait room_list 8000
}

expect_key_error() {
	local why=$1 text=$2
	[[ "$last_result" == '{"ok":false,'*"$text"* ]] || fail "$why: $last_result"
}
