#!/usr/bin/env bash
set -euo pipefail

# What the key forwards of a long-lived encrypted Full history room cost somebody who joins it
# (#79): manual, not in CI. For docs/e2ee-measurements.md.
#
# The room has HAYCHAT_FORWARDS_MEASURE_MEMBERS (50) members. HAYCHAT_FORWARDS_MEASURE_WRITERS (4)
# of them write one message on each of its chains with `room-chains-seed`: every chain is started,
# sealed for all members, stored and used the normal way, only without starting the program anew
# for each. The room grows through the sizes of HAYCHAT_FORWARDS_MEASURE_CHAINS ("200 1000"), and
# at each size
#
#   online:   A adds somebody who is signed in, HAYCHAT_FORWARDS_MEASURE_ROUNDS (3) times, while no
#             other member is
#   others:   the same once, while the writers are signed in too
#   offline:  A adds somebody who signs in only when the server has all forwards. The time starts
#             when they are signed in, here and for the device
#   device:   A adds a second device to their own account, which signs in while A is there. It
#             needs a client and a server built with -define:HAYCHAT_TEST_DEVICE_LISTS=true
#
# HAYCHAT_FORWARDS_MEASURE_SCENARIOS ("others online offline device") leaves some out, and
# HAYCHAT_FORWARDS_MEASURE_TIMEOUT (60) is how many seconds each may take.
#
# Each prints the envelopes, the time until the newest page and until everything was readable
# (room-join-time), the control channel's bytes, the CPU time of both clients and the server, and
# how long their UI threads were busy without a pause (ui-work). PostgreSQL's CPU time is not in
# there. The server must be a throwaway one.
#
# `HAYCHAT_E2EE_MEASURE_ONLY=key-forwards ./dev.sh live --e2ee-measure` runs it, and only that.
#
# Usage: dev/key-forwards-measure.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
server_pid=${HAYCHAT_MEASURE_SERVER_PID:?the PID of the server}
member_count=${HAYCHAT_FORWARDS_MEASURE_MEMBERS:-50}
writer_count=${HAYCHAT_FORWARDS_MEASURE_WRITERS:-4}
rounds=${HAYCHAT_FORWARDS_MEASURE_ROUNDS:-3}
read -r -a sizes <<<"${HAYCHAT_FORWARDS_MEASURE_CHAINS:-200 1000}"
scenarios=" ${HAYCHAT_FORWARDS_MEASURE_SCENARIOS:-others online offline device} "
command_timeout_secs=${HAYCHAT_FORWARDS_MEASURE_TIMEOUT:-60}
smoke_label="key-forwards-measure"

work_dir=$(mktemp -d -t haychat-forwards.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}

declare -A client_pid=()
declare -A client_fd=()
declare -A user_id=()

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

on_exit() {
	local status=$? client
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	if [[ $status -ne 0 ]]; then
		print_client_output 2>&1 | cut -c1-300 | tail -n 80 >&2
	fi
	rm -rf -- "${work_dir:?}"
	exit "$status"
}
trap on_exit EXIT

say() {
	echo "==> [key-forwards-measure] $*"
}

lines() {
	wc -l <"$work_dir/$1.out"
}

