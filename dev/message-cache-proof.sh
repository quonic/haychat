#!/usr/bin/env bash
set -euo pipefail

# Live proof of the message cache (#85, docs/user-guide.md "Messages kept on this device") with
# headless clients (docs/testing-harness.md, "Message Cache") against a running server:
#
#   1. fill:     alice (an admin) and bob exchange messages in an encrypted room and encrypted
#                direct messages. bob's profile then has a storage key and one file for each
#                conversation, mode 600, without any text in the clear.
#   2. changes:  an edit adds to bob's files, a delete signed by its author erases, and a delete
#                only the server vouches for (alice as an admin) hides.
#   3. restart:  while bob is away alice edits, deletes and writes, and the server loses the
#                sealed bytes of older messages (SQL). bob's next start shows them all the same,
#                with the edits, and without what was deleted.
#                Then bob writes two key backups, with the messages and without.
#   4. older:    bob's room file is replaced by a copy from step 2. The next start names it, and
#                the messages come back from the server; the one deleted since stays deleted.
#   5. damaged:  one byte is changed in two records. Every other message still opens, the one the
#                server has comes back, the other says it cannot be read, and the damaged part is
#                kept beside the file.
#   6. removed:  the file is deleted. What the server still has comes back into a new one, and
#                what only the file had does not: steps 3 to 5 did show it from the file. The new
#                file notes the two messages alice deleted, which it never had.
#   7. added:    "only add the messages this computer lacks": the backup brings back what step 6
#                lost, and nothing alice deleted. A backup without messages, one of another
#                account and one that was cut are refused, or bring nothing, and say so.
#   8. restored: a new profile takes the backup, and shows messages the server lost.
#   9. ended:    alice removes bob from the room. The file stays for now (for a week), and no text
#                is in the clear in any of the files.
#
# dev/live-proof.sh --message-cache (and --all) runs it against its throwaway server. It needs
# bash, coreutils and psql (through the HAYCHAT_DATABASE_* variables).
#
# Usage: dev/message-cache-proof.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=10
smoke_label="message-cache"

work_dir=$(mktemp -d -t haychat-message-cache.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}
passphrase="cache proof passphrase"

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

run_sql() {
	command -v psql >/dev/null 2>&1 || fail "the message cache proof needs psql on PATH"
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
		-c "$1" || fail "SQL failed: $1"
}

