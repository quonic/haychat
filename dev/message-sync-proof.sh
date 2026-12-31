#!/usr/bin/env bash
set -euo pipefail

# Live proof of the message sync (protocol 53, #85 F2, docs/protocol.md "Message sync") with
# headless clients (docs/testing-harness.md, "Message Sync") against a running server. Nobody opens
# a conversation in it: what bob has afterwards came by itself.
#
#   1. live:     alice (an admin) and bob write in an encrypted room and directly while both are
#                there. bob's cursors follow without a question, and the server has his marks.
#   2. away:     while bob is away alice writes, edits a message twice and deletes some, and 120
#                other accounts have direct conversations with him, all of them deleted. His next
#                start fetches everything, in order, and the server then loses the messages: a
#                history page shows them all the same, from bob's disk.
#   3. nothing:  the next start asks only what changed, and fetches nothing.
#   4. key:      alice writes on a new chain whose key the server has lost for bob. The messages
#                wait, and bob's mark stays before them, until alice is there again.
#   5. damaged:  the end of bob's room file is cut off. His cursor and his mark go back, and what
#                is missing comes again.
#   6. second:   another computer of bob's account with nothing but his keys fetches it all too.
#   7. restored: a key backup from before two messages. Bob's own profile refuses it, and keeps
#                its messages and its cursors. A new profile takes it, and has a hole to fill.
#   8. renamed:  deploy/sql/new-history-id.sql runs while bob is there. He reads everything once
#                more, and has it all already.
#
# dev/live-proof.sh --message-sync (and --all) runs it against its throwaway server. It needs
# bash, coreutils and psql (through the HAYCHAT_DATABASE_* variables).
#
# Usage: dev/message-sync-proof.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=15
smoke_label="message-sync"

work_dir=$(mktemp -d -t haychat-message-sync.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}
passphrase="sync proof passphrase"
many=120

declare -A client_pid=()
declare -A client_fd=()

on_exit() {
	local status=$? client
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	if [[ $status -ne 0 ]]; then
		print_client_output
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
	printf '%s\n' "$line"
}

