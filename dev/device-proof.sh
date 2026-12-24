#!/usr/bin/env bash
set -euo pipefail

# Live proof of messages between accounts with several devices (#86, protocol 54,
# docs/plan/2026-12-24-multi-device.md) with headless clients (docs/testing-harness.md, "Devices").
# No user can add a device yet, so the client and the proof's own server are built with
# -define:HAYCHAT_TEST_DEVICE_LISTS=true: a server that takes device lists, and a client with
# device-add, device-remove and device-list.
#
#   1. closed:   the running server, a normal build, refuses a device list by name, stores none,
#                and does not let the second device in.
#   2. devices:  on the proof's own server alice gets three devices and bob two. Each signs in as
#                its account, and everybody knows every device.
#   3. direct:   direct messages in both directions from devices that are not the account key's:
#                all five read each one, the server stores the core once and one wrap per device,
#                and none of the text.
#   4. room:     the same in #general, whose messages are signed and not encrypted.
#   5. changes:  another device of the author edits and deletes, in both places: everyone sees the
#                edit verified and the delete as the author's.
#   6. later:    bob adds a third device. It reads nothing from before it was added.
#   7. missing:  that device's key is missing on the server while alice signs in, and comes back
#                behind the server's back. Alice's message is refused by name (seal_refused) and
#                goes out again by itself, for all of them.
#   8. removed:  bob takes the device off his list. Its session ends and it cannot come back, new
#                messages have no wrap for it, and what it sent before is marked for a device of
#                alice's that first sees it now. In #general the server's date makes that a word in
#                the message's menu.
#   9. restored: the server is started again on a database from before the removal, with none of
#                bob's devices there. Alice's client gives it the list with the removal again, and
#                the removed device still cannot come in. Bob's keys on the server are older than
#                the removal and count for nothing (design 10.5), so her message is not sent, until
#                a device of bob's signs in: then it goes out, without the removed one.
#
# dev/live-proof.sh --devices (and --all) runs it against its throwaway server, on which only step 1
# happens. The proof's own server is on a fresh database that it creates and drops: it needs a role
# that may create databases and a free UDP port (HAYCHAT_DEVICE_PROOF_PORT, default 12354), bash,
# coreutils and psql (HAYCHAT_DATABASE_* as for the server).
#
# Usage: dev/device-proof.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
normal_address=${1:-127.0.0.1:12345}
device_port=${HAYCHAT_DEVICE_PROOF_PORT:-12354}
server_address=$normal_address
command_timeout_secs=15
smoke_label=devices
ready_timeout_secs=${HAYCHAT_SERVER_READY_TIMEOUT_SECS:-60}

work_dir=$(mktemp -d -t haychat-devices.XXXXXX)
client_bin="$work_dir/haychat-client"
server_bin="$work_dir/haychat-server"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}
main_db=${HAYCHAT_DATABASE_NAME:-haychat}
device_db="haychat_devproof_$run_tag"
device_db_created=false
device_pid=""

declare -A client_pid=()
declare -A client_fd=()

# proof_psql DATABASE ARGS...: psql against the HAYCHAT_DATABASE_* server, on DATABASE.
proof_psql() {
	local database=$1
	shift
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "$database" "$@"
}

# run_sql SQL: runs statements on the proof's own database.
run_sql() {
	proof_psql "$device_db" -c "$1" || fail "SQL failed: $1"
}

stop_device_server() {
	if [[ -z "$device_pid" ]] || ! kill -0 "$device_pid" 2>/dev/null; then
		device_pid=""
		return 0
	fi
	kill -INT "$device_pid" 2>/dev/null || true
	for _ in $(seq 1 50); do
		kill -0 "$device_pid" 2>/dev/null || break
		sleep 0.1
	done
	kill -KILL "$device_pid" 2>/dev/null || true
	wait "$device_pid" 2>/dev/null || true
	device_pid=""
}

on_exit() {
	local status=$? client
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	stop_device_server
	if [[ "$device_db_created" == true ]]; then
		proof_psql "$main_db" -c "DROP DATABASE IF EXISTS $device_db WITH (FORCE)" >/dev/null ||
			echo "could not drop the database $device_db" >&2
	fi
	if [[ $status -ne 0 ]]; then
		print_client_output
		if [[ -f "$work_dir/device-server.log" ]]; then
			echo "---- the proof's server log ----" >&2
			cat "$work_dir/device-server.log" >&2 || true
			echo "---- end server log ----" >&2
		fi
	fi
	rm -rf -- "$work_dir"
	exit "$status"
}
trap on_exit EXIT

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