# field LINE NAME: a number of a JSON line.
field() {
	[[ "$1" =~ \"$2\":(-?[0-9]+(\.[0-9]+)?) ]] || fail "no $2 in ${1:0:300}"
	echo "${BASH_REMATCH[1]}"
}

run_sql() {
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -F ' ' -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
		-c "$1" || fail "SQL failed"
}

# sign_in CLIENT [PROFILE]: starts it, notes its account and turns line times on.
sign_in() {
	local line
	start_client "$1" "kf-${2:-$1}-$run_tag" "${2:-$1}"
	line=$(wait_for_line "$1" '{"event":"connected",' 0) || fail "client $1 never connected"
	user_id[$1]=$(field "$line" userID)
	expect_ok "$1" line-times on >/dev/null
}

# add VERSION USER_ID: A adds the account and has verified it. Prints when A asked, in ms.
add() {
	local start asked
	start=$(lines a)
	expect_ok a user-keys "$2" >/dev/null
	wait_for_match a "^\\{\"event\":\"user_keys\",.*\"userID\":$2," "$start" >/dev/null ||
		fail "no keys of user $2"
	expect_ok a ui-work reset >/dev/null
	expect_ok a room-add "$room_id" "$2" >/dev/null
	asked=$(field "$last_result" atMS)
	wait_for_match a "^\\{\"event\":\"room_log\",.*\"roomID\":$room_id,.*\"logVersion\":$1," \
		"$start" >/dev/null || fail "A did not verify version $1"
	echo "$asked"
}

# cpu_ms PID: user and system time so far.
cpu_ms() {
	local stat fields
	stat=$(<"/proc/$1/stat")
	read -r -a fields <<<"${stat##*) }"
	echo $(((fields[11] + fields[12]) * 1000 / $(getconf CLK_TCK)))
}

# control CLIENT: the control channel's sent packets and bytes, received packets and bytes.
control() {
	local pattern
	expect_ok "$1" net-stats >/dev/null
	pattern="\"name\":\"control\",\"sentPackets\":([0-9]+),\"sentBytes\":([0-9]+),"
	pattern+="\"receivedPackets\":([0-9]+),\"receivedBytes\":([0-9]+)\\}"
	[[ "$last_result" =~ $pattern ]] || fail "no control channel in $last_result"
	echo "${BASH_REMATCH[@]:1:4}"
}

table_bytes() {
	run_sql "SELECT pg_total_relation_size('room_key_envelopes') +
		pg_total_relation_size('room_key_envelope_wraps')"
}

# begin CLIENT...: what everybody's counters are before a step.
declare -A cpu_before=() control_before=()
begin() {
	local client
	server_before=$(cpu_ms "$server_pid")
	table_before=$(table_bytes)
	last_envelope=$(run_sql "SELECT COALESCE(max(id), 0) FROM room_key_envelopes")
	for client in "$@"; do
		cpu_before[$client]=$(cpu_ms "${client_pid[$client]}")
		control_before[$client]=$(control "$client")
		expect_ok "$client" ui-work reset >/dev/null
	done
}

# side CLIENT LABEL: what the step cost that client. One that was started for the step has no
# counters from before.
side() {
	local before after ui
	read -r -a before <<<"${control_before[$1]:-0 0 0 0}"
	read -r -a after <<<"$(control "$1")"
	expect_ok "$1" ui-work >/dev/null
	ui=$last_result
	echo "    $2: CPU $(($(cpu_ms "${client_pid[$1]}") - ${cpu_before[$1]:-0})) ms;" \
		"UI thread $(rounded "$ui" totalMS) ms in all, longest $(rounded "$ui" maxMS) ms," \
		"$(field "$ui" over16MS) steps over 16 ms, $(field "$ui" over100MS) over 100 ms;" \
		"sent $((after[0] - before[0])) packets, $((after[1] - before[1])) bytes;" \
		"received $((after[2] - before[2])) packets, $((after[3] - before[3])) bytes"
}

# report LABEL NEWCOMER SINCE_MS RESULT: everything about one step.
report() {
	local label=$1 newcomer=$2 since=$3 result=$4 stored
	[[ "$result" == '{"ok":true,'* ]] || fail "$label: not everything was readable: $result"
	# What nobody waits for any more has to be counted too.
	sleep 2
	stored=$(run_sql "SELECT count(*), COALESCE(sum(octet_length(e.envelope) +
		octet_length(e.wrap_hashes) + (SELECT sum(octet_length(w.wrap))
		FROM room_key_envelope_wraps w WHERE w.envelope_id = e.id)), 0)
		FROM room_key_envelopes e WHERE e.id > $last_envelope")
	say "$label, $chains chains: joined $(since "$result" joinedAtMS "$since") ms, page here" \
		"$(since "$result" pageAtMS "$since") ms, newest page readable" \
		"$(since "$result" newestAtMS "$since") ms, everything" \
		"$(since "$result" allAtMS "$since") ms; $(field "$result" page) messages on the page," \
		"$(field "$result" chains) chains held, $(field "$result" requested) asked for"
	echo "    stored: envelopes and bytes $stored; the tables grew" \
		"$(($(table_bytes) - table_before)) bytes; server CPU" \
		"$(($(cpu_ms "$server_pid") - server_before)) ms"
	side "$newcomer" newcomer
	side a A
}

rounded() {
	printf '%.0f' "$(field "$1" "$2")"
}

since() {
	awk -v at="$(field "$1" "$2")" -v from="$3" 'BEGIN { printf "%.0f", at - from }'
}

cd "$repo_dir"
say "building the client (-o:speed)"
odin build client -o:speed -define:HAYCHAT_TEST_DEVICE_LISTS=true -out:"$client_bin"
say "load average: $(cut -d' ' -f1-3 /proc/loadavg)"

started=$SECONDS
sign_in a
make_admin "kf-a-$run_tag" >/dev/null
reconnect_client a >/dev/null
start=$(lines a)
expect_ok a room-create "text,member-invite,full,encrypted,managers=none" "kf-$run_tag" >/dev/null
created=$(wait_for_match a '^\{"event":"room_created",' "$start") || fail "no room"
room_id=$(field "$created" roomID)
version=1
wait_for_match a "^\\{\"event\":\"room_log\",.*\"roomID\":$room_id,.*\"logVersion\":1," "$start" \
	>/dev/null || fail "A did not verify the room"
writers=()
for ((number = 1; number < member_count; number++)); do
	sign_in "m$number"
	add $((++version)) "${user_id[m$number]}" >/dev/null
	if ((number <= writer_count)); then
		writers+=("m$number")
	else
		stop_client "m$number" >/dev/null
	fi
done
say "$member_count members in $((SECONDS - started)) s"

# seed COUNT: that many more chains, by the writers at the same time.
seed() {
	local count=$1 writer index result
	local -A from=()
	for index in "${!writers[@]}"; do
		writer=${writers[$index]}
		from[$writer]=$(lines "$writer")
		printf 'room-chains-seed %s %s\n' "$room_id" \
			$(((count + index) / ${#writers[@]})) >&"${client_fd[$writer]}"
	done
	for writer in "${writers[@]}"; do
		result=$(wait_for_line "$writer" '"cmd":"room-chains-seed"' "${from[$writer]}") ||
			fail "$writer did not write"
		[[ "$result" == '{"ok":true,'* ]] || fail "$writer: $result"
	done
	chains=$((chains + count))
	wait_for_chains
}

# wait_for_chains: until A has every chain, and the messages.
wait_for_chains() {
	local held deadline=$((SECONDS + 60))
	while true; do
		expect_ok a room-keys "$room_id" >/dev/null
		held=$(grep -o '"chainID"' <<<"$last_result" | wc -l)
		((held >= chains)) && break
		((SECONDS < deadline)) || fail "A holds $held of $chains chains"
		sleep 0.5
	done
	sleep 1
}

# online NAME LABEL: a newcomer who is signed in.
online() {
	local name=$1 start asked result
	sign_in "$name"
	sleep 1
	begin a "$name"
	start=$(lines "$name")
	printf 'room-join-time %s %s %s000\n' "$room_id" "$chains" \
		"$command_timeout_secs" >&"${client_fd[$name]}"
	((++version))
	asked=$(add "$version" "${user_id[$name]}")
	result=$(wait_for_line "$name" '"cmd":"room-join-time"' "$start") || fail "$name never read it"
	report "$2" "$name" "$asked" "$result"
	stop_client "$name" >/dev/null
}

# signs_in NAME LABEL PROFILE: somebody who starts the client for this. The commands are there before
# it is connected, and it runs them as soon as it is signed in: the time starts then, after the
# sign-in. The CPU time, the UI thread's and the bytes count from the start of the process.
signs_in() {
	local name=$1 since result
	unset "cpu_before[$name]" "control_before[$name]"
	start_client "$name" "kf-$3-$run_tag" "$3"
	printf 'line-times on\nroom-join-time %s %s %s000\n' "$room_id" "$chains" \
		"$command_timeout_secs" >&"${client_fd[$name]}"
	result=$(wait_for_line "$name" '"cmd":"room-join-time"') || fail "$name never read it"
	since=$(field "$(grep -m1 '"cmd":"line-times"' "$work_dir/$name.out")" atMS)
	report "$2" "$name" "$since" "$result"
	stop_client "$name" >/dev/null
}

offline() {
	local asked deadline
	sign_in "offline$size"
	stop_client "offline$size" >/dev/null
	begin a
	((++version))
	asked=$(add "$version" "${user_id[offline$size]}")
	deadline=$((SECONDS + 200))
	until [[ $(run_sql "SELECT count(*) FROM room_key_envelopes WHERE id > $last_envelope") == \
		"$chains" ]]; do
		((SECONDS < deadline)) || fail "the forwards were not stored"
		sleep 0.1
	done
	say "the server has all forwards after about" \
		"$(awk -v now="$(date +%s%3N)" -v from="$asked" 'BEGIN { printf "%.0f", now - from }') ms"
	signs_in "offline-$size" offline "offline$size"
}

second_device() {
	local key deadline
	begin a
	expect_ok a device-add "$work_dir/profile-second$((++device))/haychat" >/dev/null
	key=$(sed -nE 's/.*"key":"([0-9a-f]+)".*/\1/p' <<<"$last_result")
	deadline=$((SECONDS + 60))
	until [[ $(run_sql "SELECT count(*) FROM user_devices WHERE device_key = '\\x$key'") == 1 ]]; do
		((SECONDS < deadline)) || fail "the server has no such device"
		sleep 0.1
	done
	version=$(run_sql "SELECT log_version FROM rooms WHERE id = $room_id")
	signs_in "device-$size" device "second$device"
}

chains=0
device=1
for size in "${sizes[@]}"; do
	started=$SECONDS
	seed $((size - chains))
	say "$chains chains after $((SECONDS - started)) s;" \
		"load average $(cut -d' ' -f1-3 /proc/loadavg)"
	if [[ "$scenarios" == *" others "* ]]; then
		online "others$size" "others"
	fi
	for writer in "${writers[@]}"; do
		stop_client "$writer" >/dev/null
	done
	if [[ "$scenarios" == *" online "* ]]; then
		for ((round = 1; round <= rounds; round++)); do
			online "online$size-$round" "online $round"
		done
	fi
	[[ "$scenarios" != *" offline "* ]] || offline
	[[ "$scenarios" != *" device "* ]] || second_device
	for writer in "${writers[@]}"; do
		mv -- "$work_dir/$writer.in" "$work_dir/$writer.old$size"
		sign_in "$writer"
	done
	version=$(run_sql "SELECT log_version FROM rooms WHERE id = $room_id")
done
say "load average: $(cut -d' ' -f1-3 /proc/loadavg)"
