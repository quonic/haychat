#!/usr/bin/env bash
set -euo pipefail

# End-to-end encryption measurements (docs/plan/2026-12-04-post-quantum.md 7.2, #244): manual,
# not in CI. Headless clients on this host run the encrypted paths against a real server and the
# script prints what docs/e2ee-measurements.md records:
#
#   1. reconnect:  HAYCHAT_E2EE_MEASURE_RECONNECTS (50) reconnects, request to `connected` (the
#                  transport handshake and the sign-in), and the bytes of one sign-in
#   2. dm:         HAYCHAT_E2EE_MEASURE_DMS (500) encrypted direct messages from A to B, send to
#                  A's own opened echo (chat-latency @USER_ID), then a fresh B process loading
#                  the whole conversation page by page (dm-history-time) and its bytes
#   3. room:       an encrypted Full history room filled to HAYCHAT_E2EE_MEASURE_MEMBERS (30)
#                  members, some of whom have sent; the last member's Add, A's message right
#                  after it, and the time until every member read it, with each member's bytes
#                  for the step and the server's CPU
#   4. voice:      HAYCHAT_E2EE_MEASURE_VOICE (5) participants in an encrypted room: A speaks a
#                  tone, each other joins in turn (join to first decoded frame, voice-stats'
#                  firstDecodeMS); the same in an unencrypted room for reference; then A's
#                  voice key rotations: the control bytes each costs A and each listener
#   5. database:   room_key_envelopes (and since protocol 40 room_key_envelope_wraps) and
#                  direct_messages rows and bytes, this run's and all
#
# The clients are built with -o:speed, as released; dev/live-proof.sh --e2ee-measure builds the
# server the same way (`./dev.sh live --e2ee-measure`) and passes its PID. Times come from the
# clients: chat-latency, reconnect-latency, dm-history-time and firstDecodeMS are taken inside
# one process, and the room step compares the wall clock each process prints on its lines
# (line-times on), all on this host. Bytes are the application payloads per ENet channel
# (net-stats); "wire" adds ENet's own overhead.
#
# The raw client output stays in HAYCHAT_E2EE_MEASURE_KEEP (a directory) when it is set.
#
# Usage: dev/e2ee-measure.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
server_pid=${HAYCHAT_MEASURE_SERVER_PID:-}
reconnects=${HAYCHAT_E2EE_MEASURE_RECONNECTS:-50}
direct_messages=${HAYCHAT_E2EE_MEASURE_DMS:-500}
room_members=${HAYCHAT_E2EE_MEASURE_MEMBERS:-30}
voice_participants=${HAYCHAT_E2EE_MEASURE_VOICE:-5}
keep_dir=${HAYCHAT_E2EE_MEASURE_KEEP:-}
command_timeout_secs=60
smoke_label=e2ee-measure

((room_members >= 3)) || {
	echo "HAYCHAT_E2EE_MEASURE_MEMBERS must be at least 3" >&2
	exit 2
}
((voice_participants >= 2 && voice_participants <= room_members - 1)) || {
	echo "HAYCHAT_E2EE_MEASURE_VOICE must be from 2 to the member count minus one" >&2
	exit 2
}