lines() {
	wc -l <"$work_dir/$1.out"
}

expect_event() {
	local client=$1 pattern=$2 start=$3 why=$4 line
	line=$(wait_for_match "$client" "$pattern" "$start") || fail "$why"
	echo "    $client< $line" >&2
	printf '%s\n' "$line"
}

field() {
	local line=$1 name=$2
	[[ "$line" =~ \"$name\":(\"[^\"]*\"|[a-z0-9]+) ]] || fail "no $name in $line"
	local value=${BASH_REMATCH[1]}
	value=${value#\"}
	printf '%s\n' "${value%\"}"
}

# self_id CLIENT: the account it is signed in to.
self_id() {
	local line
	line=$(wait_for_line "$1" '{"event":"connected",' 0) || fail "client $1 is not connected"
	field "$line" userID
}

# peer_of CLIENT: the other account. alice's clients begin with a and bob's with b.
peer_of() {
	[[ "$1" == b* ]] && echo "$alice_id" || echo "$bob_id"
}

# add_device CLIENT NEW: CLIENT adds a device whose profile is profile-NEW. Its key is in
# device_key[NEW].
declare -A device_key=()
add_device() {
	expect_ok "$1" device-add "$work_dir/profile-$2/haychat"
	device_key[$2]=$(field "$last_result" key)
}

# wait_for_sql COUNT WHAT SQL: waits until the count that SQL asks for is COUNT.
wait_for_sql() {
	local count=$1 what=$2 sql=$3 found="" deadline=$((SECONDS + command_timeout_secs))
	while ((SECONDS < deadline)); do
		found=$(run_sql "$sql")
		[[ "$found" == "$count" ]] && return 0
		sleep 0.1
	done
	fail "$what: $found in the database, expected $count"
}

# listed NAME: waits until the server has the list with that device. Its first sign-in needs it: a
# client that brings the list itself comes later.
listed() {
	wait_for_sql 1 "the list with $1" \
		"SELECT count(*) FROM user_devices WHERE device_key = '\\x${device_key[$1]}'"
}

# start_device NAME NICKNAME [PROFILE]: starts a client on the proof's server and waits for its
# rooms.
start_device() {
	start_client "$@"
	expect_connected "$1"
	expect_ok "$1" wait room_list 8000
}

# count_of TEXT LINE: how often TEXT is in LINE.
count_of() {
	local rest=${2//"$1"/}
	echo $(((${#2} - ${#rest}) / ${#1}))
}

# knows CLIENT USER ACTIVE REMOVED: waits until CLIENT knows so many devices of the account.
knows() {
	local client=$1 user=$2 active=$3 removed=$4 result="" all
	local deadline=$((SECONDS + command_timeout_secs))
	while ((SECONDS < deadline)); do
		result=$(client_command "$client" device-list "$user") || fail "client $client: no list"
		all=$(count_of '"key":' "$result")
		if [[ $(count_of '"removedAt":0,' "$result") == "$active" ]] &&
			((all == active + removed)); then
			echo "    $client knows $active active and $removed removed devices of user $user"
			return 0
		fi
		sleep 0.2
	done
	fail "client $client should know $active active and $removed removed devices: $result"
}

# wait_server_ready LOG PID
wait_server_ready() {
	local log=$1 pid=$2 deadline=$((SECONDS + ready_timeout_secs))
	while ((SECONDS < deadline)); do
		grep -Fq "=== Server Running ===" "$log" && return 0
		grep -Fq "[Startup]" "$log" && fail "the proof's server failed during startup"
		kill -0 "$pid" 2>/dev/null || fail "the proof's server exited before it was ready"
		sleep 0.1
	done
	fail "the proof's server was not ready after ${ready_timeout_secs}s"
}

# start_device_server: the proof's server, on its database.
start_device_server() {
	mkdir -p "$work_dir/server/storage" "$work_dir/server/logs"
	env HAYCHAT_DATABASE_NAME="$device_db" HAYCHAT_LISTEN_PORT="$device_port" \
		HAYCHAT_LOG_DIR="$work_dir/server/logs" \
		HAYCHAT_FILE_STORAGE_PATH="$work_dir/server/storage" \
		HAYCHAT_ATTACHMENT_DIR="$work_dir/server/attachments" \
		HAYCHAT_SERVER_IDENTITY_FILE="$work_dir/server/storage/server_identity.json" \
		"$server_bin" >"$work_dir/device-server.log" 2>&1 &
	device_pid=$!
	wait_server_ready "$work_dir/device-server.log" "$device_pid"
}

# refused_as_removed CLIENT START: the server does not let the removed device in.
refused_as_removed() {
	expect_event "$1" \
		'^\{"event":"(connect_failed|session_ended)",.*This device was removed from the account' \
		"$2" "the removed device could sign in" >/dev/null
}

# say FROM room|dm TEXT READER...: FROM sends TEXT, and FROM and every reader see it, verified, and
# from a device nobody removed. Its ID is in message_id.
say() {
	local from=$1 kind=$2 text=$3 client pattern line protection=encrypted
	shift 3
	local -A start=()
	for client in "$from" "$@"; do
		start[$client]=$(lines "$client")
	done
	if [[ "$kind" == room ]]; then
		expect_ok "$from" send 1 "$text"
		pattern="^\\{\"event\":\"room_(chat|opened)\","
		protection=plain
	else
		expect_ok "$from" dm "$(peer_of "$from")" "$text"
		pattern="^\\{\"event\":\"direct_(message|opened)\","
	fi
	pattern+=".*\"protection\":\"$protection\",\"content\":\"$text\"\\}$"
	for client in "$from" "$@"; do
		line=$(expect_event "$client" "$pattern" "${start[$client]}" \
			"$client does not read \"$text\" from $from")
		[[ "$line" != *'"device":'* ]] || fail "$client marks a message of a known device: $line"
	done
	if [[ "$kind" == room ]]; then
		message_id=$(field "$line" messageID)
	else
		message_id=$(field "$line" id)
	fi
}

# changed EVENT room|dm MESSAGE PATTERN CLIENT...: every client sees message_edited or
# message_deleted, after the line numbers in the array before, with PATTERN in it.
declare -A before=()
note_lines() {
	local client
	for client in "$@"; do
		before[$client]=$(lines "$client")
	done
}
changed() {
	local event=$1 kind=$2 message=$3 pattern=$4 client
	shift 4
	for client in "$@"; do
		expect_event "$client" \
			"^\\{\"event\":\"$event\",.*\"kind\":\"$kind\",.*\"messageID\":$message,.*$pattern" \
			"${before[$client]}" "client $client got no $event for $kind message $message" \
			>/dev/null
	done
}

# history CLIENT room|dm: fetches the newest page into last_page.
history() {
	local client=$1 kind=$2 start event=room
	start=$(lines "$client")
	if [[ "$kind" == dm ]]; then
		event=direct
		expect_ok "$client" dm-history "$(peer_of "$client")"
	else
		expect_ok "$client" history 1
	fi
	last_page=$(expect_event "$client" "^\\{\"event\":\"${event}_history\"," "$start" \
		"client $client got no history")
}

# shown MESSAGE: that message's part of last_page (no message here has a file, so no part has
# braces in it).
shown() {
	grep -oE "\\{\"id\":$1,[^{}]*\\}" <<<"$last_page" || fail "no message $1 in $last_page"
}

# wraps MESSAGE: the devices that the stored direct message has a wrap for, by the order in which
# they were added.
wraps() {
	run_sql "SELECT string_agg(d.id::text, ',' ORDER BY d.id) FROM direct_message_wraps w
		JOIN user_devices d ON d.id = w.device_id WHERE w.message_id = $1"
}

# device_id NAME: the server's row of a device.
device_id() {
	run_sql "SELECT id FROM user_devices WHERE device_key = '\\x${device_key[$1]}'"
}

# ids NAME...: their rows, as wraps prints them.
ids() {
	local name
	for name in "$@"; do
		device_id "$name"
	done | sort -n | paste -sd,
}

cd "$repo_dir"
echo "==> [devices] building the client and a server that takes device lists"
odin build client -define:HAYCHAT_TEST_DEVICE_LISTS=true -out:"$client_bin"
odin build server -define:HAYCHAT_TEST_DEVICE_LISTS=true -out:"$server_bin"

alice="dva-$run_tag"
bob="dvb-$run_tag"

echo "==> [devices] closed: a normal server takes no device list and no second device"
start_client gate "dvg-$run_tag"
expect_connected gate
start=$(lines gate)
add_device gate gate2
expect_event gate \
	'^\{"event":"protocol_error",.*This server does not support more than one device yet' \
	"$start" "the server did not refuse the list" >/dev/null
start_client gate2 "dvg-$run_tag"
refused=$(expect_event gate2 '^\{"event":"(connect_failed|session_ended)",' 0 \
	"the second device was not refused")
[[ "$refused" == *"This server does not support more than one device yet"* ]] ||
	fail "the second device was refused with something else: $refused"
stored=$(proof_psql "$main_db" -c "SELECT count(*) FROM user_device_lists") ||
	fail "could not count the lists"
[[ "$stored" == 0 ]] || fail "the server stored $stored device lists"
kill "${client_pid[gate2]}" 2>/dev/null || true
wait "${client_pid[gate2]}" 2>/dev/null || true
unset "client_pid[gate2]"
stop_client gate

echo "==> [devices] devices: three of alice's and two of bob's on the proof's own server"
proof_psql "$main_db" -c "CREATE DATABASE $device_db" >/dev/null ||
	fail "could not create the database $device_db (the role needs CREATEDB)"
device_db_created=true
start_device_server
server_address="127.0.0.1:$device_port"

start_device a1 "$alice"
start_device b1 "$bob"
alice_id=$(self_id a1)
bob_id=$(self_id b1)
for name in a1 b1; do
	expect_ok "$name" device-list
	device_key[$name]=$(field "$last_result" key)
done
add_device a1 a2
add_device a1 a3
add_device b1 b2
for name in a2 a3 b2; do
	listed "$name"
done
start_device a2 "$alice"
start_device a3 "$alice"
start_device b2 "$bob"
for name in a2 a3; do
	[[ $(self_id "$name") == "$alice_id" ]] || fail "$name is not signed in as alice"
done
[[ $(self_id b2) == "$bob_id" ]] || fail "b2 is not signed in as bob"
everyone=(a1 a2 a3 b1 b2)
for name in "${everyone[@]}"; do
	expect_ok "$name" user-keys "$(peer_of "$name")"
	knows "$name" "$alice_id" 3 0
	knows "$name" "$bob_id" 2 0
done
accounts=$(run_sql "SELECT count(*) FROM users")
[[ "$accounts" == 2 ]] || fail "five devices made $accounts accounts"
bundles=$(run_sql "SELECT count(*) FROM user_encryption_keys")
[[ "$bundles" == 5 ]] || fail "the server has $bundles key bundles for five devices"

echo "==> [devices] direct: every device reads what any of them sends"
all_devices=$(ids "${everyone[@]}")
declare -A direct=()
say a1 dm "direct one of $run_tag" a2 a3 b1 b2
direct[one]=$message_id
say a2 dm "direct two of $run_tag" a1 a3 b1 b2
direct[two]=$message_id
say b2 dm "direct three of $run_tag" a1 a2 a3 b1
direct[three]=$message_id
say a3 dm "direct four of $run_tag" a1 a2 b1 b2
direct[four]=$message_id
for number in one two three four; do
	[[ $(wraps "${direct[$number]}") == "$all_devices" ]] ||
		fail "direct message $number has wraps for $(wraps "${direct[$number]}")," \
			"not for $all_devices"
done
readable=$(run_sql "SELECT count(*) FROM direct_messages WHERE content <> ''
	OR envelope IS NULL OR position(convert_to('$run_tag', 'UTF8') IN envelope) > 0")
[[ "$readable" == 0 ]] || fail "$readable direct messages are readable on the server"

echo "==> [devices] room: the same in a room without encryption"
declare -A room=()
say a2 room "room one of $run_tag" a1 a3 b1 b2
room[one]=$message_id
say b2 room "room two of $run_tag" a1 a2 a3 b1
room[two]=$message_id
say a3 room "room three of $run_tag" a1 a2 b1 b2
room[three]=$message_id

echo "==> [devices] changes: another device of the author edits and deletes"
note_lines "${everyone[@]}"
expect_ok a1 dm-edit "$bob_id" "${direct[two]}" "direct two edited of $run_tag"
changed message_edited dm "${direct[two]}" \
	"\"editStatus\":\"verified\",.*\"content\":\"direct two edited of $run_tag\"" "${everyone[@]}"
edit_wraps=$(run_sql "SELECT string_agg(w.device_id::text, ',' ORDER BY w.device_id)
	FROM direct_message_edit_wraps w JOIN direct_message_edits e ON e.id = w.edit_id
	WHERE e.message_id = ${direct[two]}")
[[ "$edit_wraps" == "$all_devices" ]] || fail "the edit has wraps for $edit_wraps"
note_lines "${everyone[@]}"
expect_ok a3 dm-delete "$bob_id" "${direct[one]}"
changed message_deleted dm "${direct[one]}" "\"removedByServer\":false" "${everyone[@]}"
note_lines "${everyone[@]}"
expect_ok a3 msg-edit 1 "${room[one]}" "room one edited of $run_tag"
changed message_edited room "${room[one]}" \
	"\"editStatus\":\"verified\",.*\"content\":\"room one edited of $run_tag\"" "${everyone[@]}"
note_lines "${everyone[@]}"
expect_ok a2 msg-delete 1 "${room[three]}"
changed message_deleted room "${room[three]}" "\"removedByServer\":false" "${everyone[@]}"

echo "==> [devices] later: a device reads nothing from before it was added"
stop_client a1
stop_client a2
add_device b1 b3
listed b3
start_device b3 "$bob"
history b3 dm
for number in two three four; do
	entry=$(shown "${direct[$number]}")
	[[ "$entry" == *'"decryptError":"NoWrapForRecipient",'*'"content":""}' ]] ||
		fail "b3 should not read direct message $number: $entry"
done
[[ $(shown "${direct[one]}") == *'"deleted":true,"removedByServer":false,'* ]] ||
	fail "b3 does not see the deleted message as deleted by its author"
history b3 room
[[ $(shown "${room[one]}") == *"\"content\":\"room one edited of $run_tag\"}" ]] ||
	fail "b3 does not read the room's messages: $last_page"
b3_id=$(device_id b3)

echo "==> [devices] missing: a device whose key the sender does not know"
stop_client b3
run_sql "CREATE TABLE proof_keys AS SELECT * FROM user_encryption_keys WHERE device_id = $b3_id;
	DELETE FROM user_encryption_keys WHERE device_id = $b3_id"
start_device a1b "$alice" a1
knows a1b "$bob_id" 3 0
start=$(lines a1b)
expect_ok a1b user-keys "$bob_id"
expect_event a1b "^\\{\"event\":\"user_keys\",.*\"userID\":$bob_id" "$start" \
	"alice did not fetch bob's keys" >/dev/null
# The database makes key_id itself, so it cannot be put back with the rest.
key_columns=$(run_sql "SELECT string_agg(column_name, ',') FROM information_schema.columns
	WHERE table_schema = current_schema() AND table_name = 'user_encryption_keys'
	AND is_generated = 'NEVER'")
run_sql "INSERT INTO user_encryption_keys ($key_columns) SELECT $key_columns FROM proof_keys;
	DROP TABLE proof_keys"
start=$(lines a1b)
say a1b dm "direct five of $run_tag" a3 b1 b2
direct[five]=$message_id
refused=$(expect_event a1b '^\{"event":"seal_refused",' "$start" \
	"the server did not miss a wrap for b3")
[[ "$refused" == *"\"userIDs\":[$bob_id]}" ]] || fail "the refusal does not name bob: $refused"
[[ $(tail -n "+$((start + 1))" "$work_dir/a1b.out" | grep -c '^{"event":"seal_refused",') == 1 ]] ||
	fail "alice was refused more than once"
[[ $(wraps "${direct[five]}") == $(ids a1 a2 a3 b1 b2 b3) ]] ||
	fail "direct message five has wraps for $(wraps "${direct[five]}")"
start_device b3b "$bob" b3
history b3b dm
[[ $(shown "${direct[five]}") == *"\"content\":\"direct five of $run_tag\"}" ]] ||
	fail "b3 does not read the message that was sealed again: $last_page"

echo "==> [devices] removed: bob takes the device off his list"
say b3b dm "direct six of $run_tag" a1b a3 b1 b2
direct[six]=$message_id
say b3b room "room four of $run_tag" a1b a3 b1 b2
room[four]=$message_id
# What a restored backup of the database would bring back, for the last step.
run_sql "CREATE TABLE proof_lists AS SELECT * FROM user_device_lists WHERE user_id = $bob_id;
	CREATE TABLE proof_devices AS SELECT * FROM user_devices WHERE user_id = $bob_id;
	CREATE TABLE proof_keys AS SELECT * FROM user_encryption_keys WHERE user_id = $bob_id"
# A device list has whole seconds, and a message from the second of the removal counts as later.
sleep 1.1
start=$(lines b3b)
expect_ok b1 device-remove "${device_key[b3]}"
expect_event b3b '^\{"event":"session_ended",.*"kind":"device_refused",' "$start" \
	"the removed device kept its session" >/dev/null
start=$(lines b3b)
expect_ok b3b reconnect
refused_as_removed b3b "$start"
for name in a1b a3 b1 b2; do
	knows "$name" "$bob_id" 2 1
done
say a1b dm "direct seven of $run_tag" a3 b1 b2
direct[seven]=$message_id
say b2 dm "direct eight of $run_tag" a1b a3 b1
direct[eight]=$message_id
for number in seven eight; do
	[[ $(wraps "${direct[$number]}") == "$all_devices" ]] ||
		fail "direct message $number has wraps for $(wraps "${direct[$number]}")"
done
# a2 was away since before the device was added, and hears of it when it is gone already.
start_device a2b "$alice" a2
knows a2b "$bob_id" 2 1
history a2b dm
entry=$(shown "${direct[six]}")
[[ "$entry" == *'"device":"removed"'* &&
	"$entry" == *"\"content\":\"direct six of $run_tag\"}" ]] ||
	fail "a2 does not mark what the removed device sent: $entry"
[[ $(shown "${direct[eight]}") != *'"device":'* ]] || fail "a2 marks a message of an active device"
history a2b room
# The room is not encrypted, so no client keeps what it read there, and the server dates this one
# before the removal: no mark, only a word in the message's menu.
entry=$(shown "${room[four]}")
[[ "$entry" == *'"device":"removed_later"'* &&
	"$entry" == *"\"content\":\"room four of $run_tag\"}" ]] ||
	fail "a2 does not say quietly what the removed device sent to the room: $entry"
# a1 had both before it heard of the removal: its file has the direct message without a mark.
history a1b dm
[[ $(shown "${direct[six]}") != *'"device":'* ]] ||
	fail "a1 marks a message that it had before the device was removed"

echo "==> [devices] restored: the server forgets the removal, and alice does not"
for name in b1 b2 b3b a2b; do
	stop_client "$name"
done
stop_device_server
run_sql "BEGIN;
	DELETE FROM user_device_lists WHERE user_id = $bob_id;
	INSERT INTO user_device_lists SELECT * FROM proof_lists;
	UPDATE user_devices d SET added_at = p.added_at, removed_at = p.removed_at
		FROM proof_devices p WHERE p.id = d.id;
	DELETE FROM user_encryption_keys WHERE user_id = $bob_id;
	INSERT INTO user_encryption_keys ($key_columns) SELECT $key_columns FROM proof_keys;
	COMMIT"
active="SELECT count(*) FROM user_devices WHERE user_id = $bob_id AND removed_at = 0"
wait_for_sql 3 "bob's active devices in the restored database" "$active"
start_device_server
reconnect_client a1b
reconnect_client a3
wait_for_sql 2 "bob's active devices once alice is there" "$active"
wait_for_sql 0 "bob's keys from before the removal" \
	"SELECT count(*) FROM user_encryption_keys WHERE user_id = $bob_id"
knows a1b "$bob_id" 2 1
start_client b3c "$bob" b3
refused_as_removed b3c 0
wait "${client_pid[b3c]}" 2>/dev/null || true
unset "client_pid[b3c]"
result=$(client_command a1b dm "$bob_id" "direct nine of $run_tag") || fail "no answer to dm"
echo "    a1b< $result"
[[ "$result" == '{"ok":false,'*"The server is not providing"* ]] ||
	fail "alice's client sealed a message for a contact without a usable key: $result"
start_device b1b "$bob" b1
start=$(lines a1b)
expect_ok a1b user-keys "$bob_id"
expect_event a1b "^\\{\"event\":\"user_keys\",.*\"userID\":$bob_id,.*\"canEncrypt\":true," \
	"$start" "alice did not get bob's new key bundle" >/dev/null
say a1b dm "direct nine of $run_tag" a3 b1b
[[ $(wraps "$message_id") == $(ids a1 a2 a3 b1) ]] ||
	fail "direct message nine has wraps for $(wraps "$message_id")"

for name in a1b a3 b1b; do
	stop_client "$name"
done
stop_device_server
echo "==> [devices] passed"
