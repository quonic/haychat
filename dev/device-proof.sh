#!/usr/bin/env bash
set -euo pipefail

# Live proof of messages, encrypted rooms and voice between accounts with several devices (#86,
# protocols 54 and 55, docs/plan/2026-12-24-multi-device.md) with headless clients
# (docs/testing-harness.md, "Devices"). A new device is what a copy of another one's profile becomes
# (device-add), which includes the other one's encryption key for opening what was sent to it.
#
#   1. devices:  alice gets three devices and bob two. Each signs in as its account, and everybody
#                knows every device.
#   2. direct:   direct messages in both directions from devices that are not the account key's:
#                all five read each one, the server stores the core once and one wrap per device,
#                and none of the text.
#   3. room:     the same in #general, whose messages are signed and not encrypted.
#   4. changes:  another device of the author edits and deletes, in both places: everyone sees the
#                edit verified and the delete as the author's.
#   5. secret:   an encrypted room that a1 makes and a2 lets bob into. Its member log has every
#                device, everybody reads everybody, and a chain has one wrap per device. Every
#                device's message sync is done with all of it.
#   6. call:     a2 and b2 hear each other in that room. alice adds a4 meanwhile: the server writes
#                it into the log, both change their voice keys and go on. a4 has no older
#                encryption key. It reads alice's messages from before, which her other devices
#                give it the key for, and bob's only from then on: its sync passes the one that
#                nobody will ever give it a key for. It takes the call over from a2.
#   7. stolen:   a4 lets carol in, and carol reads along. alice removes a4: its session and its
#                part of the call end, bob's client makes a new key without it, everybody's log
#                says that carol was added by a removed device, and alice removes carol. Neither
#                has a wrap for what comes next, and alice's other devices all have new encryption
#                keys (design 10.5).
#   8. later:    bob adds a third device from b1. It reads what was sent to b1 before. The server
#                shows it a member log that differs in one byte from everybody else's: with the
#                first key that somebody gives out, it says that the list was changed.
#   9. missing:  that device's key is missing on the server while alice signs in, and comes back
#                behind the server's back. Alice's message is refused by name (seal_refused) and
#                goes out again by itself, for all of them.
#  10. removed:  bob takes the device off his list. Its session ends and it cannot come back, new
#                messages have no wrap for it, and what it sent before is marked for a device of
#                alice's that first sees it now. In #general the server's date makes that a word in
#                the message's menu.
#  11. restored: the server is started again on a database from before the removal, with none of
#                bob's devices there. Alice's client gives it the list with the removal again, and
#                the removed device still cannot come in. Bob's keys on the server are older than
#                the removal and count for nothing (design 10.5), so her message waits until a
#                device of bob's signs in: then it goes out by itself, without the removed one.
#
#  12. copied:   erin's profile is copied to another computer, and both are used. The second one to
#                sign in notices it by itself, becomes a device with keys of its own, and reads
#                what was sent before and after. The first one goes on as it was (design 10.2).
#  13. carried:  a key backup of the first is restored into a new profile, which is a third device
#                then. It is the account's first, so the account has a passphrase since (4.2) and the
#                first computer a key of its own. Another one, of the second, is restored after the
#                second is gone for good:
#                the new device reads what was sent to the second meanwhile, and only then the
#                second is removed (10.4), whereupon all others have new encryption keys.
#  14. late:     a copy of the first from before all that starts only now. It becomes a device too,
#                gets the locked key from the others, reads what was sent to the first before its key
#                changed, and what comes from now on (10.3). A copy of a profile that has a key of its
#                own asks, and goes on as either, with the passphrase (10.2).
#  15. told:     gina compares hugo's key on g1 and gives her computers names. g2 has all of it
#                without asking anybody, and says whose word it is. g3 is away meanwhile, g1 is
#                started again and the server too: g3 gets it when it comes, from the server's
#                table, which has none of it to read and is empty afterwards (11.4).
#  16. hidden:   hugo removes a computer, and g2 hears of it. The server forgets the removal, and
#                g1's key backup is from before it. The profile that it is restored into waits for
#                g2, knows of the removal then, and seals nothing for the removed computer (10.4).
#  17. locked:   ida, who has two computers, sets a passphrase on the first (4.2). That gets a key
#                of its own in the account key's place, and the account key is nowhere in its profile
#                any more. Nobody has new encryption keys because of it, and messages go on both
#                ways. Removing the second computer needs the passphrase, and the right one. An old
#                copy of the first becomes a device by itself. After a restart, and with another
#                passphrase, it is the same.
#  18. sent:     kate has three computers, and the third is off while the first gets a passphrase and
#                the second another one. Each of the two takes the clear key away by itself. The
#                third has the clear key until it is
#                started: then it has the last locked key and nothing else, and removes the second
#                with the last passphrase, and not with the first. A passphrase that is set after
#                that does not reach the removed one. Each asks before it takes one that was set on
#                another (12.2, #463), and has what it had until then. What the first had compared and named is its
#                word on the others, by the key that it has since (4.2 and 11.4).
#  19. lost:     a thief has mona's second computer. In an encrypted room where mona is a manager it
#                lets nora in, makes nora a manager and lets members invite people. It also says that
#                nora's numbers were compared, gives mona's third computer a name and sits in a call.
#                mona's first computer removes it as lost while the server hides the removal from
#                the room's log. The mark and the name are gone on both others, both ask about the
#                room, and neither writes there. The first has all of it undone. What was waiting
#                goes out when the log shows the removal too, without a key for nora or for the
#                stolen computer, which cannot sign in again (12.2, D33).
#  20. helped:   omar is a member of a room where members may invite people, and no manager. His
#                second computer lets piet and quinn in and is lost. Without a day the server does
#                not help him. With one that is after piet came it says so, and with one before it
#                takes piet out, but not quinn, who was let in more than 90 days ago. omar's computer
#                writes nothing there, except to mona, the manager. Then mona takes quinn out, and
#                what was waiting goes out (D40).
#  21. found:    rosa's only computer is stolen. She restores her key backup on a new one and says
#                so (key-import-lost), which locks the old one out at once. When it turns up again,
#                it reads the messages that it had and none from after that (kept-messages). It
#                deletes everything that HayChat had there (delete-everything), but not her key
#                backup, a file of hers in the folder, or what a link in it leads to (12.2).
#  22. dated:    somebody adds a computer to tina's account and dates it a hundred days back. uwe's
#                conversation with her has the line where his computer heard of it, with that date,
#                and has it there after a restart. What she adds while his computer is off has the
#                date that it was added on, and only "added" (5.6, #442).
#  23. replaced: somebody has a copy of the profile of vera's only computer, sets a passphrase there,
#                and is in the account key's place while hers is off. will's conversation with her
#                says that a device with a new key took the place of her first one: once, also after
#                a restart, and on his other computer, which was off. vera's computer asks whether
#                that was her, and does not say first that both can go on (5.6, 12.1, #453).
#  24. asked:    vera does not answer. Her computer keeps the account key and goes on, also after a
#                restart. Somebody removes it from the account: with the key it comes back, and has
#                the question still. She says no, and removes the other computer, which then cannot
#                sign in any more. The same passphrase is not asked about again (12.2, #463).
#
# dev/live-proof.sh --devices (and --all) runs it. Its server is its own, on a fresh database that
# it creates and drops: it needs a role that may create databases and a free UDP port
# (HAYCHAT_DEVICE_PROOF_PORT, default 12354), bash, coreutils and psql (HAYCHAT_DATABASE_* as for
# the server). HAYCHAT_SERVER_BIN names a server that is built already.
#
# Usage: dev/device-proof.sh

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
device_port=${HAYCHAT_DEVICE_PROOF_PORT:-12354}
server_address="127.0.0.1:$device_port"
command_timeout_secs=15
smoke_label=devices
ready_timeout_secs=${HAYCHAT_SERVER_READY_TIMEOUT_SECS:-60}

work_dir=$(mktemp -d -t haychat-devices.XXXXXX)
client_bin="$work_dir/haychat-client"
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

# peer_of CLIENT: the other account. alice's clients begin with a, bob's with b, erin's with e,
# frank's with f, ida's with i, june's with j, kate's with k, leon's with l, rosa's with r, sven's
# with s, tina's with t, uwe's with u, vera's with v and will's with w.
peer_of() {
	case $1 in
	b*) echo "$alice_id" ;;
	e*) echo "$frank_id" ;;
	f*) echo "$erin_id" ;;
	i*) echo "$june_id" ;;
	j*) echo "$ida_id" ;;
	k*) echo "$leon_id" ;;
	l*) echo "$kate_id" ;;
	r*) echo "$sven_id" ;;
	s*) echo "$rosa_id" ;;
	t*) echo "$uwe_id" ;;
	u*) echo "$tina_id" ;;
	v*) echo "$will_id" ;;
	w*) echo "$vera_id" ;;
	*) echo "$bob_id" ;;
	esac
}

# add_device CLIENT NEW: CLIENT adds a device whose profile is profile-NEW. Its key is in
# device_key[NEW].
declare -A device_key=()
add_device() {
	expect_ok "$1" device-add "$work_dir/profile-$2/haychat"
	device_key[$2]=$(field "$last_result" key)
}

# forget_older_keys NAME: that profile has no encryption key but its own, like one from a backup that
# is older than its writer's last key.
forget_older_keys() {
	local file="$work_dir/profile-$1/haychat/config.json" text
	text=$(tr -d '\n' <"$file" | sed -E 's/"older_encryption_keys":\s*\[[^]]*\],?//')
	! grep -q older_encryption_keys <<<"$text" || fail "profile $1 still has older keys"
	printf '%s\n' "$text" >"$file"
}