work_dir=$(mktemp -d -t haychat-e2ee-measure.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}
started=$SECONDS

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
		print_client_output
	fi
	if [[ -n "$keep_dir" ]]; then
		mkdir -p -- "$keep_dir"
		cp -- "$work_dir"/*.out "$keep_dir/" 2>/dev/null || true
	fi
	rm -rf -- "$work_dir"
	exit "$status"
}
trap on_exit EXIT

say() {
	echo "==> [e2ee-measure] $*"
}

lines() {
	wc -l <"$work_dir/$1.out"
}

json_number() {
	local pattern="\"$2\":(-?[0-9]+(\\.[0-9]+)?)"
	[[ "$1" =~ $pattern ]] || fail "no \"$2\" in: $1"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# quiet CLIENT COMMAND...: expect_ok without echoing; the result is in last_result.
quiet() {
	local client=$1 result
	shift
	result=$(client_command "$client" "$@") || fail "client $client: no result for \`$*\`"
	[[ "$result" == '{"ok":true,'* ]] || fail "client $client: \`$*\` failed: $result"
	last_result=$result
}

# connect CLIENT: waits for its sign-in, notes its account ID and turns line times on.
connect() {
	local client=$1 line
	line=$(wait_for_line "$client" '{"event":"connected",' 0) ||
		fail "client $client never connected"
	user_id[$client]=$(json_number "$line" userID)
	quiet "$client" wait room_list 30000
	quiet "$client" line-times on
}

# fetch_keys CLIENT USER_ID: CLIENT pins USER_ID's bundle.
fetch_keys() {
	local client=$1 user=$2 start
	start=$(lines "$client")
	quiet "$client" user-keys "$user"
	wait_for_match "$client" "^\\{\"event\":\"user_keys\",.*\"userID\":$user," "$start" \
		>/dev/null || fail "client $client got no user_keys for user $user"
}

# control_bytes CLIENT sent|received: the control channel's bytes since CLIENT connected.
control_bytes() {
	local client=$1 direction=$2 pattern
	quiet "$client" net-stats
	pattern="\\{\"channel\":1,\"name\":\"control\",\"sentPackets\":[0-9]+,\"sentBytes\":([0-9]+),"
	pattern+="\"receivedPackets\":[0-9]+,\"receivedBytes\":([0-9]+)\\}"
	[[ "$last_result" =~ $pattern ]] || fail "no control channel in: $last_result"
	if [[ "$direction" == sent ]]; then
		printf '%s\n' "${BASH_REMATCH[1]}"
	else
		printf '%s\n' "${BASH_REMATCH[2]}"
	fi
}

# at_ms LINE: the wall clock a line was printed at (line-times).
at_ms() {
	json_number "$1" atMS
}

# server_cpu_ms: the server's CPU time so far (user + system), or 0 without its PID.
server_cpu_ms() {
	local stat rest
	local -a fields
	if [[ -z "$server_pid" ]] || [[ ! -r /proc/$server_pid/stat ]]; then
		echo 0
		return
	fi
	stat=$(</proc/"$server_pid"/stat)
	rest=${stat##*) }
	read -r -a fields <<<"$rest"
	echo $(((fields[11] + fields[12]) * 1000 / $(getconf CLK_TCK)))
}

# stats VALUE...: min, p50, mean and max of whole or decimal numbers.
stats() {
	printf '%s\n' "$@" | sort -g | awk '
		{ v[NR] = $1; s += $1 }
		END {
			if (NR == 0) { print "none"; exit }
			printf "min %.1f, p50 %.1f, mean %.1f, max %.1f (n=%d)", v[1],
				v[int((NR + 1) / 2)], s / NR, v[NR], NR
		}'
}

# db SQL: one query against the server's database, unaligned, like make_admin.
db() {
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -F ' ' -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
		-c "$1" || fail "SQL failed: $1"
}

machine() {
	local model cores memory kernel
	model=$(grep -m1 'model name' /proc/cpuinfo | sed 's/.*: //')
	cores=$(nproc)
	memory=$(awk '/MemTotal/ {printf "%.0f GiB", $2 / 1048576}' /proc/meminfo)
	kernel=$(uname -r)
	say "machine: $model, $cores logical CPUs, $memory, Linux $kernel"
	say "$(odin version 2>/dev/null || echo 'odin'), clients -o:speed"
}

# verified ROOM VERSION: the pattern of a room_log line that verified ROOM at VERSION.
verified() {
	printf '%s' "^\\{\"event\":\"room_log\",\"serverID\":[0-9]+,\"roomID\":$1,"
	printf '%s' "\"status\":\"verified\",\"logVersion\":$2,"
}

# create_room CLIENT SPEC NAME: CLIENT creates a room and prints its ID once the log (encrypted
# rooms) or the room is there.
create_room() {
	local client=$1 spec=$2 name=$3 start created room
	start=$(lines "$client")
	quiet "$client" room-create "$spec" "$name"
	created=$(wait_for_match "$client" "^\\{\"event\":\"room_created\",.*\"name\":\"$name\"" \
		"$start") || fail "$client never got room_created for $name"
	room=$(json_number "$created" roomID)
	if [[ "$spec" == *encrypted* ]]; then
		wait_for_match "$client" "$(verified "$room" 1)" "$start" >/dev/null ||
			fail "$client never verified room $room's Create"
	fi
	printf '%s\n' "$room"
}

# add_member ROOM CLIENT VERSION: A adds CLIENT to the encrypted ROOM, whose log then reaches
# VERSION, and waits until both have verified it. Prints A's room_log line.
add_member() {
	local room=$1 client=$2 version=$3 astart cstart line
	fetch_keys a "${user_id[$client]}"
	astart=$(lines a)
	cstart=$(lines "$client")
	quiet a room-add "$room" "${user_id[$client]}"
	line=$(wait_for_match a "$(verified "$room" "$version")" "$astart") ||
		fail "A never verified room $room at version $version"
	wait_for_match "$client" "$(verified "$room" "$version")" "$cstart" >/dev/null ||
		fail "$client never verified room $room at version $version"
	printf '%s\n' "$line"
}

# read_line CLIENT ROOM MARKER START: CLIENT's opened room message carrying MARKER.
read_line() {
	local pattern="^\\{\"event\":\"room_(chat|opened)\",\"serverID\":[0-9]+,\"roomID\":$2,"
	pattern+=".*\"content\":\"$3\""
	wait_for_match "$1" "$pattern" "$4" || fail "client $1 never read $3 in room $2"
}

cd "$repo_dir"
machine
[[ -n "$server_pid" ]] || say "no HAYCHAT_MEASURE_SERVER_PID: server CPU is left out"
say "building the client (-o:speed)"
odin build client -o:speed -out:"$client_bin"

start_client a "em-a-$run_tag"
start_client b "em-b-$run_tag"
connect a
connect b
make_admin "em-a-$run_tag" >/dev/null
reconnect_client a >/dev/null
quiet a line-times on

# ── 1. reconnect ────────────────────────────────────────────────────
say "1. reconnect: $reconnects reconnects of A, request to connected"
quiet a reconnect-latency "$reconnects"
say "reconnect: $last_result"
reconnect_client a >/dev/null
sleep 2
say "sign-in bytes on the control channel (handshake, sign-in and the lists after it):" \
	"sent $(control_bytes a sent), received $(control_bytes a received)"
quiet a net-stats
say "A's net-stats 2 s after a sign-in: $last_result"

# ── 2. direct messages ──────────────────────────────────────────────
say "2. dm: $direct_messages encrypted direct messages A -> B, then B loads them"
fetch_keys a "${user_id[b]}"
fetch_keys b "${user_id[a]}"
quiet a chat-latency "@${user_id[b]}" 1 50
[[ "$last_result" == *'"received":1,'* ]] || fail "A's first direct message never came back"
dm_sent_before=$(control_bytes a sent)
quiet a chat-latency "@${user_id[b]}" "$direct_messages" 20
say "dm send to echo: $last_result"
dm_sent_after=$(control_bytes a sent)
say "dm: A sent $(((dm_sent_after - dm_sent_before) / direct_messages)) control bytes per message"
stop_client b
start_client b2 "em-b-$run_tag" b
connect b2
user_id[b]=${user_id[b2]}
history_before=$(control_bytes b2 received)
quiet b2 dm-history-time "${user_id[a]}"
say "dm history load (fresh B): $last_result"
history_after=$(control_bytes b2 received)
say "dm history: B received $((history_after - history_before)) control bytes"

# ── 3. encrypted Full history room ──────────────────────────────────
say "3. room: an encrypted Full history room with $room_members members"
members=(a b2)
for index in $(seq 1 $((room_members - 3))); do
	start_client "m$index" "em-m$index-$run_tag"
	members+=("m$index")
done
start_client n "em-n-$run_tag"
for client in "${members[@]:2}" n; do
	connect "$client"
done
room=$(create_room a "text,member-invite,full,encrypted,managers=none" "em-room-$run_tag")
version=1
for client in "${members[@]:1}"; do
	version=$((version + 1))
	add_member "$room" "$client" "$version" >/dev/null
done
say "room $room: ${#members[@]} members at log version $version; senders write first"
# A few members send, so the newcomer has chains to receive besides A's (Full history).
senders=(a b2 "${members[@]:2:5}")
for client in "${senders[@]}"; do
	marker="em-before-$client-$run_tag"
	start=$(lines "$client")
	quiet "$client" send "$room" "$marker"
	read_line "$client" "$room" "$marker" "$start" >/dev/null
done
sleep 3
all=("${members[@]}" n)
declare -A before_received=()
declare -A before_sent=()
declare -A read_start=()
for client in "${all[@]}"; do
	before_received[$client]=$(control_bytes "$client" received)
	before_sent[$client]=$(control_bytes "$client" sent)
	read_start[$client]=$(lines "$client")
done
cpu_before=$(server_cpu_ms)
fetch_keys a "${user_id[n]}"
astart=$(lines a)
quiet a room-add "$room" "${user_id[n]}"
add_at=$(at_ms "$last_result")
version=$((version + 1))
log_line=$(wait_for_match a "$(verified "$room" "$version")" "$astart") ||
	fail "A never verified the newcomer's Add"
log_at=$(at_ms "$log_line")
marker="em-after-add-$run_tag"
quiet a send "$room" "$marker"
send_at=$(at_ms "$last_result")
reads=()
read_last=0
for client in "${all[@]}"; do
	line=$(read_line "$client" "$room" "$marker" "${read_start[$client]}")
	at=$(at_ms "$line")
	reads+=("$(awk -v a="$at" -v b="$send_at" 'BEGIN { printf "%.1f", a - b }')")
	read_last=$(awk -v a="$at" -v b="$read_last" 'BEGIN { print (a > b) ? a : b }')
done
say "room: Add to A's verified log $(awk -v a="$log_at" -v b="$add_at" \
	'BEGIN { printf "%.1f", a - b }') ms; send to read per member (ms): $(stats "${reads[@]}")"
# The script sends only after it saw A's verified log (it polls every 100 ms), so the total
# adds the two parts measured on the clients and leaves the script's reaction out.
say "room: Add to every member reading the message (Add to A's log + send to last read):" \
	"$(awk -v l="$log_at" -v a="$add_at" -v r="$read_last" -v s="$send_at" \
		'BEGIN { printf "%.1f", (l - a) + (r - s) }') ms"
# Forwards and key answers go on after the read; let them finish before counting bytes.
sleep 5
cpu_after=$(server_cpu_ms)
received=()
for client in "${members[@]:1}"; do
	received+=("$(($(control_bytes "$client" received) - before_received[$client]))")
done
say "room step bytes received per existing member other than A: $(stats "${received[@]}")"
say "room step bytes: newcomer received $(($(control_bytes n received) - before_received[n])), A" \
	"sent $(($(control_bytes a sent) - before_sent[a])) and received" \
	"$(($(control_bytes a received) - before_received[a]))"
say "room step server CPU: $((cpu_after - cpu_before)) ms"
quiet n room-keys "$room"
say "newcomer's chains: $(grep -o '"senderID"' <<<"$last_result" | wc -l) held"

# ── 4. voice ────────────────────────────────────────────────────────
say "4. voice: $voice_participants participants, join to first decoded frame"
voice_clients=(a b2 "${members[@]:2:$((voice_participants - 2))}")
# join_measure ROOM KIND: A speaks a tone in ROOM; every other voice client joins in turn.
join_measure() {
	local room=$1 kind=$2 client start line samples=()
	quiet a voice-source tone:440:0.3
	quiet a voice-sink null
	start=$(lines a)
	quiet a voice-join "$room"
	wait_for_match a "^\\{\"event\":\"voice_status\",.*\"roomID\":$room,.*\"status\":\"joined\"," \
		"$start" >/dev/null || fail "A never joined voice in room $room"
	sleep 1
	for client in "${voice_clients[@]:1}"; do
		quiet "$client" voice-source silence
		quiet "$client" voice-sink null
		quiet "$client" voice-join "$room"
		line=""
		for _ in $(seq 1 100); do
			quiet "$client" voice-stats
			# The harness prints 0 as 0.0: only a value above zero is a decoded frame.
			if [[ "$last_result" =~ \"firstDecodeMS\":([0-9.]+) ]]; then
				line=${BASH_REMATCH[1]}
				[[ "$line" =~ ^0*(\.0*)?$ ]] || break
				line=""
			fi
			sleep 0.1
		done
		[[ -n "$line" ]] || fail "$client decoded no frame in room $room within 10 s"
		samples+=("$line")
	done
	say "voice ($kind): join to first decoded frame (ms): $(stats "${samples[@]}")"
}
voice_room=$(create_room a "both,member-invite,full,encrypted,managers=none" "em-voice-$run_tag")
version=1
for client in "${voice_clients[@]:1}"; do
	version=$((version + 1))
	add_member "$voice_room" "$client" "$version" >/dev/null
done
join_measure "$voice_room" encrypted

say "voice key rotation: 10 s idle, then 10 s with A rotating every 2 s"
declare -A idle_received=()
for client in "${voice_clients[@]}"; do
	idle_received[$client]=$(control_bytes "$client" received)
done
idle_sent=$(control_bytes a sent)
sleep 10
for client in "${voice_clients[@]}"; do
	idle_received[$client]=$(($(control_bytes "$client" received) - idle_received[$client]))
done
idle_sent=$(($(control_bytes a sent) - idle_sent))
declare -A rotate_received=()
for client in "${voice_clients[@]}"; do
	rotate_received[$client]=$(control_bytes "$client" received)
done
rotate_sent=$(control_bytes a sent)
astart=$(lines a)
quiet a voice-key-rotate 2
sleep 10
quiet a voice-key-rotate 1800
sent_key="^{\"event\":\"voice_key\",\"serverID\":[0-9]*,\"roomID\":$voice_room,"
sent_key+="\"kind\":\"sent\""
rotations=$(tail -n "+$((astart + 1))" "$work_dir/a.out" | grep -c "$sent_key" || true)
((rotations > 0)) || fail "A never rotated its voice key"
rotate_sent=$(($(control_bytes a sent) - rotate_sent))
per_listener=()
for client in "${voice_clients[@]:1}"; do
	rotate_received[$client]=$(($(control_bytes "$client" received) - rotate_received[$client]))
	per_listener+=("$(((rotate_received[$client] - idle_received[$client]) / rotations))")
done
say "voice key rotation: $rotations rotations; A sent $(((rotate_sent - idle_sent) / rotations))" \
	"control bytes per rotation over idle; each listener received per rotation:" \
	"$(stats "${per_listener[@]}")"
for client in "${voice_clients[@]}"; do
	quiet "$client" voice-leave
done

plain_room=$(create_room a "both,public" "em-plain-$run_tag")
# A new Public room includes every account; give its room list time to arrive.
sleep 2
join_measure "$plain_room" unencrypted
for client in "${voice_clients[@]}"; do
	quiet "$client" voice-leave
done

# ── 5. database ─────────────────────────────────────────────────────
say "5. database"
say "room_key_envelopes, this run's rooms: $(db "SELECT count(*) || ' rows, ' ||
	coalesce(sum(octet_length(envelope)), 0) || ' envelope bytes, ' ||
	coalesce(round(avg(octet_length(envelope))), 0) || ' average'
	FROM room_key_envelopes WHERE room_id IN ($room, $voice_room)")"
say "room_key_envelopes, all: $(db "SELECT count(*) || ' rows, ' ||
	coalesce(sum(octet_length(envelope)), 0) || ' envelope bytes; table ' ||
	pg_size_pretty(pg_total_relation_size('room_key_envelopes'))
	FROM room_key_envelopes")"
# Room key envelopes keep their wraps in a table of their own (since protocol 40).
say "room_key_envelope_wraps, this run's rooms: $(db "SELECT count(*) || ' rows, ' ||
	coalesce(sum(octet_length(w.wrap)), 0) || ' wrap bytes'
	FROM room_key_envelope_wraps w JOIN room_key_envelopes e ON e.id = w.envelope_id
	WHERE e.room_id IN ($room, $voice_room)")"
say "room_key_envelope_wraps, all: $(db "SELECT count(*) || ' rows, ' ||
	coalesce(sum(octet_length(wrap)), 0) || ' wrap bytes; table ' ||
	pg_size_pretty(pg_total_relation_size('room_key_envelope_wraps'))
	FROM room_key_envelope_wraps")"
say "direct_messages, this run's: $(db "SELECT count(*) || ' rows, ' ||
	coalesce(sum(octet_length(envelope)), 0) || ' envelope bytes, ' ||
	coalesce(round(avg(octet_length(envelope))), 0) || ' average'
	FROM direct_messages WHERE sender_user_id IN (${user_id[a]}, ${user_id[b]})
	AND recipient_user_id IN (${user_id[a]}, ${user_id[b]})")"
say "direct_messages, all: $(db "SELECT count(*) || ' rows, ' ||
	coalesce(sum(octet_length(envelope)), 0) || ' envelope bytes; table ' ||
	pg_size_pretty(pg_total_relation_size('direct_messages'))
	FROM direct_messages")"
# Their wraps are in a table of their own since protocol 54, one for each device.
say "direct_message_wraps, this run's: $(db "SELECT count(*) || ' rows, ' ||
	coalesce(sum(octet_length(w.wrap)), 0) || ' wrap bytes'
	FROM direct_message_wraps w JOIN direct_messages m ON m.id = w.message_id
	WHERE m.sender_user_id IN (${user_id[a]}, ${user_id[b]})
	AND m.recipient_user_id IN (${user_id[a]}, ${user_id[b]})")"
say "direct_message_wraps, all: $(db "SELECT count(*) || ' rows, ' ||
	coalesce(sum(octet_length(wrap)), 0) || ' wrap bytes; table ' ||
	pg_size_pretty(pg_total_relation_size('direct_message_wraps'))
	FROM direct_message_wraps")"

for client in "${!client_pid[@]}"; do
	stop_client "$client"
done
say "done in $((SECONDS - started)) s"
