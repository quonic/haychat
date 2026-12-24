#!/usr/bin/env bash
set -euo pipefail

# What the message cache costs a start (#85): manual, not in CI. One account with an encrypted
# room of 60 messages starts again and again and fetches the room's newest page, with three
# copies of its profile, in turn:
#
#   none:    without a cache file, so that every message of the page is verified and written
#   small:   with those 60 messages in the file
#   large:   with HAYCHAT_CACHE_MEASURE_MESSAGES (100000) more (client.testMessageCacheFill)
#
# For each it prints the median and the largest time from the start of the process until it was
# signed in and took its first command (signed in), until the page was applied and all its messages
# were shown (page), and until the room's file was read (file), and the largest memory use, for
# docs/e2ee-measurements.md. The harness runs the same State code as the window, without drawing.
#
# `./dev.sh live --e2ee-measure` runs it after dev/e2ee-measure.sh; HAYCHAT_E2EE_MEASURE_ONLY=
# message-cache runs it alone. HAYCHAT_CACHE_MEASURE_ROUNDS (15) is how often each profile starts.
# The server must be a throwaway one: the script moves its message IDs up, to have room below
# them for the others.
#
# Usage: dev/message-cache-measure.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
rounds=${HAYCHAT_CACHE_MEASURE_ROUNDS:-15}
messages=${HAYCHAT_CACHE_MEASURE_MESSAGES:-100000}
command_timeout_secs=30
smoke_label=message-cache-measure

work_dir=$(mktemp -d -t haychat-cache-measure.XXXXXX)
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
	echo "==> [message-cache-measure] $*"
}

lines() {
	wc -l <"$work_dir/$1.out"
}

# at_ms CLIENT PATTERN: the time of the last line that matches.
at_ms() {
	local line
	line=$(grep -E "$2" "$work_dir/$1.out" | tail -n 1)
	[[ "$line" =~ \"atMS\":([0-9]+) ]] || fail "client $1 has no timed line for $2"
	echo "${BASH_REMATCH[1]}"
}

# start_once PROFILE ROUND: starts the client on PROFILE, fetches the page, quits, and appends
# "signed-in page file memory" to PROFILE.times (milliseconds and KiB). Round 0 only warms the
# system's file cache and is not counted.
start_once() {
	local profile=$1 client="$1$2" started fd shown memory times
	mkfifo "$work_dir/$client.in"
	started=$(date +%s%3N)
	"$client_bin" --headless --name "$bob" --server "$server_address" \
		--config-dir "$work_dir/profile-$profile" \
		<"$work_dir/$client.in" >"$work_dir/$client.out" 2>"$work_dir/$client.err" &
	client_pid[$client]=$!
	exec {fd}>"$work_dir/$client.in"
	client_fd[$client]=$fd
	printf 'line-times on\nwait connected 20000\nwait room_list 20000\nhistory %s\n' \
		"$room_id" >&"$fd"
	wait_for_line "$client" '{"event":"room_history",' 0 >/dev/null || fail "no page for $client"
	# The page's lines name what they show; what waited for a key or the file follows alone.
	for _ in $(seq 1 100); do
		shown=$(grep -oE "\"content\":\"message [0-9]+ of $run_tag\"" "$work_dir/$client.out" |
			sort -u | wc -l)
		((shown >= 50)) && break
		sleep 0.1
	done
	((shown >= 50)) || fail "client $client shows $shown messages of the page"
	wait_for_line "$client" '{"event":"message_cache","action":"loaded"' 0 >/dev/null ||
		fail "client $client did not read the room's file"
	memory=$(sed -nE 's/^VmHWM:\s+([0-9]+) kB/\1/p' "/proc/${client_pid[$client]}/status")
	stop_client "$client" >/dev/null
	# The harness connects before it reads commands, so this result follows `connected` at once.
	times="$(($(at_ms "$client" '"cmd":"line-times"') - started))"
	times+=" $(($(at_ms "$client" "\"content\":\"message [0-9]+ of $run_tag\"") - started))"
	times+=" $(($(at_ms "$client" '^\{"event":"message_cache","action":"loaded"') - started))"
	if (($2 > 0)); then
		echo "$times $memory" >>"$work_dir/$profile.times"
	fi
}

# column PROFILE NUMBER: the median and the largest value of one column.
column() {
	cut -d' ' -f"$2" "$work_dir/$1.times" | sort -n |
		awk '{ value[NR] = $1 } END { print value[int((NR + 1) / 2)] " / " value[NR] }'
}

cd "$repo_dir"
say "building the client and the fill (-o:speed)"
odin build client -o:speed -out:"$client_bin" &
build=$!
odin test client -o:speed -keep-executable -out:"$work_dir/fill" \
	-define:ODIN_TEST_NAMES=client.testMessageCacheFill >"$work_dir/fill.log" 2>&1 ||
	fail "the fill does not build: $(cat "$work_dir/fill.log")"
wait "$build"

PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
	-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
	-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
	-c "SELECT setval(pg_get_serial_sequence('chat_messages', 'id'), 10000000)" >/dev/null ||
	fail "could not move the message IDs"

say "a room with 60 messages"
alice="cma-$run_tag"
bob="cmb-$run_tag"
start_client a "$alice" >/dev/null
start_client b "$bob" small >/dev/null
expect_connected a >/dev/null
expect_connected b >/dev/null
make_admin "$alice" >/dev/null
reconnect_client a >/dev/null
expect_ok a users >/dev/null
[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$bob\", ]] || fail "no account for bob"
bob_id=${BASH_REMATCH[1]}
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
for ((number = 1; number <= 60; number++)); do
	printf 'send %s message %s of %s\n' "$room_id" "$number" "$run_tag"
done >&"${client_fd[a]}"
wait_for_line b "\"content\":\"message 60 of $run_tag\"" 0 >/dev/null || fail "bob got too few"
stop_client a >/dev/null
stop_client b >/dev/null

copy_profile small none
copy_profile small large
large_files=("$work_dir"/profile-large/haychat/cache/*/r"$room_id".hcmsgs)
say "filling a file with $messages messages"
HAYCHAT_CACHE_FILL="$messages ${large_files[0]}" "$work_dir/fill" >"$work_dir/fill.log" 2>&1 ||
	fail "the fill failed: $(cat "$work_dir/fill.log")"
size=$(stat -c %s "${large_files[0]}")
((size > messages * 400)) || fail "the file has only $size bytes"

for ((round = 0; round <= rounds; round++)); do
	for profile in none small large; do
		if [[ $profile == none ]]; then
			rm -rf -- "${work_dir:?}/profile-none/haychat/cache"
		fi
		start_once "$profile" "$round"
	done
done

say "median / largest of $rounds starts, in ms from the start of the process ($size bytes)"
echo "| Cache file | Signed in | Page shown | File read | Memory KiB |"
echo "| --- | --- | --- | --- | --- |"
for profile in none small large; do
	echo "| $profile | $(column $profile 1) | $(column $profile 2) |" \
		"$(column $profile 3) | $(column $profile 4) |"
done
say "done"