# encryption_key CLIENT: the public part of its key.
encryption_key() {
	expect_ok "$1" device-status >&2
	field "$last_result" encryptionKey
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

# all_said CLIENT: until the server has everything that CLIENT has to say to its other computers.
all_said() {
	local result="" deadline=$((SECONDS + command_timeout_secs))
	while ((SECONDS < deadline)); do
		result=$(client_command "$1" own-messages) || fail "client $1: no answer"
		[[ "$result" == *'"unsent":0,"unread":0,'* ]] && return 0
		sleep 0.2
	done
	fail "client $1 has not said everything: $result"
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

# say FROM room|secret|dm TEXT READER...: FROM sends TEXT to #general, to the encrypted room or to
# the other account, and FROM and every reader see it, verified, and from a device nobody removed.
# Its ID is in message_id.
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
	elif [[ "$kind" == secret ]]; then
		expect_ok "$from" send "$secret_id" "$text"
		pattern="^\\{\"event\":\"room_(chat|opened)\",.*\"roomID\":$secret_id,"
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
	if [[ "$kind" != dm ]]; then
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

# history CLIENT room|secret|dm: fetches the newest page into last_page.
history() {
	local client=$1 kind=$2 start event=room
	start=$(lines "$client")
	if [[ "$kind" == dm ]]; then
		event=direct
		expect_ok "$client" dm-history "$(peer_of "$client")"
	elif [[ "$kind" == secret ]]; then
		expect_ok "$client" history "$secret_id"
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

# chain_wraps MESSAGE: the same for the first envelope of the chain that a message of the encrypted
# room belongs to.
chain_wraps() {
	run_sql "SELECT string_agg(k.device_id::text, ',' ORDER BY k.device_id)
		FROM room_key_envelope_wraps w
		JOIN user_encryption_keys k ON k.user_id = w.user_id AND k.key_id = w.key_id
		WHERE w.envelope_id = (SELECT min(e.id) FROM room_key_envelopes e
			JOIN chat_messages m ON m.room_id = e.room_id AND m.epoch = e.epoch
				AND m.sender_user_id = e.sender_user_id AND m.chain_id = e.chain_id
			WHERE m.id = $1)"
}

# log_at VERSION CLIENT...: every client has verified the encrypted room's log at VERSION. Its last
# line is in log_line.
log_at() {
	local version=$1 client pattern
	shift
	pattern="^\\{\"event\":\"room_log\",\"serverID\":[0-9]+,\"roomID\":$secret_id,"
	pattern+="\"status\":\"verified\",\"logVersion\":$version,"
	for client in "$@"; do
		log_line=$(expect_event "$client" "$pattern" 0 \
			"client $client did not verify the log at version $version")
	done
}

# synced CLIENT WAITING: waits until CLIENT's message sync has read all of the secret room and
# waits for WAITING items. Without one it is done with everything, else its mark stays before that.
synced() {
	local deadline=$((SECONDS + 2 * command_timeout_secs)) room="" latest mark
	while true; do
		expect_ok "$1" sync-status >/dev/null
		if [[ "$last_result" =~ \{\"kind\":\"room\",\"id\":$secret_id,[^}]*\} ]]; then
			room=${BASH_REMATCH[0]}
			latest=$(field "$room" latest) mark=$(field "$room" mark)
			if [[ $(field "$room" waiting) == "$2" && $(field "$room" leftBehind) == 0 ]] &&
				((latest > 0 && ($2 == 0 ? mark == latest : mark < latest))); then
				return 0
			fi
		fi
		((SECONDS < deadline)) || fail "client $1's sync is not where it should be: $room"
		sleep 0.2
	done
}

# join_call CLIENT: joins the encrypted room's voice, sending a tone.
join_call() {
	local start
	start=$(lines "$1")
	expect_ok "$1" voice-source tone:440:0.2
	expect_ok "$1" voice-gate open
	expect_ok "$1" voice-join "$secret_id"
	expect_event "$1" '^\{"event":"voice_status",.*"status":"joined",.*"encrypted":true,' "$start" \
		"client $1 did not join the encrypted room's voice" >/dev/null
}

# voice_key CLIENT KIND USER EPOCH START [REST]: a voice_key event of the encrypted room.
voice_key() {
	expect_event "$1" "^\\{\"event\":\"voice_key\",\"serverID\":[0-9]+,\"roomID\":$secret_id,$(
	)\"kind\":\"$2\",\"userID\":$3,\"epoch\":$4,.*${6:-}" "$5" \
		"client $1 has no voice_key $2 for user $3 at version $4" >/dev/null
}

# opens_frames CLIENT COUNT: waits until the client has opened COUNT more voice frames.
opens_frames() {
	local client=$1 count=$2 first opened deadline=$((SECONDS + command_timeout_secs))
	expect_ok "$client" voice-stats >/dev/null
	first=$(field "$last_result" framesOpened)
	opened=$first
	while ((opened < first + count)); do
		((SECONDS < deadline)) || fail "client $client hears nobody ($first to $opened frames)"
		sleep 0.2
		expect_ok "$client" voice-stats >/dev/null
		opened=$(field "$last_result" framesOpened)
	done
}

# hears CLIENT...: every client opens voice frames, and in the half second after that all of them.
# The first frames of a device that takes a call over can come before its key. They name their key
# by its number in the session alone, and so they are tried with the key of the device before.
hears() {
	local client failed
	for client in "$@"; do
		opens_frames "$client" 5
		failed=$(field "$last_result" dropBadTag)
		opens_frames "$client" 25
		[[ $(field "$last_result" dropBadTag) == "$failed" ]] ||
			fail "$client gets frames that do not open"
		echo "    $client hears the other one"
	done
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
# takes_passphrase CLIENT: until it asks about a passphrase that was set on another computer of its
# account, and then until it has that one and the account's key nowhere else (#463).
takes_passphrase() {
	wait_status "$1" offered open
	expect_ok "$1" device-offered yes
	wait_status "$1" isLocked true
	[[ -z $(status_field "$1" offered) ]] || fail "client $1 still asks about the passphrase"
}

echo "==> [devices] building the client"
odin build client -out:"$client_bin"
server_bin=${HAYCHAT_SERVER_BIN:-}
if [[ -z "$server_bin" ]]; then
	echo "==> [devices] building the server (HAYCHAT_SERVER_BIN is not set)"
	server_bin="$work_dir/haychat-server"
	odin build server -out:"$server_bin"
fi

alice="dva-$run_tag"
bob="dvb-$run_tag"
carol="dvc-$run_tag"

echo "==> [devices] devices: three of alice's and two of bob's"
proof_psql "$main_db" -c "CREATE DATABASE $device_db" >/dev/null ||
	fail "could not create the database $device_db (the role needs CREATEDB)"
device_db_created=true
start_device_server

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

echo "==> [devices] secret: an encrypted room whose member log has every device"
start=$(lines a1)
proof_psql "$device_db" -v owner="$alice" -f deploy/sql/make-admin.sql >/dev/null ||
	fail "could not make alice an admin"
expect_event a1 '^\{"event":"account_updated",.*"isAdmin":true' "$start" \
	"a1 did not hear that alice is an admin" >/dev/null
start=$(lines a1)
expect_ok a1 room-create "both,admin-invite,encrypted,managers=none" "secret-$run_tag"
line=$(expect_event a1 "^\\{\"event\":\"room_created\",.*\"name\":\"secret-$run_tag\"" "$start" \
	"a1 got no room_created")
secret_id=$(field "$line" roomID)
log_at 1 a1 a2 a3
expect_ok a2 room-add "$secret_id" "$bob_id"
log_at 2 "${everyone[@]}"
declare -A secret=()
say a2 secret "secret one of $run_tag" a1 a3 b1 b2
secret[one]=$message_id
[[ $(chain_wraps "$message_id") == "$all_devices" ]] ||
	fail "a2's chain has wraps for $(chain_wraps "$message_id"), not for $all_devices"
say b2 secret "secret two of $run_tag" a1 a2 a3 b1
secret[two]=$message_id
[[ $(chain_wraps "$message_id") == "$all_devices" ]] ||
	fail "b2's chain has wraps for $(chain_wraps "$message_id"), not for $all_devices"
note_lines "${everyone[@]}"
expect_ok a3 msg-edit "$secret_id" "${secret[one]}" "secret one edited of $run_tag"
changed message_edited room "${secret[one]}" \
	"\"editStatus\":\"verified\",.*\"content\":\"secret one edited of $run_tag\"" "${everyone[@]}"
for name in "${everyone[@]}"; do
	synced "$name" 0
done

echo "==> [devices] call: a device is added while two others talk, and takes the call over"
declare -A at=([a2]=$(lines a2) [b2]=$(lines b2))
join_call a2
join_call b2
voice_key a2 accepted "$bob_id" 2 "${at[a2]}"
voice_key b2 accepted "$alice_id" 2 "${at[b2]}"
hears a2 b2
at=([a2]=$(lines a2) [b2]=$(lines b2))
add_device a1 a4
listed a4
forget_older_keys a4
log_at 3 "${everyone[@]}"
voice_key a2 accepted "$bob_id" 3 "${at[a2]}"
voice_key b2 accepted "$alice_id" 3 "${at[b2]}"
hears a2 b2
start_device a4 "$alice"
log_at 3 a4
say b1 secret "secret three of $run_tag" a1 a2 a3 a4 b2
secret[three]=$message_id
[[ $(chain_wraps "$message_id") == $(ids "${everyone[@]}" a4) ]] ||
	fail "b1's chain has wraps for $(chain_wraps "$message_id")"
start=$(lines a4)
history a4 secret
entry=$(shown "${secret[two]}")
[[ "$entry" == *'"content":""}' ]] || fail "a4 reads what bob wrote before it was added: $entry"
[[ "$entry" == *'"decryptError":"before_device"'* ]] ||
	fail "a4 waits for a key that never comes: $entry"
# Its sync asks for the keys too, so the edit may be there from the start.
pattern="^\\{\"event\":\"room_(history|opened)\",.*\"content\":\"secret one( edited)? of $run_tag\""
expect_event a4 "$pattern" "$start" "a4 did not get alice's older key from her other devices" \
	>/dev/null
synced a4 0
at=([a2]=$(lines a2) [b2]=$(lines b2) [a4]=$(lines a4))
join_call a4
expect_event a2 '^\{"event":"voice_left",.*"reason":"joined voice on another device"' "${at[a2]}" \
	"a2 is still in the call" >/dev/null
voice_key b2 accepted "$alice_id" 3 "${at[b2]}"
voice_key a4 accepted "$bob_id" 3 "${at[a4]}"
hears a4 b2

echo "==> [devices] stolen: what a device does is undone after it is removed"
start_device c1 "$carol"
carol_id=$(self_id c1)
expect_ok a4 user-keys "$carol_id"
expect_event a4 "^\\{\"event\":\"user_keys\",.*\"userID\":$carol_id,.*\"canEncrypt\":true," 0 \
	"a4 got no keys for carol" >/dev/null
expect_ok a4 room-add "$secret_id" "$carol_id"
log_at 4 "${everyone[@]}" a4 c1
[[ "$log_line" == *"added $carol"* ]] || fail "the log does not say who added carol: $log_line"
say b2 secret "secret four of $run_tag" "${everyone[@]}" a4 c1
sleep 1.1
at=([a4]=$(lines a4) [b2]=$(lines b2))
declare -A old_key=()
for name in a1 a2 a3 b1; do
	old_key[$name]=$(encryption_key "$name")
done
expect_ok a1 device-remove "${device_key[a4]}"
expect_event a4 '^\{"event":"session_ended",.*"kind":"device_refused",' "${at[a4]}" \
	"the removed device kept its session" >/dev/null
log_at 5 "${everyone[@]}" c1
for name in "${everyone[@]}" c1; do
	expect_ok "$name" room-log "$secret_id"
	owner=$alice
	[[ "$name" == a* ]] && owner=you
	expect_event "$name" "^\\{\"event\":\"room_log\",.*\"logVersion\":5,.*$(
	)$carol was added by a device that $owner ha(s|ve) removed since\\." 0 \
		"client $name does not say that a removed device added carol" >/dev/null
done
for name in a1 a2 a3; do
	[[ $(encryption_key "$name") != "${old_key[$name]}" ]] ||
		fail "$name still has the encryption key from before the removal"
done
[[ $(encryption_key b1) == "${old_key[b1]}" ]] || fail "b1 has a new key for alice's removal"
join_call a2
voice_key b2 accepted "$alice_id" 5 "${at[b2]}"
hears a2 b2
expect_ok a1 room-remove "$secret_id" "$carol_id"
log_at 6 "${everyone[@]}"
start=$(lines c1)
say b1 secret "secret five of $run_tag" a1 a2 a3 b2
say a2 secret "secret six of $run_tag" a1 a3 b1 b2
[[ $(chain_wraps "$message_id") == "$all_devices" ]] ||
	fail "a2's chain has wraps for $(chain_wraps "$message_id"), not for $all_devices"
hears a2 b2
expect_ok c1 history 1
! tail -n "+$((start + 1))" "$work_dir/c1.out" | grep -Eq "secret (five|six) of" ||
	fail "carol reads a room that she was removed from"
expect_ok a2 voice-leave
expect_ok b2 voice-leave
stop_client c1
kill "${client_pid[a4]}" 2>/dev/null || true
wait "${client_pid[a4]}" 2>/dev/null || true
unset "client_pid[a4]"

echo "==> [devices] later: a device reads what was sent to the one it was copied from"
stop_client a1
stop_client a2
add_device b1 b3
listed b3
log_at 7 a3 b1 b2
# While b3 reads the log for the first time, the last entry has another second in it. The server
# writes such an entry without a signature, so nothing in it is wrong.
other_second="UPDATE room_log_entries SET entry = set_byte(entry, 130, get_byte(entry, 130) # 1)
	WHERE room_id = $secret_id AND version = 7"
run_sql "$other_second"
start_device b3 "$bob"
log_at 7 b3
other_head=$(field "$log_line" headHash)
run_sql "$other_second"
log_at 7 b1
[[ "$other_head" != $(field "$log_line" headHash) ]] || fail "b3 has the same log as b1"
start=$(lines b3)
say b1 secret "secret seven of $run_tag" a3 b2
expect_event b3 "^\\{\"event\":\"room_log\",.*\"roomID\":$secret_id,\"status\":\"failed\",.*$(
)\"logError\":\"Fork\",\"warning\":\"This room's member list was changed on the server\"" "$start" \
	"b3 did not notice that its log is another one" >/dev/null
! tail -n "+$((start + 1))" "$work_dir/b3.out" | grep -q "secret seven of" ||
	fail "b3 shows a message in a room with another log"
history b3 dm
for number in three four; do
	entry=$(shown "${direct[$number]}")
	[[ "$entry" == *"\"content\":\"direct $number of $run_tag\"}" ]] ||
		fail "b3 should read direct message $number, which b1 could: $entry"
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
log_at 8 a1b a3 b1 b2
say b2 secret "secret eight of $run_tag" a1b a3 b1
[[ $(chain_wraps "$message_id") == "$all_devices" ]] ||
	fail "b2's chain has wraps for $(chain_wraps "$message_id"), not for $all_devices"
# a2 was away since before the device was added, and hears of it when it is gone already. Its mailbox
# says both, one after the other, and a page that came between the two would be shown without a mark.
all_said a1b
all_said a3
start_device a2b "$alice" a2
knows a2b "$bob_id" 2 1
history a2b dm
entry=$(shown "${direct[six]}")
[[ "$entry" == *'"device":"removed"'* &&
	"$entry" == *"\"content\":\"direct six of $run_tag\"}" ]] ||
	fail "a2 does not mark what the removed device sent: $entry"
[[ $(shown "${direct[eight]}") != *'"device":'* ]] || fail "a2 marks a message of an active device"
history a2b room
# The room is not encrypted, so no client keeps what it read there. It is marked all the same.
entry=$(shown "${room[four]}")
[[ "$entry" == *'"device":"removed"'* &&
	"$entry" == *"\"content\":\"room four of $run_tag\"}" ]] ||
	fail "a2 does not mark what the removed device sent to the room: $entry"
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
nine="direct nine of $run_tag"
expect_ok a1b dm "$bob_id" "$nine"
[[ "$last_result" == *'"queued":true'* ]] ||
	fail "alice's client sealed a message for a contact without a usable key: $last_result"
start=$(lines a3)
sleep 1
! tail -n "+$((start + 1))" "$work_dir/a3.out" | grep -q "$nine" ||
	fail "alice's message went out before bob had a new key"
start_device b1b "$bob" b1
for name in a1b a3 b1b; do
	pattern="^\\{\"event\":\"direct_(message|opened)\",.*\"protection\":\"encrypted\",$(
	)\"content\":\"$nine\"\\}$"
	line=$(expect_event "$name" "$pattern" 0 "$name does not read \"$nine\"")
done
message_id=$(field "$line" id)
[[ $(wraps "$message_id") == $(ids a1 a2 a3 b1) ]] ||
	fail "direct message nine has wraps for $(wraps "$message_id")"

for name in a1b a3 b1b; do
	stop_client "$name"
done

# status_field CLIENT NAME: a field of its device-status.
status_field() {
	expect_ok "$1" device-status >&2
	field "$last_result" "$2"
}

# wait_status CLIENT NAME VALUE: until its device-status says so.
wait_status() {
	local deadline=$((SECONDS + command_timeout_secs)) found=""
	while ((SECONDS < deadline)); do
		found=$(status_field "$1" "$2" 2>/dev/null)
		[[ "$found" == "$3" ]] && return 0
		sleep 0.2
	done
	fail "client $1's $2 is $found, expected $3"
}

# refused CLIENT COMMAND ARGS... TEXT: the command is refused with TEXT in the reason.
refused() {
	local client=$1 text=${*: -1} result
	result=$(client_command "$client" "${@:2:$#-2}") || fail "client $client: no answer to $2"
	[[ "$result" == '{"ok":false,'*"$text"* ]] || fail "client $client did $2: $result"
	echo "    $client refuses $2: $text"
}

# reads CLIENT TEXT...: the newest page of its direct messages has them all, opened.
reads() {
	local client=$1 text
	shift
	history "$client" dm
	for text in "$@"; do
		grep -Eq "\"protection\":\"encrypted\",\"content\":\"$text\"" <<<"$last_page" ||
			fail "$client does not read \"$text\": $last_page"
	done
}

echo "==> [devices] copied: a copy of a profile becomes a device of its own by itself"
erin="dve-$run_tag"
frank="dvf-$run_tag"
start_device e1 "$erin"
start_device f1 "$frank"
erin_id=$(self_id e1)
frank_id=$(self_id f1)
expect_ok e1 user-keys "$frank_id"
expect_ok f1 user-keys "$erin_id"
say f1 dm "before the copy $run_tag" e1
stop_client e1
copy_profile e1 e2
copy_profile e1 late
start_device e1b "$erin" e1
start_device e2 "$erin"
wait_status e2 isAccountKey false
[[ $(status_field e1b isAccountKey) == true ]] || fail "the first computer has another key"
[[ $(status_field e1b olderKeys) == 0 ]] || fail "the first computer has another encryption key"
[[ $(status_field e2 olderKeys) == 1 ]] || fail "the copy did not keep the key that it had"
for name in e1b e2 f1; do
	knows "$name" "$erin_id" 2 0
done
say f1 dm "after the copy $run_tag" e1b e2
say e2 dm "from the copy $run_tag" e1b f1
reads e2 "before the copy $run_tag" "after the copy $run_tag" "from the copy $run_tag"

echo "==> [devices] carried: key backups become devices, one of them in another's place"
passphrase="correct horse battery $run_tag"
old_key[e1b]=$(encryption_key e1b)
key_command e1b key-export "$work_dir/erin1.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "e1's export failed"
wait_status e1b isLocked true
[[ $(encryption_key e1b) == "${old_key[e1b]}" ]] || fail "the passphrase gave e1 new encryption keys"
for name in e1b e2 f1; do
	knows "$name" "$erin_id" 2 1
done
start_offline_client e3 e3
key_command e3 key-import "$work_dir/erin1.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "the import of e1's backup failed"
expect_connected e3
expect_ok e3 wait room_list 8000
for name in e1b e2 e3 f1; do
	knows "$name" "$erin_id" 3 1
done
[[ $(status_field e3 isAccountKey) == false ]] || fail "the restored profile has e1's key"
takes_passphrase e2
say f1 dm "with the backup $run_tag" e1b e2 e3
say e3 dm "from the backup $run_tag" e1b e2 f1
reads e3 "before the copy $run_tag" "after the copy $run_tag" "from the copy $run_tag"
key_command e2 key-export "$work_dir/erin2.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "e2's export failed"
stop_client e2
say f1 dm "to the gone one $run_tag" e1b e3
old_key[e1b]=$(encryption_key e1b)
old_key[e3]=$(encryption_key e3)
# A device list has whole seconds, and a message from the second of the removal counts as later.
sleep 1.1
start_offline_client e4 e4
key_command e4 key-import-gone "$work_dir/erin2.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "the import of e2's backup failed"
expect_connected e4
expect_ok e4 wait room_list 8000
for name in e1b e3 e4 f1; do
	knows "$name" "$erin_id" 3 2
done
reads e4 "before the copy $run_tag" "from the copy $run_tag" "to the gone one $run_tag"
[[ "$last_page" != *'"device":'* ]] || fail "e4 marks what the gone one sent: $last_page"
for name in e1b e3; do
	[[ $(encryption_key "$name") != "${old_key[$name]}" ]] ||
		fail "$name still has the encryption key from before the removal"
done
say f1 dm "after the removal $run_tag" e1b e3 e4
start_client e2b "$erin" e2
refused_as_removed e2b 0
wait "${client_pid[e2b]}" 2>/dev/null || true
unset "client_pid[e2b]"

echo "==> [devices] late: old copies start only now"
start_device e5 "$erin" late
wait_status e5 isAccountKey false
takes_passphrase e5
for name in e1b e3 e4 e5 f1; do
	knows "$name" "$erin_id" 4 2
done
say f1 dm "with the late one $run_tag" e1b e3 e4 e5
reads e5 "before the copy $run_tag" "to the gone one $run_tag" "with the late one $run_tag"
entry=$(grep -oE "\\{\"id\":[0-9]+,[^{}]*\\}" <<<"$last_page" | tail -n 2 | head -n 1)
[[ "$entry" == *'"decryptError":"NoWrapForRecipient",'* ]] ||
	fail "e5 should not read what was sent after e1 got another key: $entry"
stop_client e5
copy_profile late late2
start_device e5b "$erin" late
[[ $(status_field e5b copyQuestion) == false ]] || fail "e5 asks for no reason"
start_device e6 "$erin" late2
wait_status e6 copyQuestion true
say f1 dm "while it asks $run_tag" e1b e3 e4 e5b e6
refused e6 device-copy yes "passphrase"
secret_command e6 device-passphrase "$passphrase"
expect_ok e6 device-copy yes
wait_status e6 copyQuestion false
for name in e1b e3 e4 e5b e6 f1; do
	knows "$name" "$erin_id" 5 2
done
expect_ok e6 wait room_list 8000
say f1 dm "with five $run_tag" e1b e3 e4 e5b e6
stop_client e6
copy_profile late2 late3
start_device e6b "$erin" late2
start_device e7 "$erin" late3
wait_status e7 copyQuestion true
result=$(client_command e7 device-copy yes) || fail "no answer to device-copy"
[[ "$result" == *"Your account is already on five computers."* ]] ||
	fail "a sixth device was not refused by name: $result"
[[ $(status_field e7 choosing) == true ]] || fail "e7 does not ask which one to replace"
replaced_key=$(status_field e5b key)
secret_command e7 device-passphrase "$passphrase"
expect_ok e7 device-become "$replaced_key"
wait_status e7 choosing false
for name in e1b e7 f1; do
	knows "$name" "$erin_id" 5 3
done
expect_event e5b '^\{"event":"session_ended",.*"kind":"device_refused",' 0 \
	"the replaced device kept its session" >/dev/null

for name in e1b e3 e4 e5b e6b e7 f1; do
	stop_client "$name"
done

# told CLIENT USER PATTERN WHAT: until what CLIENT's own other computers said of USER matches.
# Nothing is asked of the server.
told() {
	local client=$1 user=$2 pattern=$3 what=$4 result=""
	local deadline=$((SECONDS + command_timeout_secs))
	while ((SECONDS < deadline)); do
		result=$(client_command "$client" device-told "$user") || fail "client $client: no answer"
		if [[ "$result" =~ $pattern ]]; then
			echo "    $client< $result" >&2
			return 0
		fi
		sleep 0.2
	done
	fail "$what: $result"
}

# named CLIENT KEY NAME: until CLIENT calls the device with that key so.
named() {
	local result="" deadline=$((SECONDS + command_timeout_secs))
	while ((SECONDS < deadline)); do
		result=$(client_command "$1" device-list) || fail "client $1: no list"
		[[ "$result" == *"\"key\":\"$2\",\"name\":\"$3\""* ]] && return 0
		sleep 0.2
	done
	fail "client $1 does not know the name $3: $result"
}

echo "==> [devices] told: what one computer knows the others hear of"
gina="dvg-$run_tag"
hugo="dvh-$run_tag"
start_device g1 "$gina"
start_device h1 "$hugo"
gina_id=$(self_id g1)
hugo_id=$(self_id h1)
expect_ok g1 user-keys "$hugo_id"
expect_ok h1 user-keys "$gina_id"
waiting="SELECT count(DISTINCT w.device_id) FROM own_device_message_wraps w
	JOIN user_devices d ON d.id = w.device_id WHERE d.user_id = $gina_id"
expect_ok g1 verify "$hugo_id"
hugo_key=$(field "$last_result" identityPublicKey)
# The accounts above have several, and theirs may still wait for a computer that is off.
[[ $(run_sql "SELECT count(*) FROM own_device_messages m
	JOIN user_devices d ON d.id = m.sender_device_id
	WHERE (SELECT count(*) FROM user_devices o WHERE o.user_id = d.user_id) = 1") == 0 ]] ||
	fail "accounts with one computer sent messages to themselves"
device_key[g1]=$(status_field g1 key)
add_device g1 g2
listed g2
start_device g2 "$gina"
pattern="\"verified\":true,\"verifiedHere\":false,\"told\":\\[\{\"device\":\"${device_key[g1]}\""
told g2 "$hugo_id" "$pattern" "g2 does not have the mark that g1 made"
start=$(lines g2)
expect_ok g2 user-keys "$hugo_id"
line=$(expect_event g2 "^\\{\"event\":\"user_keys\",.*\"userID\":$hugo_id," "$start" \
	"g2 did not fetch hugo's keys")
[[ "$line" == *'"keyState":"verified",'*"\"identityPublicKey\":\"$hugo_key\""* ]] ||
	fail "g2 has another key of hugo's than the server: $line"
expect_ok g1 device-name "${device_key[g1]}" "Under the desk $run_tag"
expect_ok g2 device-name "${device_key[g2]}" "Work laptop $run_tag"
named g2 "${device_key[g1]}" "Under the desk $run_tag"
named g1 "${device_key[g2]}" "Work laptop $run_tag"
all_said g1
all_said g2
wait_for_sql 0 "computers with messages that they did not confirm" "$waiting"

# g3 is on the list and was never started: everything waits for it.
add_device g1 g3
listed g3
stop_client g2
start_client g3 "$gina"
expect_connected g3
expect_ok g3 wait room_list 8000
told g3 "$hugo_id" '"verified":true' "g3 does not have the mark"
all_said g3
stop_client g3
expect_ok g1 device-name "${device_key[g1]}" "On the desk $run_tag"
stop_client g1
start_device g1b "$gina" g1
all_said g1b
wait_for_sql 2 "computers that something waits for" "$waiting"
[[ $(run_sql "SELECT count(*) FROM own_device_messages m
	WHERE position('desk'::bytea IN m.envelope) > 0
		OR position('\\x$hugo_key'::bytea IN m.envelope) > 0") == 0 ]] ||
	fail "the server can read what the computers tell each other"
stop_client g1b
stop_device_server
start_device_server
start_device g3b "$gina" g3
named g3b "${device_key[g1]}" "On the desk $run_tag"
wait_for_sql 1 "computers that something waits for, without g3" "$waiting"
start_device g2b "$gina" g2
named g2b "${device_key[g1]}" "On the desk $run_tag"
wait_for_sql 0 "computers that something waits for, without g2 too" "$waiting"
stop_client g3b

echo "==> [devices] hidden: the user's other computer knows what the server hides"
start_device g1c "$gina" g1
add_device h1 h2
listed h2
start_device h2 "$hugo"
for name in g1c g2b; do
	expect_ok "$name" user-keys "$hugo_id"
	knows "$name" "$hugo_id" 2 0
done
key_command g1c key-export "$work_dir/gina.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "g1's export failed"
wait_status g1c isLocked true
takes_passphrase g2b
stop_client g1c
run_sql "DROP TABLE IF EXISTS proof_lists, proof_devices, proof_keys;
	CREATE TABLE proof_lists AS SELECT * FROM user_device_lists WHERE user_id = $hugo_id;
	CREATE TABLE proof_devices AS SELECT * FROM user_devices WHERE user_id = $hugo_id;
	CREATE TABLE proof_keys AS SELECT $key_columns FROM user_encryption_keys
		WHERE user_id = $hugo_id"
sleep 1.1
expect_ok h1 device-remove "${device_key[h2]}"
knows g2b "$hugo_id" 1 1
all_said g2b
for name in h1 h2 g2b; do
	stop_client "$name"
done
stop_device_server
run_sql "BEGIN;
	DELETE FROM user_device_lists WHERE user_id = $hugo_id;
	INSERT INTO user_device_lists SELECT * FROM proof_lists;
	UPDATE user_devices d SET added_at = p.added_at, removed_at = p.removed_at
		FROM proof_devices p WHERE p.id = d.id;
	DELETE FROM user_encryption_keys WHERE user_id = $hugo_id;
	INSERT INTO user_encryption_keys ($key_columns) SELECT $key_columns FROM proof_keys;
	COMMIT"
start_device_server
start_device g2c "$gina" g2
start_offline_client g4 g4
key_command g4 key-import "$work_dir/gina.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "the import of g1's backup failed"
expect_connected g4
# g2c has told the server of the removal, so that has no key of hugo's any more. Until it has answered
# g4's question about him, g4 knows only that, refuses to write, and the user would try again.
deadline=$((SECONDS + command_timeout_secs))
while :; do
	result=$(client_command g4 dm "$hugo_id" "after the restore $run_tag") ||
		fail "client g4: no answer"
	echo "    g4< $result"
	[[ "$result" == '{"ok":true,'* ]] && break
	[[ "$result" == *'"error":"The server is not providing '* ]] && ((SECONDS < deadline)) ||
		fail "g4 cannot write to hugo after the restore: $result"
	sleep 0.1
done
knows g4 "$hugo_id" 1 1
wait_awaited() {
	local result="" deadline=$((SECONDS + command_timeout_secs))
	while ((SECONDS < deadline)); do
		result=$(client_command "$1" own-messages) || fail "client $1: no answer"
		[[ "$result" == *'"awaited":false,'* ]] && return 0
		sleep 0.2
	done
	fail "client $1 still waits for the others: $result"
}
wait_awaited g4
[[ "$(client_command g4 own-messages)" == *"\"whole\":[\"${device_key[g2]}\""* ]] ||
	fail "g4 did not hear everything from g2"
# hugo's remaining keys on the server are from before the removal, so the message waits until he
# signs in and makes new ones.
start_device h1b "$hugo" h1
pattern="^\\{\"event\":\"direct_(message|opened)\",.*\"protection\":\"encrypted\",$(
)\"content\":\"after the restore $run_tag\"\\}$"
line=$(expect_event h1b "$pattern" 0 "hugo does not read what g4 wrote")
message_id=$(field "$line" id)
device_key[h1]=$(status_field h1b key)
[[ $(wraps "$message_id") != *"$(device_id h2)"* ]] ||
	fail "g4 sealed its message for the computer that hugo removed"

for name in g2c g4 h1b; do
	stop_client "$name"
done


# account_key_of PROFILE: the account key that its config.json has in the clear. The profile has no
# older encryption keys, whose entries have the same name.
account_key_of() {
	tr -d '\n' <"$work_dir/profile-$1/haychat/config.json" |
		sed -nE 's/.*"private_key":[[:space:]]*"([0-9a-f]{64})".*/\1/p'
}

# with_account_key PROFILE: its config.json has the account key that is in account_key.
with_account_key() {
	grep -qF -- "$account_key" "$work_dir/profile-$1/haychat/config.json" ||
		fail "profile $1 does not have the account key in the clear"
}

# without_account_key PROFILE: no file there has the account key in it that is in account_key.
without_account_key() {
	local found
	if found=$(grep -rliF -- "$account_key" "$work_dir/profile-$1"); then
		fail "the account key is still in $found"
	fi
	[[ $(stat -c %a "$work_dir/profile-$1/haychat/account.dat") == 600 ]] ||
		fail "profile $1 has no account.dat that only its user can read"
}

echo "==> [devices] locked: a passphrase for the account's key"
ida="dvi-$run_tag"
june="dvj-$run_tag"
passphrase="five plain words $run_tag"
second_passphrase="another long one $run_tag"
start_device i1 "$ida"
start_device j1 "$june"
ida_id=$(self_id i1)
june_id=$(self_id j1)
expect_ok i1 user-keys "$june_id"
expect_ok j1 user-keys "$ida_id"
say j1 dm "before the passphrase $run_tag" i1
stop_client i1
copy_profile i1 i2
copy_profile i1 iold
start_device i1b "$ida" i1
start_device i2 "$ida"
wait_status i2 isAccountKey false
for name in i1b i2 j1; do
	knows "$name" "$ida_id" 2 0
done
account_key=$(account_key_of i1)
[[ ${#account_key} -eq 64 ]] || fail "ida's profile has no account key"
for name in i1b i2; do
	old_key[$name]=$(encryption_key "$name")
done
protect_account i1b "$passphrase"
[[ $(status_field i1b isAccountKey) == false ]] || fail "i1 still signs with the account key"
without_account_key i1
for name in i1b i2 j1; do
	knows "$name" "$ida_id" 2 1
done
for name in i1b i2; do
	[[ $(encryption_key "$name") == "${old_key[$name]}" ]] ||
		fail "the passphrase gave $name new encryption keys"
done
say j1 dm "with the passphrase $run_tag" i1b i2
say i1b dm "from the locked one $run_tag" i2 j1

second_key=$(status_field i2 key)
refused i1b device-remove "$second_key" "passphrase"
secret_command i1b device-passphrase "not the passphrase"
refused i1b device-remove "$second_key" "not your account's passphrase"
knows i1b "$ida_id" 2 1
# A device list has whole seconds, and a message from the second of the removal counts as later.
sleep 1.1
secret_command i1b device-passphrase "$passphrase"
expect_ok i1b device-remove "$second_key"
expect_event i2 '^\{"event":"session_ended",.*"kind":"device_refused",' 0 \
	"the removed computer kept its session" >/dev/null
stop_client i2
for name in i1b j1; do
	knows "$name" "$ida_id" 1 2
done
[[ $(encryption_key i1b) != "${old_key[i1b]}" ]] || fail "i1 has the encryption key from before"
without_account_key i1

start_device i3 "$ida" iold
wait_status i3 isAccountKey false
for name in i1b i3 j1; do
	knows "$name" "$ida_id" 2 2
done
say j1 dm "with the old copy $run_tag" i1b i3
reads i3 "before the passphrase $run_tag" "with the old copy $run_tag"

stop_client i1b
start_device i1c "$ida" i1
[[ $(status_field i1c isLocked) == true ]] || fail "i1 forgot the passphrase"
[[ $(status_field i1c copyQuestion) == false ]] || fail "i1 takes itself for a copy"
secret_command i1c device-passphrase "$passphrase"
secret_command i1c device-lock "$second_passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "i1 set no other passphrase"
third_key=$(status_field i3 key)
secret_command i1c device-passphrase "$passphrase"
refused i1c device-remove "$third_key" "not your account's passphrase"
sleep 1.1
secret_command i1c device-passphrase "$second_passphrase"
expect_ok i1c device-remove "$third_key"
for name in i1c j1; do
	knows "$name" "$ida_id" 1 3
done
say j1 dm "with another passphrase $run_tag" i1c
without_account_key i1
# not_printed TEXT...: no client and not the server has printed any of them.
not_printed() {
	local text
	for text in "$@"; do
		if grep -rqF -- "$text" "$work_dir"/*.out "$work_dir"/*.err "$work_dir/device-server.log"; then
			fail "a passphrase or the account key was printed"
		fi
	done
}
not_printed "$passphrase" "$second_passphrase" "$account_key"

stop_client i3
stop_client i1c
stop_client j1

# locked_key PROFILE: the locked account key in its account.dat, in hex.
locked_key() {
	od -An -v -tx1 -j 44 -N 176 "$work_dir/profile-$1/haychat/account.dat" | tr -d ' \n'
}

# has_bytes PROFILE HEX: whether a file there has these bytes in it.
has_bytes() {
	local file bytes
	bytes=$(sed 's/../ &/g' <<<"$2")
	while IFS= read -r -d '' file; do
		if od -An -v -tx1 "$file" | tr -d '\n' | grep -F -- "$bytes" >/dev/null; then
			echo "$file"
			return 0
		fi
	done < <(find "$work_dir/profile-$1" -type f -print0)
	return 1
}

echo "==> [devices] sent: a passphrase reaches the account's other computers"
kate="dvk-$run_tag"
leon="dvl-$run_tag"
passphrases=("the first one $run_tag" "the second one $run_tag" "the third one $run_tag")
start_device k1 "$kate"
start_device l1 "$leon"
kate_id=$(self_id k1)
leon_id=$(self_id l1)
expect_ok k1 user-keys "$leon_id"
expect_ok l1 user-keys "$kate_id"
expect_ok k1 verify "$leon_id"
account_key=$(account_key_of k1)
[[ ${#account_key} -eq 64 ]] || fail "kate's profile has no account key"
device_key[k1]=$(status_field k1 key)
expect_ok k1 device-name "${device_key[k1]}" "Under the desk $run_tag"
for name in k2 k3; do
	add_device k1 "$name"
	listed "$name"
	start_device "$name" "$kate"
	with_account_key "$name"
done
for name in k2 k3; do
	told "$name" "$leon_id" '"verified":true' "$name does not have the mark that k1 made"
	named "$name" "${device_key[k1]}" "Under the desk $run_tag"
done
for name in k1 k2 k3; do
	all_said "$name"
done
stop_client k3

protect_account k1 "${passphrases[0]}"
wait_status k2 offered open
with_account_key k2
takes_passphrase k2
device_key[k1]=$(status_field k1 key)
first_locked=$(locked_key k1)
[[ $(locked_key k2) == "$first_locked" ]] || fail "k2 has another locked key than k1"
pattern="\"verified\":true,\"verifiedHere\":false,\"told\":\\[\{\"device\":\"${device_key[k1]}\""
told k2 "$leon_id" "$pattern" "the mark is not k1's any more"
named k2 "${device_key[k1]}" "Under the desk $run_tag"
secret_command k2 device-passphrase "${passphrases[0]}"
secret_command k2 device-lock "${passphrases[1]}"
[[ "$last_result" == '{"ok":true,'* ]] || fail "k2 set no other passphrase"
last_locked=$(locked_key k2)
wait_status k1 offered open
[[ $(locked_key k1) == "$first_locked" ]] || fail "k1 did not keep the first passphrase"
takes_passphrase k1
[[ $(status_field k1 lockedAt) == "$(status_field k2 lockedAt)" ]] ||
	fail "k1 took another passphrase than k2 has"
[[ $(locked_key k1) == "$last_locked" && "$last_locked" != "$first_locked" ]] ||
	fail "k1 does not have the second passphrase"
for name in k1 k2; do
	without_account_key "$name"
	! file=$(has_bytes "$name" "$first_locked") || fail "the old locked key is still in $file"
	all_said "$name"
done

# k3 was off all the time.
with_account_key k3
[[ $(run_sql "SELECT count(*) > 0 FROM own_device_message_wraps w
	JOIN user_devices d ON d.id = w.device_id
	WHERE d.device_key = '\\x${device_key[k3]}'") == t ]] || fail "nothing waits for k3"
[[ $(run_sql "SELECT count(*) FROM own_device_messages m
	WHERE position('\\x$last_locked'::bytea IN m.envelope) > 0
		OR position('\\x$first_locked'::bytea IN m.envelope) > 0") == 0 ]] ||
	fail "the server can read the locked key"
start_device k3b "$kate" k3
takes_passphrase k3b
[[ $(locked_key k3) == "$last_locked" ]] || fail "k3 has another locked key than k2"
without_account_key k3
! file=$(has_bytes k3 "$first_locked") || fail "k3 has the first locked key too, in $file"
told k3b "$leon_id" "\"device\":\"${device_key[k1]}\"" "the mark is not k1's any more on k3"
say l1 dm "for all three $run_tag" k1 k2 k3b
say k3b dm "from the third $run_tag" k1 k2 l1

secret_command k3b device-passphrase "${passphrases[0]}"
refused k3b device-remove "${device_key[k2]}" "not your account's passphrase"
sleep 1.1
secret_command k3b device-passphrase "${passphrases[1]}"
expect_ok k3b device-remove "${device_key[k2]}"
expect_event k2 '^\{"event":"session_ended",.*"kind":"device_refused",' 0 \
	"the removed computer kept its session" >/dev/null
for name in k1 k3b l1; do
	knows "$name" "$kate_id" 2 2
done
secret_command k1 device-passphrase "${passphrases[1]}"
secret_command k1 device-lock "${passphrases[2]}"
[[ "$last_result" == '{"ok":true,'* ]] || fail "k1 set no third passphrase"
takes_passphrase k3b
[[ $(status_field k3b lockedAt) == "$(status_field k1 lockedAt)" ]] ||
	fail "k3 took another passphrase than k1 has"
for name in k1 k3b; do
	all_said "$name"
done
[[ $(run_sql "SELECT count(*) FROM own_device_message_wraps w
	JOIN user_devices d ON d.id = w.device_id
	WHERE d.device_key = '\\x${device_key[k2]}'") == 0 ]] || fail "something waits for the removed k2"
[[ $(locked_key k2) == "$last_locked" ]] || fail "the removed k2 got the third passphrase"
say l1 dm "with the third passphrase $run_tag" k1 k3b
for name in k1 k2 k3b l1; do
	stop_client "$name"
done
for name in k1 k2 k3; do
	without_account_key "$name"
done
for name in k1 k3; do
	! file=$(has_bytes "$name" "$last_locked") || fail "the second locked key is still in $file"
done
not_printed "${passphrases[@]}" "$account_key"

# lost_list CLIENT PATTERN WHAT: until device-lost-list matches. Its answer is in last_result.
lost_list() {
	local deadline=$((SECONDS + command_timeout_secs))
	while ((SECONDS < deadline)); do
		last_result=$(client_command "$1" device-lost-list) || fail "client $1: no answer"
		if [[ "$last_result" =~ $2 ]]; then
			echo "    $1< $last_result" >&2
			return 0
		fi
		sleep 0.2
	done
	fail "$3: $last_result"
}

# make_admin_here CLIENT NICKNAME: on the database of this proof's own server.
make_admin_here() {
	local start
	start=$(lines "$1")
	proof_psql "$device_db" -v owner="$2" -f deploy/sql/make-admin.sql >/dev/null ||
		fail "could not make $2 an admin"
	expect_event "$1" '^\{"event":"account_updated",.*"isAdmin":true' "$start" \
		"$1 did not hear that $2 is an admin" >/dev/null
}

# room_of CLIENT ACCESS NAME: CLIENT makes an encrypted room, which secret_id is from now on.
room_of() {
	local start line
	start=$(lines "$1")
	expect_ok "$1" room-create "both,$2,encrypted,managers=none" "$3"
	line=$(expect_event "$1" "^\\{\"event\":\"room_created\",.*\"name\":\"$3\"" "$start" \
		"$1 got no room_created")
	secret_id=$(field "$line" roomID)
	log_at 1 "$1"
}

# lets_in CLIENT NAME: CLIENT adds the account of the client NAME to the room.
lets_in() {
	local id start
	id=$(self_id "$2") start=$(lines "$1")
	expect_ok "$1" user-keys "$id"
	expect_event "$1" "^\\{\"event\":\"user_keys\",.*\"userID\":$id,.*\"canEncrypt\":true," "$start" \
		"$1 got no keys for $2" >/dev/null
	expect_ok "$1" room-add "$secret_id" "$id"
}

# sent_by CLIENT: how many messages of its account the room has.
sent_by() {
	run_sql "SELECT count(*) FROM chat_messages
		WHERE room_id = $secret_id AND sender_user_id = $(self_id "$1")"
}

echo "==> [devices] lost: what a stolen computer did is asked about and undone"
mona="dvm-$run_tag"
omar="dvo-$run_tag"
nora="dvn-$run_tag"
start_device m1 "$mona"
start_device o1 "$omar"
start_device n1 "$nora"
mona_id=$(self_id m1)
omar_id=$(self_id o1)
nora_id=$(self_id n1)
for name in m1 o1; do
	device_key[$name]=$(status_field "$name" key)
done
for name in m2 m3; do
	add_device m1 "$name"
	listed "$name"
	start_device "$name" "$mona"
done
expect_ok m1 device-name "${device_key[m3]}" "Desk $run_tag"
make_admin_here m1 "$mona"
room_of m1 admin-invite "lost-$run_tag"
lets_in m1 o1
log_at 2 m1 m2 m3 o1
say m2 secret "lost one of $run_tag" m1 m3 o1
# The thief: a reader who gets the manager's role, a rule, a false mark and a false name.
lets_in m2 n1
log_at 3 m1 m2 m3 o1 n1
expect_ok m2 room-manager "$secret_id" "$nora_id" on
log_at 4 m1 m2 m3 o1 n1
expect_ok m2 room-access "$secret_id" member-invite
log_at 5 m1 m2 m3 o1 n1
expect_ok m2 verify "$nora_id"
expect_ok m2 device-name "${device_key[m3]}" "Not yours $run_tag"
all_said m2
for name in m1 m3; do
	told "$name" "$nora_id" '"verified":true' "$name does not have the mark that m2 made"
done
named m3 "${device_key[m3]}" "Not yours $run_tag"
say o1 secret "lost two of $run_tag" m1 m2 m3 n1
at=([m2]=$(lines m2) [o1]=$(lines o1))
join_call m2
join_call o1
voice_key m2 accepted "$omar_id" 5 "${at[m2]}"
voice_key o1 accepted "$mona_id" 5 "${at[o1]}"
hears m2 o1
# From here on the server keeps to itself that the computer is off the list: it says of every new
# list that this room's member log has it already.
run_sql "CREATE FUNCTION proof_hide_list() RETURNS trigger LANGUAGE plpgsql AS \$\$ BEGIN
		INSERT INTO room_log_lists (room_id, list_hash, version) VALUES ($secret_id, NEW.list_hash, 5)
			ON CONFLICT DO NOTHING;
		RETURN NULL;
	END \$\$;
	CREATE TRIGGER proof_hide_list AFTER INSERT ON user_device_lists
		FOR EACH ROW EXECUTE FUNCTION proof_hide_list()"
sleep 1.1
at=([m2]=$(lines m2) [o1]=$(lines o1))
stolen=$(ids m2)
expect_ok m1 device-lost "${device_key[m2]}"
expect_event m2 '^\{"event":"session_ended",.*"kind":"device_refused",' "${at[m2]}" \
	"the stolen computer kept its session" >/dev/null
for name in m1 m3; do
	knows "$name" "$mona_id" 2 1
	pattern="\"lost\":\\[\\{\"key\":\"${device_key[m2]}\",\"since\":0\\}\\],"
	pattern+="\"questions\":\\[\\{\"roomID\":$secret_id,\"userID\":$nora_id,.*"
	pattern+="\"deeds\":\\[\"LetIn\",\"MadeManager\"\\],\"status\":\"Open\",.*"
	pattern+="\"userID\":0,.*\"deeds\":\\[\"SetAccess\"\\],\"status\":\"Open\",.*"
	pattern+="\"takenBack\":\\[\\{\"userID\":$nora_id,\"device\":\"${device_key[m2]}\",\"mark\":true,"
	lost_list "$name" "$pattern" "$name does not ask what m2 did"
	told "$name" "$nora_id" '"verified":false' "$name still has the mark that m2 made"
	named "$name" "${device_key[m3]}" "Desk $run_tag"
	[[ $(status_field "$name" notice) == Lost ]] || fail "$name does not say that there is a question"
done
# Neither writes anything there before that is answered and undone.
count=$(sent_by m1)
expect_ok m1 send "$secret_id" "held one of $run_tag"
expect_ok m3 send "$secret_id" "held two of $run_tag"
sleep 2
[[ $(sent_by m1) == "$count" ]] || fail "mona's computers write while nora reads"
start_nora=$(lines n1)
expect_ok m1 device-undo "$secret_id" "$nora_id" undo
expect_ok m1 device-undo "$secret_id" 0 undo
for name in m1 m3; do
	lost_list "$name" '"questions":\[\],"rooms":\[\]' "$name still asks something"
done
log_at 8 m1 m3 o1
[[ "$log_line" == *'"access":3,'* ]] || fail "members can still invite: $log_line"
for text in "$mona removed $nora as a manager" "$mona removed $nora\""; do
	[[ "$log_line" == *"$text"* ]] || fail "the log does not say: $text"
done
# The log does not say yet that the computer is off the list, so nobody gets a key from mona.
sleep 1
[[ $(run_sql "SELECT count(*) FROM room_key_envelopes
	WHERE room_id = $secret_id AND sender_user_id = $mona_id AND epoch >= 5") == 0 &&
	$(sent_by m1) == "$count" ]] || fail "mona's computers write while the log hides the removal"
# The server says it after all.
start=$(lines o1)
run_sql "DROP TRIGGER proof_hide_list ON user_device_lists; DROP FUNCTION proof_hide_list();
	DELETE FROM room_log_lists WHERE room_id = $secret_id AND version = 5 AND list IS NULL"
stop_device_server
start_device_server
log_at 9 m1 m3 o1
for text in "held one" "held two"; do
	expect_event o1 "\"content\":\"$text of $run_tag\"\\}$" "$start" "o1 does not read what waited" >/dev/null
done
say m1 secret "lost three of $run_tag" m3 o1
[[ $(chain_wraps "$message_id") == $(ids m1 m3 o1) ]] ||
	fail "m1's chain has wraps for $(chain_wraps "$message_id")"
say m3 secret "lost four of $run_tag" m1 o1
say o1 secret "lost five of $run_tag" m1 m3
[[ $(chain_wraps "$message_id") == $(ids m1 m3 o1) ]] ||
	fail "o1's chain has wraps for $(chain_wraps "$message_id")"
at=([m1]=$(lines m1) [o1]=$(lines o1))
join_call o1
join_call m1
voice_key m1 accepted "$omar_id" 9 "${at[m1]}"
voice_key o1 accepted "$mona_id" 9 "${at[o1]}"
hears m1 o1
[[ $(run_sql "SELECT count(*) FROM own_device_message_wraps WHERE device_id = $stolen") == 0 ]] ||
	fail "something waits for the stolen computer"
! tail -n "+$((start_nora + 1))" "$work_dir/n1.out" | grep -Eq '(held (one|two)|lost (three|four|five)) of' ||
	fail "nora reads a room that she was removed from"
kill "${client_pid[m2]}" 2>/dev/null || true
wait "${client_pid[m2]}" 2>/dev/null || true
unset "client_pid[m2]"
start_client m2b "$mona" m2
refused_as_removed m2b 0
for name in m1 o1; do
	expect_ok "$name" voice-leave
done

echo "==> [devices] helped: the server takes out whom a member's stolen computer let in"
piet="dvp-$run_tag"
quinn="dvq-$run_tag"
start_device p1 "$piet"
start_device q1 "$quinn"
piet_id=$(self_id p1)
quinn_id=$(self_id q1)
add_device o1 o2
listed o2
start_device o2 "$omar"
room_of m1 member-invite "helped-$run_tag"
lets_in m1 o1
log_at 2 m1 o1 o2
lets_in o2 p1
log_at 3 m1 o1 o2
lets_in o2 q1
log_at 4 m1 o1 o2 p1 q1
stop_client o2
# The server received the one five days ago, and the other a hundred.
run_sql "UPDATE room_log_entries SET created_at = now() - interval '5 days'
	WHERE room_id = $secret_id AND version = 3;
	UPDATE room_log_entries SET created_at = now() - interval '100 days'
	WHERE room_id = $secret_id AND version = 4"
sleep 1.1
expect_ok o1 device-lost "${device_key[o2]}"
for name in "$piet_id" "$quinn_id"; do
	expect_ok o1 device-undo "$secret_id" "$name" undo
done
# asked USER WAY REFUSAL: what o1 says about undoing the entry that let USER in.
asked() {
	local pattern="\"userID\":$1,\"device\":\"${device_key[o2]}\",\"deeds\":\\[\"LetIn\"\\],"
	pattern+="\"status\":\"Undo\",\"by\":$omar_id,\"way\":\"$2\",\"refusal\":\"$3\","
	lost_list o1 "$pattern" "o1 should get $2 $3 for user $1"
}
asked "$piet_id" Manager ""
[[ "$last_result" == *"Only a manager can remove"* ]] || fail "o1 does not say who can: $last_result"
# With a day that is not over yet when piet came, the server says no, and with an earlier one yes.
expect_ok o1 device-lost "${device_key[o2]}" "$(($(date +%s) - 3 * 86400))"
asked "$piet_id" Manager AddedBefore
start=$(lines o1)
expect_ok o1 device-lost "${device_key[o2]}" "$(($(date +%s) - 200 * 86400))"
asked "$quinn_id" Manager AddedTooLongAgo
expect_event o1 "^\\{\"event\":\"room_log\",.*\"roomID\":$secret_id,.*the server removed $piet\"" "$start" \
	"the server did not take piet out" >/dev/null
count=$(sent_by o1)
expect_ok o1 send "$secret_id" "held three of $run_tag"
start=$(lines m1)
expect_ok o1 device-tell "$secret_id" "quinn is not my friend, $run_tag"
[[ "$last_result" == *'"sent":1,"members":1}' ]] || fail "o1 does not write to mona alone"
expect_event m1 "^\\{\"event\":\"direct_(message|opened)\",.*\"protection\":\"encrypted\",$(
	)\"content\":\"quinn is not my friend, $run_tag\"\\}$" "$start" "mona did not get omar's message" \
	>/dev/null
[[ $(sent_by o1) == "$count" ]] || fail "omar's computer writes while quinn reads"
expect_ok m1 room-remove "$secret_id" "$quinn_id"
expect_event m1 "\"content\":\"held three of $run_tag\"\\}$" "$start" \
	"what waited did not go out once a manager had taken quinn out" >/dev/null
[[ $(run_sql "SELECT count(*) FROM chat_messages WHERE room_id = $secret_id
	AND sender_user_id = $omar_id") == 1 ]] || fail "omar's message is not there once"
for name in m1 m3 o1 n1 p1 q1; do
	stop_client "$name"
done

# reads_kept CLIENT KIND ID TITLE: CLIENT, which was removed, opens what it has of that room or
# person. The answer is in last_result.
reads_kept() {
	local entry
	expect_ok "$1" kept-messages
	entry=$(grep -oE "\\{\"number\":[0-9]+,\"kind\":\"$2\",\"id\":$3,[^{}]*\\}" <<<"$last_result") ||
		fail "client $1 has no messages of $2 $3: $last_result"
	[[ "$entry" == *"\"title\":\"$4\"}" ]] || fail "client $1 does not know the name $4: $entry"
	expect_ok "$1" kept-messages "$(field "$entry" number)"
}

echo "==> [devices] found: a stolen only computer is locked out, reads on, and deletes everything"
rosa="dvr-$run_tag"
sven="dvs-$run_tag"
start_device r1 "$rosa"
start_device s1 "$sven"
rosa_id=$(self_id r1)
sven_id=$(self_id s1)
expect_ok r1 user-keys "$sven_id"
expect_ok s1 user-keys "$rosa_id"
make_admin_here s1 "$sven"
room_of s1 member-invite "found-$run_tag"
lets_in s1 r1
log_at 2 r1 s1
say s1 dm "before the file $run_tag" r1
say r1 secret "in the room $run_tag" s1
key_command r1 key-export "$work_dir/rosa.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "r1's export failed"
wait_status r1 isLocked true
log_at 3 r1 s1 # The passphrase gave r1 a key of its own.
device_key[r1]=$(status_field r1 key)
say s1 dm "after the file $run_tag" r1
say r1 dm "from the laptop $run_tag" s1
refused r1 kept-messages "this computer was not removed from its account"
refused r1 delete-everything "do not say that this one was removed"
file_sum=$(sha256sum <"$work_dir/rosa.hckeys")
sleep 1.1
at=([r1]=$(lines r1))
start_offline_client r2 r2
key_command r2 key-import-lost "$work_dir/rosa.hckeys" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "the import of rosa's backup failed"
expect_connected r2
expect_ok r2 wait room_list 8000
expect_event r1 '^\{"event":"session_ended",.*"kind":"device_refused",' "${at[r1]}" \
	"the stolen computer kept its session" >/dev/null
lost_list r2 "\"lost\":\\[\\{\"key\":\"${device_key[r1]}\",\"since\":[1-9]" "r2 does not call r1 lost"
for name in r2 s1; do
	knows "$name" "$rosa_id" 1 2
done
log_at 4 r2 s1
say s1 dm "without the laptop $run_tag" r2
say s1 secret "the room without it $run_tag" r2
say r2 dm "from the new one $run_tag" s1
stop_client r1

# It turns up again. It can read what is on it, and no more.
start_client r1b "$rosa" r1
refused_as_removed r1b 0
wait "${client_pid[r1b]}" 2>/dev/null || true
unset "client_pid[r1b]"
start_offline_client r1c r1 # From now on without the server: what it says is in the signed list.
wait_status r1c notice Removed
reads_kept r1c Direct "$sven_id" "$sven"
for text in "before the file" "after the file" "from the laptop"; do
	[[ "$last_result" == *"\"text\":\"$text $run_tag\""* ]] || fail "r1 lost \"$text\": $last_result"
done
for text in "without the laptop" "from the new one"; do
	[[ "$last_result" != *"$text"* ]] || fail "r1 has \"$text\": $last_result"
done
reads_kept r1c Room "$secret_id" "#found-$run_tag"
[[ "$last_result" == *"\"text\":\"in the room $run_tag\""* && "$last_result" != *"without it"* ]] ||
	fail "r1 does not have the room as it was: $last_result"

# Somebody has put a file of theirs into the folder, and one beside it that a link leads to.
profile_dir="$work_dir/profile-r1/haychat"
printf 'mine\n' >"$work_dir/beside.txt"
printf 'mine\n' >"$profile_dir/shopping.txt"
ln -s "$work_dir/beside.txt" "$profile_dir/keys/link.txt"
expect_ok r1c delete-everything
wait "${client_pid[r1c]}" || fail "the deletion ended with an error"
unset "client_pid[r1c]"
[[ "$last_result" == *"$profile_dir/shopping.txt"* && "$last_result" == *"$profile_dir/keys/link.txt"* &&
	"$last_result" == *"\"manual\":[\"$work_dir/rosa.hckeys\"]"* ]] ||
	fail "it does not say what is left: $last_result"
left=$(cd "$profile_dir" && find . ! -type d | sort | tr '\n' ' ')
[[ "$left" == "./keys/link.txt ./shopping.txt " ]] || fail "this is left: $left"
[[ $(cat "$work_dir/beside.txt" "$profile_dir/shopping.txt") == $'mine\nmine' ]] ||
	fail "the deletion changed a file that is not HayChat's"
[[ $(sha256sum <"$work_dir/rosa.hckeys") == "$file_sum" ]] || fail "the deletion touched the backup"
say r2 dm "after the deletion $run_tag" s1
not_printed "$passphrase"
for name in r2 s1; do
	stop_client "$name"
done

# shows CLIENT LINES DEVICES: CLIENT's conversation has these lines, in JSON, and the dialog that
# compares keys says DEVICES, a pattern.
shows() {
	history "$1" dm
	expect_ok "$1" dm-lines "$(peer_of "$1")"
	[[ "$last_result" == *"\"lines\":[$2],"* ]] || fail "$1 should show $2: $last_result"
	[[ "$last_result" =~ \"devices\":\"$3\"\}$ ]] || fail "$1 should say $3: $last_result"
}

echo "==> [devices] dated: a computer with an old date is shown where it was heard of"
tina="dvt-$run_tag"
uwe="dvu-$run_tag"
start_device t1 "$tina"
start_device u1 "$uwe"
tina_id=$(self_id t1)
uwe_id=$(self_id u1)
expect_ok t1 user-keys "$uwe_id"
expect_ok u1 user-keys "$tina_id"
say t1 dm "one $run_tag" u1
shows u1 "\"one $run_tag\"" "1 device: since [0-9-]{10}"
sleep 1.1 # A line goes before a message of the same second.
dated=$(($(date +%s) - 100 * 86400))
expect_ok t1 device-add-dated "$dated" "$work_dir/profile-t2/haychat"
device_key[t2]=$(field "$last_result" key)
knows u1 "$tina_id" 2 0
dated=$(date -u -d "@$dated" +%F)
seen="\"one $run_tag\",\"* $tina added a device, dated $dated.\""
known="since $dated \\(known here since [0-9-]{10}\\)"
shows u1 "$seen" "2 devices: $known, since [0-9-]{10}"
sleep 1.1
say u1 dm "two $run_tag" t1
seen+=",\"two $run_tag\""
shows u1 "$seen" "2 devices: $known, since [0-9-]{10}"
# Its key store knows until when the server was there: an old date in that session would be noticed.
ended=$(date +%s)
stop_client u1
heard=$(grep -hoE '"heard_at": ?[0-9]+' "$work_dir"/profile-u1/haychat/keys/*.json | grep -oE '[0-9]+$' |
	sort -n | tail -n 1)
((heard >= ended - 2)) || fail "u1 heard the server until $heard and ended at $ended"
sleep 1.1
add_device t1 t3
listed t3
sleep 1.1
expect_ok t1 dm "$uwe_id" "three $run_tag"
start_device u1b "$uwe" u1
knows u1b "$tina_id" 3 0
seen+=",\"* $tina added a device.\",\"three $run_tag\""
shows u1b "$seen" "3 devices: $known, since [0-9-]{10}, since [0-9-]{10}"
for name in t1 u1b; do
	stop_client "$name"
done

echo "==> [devices] replaced: somebody's computer takes the place of the only one"
vera="dvv-$run_tag"
will="dvw-$run_tag"
start_device v1 "$vera"
start_device w1 "$will"
vera_id=$(self_id v1)
will_id=$(self_id w1)
expect_ok v1 user-keys "$will_id"
expect_ok w1 user-keys "$vera_id"
add_device w1 w2
listed w2
start_device w2 "$will"
expect_ok w2 user-keys "$vera_id"
say v1 dm "one $run_tag" w1 w2
sleep 1.1
expect_ok v1 device-name "$(status_field v1 key)" "Desktop"
for name in v1 w2; do
	stop_client "$name"
done
copy_profile v1 v2
account_key=$(account_key_of v1)
[[ ${#account_key} -eq 64 ]] || fail "vera's profile has no account key"
# The copy signs in only when it has the place: with the account key it would be noticed as a copy.
start_offline_client v2_off v2
secret_command v2_off device-lock "$passphrase"
wait_status v2_off isAccountKey false
stop_client v2_off
start_device v2 "$vera"
knows w1 "$vera_id" 1 1
seen="\"one $run_tag\",\"* A device with a new key took the place of $vera's first one. $(
)That happens when somebody sets a passphrase for their account.\""
known="since [0-9-]{10} \\(with a new key since [0-9-]{10}\\)"
shows w1 "$seen" "1 device: $known"
sleep 1.1
say v2 dm "two $run_tag" w1
seen+=",\"two $run_tag\""
stop_client w1
start_device w1b "$will" w1
start_device w2b "$will" w2
for name in w1b w2b; do
	knows "$name" "$vera_id" 1 1
	shows "$name" "$seen" "1 device: $known"
done
sleep 1.1
start_device v1b "$vera" v1
wait_status v1b notice Offered
[[ $(status_field v1b isAccountKey) == false ]] || fail "v1 still signs with the account key"
knows w1b "$vera_id" 2 1
shows w1b "$seen,\"* $vera added a device.\"" "2 devices: $known, since [0-9-]{10}"
not_printed "$passphrase"

echo "==> [devices] asked: the owner of an account keeps its key, and removes somebody's computer"
with_account_key v1
offered_at=$(status_field v1b offeredAt)
[[ "$offered_at" == "$(status_field v2 lockedAt)" ]] || fail "v1 asks about another passphrase"
say w1b dm "three $run_tag" v1b v2 w2b
say v1b dm "four $run_tag" v2 w1b w2b
stop_client v1b
start_device v1c "$vera" v1
[[ $(status_field v1c offered) == open && $(status_field v1c notice) == Offered ]] ||
	fail "v1 forgot the question"
all_said v1c
with_account_key v1

# A device list has whole seconds.
sleep 1.1
secret_command v2 device-passphrase "$passphrase"
expect_ok v2 device-remove "$(status_field v1c key)"
wait_status v1c notice Removed
# The copy still waits there: that is when the window offers "Add this computer again".
[[ $(status_field v1c offered) == open ]] || fail "v1 forgot the question with its removal"
with_account_key v1
sleep 1.1
expect_ok v1c device-become
wait_status v1c standing active
for name in v1c v2 w1b; do
	knows "$name" "$vera_id" 2 2
done
wait_status v1c offered open
say w1b dm "five $run_tag" v1c v2 w2b

expect_ok v1c device-offered no
[[ $(status_field v1c offered) == refused && $(status_field v1c notice) == NewKey ]] ||
	fail "v1 does not say what to do with the other computer"
with_account_key v1
sleep 1.1
expect_ok v1c device-remove "$(status_field v2 key)"
expect_event v2 '^\{"event":"session_ended",.*"kind":"device_refused",' 0 \
	"somebody's computer kept its session" >/dev/null
stop_client v2
for name in v1c w1b; do
	knows "$name" "$vera_id" 1 3
done
say w1b dm "six $run_tag" v1c w2b
stop_client v1c
start_device v1d "$vera" v1
[[ $(status_field v1d offered) == refused && $(status_field v1d notice) != Offered ]] ||
	fail "v1 asks again about a passphrase that was refused"
[[ $(status_field v1d offeredAt) == "$offered_at" ]] || fail "v1 has another passphrase to ask about"
start_client v2b "$vera" v2
refused_as_removed v2b 0
wait "${client_pid[v2b]}" 2>/dev/null || true
unset "client_pid[v2b]"
not_printed "$account_key"
for name in v1d w1b w2b; do
	stop_client "$name"
done
stop_device_server
echo "==> [devices] passed"