field() {
	local line=$1 name=$2
	[[ "$line" =~ \"$name\":(\"[^\"]*\"|-?[a-z0-9]+) ]] || fail "no $name in $line"
	local value=${BASH_REMATCH[1]}
	value=${value#\"}
	printf '%s\n' "${value%\"}"
}

run_sql() {
	command -v psql >/dev/null 2>&1 || fail "the message sync proof needs psql on PATH"
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
		"$@" || fail "SQL failed: $*"
}

user_id() {
	local client=$1 nickname=$2
	expect_ok "$client" users >/dev/null
	[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$nickname\", ]] ||
		fail "client $client's users do not list $nickname"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

room_log() {
	local pattern="^\\{\"event\":\"room_log\",\"serverID\":[0-9]+,\"roomID\":$room_id,"
	pattern+="\"status\":\"verified\",\"logVersion\":$2,"
	expect_event "$1" "$pattern" "$3" \
		"client $1 never verified the room's log at version $2" >/dev/null
}

# write CLIENT room|dm TEXT: alice's CLIENT sends TEXT, and the server has it. Its ID is in
# message_id.
write() {
	local client=$1 kind=$2 text=$3 start line
	start=$(lines "$client")
	if [[ "$kind" == room ]]; then
		expect_ok "$client" send "$room_id" "$text" >/dev/null
		line=$(expect_event "$client" "^\\{\"event\":\"room_chat\",.*\"content\":\"$text\"" \
			"$start" "alice did not see \"$text\" stored")
		message_id=$(field "$line" messageID)
	else
		expect_ok "$client" dm "$bob_id" "$text" >/dev/null
		line=$(expect_event "$client" "^\\{\"event\":\"direct_message\",.*\"content\":\"$text\"" \
			"$start" "alice did not see \"$text\" stored")
		message_id=$(field "$line" id)
	fi
}

# changed CLIENT EVENT room|dm MESSAGE START: waits for message_edited or message_deleted.
changed() {
	expect_event "$1" \
		"^\\{\"event\":\"$2\",.*\"kind\":\"$3\",.*\"messageID\":$4,.*\"found\":true," "$5" \
		"client $1 got no $2 for $3 message $4" >/dev/null
}

# status CLIENT: sync-status, in last_status.
status() {
	expect_ok "$1" sync-status >/dev/null
	last_status=$last_result
}

# conversation room|dm [ID]: what last_status says of it.
conversation() {
	local id=${2:-$room_id}
	[[ "$1" == dm ]] && id=${2:-$alice_id}
	[[ "$last_status" =~ \{\"kind\":\"$1\",\"id\":$id,[^}]*\} ]] || return 1
	printf '%s\n' "${BASH_REMATCH[0]}"
}

# until_status CLIENT WHY TEST...: asks for the status until TEST succeeds.
until_status() {
	local client=$1 why=$2 deadline=$((SECONDS + 2 * command_timeout_secs))
	shift 2
	while true; do
		status "$client"
		if "$@"; then
			return 0
		fi
		((SECONDS < deadline)) || fail "client $client: $why: $last_status"
		sleep 0.2
	done
}

is_complete() {
	[[ $(field "$last_status" on) == true && $(field "$last_status" complete) == true ]] &&
		conversation room >/dev/null && conversation dm >/dev/null
}

waits_for_two() {
	local room
	room=$(conversation room) && [[ $(field "$room" waiting) == 2 ]]
}

# newest_change room|dm: the number of the last change in the conversation.
newest_change() {
	if [[ "$1" == room ]]; then
		run_sql -c "SELECT max(change_id) FROM (SELECT change_id FROM chat_messages
			WHERE room_id = $room_id UNION ALL SELECT change_id FROM chat_message_edits
			WHERE room_id = $room_id) c"
	else
		run_sql -c "SELECT max(change_id) FROM (SELECT change_id FROM direct_messages
			WHERE sender_user_id IN ($alice_id, $bob_id)
			AND recipient_user_id IN ($alice_id, $bob_id)
			UNION ALL SELECT change_id FROM direct_message_edits
			WHERE sender_user_id IN ($alice_id, $bob_id)
			AND recipient_user_id IN ($alice_id, $bob_id)) c"
	fi
}

# mark CLIENT room|dm: what that computer of bob's has told the server.
mark() {
	local device
	expect_ok "$1" device-status >/dev/null
	device="SELECT id FROM user_devices WHERE user_id = $bob_id
		AND device_key = '\\x$(field "$last_result" key)'"
	if [[ "$2" == room ]]; then
		run_sql -c "SELECT change_id FROM room_sync_marks
			WHERE room_id = $room_id AND device_id = ($device)"
	else
		run_sql -c "SELECT change_id FROM direct_sync_marks
			WHERE peer_user_id = $alice_id AND device_id = ($device)"
	fi
}

# expect_mark CLIENT room|dm: waits until the server has CLIENT's mark. A conversation's marks are
# ten seconds apart.
expect_mark() {
	local deadline=$((SECONDS + 30)) found expected
	while true; do
		status "$1"
		expected=$(field "$(conversation "$2")" mark)
		found=$(mark "$1" "$2")
		[[ "$found" == "$expected" ]] && return 0
		((SECONDS < deadline)) || fail "bob's $2 mark is \"$found\", expected $expected"
		sleep 0.5
	done
}

# expect_complete CLIENT [unreadable]: everything is on bob's disk, up to the newest change of the
# room and of the conversation with alice. After an answer a cursor stands at the server's newest
# change altogether, which may be another conversation's. The mark is there too, except when there
# are messages that CLIENT cannot read and has given up on.
expect_complete() {
	local kind line newest
	until_status "$1" "never complete" is_complete
	for kind in room dm; do
		newest=$(newest_change "$kind")
		line=$(conversation "$kind")
		(($(field "$line" cursor) >= newest)) &&
			[[ "${2:-}" == unreadable || $(field "$line" mark) -ge "$newest" ]] ||
			fail "client $1's $kind should be at $newest: $line"
	done
}

# stats CLIENT room|dm NAME=VALUE...: cache-stats, and what it has to say.
stats() {
	local client=$1 kind=$2 id=$room_id start line expected name
	shift 2
	[[ "$kind" == dm ]] && id=$alice_id
	start=$(lines "$client")
	expect_ok "$client" cache-stats "$kind" "$id" >/dev/null
	line=$(expect_event "$client" \
		"^\\{\"event\":\"message_cache\",\"action\":\"stats\",.*\"kind\":\"$kind\"," "$start" \
		"client $client did not answer cache-stats")
	for expected in "$@"; do
		name=${expected%%=*}
		[[ $(field "$line" "$name") == "${expected#*=}" ]] ||
			fail "client $client's $kind cache: expected $expected in $line"
	done
}

# shown CLIENT room|dm TEXT...: the newest page of the history shows every TEXT.
shown() {
	local client=$1 kind=$2 start text command=history id=$room_id event=room
	shift 2
	if [[ "$kind" == dm ]]; then
		command=dm-history
		id=$alice_id
		event=direct
	fi
	start=$(lines "$client")
	expect_ok "$client" "$command" "$id" >/dev/null
	expect_event "$client" "^\\{\"event\":\"${event}_history\"," "$start" \
		"client $client got no history" >/dev/null
	for text in "$@"; do
		expect_event "$client" \
			"^\\{\"event\":\"${event}_(history|opened)\",.*\"content\":\"$text\"" "$start" \
			"client $client's history does not show \"$text\"" >/dev/null
	done
}

# start_bob NAME [PROFILE]: the next client on bob's profile, or on PROFILE.
start_bob() {
	start_client "$1" "$bob" "${2:-b}"
	expect_connected "$1"
	expect_ok "$1" wait room_list 5000 >/dev/null
}

start_alice() {
	start_client "$1" "$alice" a
	expect_connected "$1"
	expect_ok "$1" wait room_list 5000 >/dev/null
}

cd "$repo_dir"
echo "==> [message-sync] building the client"
odin build client -out:"$client_bin"

alice="msa-$run_tag"
bob="msb-$run_tag"

echo "==> [message-sync] live: the cursors follow what arrives, without a question"
start_client a "$alice"
start_client b "$bob"
expect_connected a
expect_connected b
expect_ok b wait room_list 5000
make_admin "$alice"
reconnect_client a
alice_id=$(user_id b "$alice")
bob_id=$(user_id a "$bob")
start=$(lines a)
expect_ok a room-create "text,admin-invite,encrypted,managers=none" "sync-$run_tag"
created=$(expect_event a "^\\{\"event\":\"room_created\",.*\"name\":\"sync-$run_tag\"" \
	"$start" "alice never got room_created")
room_id=$(field "$created" roomID)
room_log a 1 "$start"
bstart=$(lines b)
expect_ok a room-add "$room_id" "$bob_id"
room_log a 2 "$start"
room_log b 2 "$bstart"
declare -a room_message=() direct_message=()
for number in 1 2 3; do
	write a room "room $number of $run_tag"
	room_message[number]=$message_id
	write a dm "direct $number of $run_tag"
	direct_message[number]=$message_id
done
expect_complete b
pages=$(field "$last_status" pages)
write a room "room 4 of $run_tag"
room_message[4]=$message_id
write a dm "direct 4 of $run_tag"
direct_message[4]=$message_id
expect_complete b
[[ $(field "$last_status" pages) == "$pages" ]] ||
	fail "bob asked for messages that had arrived: $last_status"
stats b room usable=true messages=4
stats b dm usable=true messages=4
expect_mark b room
expect_mark b dm
stop_client b

echo "==> [message-sync] away: messages, edits, deletes, and $many other direct conversations"
for number in 5 6 7; do
	write a room "room $number of $run_tag"
	room_message[number]=$message_id
	write a dm "direct $number of $run_tag"
	direct_message[number]=$message_id
done
for version in first second; do
	start=$(lines a)
	expect_ok a msg-edit "$room_id" "${room_message[2]}" "room 2 $version edit of $run_tag"
	changed a message_edited room "${room_message[2]}" "$start"
	start=$(lines a)
	expect_ok a dm-edit "$bob_id" "${direct_message[6]}" "direct 6 $version edit of $run_tag"
	changed a message_edited dm "${direct_message[6]}" "$start"
done
start=$(lines a)
expect_ok a msg-delete "$room_id" "${room_message[3]}"
changed a message_deleted room "${room_message[3]}" "$start"
expect_ok a msg-delete "$room_id" "${room_message[7]}"
changed a message_deleted room "${room_message[7]}" "$start"
expect_ok a dm-delete "$bob_id" "${direct_message[1]}"
changed a message_deleted dm "${direct_message[1]}" "$start"
run_sql -c "INSERT INTO users (nickname)
	SELECT 'msp-$run_tag-' || g FROM generate_series(1, $many) g;
	INSERT INTO direct_messages (sender_user_id, recipient_user_id, content, client_message_id,
		deleted_at)
	SELECT u.id, $bob_id, '', decode(md5(u.nickname), 'hex'), CURRENT_TIMESTAMP FROM users u
	WHERE u.nickname LIKE 'msp-$run_tag-%' ORDER BY md5(u.nickname)"
start_bob b2
expect_complete b2
# The room, alice and the others. Cursors below zero would not match.
conversations=$(grep -o '"cursor":[0-9]*' <<<"$last_status" | wc -l)
((conversations >= many + 2)) || fail "expected $((many + 2)) conversations: $last_status"
stats b2 room usable=true damage= messages=5 edits=2 hidden=0 erased=2
stats b2 dm usable=true damage= messages=6 edits=2 hidden=0 erased=1
expect_mark b2 room
expect_mark b2 dm
# The columns must not be empty (chat_messages_content_or_sealed), so a zero byte takes the place.
run_sql -c "UPDATE chat_messages SET sealed = '\\x00'
		WHERE room_id = $room_id AND sealed IS NOT NULL;
	UPDATE chat_message_edits SET sealed = '\\x00' WHERE room_id = $room_id;
	UPDATE direct_messages SET envelope = '\\x00'
		WHERE sender_user_id = $alice_id AND recipient_user_id = $bob_id AND envelope IS NOT NULL;
	UPDATE direct_message_edits SET envelope = '\\x00' WHERE sender_user_id = $alice_id"
shown b2 room "room 1 of $run_tag" "room 2 second edit of $run_tag" "room 6 of $run_tag"
shown b2 dm "direct 5 of $run_tag" "direct 6 second edit of $run_tag" "direct 7 of $run_tag"
status b2
[[ $(field "$last_status" fullPages) == 0 ]] ||
	fail "bob asked for sealed bytes that he has: $last_status"
stop_client b2

echo "==> [message-sync] nothing: the next start asks what changed, and fetches nothing"
start_bob b3
expect_complete b3
[[ $(field "$last_status" pages) == 0 && $(field "$last_status" items) == 0 ]] ||
	fail "bob fetched what he had: $last_status"
stop_client b3

echo "==> [message-sync] key: the server lost bob's copy of a chain's key, and alice is away"
stop_client a
start_alice a2
write a2 room "room 8 of $run_tag"
write a2 room "room 9 of $run_tag"
stop_client a2
first_waiting=$(run_sql -c "SELECT min(change_id) FROM (SELECT change_id FROM chat_messages
	WHERE room_id = $room_id ORDER BY id DESC LIMIT 2) c")
run_sql -c "DELETE FROM room_key_envelope_wraps WHERE user_id = $bob_id
	AND envelope_id = (SELECT max(id) FROM room_key_envelopes WHERE room_id = $room_id)"
start_bob b4
until_status b4 "the two messages do not wait" waits_for_two
line=$(conversation room)
(($(field "$line" cursor) < first_waiting && $(field "$line" mark) < first_waiting)) ||
	fail "bob's cursor passed messages that he cannot read: $line"
expect_mark b4 room
(($(mark b4 room) < first_waiting)) || fail "the server was told of messages that wait: $line"
start_alice a3
expect_complete b4
stats b4 room messages=7 edits=2
expect_mark b4 room
shown b4 room "room 8 of $run_tag" "room 9 of $run_tag"
stop_client b4

echo "==> [message-sync] damaged: the end of bob's room file is gone"
profile="$work_dir/profile-b/haychat"
cache_dirs=("$profile"/cache/*)
room_file="${cache_dirs[0]}/r$room_id.hcmsgs"
[[ -f "$room_file" ]] || fail "bob has no file for the room"
# The last two records are messages 8 and 9 or cursors after them: cut before the first of those
# chain's messages, the fourth HCR1 from the end at the latest.
mapfile -t offsets < <(grep -abo HCR1 "$room_file" | cut -d: -f1)
truncate -s "${offsets[-4]}" "$room_file"
start_bob b5
shown b5 room "room 8 of $run_tag" "room 9 of $run_tag"
expect_complete b5
[[ $(field "$last_status" items) != 0 ]] || fail "bob did not notice the damage: $last_status"
stats b5 room usable=true damage=short messages=7 edits=2
expect_mark b5 room
key_command b5 key-export "$work_dir/older.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "bob's export failed"
write a3 room "room 10 of $run_tag"
write a3 dm "direct 8 of $run_tag"
expect_complete b5
stop_client b5

echo "==> [message-sync] second: another computer with bob's account and nothing kept"
copy_profile b second
second="$work_dir/profile-second/haychat"
rm -rf -- "$second/cache" "$second/keys" "$second/storage.key"
start_bob c second
# What the server lost in step 2 is on neither side for this one: five messages and two edits. It is
# not waited for, and the server is not told that this computer has it.
expect_complete c unreadable
line=$(conversation room)
# Alice's first message is the first of them. Change numbers are the server's, not the room's.
before_first=$(run_sql -c "SELECT min(change_id) - 1 FROM chat_messages WHERE room_id = $room_id")
[[ $(field "$line" leftBehind) == 7 && $(field "$line" mark) == "$before_first" ]] ||
	fail "client c should have given up on seven items after $before_first: $line"
stats c room usable=true damage= messages=3 edits=0
stats c dm usable=true damage= messages=1 edits=0
stop_client c

echo "==> [message-sync] restored: a backup from before the last two messages"
start_offline_client b6 b
key_command b6 key-import "$work_dir/older.hckeys" "$passphrase"
[[ "$last_result" == *"uses this account already"* ]] ||
	fail "a computer of the account took the backup: $last_result"
stop_client b6
start_bob b6b
expect_complete b6b
[[ $(field "$last_status" items) == 0 ]] ||
	fail "bob's cursors did not survive the refused restore: $last_status"
stats b6b room messages=8 edits=2
stats b6b dm messages=7 edits=2
start_offline_client n new
key_command n key-import "$work_dir/older.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "the new profile did not take the backup"
expect_ok n wait connected 10000
expect_ok n wait room_list 5000
expect_complete n
[[ $(field "$last_status" items) == 2 ]] ||
	fail "the new profile should fetch the two messages after the backup: $last_status"
stats n room messages=8 edits=2
stats n dm messages=7 edits=2
stop_client n

echo "==> [message-sync] renamed: the history gets a new name while bob is there"
history_id=$(field "$last_status" historyID)
run_sql -f deploy/sql/new-history-id.sql >/dev/null 2>&1
write a3 room "room 11 of $run_tag"
write a3 dm "direct 9 of $run_tag"
stop_client b6b
start_bob b7
expect_complete b7
[[ $(field "$last_status" historyID) != "$history_id" ]] || fail "the history has the old name"
[[ $(field "$last_status" items) -gt 10 ]] || fail "bob did not read again: $last_status"
stats b7 room damage= messages=9 edits=2
stats b7 dm damage= messages=8 edits=2
expect_mark b7 room
expect_mark b7 dm
stop_client b7
stop_client a3

echo "==> [message-sync] passed"