# user_id CLIENT NICKNAME: the account ID of NICKNAME from CLIENT's users.
user_id() {
	local client=$1 nickname=$2
	expect_ok "$client" users >&2
	[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$nickname\", ]] ||
		fail "client $client's users do not list $nickname"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# room_log CLIENT VERSION START: waits for the room's log verified at VERSION.
room_log() {
	local pattern="^\\{\"event\":\"room_log\",\"serverID\":[0-9]+,\"roomID\":$room_id,"
	pattern+="\"status\":\"verified\",\"logVersion\":$2,"
	expect_event "$1" "$pattern" "$3" \
		"client $1 never verified the room's log at version $2" >/dev/null
}

# say FROM TO room|dm TEXT: FROM sends TEXT, encrypted, and TO opens it. Its ID is in message_id.
say() {
	local from=$1 to=$2 kind=$3 text=$4 start pattern line
	start=$(lines "$to")
	if [[ "$kind" == room ]]; then
		expect_ok "$from" send "$room_id" "$text"
		pattern="^\\{\"event\":\"room_(chat|opened)\","
	else
		expect_ok "$from" dm "$(peer_of "$from")" "$text"
		pattern="^\\{\"event\":\"direct_(message|opened)\","
	fi
	pattern+=".*\"protection\":\"encrypted\",\"content\":\"$text\"\\}$"
	line=$(expect_event "$to" "$pattern" "$start" "$to did not open \"$text\" from $from")
	if [[ "$kind" == room ]]; then
		message_id=$(field "$line" messageID)
	else
		message_id=$(field "$line" id)
	fi
}

# peer_of CLIENT: the other account. bob's clients are b, b2, b3, ... and n.
peer_of() {
	[[ "$1" == [bn]* ]] && echo "$alice_id" || echo "$bob_id"
}

# changed CLIENT EVENT room|dm MESSAGE START: waits for message_edited or message_deleted.
changed() {
	expect_event "$1" \
		"^\\{\"event\":\"$2\",.*\"kind\":\"$3\",.*\"messageID\":$4,.*\"found\":true," "$5" \
		"client $1 got no $2 for $3 message $4" >/dev/null
}

# history CLIENT room|dm TEXT...: fetches the newest page and waits until every TEXT was shown, in
# the page or once it was opened. The page is in last_page.
history() {
	local client=$1 kind=$2 start text command=history id=$room_id event=room
	shift 2
	if [[ "$kind" == dm ]]; then
		command=dm-history
		id=$(peer_of "$client")
		event=direct
	fi
	start=$(lines "$client")
	expect_ok "$client" "$command" "$id"
	last_page=$(expect_event "$client" "^\\{\"event\":\"${event}_history\"," "$start" \
		"client $client got no history")
	for text in "$@"; do
		expect_event "$client" \
			"^\\{\"event\":\"${event}_(history|opened)\",.*\"content\":\"$text\"" "$start" \
			"client $client's history does not show \"$text\"" >/dev/null
	done
}

# stats CLIENT room|dm NAME=VALUE...: cache-stats, and what it has to say. The line is in
# last_stats.
stats() {
	local client=$1 kind=$2 id=$room_id start expected name
	shift 2
	[[ "$kind" == dm ]] && id=$(peer_of "$client")
	start=$(lines "$client")
	expect_ok "$client" cache-stats "$kind" "$id"
	last_stats=$(expect_event "$client" \
		"^\\{\"event\":\"message_cache\",\"action\":\"stats\",.*\"kind\":\"$kind\"," "$start" \
		"client $client did not answer cache-stats")
	for expected in "$@"; do
		name=${expected%%=*}
		[[ $(field "$last_stats" "$name") == "${expected#*=}" ]] ||
			fail "client $client's $kind cache: expected $expected in $last_stats"
	done
}

# start_bob NAME: the next client on bob's profile.
start_bob() {
	start_client "$1" "$bob" b
	expect_connected "$1"
	expect_ok "$1" wait room_list 5000
}

# no_text_in_cache: bob's cache holds none of the messages in the clear.
no_text_in_cache() {
	if grep -raqF -- "$run_tag" "$cache_dir"; then
		fail "bob's message cache shows a message in the clear"
	fi
}

# message_offsets FILE: where the records of its messages start (kind 1, the byte after a record's
# name and length). The message sync's cursors stand between them.
message_offsets() {
	local offset
	for offset in $(grep -abo HCR1 "$1" | cut -d: -f1); do
		[[ $(od -An -tu1 -j$((offset + 8)) -N1 "$1") -ne 1 ]] || echo "$offset"
	done
}

# flip_byte FILE OFFSET
flip_byte() {
	local value
	value=$(od -An -tu1 -j"$2" -N1 "$1")
	printf '%b' "\\x$(printf '%02x' $((value ^ 255)))" |
		dd of="$1" bs=1 seek="$2" conv=notrunc status=none
}

cd "$repo_dir"
echo "==> [message-cache] building the client"
odin build client -out:"$client_bin"

alice="mca-$run_tag"
bob="mcb-$run_tag"

echo "==> [message-cache] fill: a room and direct messages, and what is on bob's disk"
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
expect_ok a room-create "text,admin-invite,encrypted,managers=none" "cache-$run_tag"
created=$(expect_event a "^\\{\"event\":\"room_created\",.*\"name\":\"cache-$run_tag\"" \
	"$start" "alice never got room_created")
room_id=$(field "$created" roomID)
room_log a 1 "$start"
bstart=$(lines b)
expect_ok a room-add "$room_id" "$bob_id"
room_log a 2 "$start"
room_log b 2 "$bstart"
declare -a room_message=()
for number in 1 2 3 4 5; do
	say a b room "room $number of $run_tag"
	room_message[number]=$message_id
done
say b a room "room 6 of $run_tag"
room_message[6]=$message_id
declare -a direct_message=()
for number in 1 2 3; do
	say a b dm "direct $number of $run_tag"
	direct_message[number]=$message_id
done
say b a dm "direct 4 of $run_tag"
stats b room usable=true messages=6 edits=0 hidden=0 erased=0
stats b dm usable=true messages=4 edits=0 hidden=0 erased=0

profile="$work_dir/profile-b/haychat"
[[ $(stat -c '%a %s' "$profile/storage.key") == "600 48" ]] ||
	fail "storage.key: $(stat -c '%a %s' "$profile/storage.key")"
cache_dirs=("$profile"/cache/*)
cache_dir=${cache_dirs[0]}
room_file="$cache_dir/r$room_id.hcmsgs"
for file in "$room_file" "$cache_dir/d$alice_id.hcmsgs"; do
	[[ $(stat -c %a "$file") == 600 ]] || fail "$file is not there with mode 600"
done
no_text_in_cache

echo "==> [message-cache] changes: an edit, an author's delete, a delete by an admin"
start=$(lines b)
expect_ok a msg-edit "$room_id" "${room_message[2]}" "room 2 edited of $run_tag"
changed b message_edited room "${room_message[2]}" "$start"
expect_ok a msg-delete "$room_id" "${room_message[3]}"
changed b message_deleted room "${room_message[3]}" "$start"
expect_ok a msg-delete "$room_id" "${room_message[6]}" admin
changed b message_deleted room "${room_message[6]}" "$start"
expect_ok a dm-edit "$bob_id" "${direct_message[2]}" "direct 2 edited of $run_tag"
changed b message_edited dm "${direct_message[2]}" "$start"
expect_ok a dm-delete "$bob_id" "${direct_message[3]}"
changed b message_deleted dm "${direct_message[3]}" "$start"
stats b room messages=4 edits=1 hidden=1 erased=1
stats b dm messages=3 edits=1 hidden=0 erased=1
stop_client b
cp -- "$room_file" "$work_dir/older.hcmsgs"
# The third message's record is the erased one: zeros after its 20-byte header.
mapfile -t offsets < <(message_offsets "$room_file")
erased=$(od -An -v -tx1 -j$((offsets[2] + 20)) -N64 "$room_file" | tr -d ' \n0')
[[ -z "$erased" ]] || fail "the deleted message is still in bob's file"

echo "==> [message-cache] restart: the server lost the sealed bytes, and bob was away for a while"
start=$(lines a)
expect_ok a msg-edit "$room_id" "${room_message[4]}" "room 4 edited of $run_tag"
changed a message_edited room "${room_message[4]}" "$start"
expect_ok a msg-delete "$room_id" "${room_message[5]}"
changed a message_deleted room "${room_message[5]}" "$start"
for number in 7 8; do
	start=$(lines a)
	expect_ok a send "$room_id" "room $number of $run_tag"
	sent=$(expect_event a "^\\{\"event\":\"room_chat\",.*\"content\":\"room $number of $run_tag\"" \
		"$start" "alice did not see message $number")
	room_message[number]=$(field "$sent" messageID)
done
# The columns must not be empty (chat_messages_content_or_sealed), so a zero byte takes the place.
lost_room="${room_message[1]},${room_message[2]}"
lost_direct="${direct_message[1]},${direct_message[2]}"
run_sql "BEGIN;
	UPDATE chat_messages SET sealed = '\\x00' WHERE id IN ($lost_room);
	UPDATE chat_message_edits SET sealed = '\\x00' WHERE message_id IN ($lost_room);
	UPDATE direct_messages SET envelope = '\\x00' WHERE id IN ($lost_direct);
	UPDATE direct_message_edits SET envelope = '\\x00' WHERE message_id IN ($lost_direct);
	COMMIT;"
start_bob b2
history b2 room "room 1 of $run_tag" "room 2 edited of $run_tag" "room 4 edited of $run_tag" \
	"room 7 of $run_tag" "room 8 of $run_tag"
for number in 3 5 6; do
	[[ "$last_page" =~ \"id\":${room_message[number]},[^}]*\"deleted\":true, ]] ||
		fail "bob's history does not show message $number as deleted: $last_page"
done
history b2 dm "direct 1 of $run_tag" "direct 2 edited of $run_tag" "direct 4 of $run_tag"
stats b2 room usable=true damage= messages=5 edits=2 hidden=1 erased=2
stats b2 dm usable=true damage= messages=3 edits=1 hidden=0 erased=1
file_id=$(field "$last_stats" fileID)
key_command b2 key-export-keys "$work_dir/keys.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'*'"messages":null,'* ]] || fail "bob's export of the keys failed"
key_command b2 key-export "$work_dir/all.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'*'"messages":{"conversations":2,'*'"unreadable":0}'* ]] ||
	fail "the backup does not have bob's two conversations"
[[ $(stat -c %a "$work_dir/all.hckeys") == 600 ]] || fail "the backup is not mode 600"
if grep -aqF -- "$run_tag" "$work_dir/all.hckeys" || grep -abqo HCR1 "$work_dir/all.hckeys"; then
	fail "the backup shows messages, or the records they are in"
fi
stop_client b2

echo "==> [message-cache] older: bob's room file is replaced by a copy from before"
cp -- "$work_dir/older.hcmsgs" "$room_file"
start_bob b3
history b3 room "room 1 of $run_tag" "room 2 edited of $run_tag" "room 4 edited of $run_tag" \
	"room 7 of $run_tag" "room 8 of $run_tag"
loaded=$(expect_event b3 \
	"^\\{\"event\":\"message_cache\",\"action\":\"loaded\",.*\"kind\":\"room\"," 0 \
	"bob's client did not read the older file")
[[ $(field "$loaded" damage) == short ]] || fail "the older file was not noticed: $loaded"
[[ "$last_page" =~ \"id\":${room_message[5]},[^}]*\"deleted\":true, ]] ||
	fail "a deleted message came back with the older file: $last_page"
stats b3 room messages=5 edits=2 hidden=1 erased=2
history b3 dm "direct 4 of $run_tag"
stats b3 dm fileID="$file_id"
stop_client b3

echo "==> [message-cache] damaged: a changed byte in two records of the room's file"
mapfile -t offsets < <(message_offsets "$room_file")
# Messages 1 (the server's bytes are gone) and 4 are the file's first and fourth messages.
flip_byte "$room_file" $((offsets[0] + 60))
flip_byte "$room_file" $((offsets[3] + 60))
start_bob b4
history b4 room "room 2 edited of $run_tag" "room 4 edited of $run_tag" "room 7 of $run_tag" \
	"room 8 of $run_tag"
loaded=$(expect_event b4 \
	"^\\{\"event\":\"message_cache\",\"action\":\"loaded\",.*\"kind\":\"room\"," 0 \
	"bob's client did not read the damaged file")
[[ $(field "$loaded" damage) == records ]] || fail "the damage was not noticed: $loaded"
stats b4 room messages=4 edits=2 hidden=1 erased=2
history b4 room "room 2 edited of $run_tag"
if [[ "$last_page" == *"room 1 of $run_tag"* ]] ||
	[[ ! "$last_page" =~ \"id\":${room_message[1]},[^}]*\"decryptError\":\"[^\"]+\" ]]; then
	fail "message 1 should not be readable any more: $last_page"
fi
compgen -G "$room_file.*.damaged" >/dev/null ||
	fail "the damaged part of the file was not kept: $(ls "$cache_dir")"
stop_client b4

echo "==> [message-cache] removed: bob's room file is gone"
rm -- "$room_file"
start_bob b5
history b5 room "room 4 edited of $run_tag" "room 7 of $run_tag" "room 8 of $run_tag"
stats b5 room damage=missing messages=3 edits=1 hidden=0 erased=2
history b5 room "room 4 edited of $run_tag"
if [[ "$last_page" == *"room 2"* ]] ||
	[[ ! "$last_page" =~ \"id\":${room_message[2]},[^}]*\"decryptError\":\"[^\"]+\" ]]; then
	fail "message 2 is on neither side and should not be readable: $last_page"
fi

# add_messages CLIENT FILE NAME=VALUE...: key-add-messages, and what the key_messages event has
# to say.
add_messages() {
	local client=$1 path=$2 start added expected
	shift 2
	start=$(lines "$client")
	key_command "$client" key-add-messages "$path" "$passphrase"
	[[ "$last_result" == '{"ok":true,'* ]] || fail "client $client did not take $path"
	added=$(expect_event "$client" '^\{"event":"key_messages",' "$start" \
		"client $client never finished with $path")
	for expected in "$@"; do
		[[ $(field "$added" "${expected%%=*}") == "${expected#*=}" ]] ||
			fail "expected $expected in $added"
	done
}

echo "==> [message-cache] added: only the messages that bob's profile lacks"
key_command b5 key-add-messages "$work_dir/keys.hckeys" "$passphrase"
expect_key_error "a backup without messages was taken" "no messages in this backup"
key_command a key-add-messages "$work_dir/all.hckeys" "$passphrase"
expect_key_error "alice took bob's messages" "another account"
# Cut in the only chunk there is.
head -c -100 "$work_dir/all.hckeys" >"$work_dir/cut.hckeys"
add_messages b5 "$work_dir/cut.hckeys" messages=0 damaged=true
# Lacking are messages 1, 2 with its edit, and 6, which the server alone called deleted: the next
# page hides it again.
add_messages b5 "$work_dir/all.hckeys" messages=3 edits=1 present=8 removed=0 refused=0 skipped=0 \
	damaged=false
history b5 room "room 1 of $run_tag" "room 2 edited of $run_tag" "room 4 edited of $run_tag"
for number in 3 5 6; do
	[[ "$last_page" =~ \"id\":${room_message[number]},[^}]*\"deleted\":true, ]] ||
		fail "message $number is not deleted any more: $last_page"
done
stats b5 room messages=5 edits=2 hidden=1 erased=2
add_messages b5 "$work_dir/all.hckeys" messages=0 edits=0 present=11 removed=1

echo "==> [message-cache] restored: a new profile with the backup"
start_offline_client n new
key_command n key-import "$work_dir/all.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'*'"messages":{"conversations":2,'*'"unreadable":0}'* ]] ||
	fail "the new profile did not take the backup"
expect_ok n wait connected 10000
expect_ok n wait room_list 5000
history n room "room 1 of $run_tag" "room 2 edited of $run_tag" "room 4 edited of $run_tag" \
	"room 7 of $run_tag" "room 8 of $run_tag"
stats n room usable=true damage= messages=5 edits=2 hidden=1 erased=2
history n dm "direct 1 of $run_tag" "direct 2 edited of $run_tag" "direct 4 of $run_tag"
stats n dm usable=true damage= messages=3 edits=1 hidden=0 erased=1
new_profile="$work_dir/profile-new/haychat"
[[ $(stat -c '%a %s' "$new_profile/storage.key") == "600 48" ]] ||
	fail "the new profile has no storage key of its own"
if cmp -s "$new_profile/storage.key" "$profile/storage.key"; then
	fail "the backup carried bob's storage key"
fi
extra=$(find "$new_profile" "$profile" \( -name '*.import-*' -o -name '*.tmp*' \) | head -n 3)
[[ -z "$extra" ]] || fail "an import left files behind: $extra"
stop_client n

echo "==> [message-cache] ended: alice removes bob from the room"
start=$(lines b5)
expect_ok a room-remove "$room_id" "$bob_id"
expect_event b5 "^\\{\"event\":\"room_membership\",.*\"roomID\":$room_id,.*\"joined\":false" "$start" \
	"bob was not removed from the room" >/dev/null
stop_client b5
[[ -f "$room_file" ]] || fail "bob's file of the room went at once"
no_text_in_cache
stop_client a
if grep -rqF -- "$passphrase" "$work_dir"/*.out "$work_dir"/*.err "$work_dir"/profile-*; then
	fail "the backup's passphrase was printed or kept"
fi

echo "==> [message-cache] passed"
