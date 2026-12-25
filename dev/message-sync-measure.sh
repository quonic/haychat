#!/usr/bin/env bash
set -euo pipefail

# What the message sync costs a client (#85 F2, protocol 53): manual, not in CI. For
# docs/e2ee-measurements.md:
#
#   first sync:  bob was away while alice wrote HAYCHAT_SYNC_MEASURE_ROOM (10000) messages in an
#                encrypted room and HAYCHAT_SYNC_MEASURE_DIRECT (2000) to him. The time from his
#                sign-in until all of them are on his disk, the bytes, and the largest memory use
#   sign-in:     the bytes of his next sign-in, with nothing new, beside the same profile with a
#                key store that says it is from a newer build: it is read but not written, and so
#                nothing is synced. Then again with HAYCHAT_SYNC_MEASURE_PEERS (100) more direct
#                conversations
#   page:        the bytes of the direct conversation's newest page, for bob, who has the messages,
#                and for that other profile, which needs the sealed bytes from the server
#
# Bytes are the payloads of the control channel (net-stats). `./dev.sh live --e2ee-measure` runs it
# after dev/message-cache-measure.sh; HAYCHAT_E2EE_MEASURE_ONLY=message-sync runs it alone. The
# server must be a throwaway one.
#
# Usage: dev/message-sync-measure.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
room_messages=${HAYCHAT_SYNC_MEASURE_ROOM:-10000}
direct_messages=${HAYCHAT_SYNC_MEASURE_DIRECT:-2000}
peers=${HAYCHAT_SYNC_MEASURE_PEERS:-100}
command_timeout_secs=30
smoke_label=message-sync-measure

work_dir=$(mktemp -d -t haychat-sync-measure.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}

declare -A client_pid=()
declare -A client_fd=()

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

on_exit() {
	local status=$? client
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	if [[ $status -ne 0 ]]; then
		print_client_output 2>&1 | cut -c1-400 | tail -n 60 >&2
	fi
	rm -rf -- "${work_dir:?}"
	exit "$status"
}
trap on_exit EXIT

say() {
	echo "==> [message-sync-measure] $*"
}

lines() {
	wc -l <"$work_dir/$1.out"
}

run_sql() {
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
		-c "$1" || fail "SQL failed"
}

# control CLIENT: the control channel's sent and received bytes since CLIENT connected.
control() {
	local result pattern
	result=$(client_command "$1" net-stats) || fail "client $1: no net-stats"
	pattern="\"name\":\"control\",\"sentPackets\":[0-9]+,\"sentBytes\":([0-9]+),"
	pattern+="\"receivedPackets\":[0-9]+,\"receivedBytes\":([0-9]+)\\}"
	[[ "$result" =~ $pattern ]] || fail "no control channel in: $result"
	echo "${BASH_REMATCH[@]:1:2}"
}

# quiet CLIENT: waits until CLIENT's control channel was quiet for two seconds, and prints its
# bytes.
quiet() {
	local before="" now quiet_polls=0 poll
	wait_for_line "$1" '{"event":"connected",' 0 >/dev/null || fail "client $1 never connected"
	for ((poll = 0; poll < 240; poll++)); do
		now=$(control "$1")
		if [[ "$now" == "$before" ]]; then
			((++quiet_polls >= 4)) && break
		else
			quiet_polls=0
		fi
		before=$now
		sleep 0.5
	done
	((quiet_polls >= 4)) || fail "client $1's control channel never went quiet"
	echo "$now"
}

# without_sync NAME: a copy of bob's profile whose key store is not written any more.
without_sync() {
	local store
	copy_profile bob "$1"
	for store in "$work_dir/profile-$1"/haychat/keys/*; do
		sed -i -E 's/("format": *)[0-9]+/\1999/' "$store"
	done
}

cd "$repo_dir"
say "building the client (-o:speed)"
odin build client -o:speed -out:"$client_bin"

say "$room_messages messages in a room and $direct_messages to bob, who is away"
alice="sya-$run_tag"
bob="syb-$run_tag"
start_client a "$alice" >/dev/null
start_client b "$bob" bob >/dev/null
expect_connected a >/dev/null
expect_connected b >/dev/null
make_admin "$alice" >/dev/null
reconnect_client a >/dev/null
expect_ok a users >/dev/null
[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$bob\", ]] || fail "no account for bob"
bob_id=${BASH_REMATCH[1]}
expect_ok b users >/dev/null
[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$alice\", ]] || fail "no account for alice"
alice_id=${BASH_REMATCH[1]}
start=$(lines a)
expect_ok a room-create "text,admin-invite,encrypted,managers=none" "measure-$run_tag" >/dev/null
created=$(wait_for_match a '^\{"event":"room_created",' "$start") || fail "no room"
[[ "$created" =~ \"roomID\":([0-9]+) ]] || fail "no room ID in $created"
room_id=${BASH_REMATCH[1]}
wait_for_match a "^\\{\"event\":\"room_log\",.*\"roomID\":$room_id,.*\"logVersion\":1," \
	"$start" >/dev/null || fail "alice did not verify the room"
expect_ok a room-add "$room_id" "$bob_id" >/dev/null
wait_for_match b "^\\{\"event\":\"room_log\",.*\"roomID\":$room_id,.*\"logVersion\":2," 0 \
	>/dev/null || fail "bob did not verify the room"
expect_ok a dm "$bob_id" "the first of $run_tag" >/dev/null
wait_for_line b "\"content\":\"the first of $run_tag\"" 0 >/dev/null || fail "bob got nothing"
stop_client b >/dev/null

# send_all COMMAND ID COUNT TEXT: in groups, since the harness and the server take what comes.
send_all() {
	local command=$1 id=$2 count=$3 text=$4 number
	for ((number = 1; number <= count; number++)); do
		printf '%s %s %s %s of %s\n' "$command" "$id" "$text" "$number" "$run_tag" \
			>&"${client_fd[a]}"
		if ((number % 100 == 0 || number == count)); then
			command_timeout_secs=120 wait_for_line a \
				"\"content\":\"$text $number of $run_tag\"" 0 >/dev/null ||
				fail "alice did not see $text $number"
		fi
	done
}
started=$SECONDS
send_all send "$room_id" "$room_messages" message
send_all dm "$bob_id" "$direct_messages" direct
say "written in $((SECONDS - started)) s"

mkfifo "$work_dir/first.in"
"$client_bin" --headless --name "$bob" --server "$server_address" \
	--config-dir "$work_dir/profile-bob" \
	<"$work_dir/first.in" >"$work_dir/first.out" 2>"$work_dir/first.err" &
client_pid[first]=$!
exec {fd}>"$work_dir/first.in"
client_fd[first]=$fd
printf 'line-times on\nwait connected 20000\nwait room_list 20000\n' >&"$fd"
deadline=$((SECONDS + 300))
while true; do
	status=$(client_command first sync-status) || fail "no sync-status"
	[[ "$status" == *'"complete":true'* ]] && break
	((SECONDS < deadline)) || fail "the first sync did not end: ${status:0:400}"
	sleep 0.1
done
at() {
	[[ "$1" =~ \"atMS\":([0-9]+) ]] || fail "no time in ${1:0:200}"
	echo "${BASH_REMATCH[1]}"
}
begun=$(at "$(grep -m1 '"cmd":"wait","event":"connected"' "$work_dir/first.out")")
ended=$(at "$status")
[[ "$status" =~ \"pages\":([0-9]+),\"items\":([0-9]+) ]] || fail "no counts in ${status:0:400}"
pages=${BASH_REMATCH[1]} items=${BASH_REMATCH[2]}
((items >= room_messages + direct_messages)) || fail "only $items items were fetched"
memory=$(sed -nE 's/^VmHWM:\s+([0-9]+) kB/\1/p' "/proc/${client_pid[first]}/status")
read -r sent received <<<"$(control first)"
say "first sync: $items items on $pages pages in $((ended - begun)) ms," \
	"sent $sent bytes, received $received bytes, peak memory $memory KiB"
stop_client first >/dev/null

# sign_in NAME PROFILE LABEL: the bytes of a sign-in, without the pages the harness asks for.
sign_in() {
	start_client "$1" "$bob" "$2" >/dev/null
	read -r sent received <<<"$(quiet "$1")"
	say "sign-in, $3: sent $sent bytes, received $received bytes"
}
# page CLIENT LABEL
page() {
	local before after
	before=$(control "$1")
	start=$(lines "$1")
	expect_ok "$1" dm-history "$alice_id" >/dev/null
	wait_for_line "$1" '{"event":"direct_history",' "$start" >/dev/null || fail "no page"
	after=$(quiet "$1")
	say "page of 50 direct messages, $2: received $((${after#* } - ${before#* })) bytes"
}
without_sync plain
sign_in with bob "nothing new"
page with "from the disk"
sign_in plain plain "without the sync"
page plain "without the sync"
stop_client with >/dev/null
stop_client plain >/dev/null

run_sql "INSERT INTO users (nickname)
	SELECT 'syp-$run_tag-' || g FROM generate_series(1, $peers) g;
	INSERT INTO direct_messages (sender_user_id, recipient_user_id, content, client_message_id,
		deleted_at)
	SELECT u.id, $bob_id, '', decode(md5(u.nickname), 'hex'), CURRENT_TIMESTAMP FROM users u
	WHERE u.nickname LIKE 'syp-$run_tag-%'" >/dev/null
sign_in many bob "$peers new conversations with one deleted message each"
stop_client many >/dev/null
without_sync plain-many
sign_in many2 bob "nothing new, $peers more conversations"
sign_in plain2 plain-many "without the sync, $peers more conversations"
stop_client many2 >/dev/null
stop_client plain2 >/dev/null
say "done"
