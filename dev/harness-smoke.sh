#!/usr/bin/env bash
set -euo pipefail

# Smoke test for the headless client harness (docs/testing-harness.md). It builds the client,
# starts headless clients against a running server, and drives them over named pipes the way
# an agent would.
#
#   1. single client: connect, `status`, `wait room_list`, `rooms`, then `reconnect` and wait
#      for the worker to connect again; then (#68) `settings-export` writes a file without a
#      key, and `settings-import` takes a changed one, adding its new server only when asked
#   2. two clients:   A sends to room 1 and B must print the matching room_chat event
#   3. direct message: A sees B come online (presence), finds B's ID with `users`, and sends
#      it a direct message; B must print the matching direct_message event, and B's
#      `dm-history` with A must contain it
#   4. rename:         B quits and comes back from the same profile (the same identity key)
#      under a new name; A must see the same user ID come online with the new nickname, and
#      A's `users` must list it under that name
#   5. room admin:     A is made an admin with deploy/sql/make-admin.sql (psql), reconnects
#      and must report isAdmin; A creates a room, B must see room_membership and list it in
#      `rooms`, and B sends to it; A renames it and B must see room_edited; A deletes it and B
#      must see room_deleted and fall back to #general
#   6. read state:     D signs up and goes offline; C sends two messages to room 1 and a direct
#      message to D. D comes back and `rooms` shows 2 unread in room 1, `conversations` 1 from
#      C. A second session of D (the same profile) is connected when D runs `read`; it must
#      receive both read_marker events and then list 0, and a third session started afterwards
#      must list 0 from the server
#   7. pictures:       (#142) `--picture-check` with the decoder next to the client shows one
#      picture of each format and refuses another file; without the decoder there are no
#      pictures; and a decoder that never answers ends with a client that is killed
#
# dev/live-proof.sh --harness runs it against its throwaway server. It needs bash, coreutils,
# and psql (for step 5, which reaches the server's database through the HAYCHAT_DATABASE_*
# variables dev/live-proof.sh runs under); JSON lines are matched as text because the harness
# prints compact JSON with a fixed key order.
#
# Usage: dev/harness-smoke.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
room_id=1
command_timeout_secs=10

work_dir=$(mktemp -d -t haychat-harness.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)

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

cd "$repo_dir"
echo "==> [harness] building the client"
odin build client -out:"$client_bin"

echo "==> [harness] pictures: --picture-check"
picture_files=("$repo_dir"/picture-decoder/testdata/{png-rgba.png,jpeg-420.jpg,gif-keep.gif})
picture_files+=("$repo_dir/picture-decoder/testdata/webp-lossy.webp")
# Prints the output and expects the exit status and, for each file, the result.
expect_pictures() {
	local expected_status=$1 expected_results=$2 status=0 output results
	shift 2
	output=$("$client_bin" --picture-check "$@") || status=$?
	echo "$output" | sed "s|$repo_dir/||; s/^/    /"
	results=$(sed -n 's/.*"event":"picture".*"result":"\([A-Za-z]*\)".*/\1/p' <<<"$output" | xargs)
	((status == expected_status)) || fail "[pictures] exit status $status, not $expected_status"
	[[ "$results" == "$expected_results" ]] ||
		fail "[pictures] results '$results', not '$expected_results'"
}
expect_pictures 3 "" "${picture_files[@]}"
odin build picture-decoder -o:speed -out:"$work_dir/haychat-picture-decoder"
expect_pictures 0 "Shown Shown Shown Shown" "${picture_files[@]}"
expect_pictures 1 "NotAPicture Shown" "$repo_dir/LICENSE" "${picture_files[0]}"
# The test build loops for ever when a "picture" asks for it (picture-decoder/attempts_*.odin).
odin build picture-decoder -o:speed -define:HAYCHAT_TEST_PICTURE_ATTEMPTS=true \
	-out:"$work_dir/hc-pic-loops"
loops_running() {
	cat /proc/[0-9]*/comm 2>/dev/null | grep -cx hc-pic-loops || true
}
wait_for_loops() {
	local tries
	for tries in {1..40}; do
		(($(loops_running) == $1)) && return
		sleep 0.1
	done
	fail "[pictures] $(loops_running) decoders run, not $1 (after $tries tries)"
}
printf 'HAYCHAT_TEST_ATTEMPT\020' >"$work_dir/endless-loop" # 16 is Attempt.EndlessLoop
HAYCHAT_PICTURE_DECODER="$work_dir/hc-pic-loops" \
	"$client_bin" --picture-check "$work_dir/endless-loop" >"$work_dir/loops.out" &
loops_client=$!
for _ in {1..40}; do
	grep -q '"status":"Ready"' "$work_dir/loops.out" && break
	sleep 0.1
done
wait_for_loops 1
kill -KILL "$loops_client"
wait "$loops_client" || true
wait_for_loops 0
echo "==> [harness] pictures passed"

echo "==> [harness] single client: connect, status, rooms"
start_client a "harness-a-$run_tag"
expect_connected a
expect_ok a status
[[ "$last_result" == *'"connected":true'* ]] || fail "client a status is not connected"
expect_ok a wait room_list 5000
expect_ok a rooms
[[ "$last_result" == *'"loaded":true'* ]] || fail "client a rooms are not loaded"
# The first `connected` is still counted for `wait`; take it so the next wait needs a new one.
expect_ok a wait connected 0
expect_ok a reconnect
expect_ok a wait connected 8000
expect_ok a status
[[ "$last_result" == *'"connected":true'* ]] || fail "client a is not connected after reconnect"
# Settings files (#68), read back with one change and one server more, which nobody answers on.
settings_file="$work_dir/a-settings.json"
expect_ok a settings-export "$settings_file"
if grep -Eq 'private|encryption|device|token|seed' "$settings_file"; then
	fail "the settings file holds what it must not: $(cat "$settings_file")"
fi
sed -i -e 's/"voice_bitrate": [0-9]*/"voice_bitrate": 32000/' \
	-e 's/"servers": \[/&{"host": "127.0.0.1", "port": 9},/' "$settings_file"
expect_ok a settings-import "$settings_file"
[[ "$last_result" == *'"changes":["Voice bitrate: 32000 bit/s (now '* &&
	"$last_result" == *'"newServers":["127.0.0.1:9, no key: '*'"serversAdded":false,'* ]] ||
	fail "the import does not say what it changed: $last_result"
expect_ok a settings-import "$settings_file" add-servers
[[ "$last_result" == *'"changes":[],'*'"serversAdded":true,'* ]] ||
	fail "the second import did not add the server only: $last_result"
sed -i 's/"version": 1/"version": 2/' "$settings_file"
if ! refused=$(client_command a settings-import "$settings_file") ||
	[[ "$refused" != '{"ok":false,'*'newer version'* ]]; then
	fail "a newer settings file was not refused: ${refused:-no result}"
fi
expect_ok a status
[[ "$last_result" == *'"connected":true'* ]] || fail "client a lost its session to an import"
echo "==> [harness] single client passed"

# Needs every user to be a member of room 1. On main before the open-rooms change (work
# package A), new users join no rooms, so the server rejects A's message and B sees nothing.
echo "==> [harness] two clients: A sends to room $room_id, B receives it"
start_client b "harness-b-$run_tag"
expect_connected b
expect_ok b wait room_list 5000
message="harness smoke $run_tag"
expect_ok a send "$room_id" "$message"
if ! received=$(client_command b wait room_chat 5000) ||
	[[ "$received" != '{"ok":true,'* ]]; then
	fail "[two-client] client b did not receive a room_chat event within 5 s" \
		"(${received:-no result}); both clients must be members of room $room_id" \
		"(rooms are open, so check that the #general fixture was loaded before they connected)"
fi
chat_line=$(wait_for_line b "\"content\":\"$message\"" 0) ||
	fail "[two-client] client b received a room_chat event without the sent text"
echo "    b< $chat_line"
echo "==> [harness] two clients passed"

echo "==> [harness] direct message: A finds B with \`users\`, B receives A's message"
nickname_b="harness-b-$run_tag"
# B's first session signing in is announced to every other session, so A hears of it.
presence_line=$(wait_for_match a \
	"^\\{\"event\":\"presence\",.*\"nickname\":\"$nickname_b\",\"isOnline\":true\\}$") ||
	fail "[dm] client a did not receive a presence event for $nickname_b"
echo "    a< $presence_line"
expect_ok a users
[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$nickname_b\",\"isOnline\":true, ]] ||
	fail "[dm] client a's users do not list $nickname_b as online"
user_b=${BASH_REMATCH[1]}
dm_message="harness dm $run_tag"
expect_ok a dm "$user_b" "$dm_message"
if ! received=$(client_command b wait direct_message 5000) ||
	[[ "$received" != '{"ok":true,'* ]]; then
	fail "[dm] client b did not receive a direct_message event within 5 s (${received:-no result})"
fi
dm_line=$(wait_for_match b \
	"^\\{\"event\":\"direct_message\",.*\"content\":\"$dm_message\"\\}$") ||
	fail "[dm] client b received a direct_message event without the sent text"
echo "    b< $dm_line"
[[ "$dm_line" =~ \"senderID\":([0-9]+), ]] || fail "[dm] the direct_message has no senderID"
user_a=${BASH_REMATCH[1]}
[[ "$dm_line" == *"\"recipientID\":$user_b,"* ]] ||
	fail "[dm] the direct_message is not addressed to user $user_b"
history_start=$(wc -l <"$work_dir/b.out")
expect_ok b dm-history "$user_a"
history_line=$(wait_for_match b "^\\{\"event\":\"direct_history\",.*\"peerUserID\":$user_a," \
	"$history_start") || fail "[dm] client b did not receive a direct_history page"
[[ "$history_line" == *"\"content\":\"$dm_message\""* ]] ||
	fail "[dm] client b's history with user $user_a does not contain the message: $history_line"
echo "    b< $history_line"
echo "==> [harness] direct message passed"

# The identity is the key, so the same profile under a new name renames user B rather than
# creating an account or being refused as a taken name.
echo "==> [harness] rename: B returns from the same profile under a new name"
renamed_b="harness-r-$run_tag"
rename_start=$(wc -l <"$work_dir/a.out")
stop_client b
start_client b2 "$renamed_b" b
expect_connected b2
rename_pattern="^\\{\"event\":\"presence\",.*\"userID\":$user_b,"
rename_pattern+="\"nickname\":\"$renamed_b\",\"isOnline\":true\\}$"
rename_line=$(wait_for_match a "$rename_pattern" "$rename_start") ||
	fail "[rename] client a did not see user $user_b come back as $renamed_b"
echo "    a< $rename_line"
expect_ok a users
[[ "$last_result" == *"{\"id\":$user_b,\"nickname\":\"$renamed_b\",\"isOnline\":true,"* ]] ||
	fail "[rename] client a's users do not list user $user_b as $renamed_b"
echo "==> [harness] rename passed"

# The admin role lives in the database; a session learns it at sign-in, so A reconnects.
echo "==> [harness] room admin: A becomes an admin, creates, renames, and deletes a room"
nickname_a="harness-a-$run_tag"
expect_ok a status
[[ "$last_result" == *'"isAdmin":false,'* ]] || fail "[admin] client a is an admin already"
make_admin "$nickname_a"
reconnect_client a
expect_ok a status
[[ "$last_result" == *'"isAdmin":true,'* ]] ||
	fail "[admin] client a does not report isAdmin after reconnecting"

room_name="harness-room-$run_tag"
renamed_room="harness-renamed-$run_tag"
admin_start_a=$(wc -l <"$work_dir/a.out")
admin_start_b=$(wc -l <"$work_dir/b2.out")
expect_ok a room-create both "$room_name" "made by the harness"
created_line=$(wait_for_match a \
	"^\\{\"event\":\"room_created\",.*\"name\":\"$room_name\"," "$admin_start_a") ||
	fail "[admin] client a did not receive room_created for $room_name"
echo "    a< $created_line"
[[ "$created_line" =~ \"roomID\":([0-9]+), ]] || fail "[admin] room_created has no roomID"
new_room=${BASH_REMATCH[1]}
membership_line=$(wait_for_line b2 \
	"{\"event\":\"room_membership\",\"serverID\":1,\"roomID\":$new_room,\"joined\":true," \
	"$admin_start_b") || fail "[admin] client b did not receive room_membership for $new_room"
echo "    b< $membership_line"
wait_for_match b2 "^\\{\"event\":\"room_list\",.*\"name\":\"$room_name\"" \
	"$admin_start_b" >/dev/null || fail "[admin] client b's room list never listed $room_name"
expect_ok b2 rooms
[[ "$last_result" == *"{\"id\":$new_room,\"name\":\"$room_name\","* ]] ||
	fail "[admin] client b's rooms do not list $room_name"
# Sending selects the room on B, so the delete below has to move B back to #general.
expect_ok b2 send "$new_room" "hello new room $run_tag"
wait_for_line a "\"content\":\"hello new room $run_tag\"" "$admin_start_a" >/dev/null ||
	fail "[admin] client a did not receive B's message in the new room"

expect_ok a room-edit "$new_room" both "$renamed_room" "renamed by the harness"
edited_line=$(wait_for_match b2 \
	"^\\{\"event\":\"room_edited\",.*\"roomID\":$new_room,\"name\":\"$renamed_room\"," \
	"$admin_start_b") || fail "[admin] client b did not receive room_edited for $new_room"
echo "    b< $edited_line"

expect_ok a room-delete "$new_room"
deleted_line=$(wait_for_line b2 \
	"{\"event\":\"room_deleted\",\"serverID\":1,\"roomID\":$new_room}" "$admin_start_b") ||
	fail "[admin] client b did not receive room_deleted for $new_room"
echo "    b< $deleted_line"
expect_ok b2 status
[[ "$last_result" == *'"selectedRoomID":1,'* ]] ||
	fail "[admin] client b did not fall back to #general after the delete"
echo "==> [harness] room admin passed"

# Counts are matched exactly, so the readers are fresh accounts: nobody else writes to room 1
# or to them while this runs, and a new account has nothing unread from before it joined.
echo "==> [harness] read state: badges survive a reconnect and clear on a second session"
nickname_c="harness-c-$run_tag"
nickname_d="harness-d-$run_tag"
start_client d "$nickname_d"
expect_connected d
expect_ok d wait room_list 5000
stop_client d

start_client c "$nickname_c"
expect_connected c
connected_c=$(wait_for_line c '{"event":"connected",' 0) || fail "[read] client c never connected"
[[ "$connected_c" =~ \"userID\":([0-9]+), ]] || fail "[read] client c's connected line lacks userID"
user_c=${BASH_REMATCH[1]}
expect_ok c wait user_list 5000
expect_ok c users
[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$nickname_d\",\"isOnline\":false, ]] ||
	fail "[read] client c's users do not list $nickname_d as offline"
user_d=${BASH_REMATCH[1]}
for text in "read one $run_tag" "read two $run_tag"; do
	expect_ok c send "$room_id" "$text"
	# The sender's own copy means the server stored it.
	wait_for_line c "\"content\":\"$text\"" 0 >/dev/null ||
		fail "[read] client c never saw its room message stored"
done
expect_ok c dm "$user_d" "read dm $run_tag"
wait_for_match c "^\\{\"event\":\"direct_message\",.*\"content\":\"read dm $run_tag\"\\}$" \
	>/dev/null || fail "[read] client c never saw its direct message stored"

# room_list and conversations arrive by themselves after connecting; their counts come from
# the server's read markers (D has none yet, so its join time decides for the room).
room_unread_pattern="\\{\"id\":$room_id,\"name\":\"[^\"]*\",\"description\":\"[^\"]*\","
room_unread_pattern+="\"lastReadMessageId\":[0-9]+,\"unreadCount\":"
dm_unread_pattern="\\{\"peerUserID\":$user_c,[^}]*\"unreadCount\":"
expect_room_unread() {
	local client=$1 expected=$2 why=$3
	expect_ok "$client" rooms
	[[ "$last_result" =~ ${room_unread_pattern}${expected},\"roomType\":[0-9]+, ]] ||
		fail "[read] client $client: expected $expected unread in room $room_id $why"
}
expect_dm_unread() {
	local client=$1 expected=$2 why=$3
	expect_ok "$client" conversations
	[[ "$last_result" =~ ${dm_unread_pattern}${expected}\} ]] ||
		fail "[read] client $client: expected $expected unread from user $user_c $why"
}
# Each session is its own process on its own profile (#81: a client locks its profile
# directory), so d2 and d3 run on copies of d's: the same identity key, the same account.
copy_profile d d2
copy_profile d d3
start_client d1 "$nickname_d" d
expect_connected d1
# A second client on d1's profile refuses to start, before it reads or writes the profile.
lock_status=0
"$client_bin" --headless --server "$server_address" --config-dir "$work_dir/profile-d" \
	</dev/null >"$work_dir/d-locked.out" 2>"$work_dir/d-locked.err" || lock_status=$?
((lock_status == 3)) || fail "[lock] a second client on d's profile exited with $lock_status"
lock_line='{"event":"startup_failed","message":"HayChat is already running with this profile",'
lock_line+='"failure":"ProfileLocked"}'
[[ "$(cat "$work_dir/d-locked.out")" == "$lock_line" ]] ||
	fail "[lock] unexpected output from the second client: $(cat "$work_dir/d-locked.out")"
echo "    a second client on d1's profile: exit 3, $lock_line"
# #298: a client that cannot read all of config.json says where, says no key, and leaves the file.
copy_profile d broken
broken_config="$work_dir/profile-broken/haychat/config.json"
broken_key=$(sed -n 's/.*"private_key":[[:space:]]*"\([0-9a-f]\{64\}\)".*/\1/p' "$broken_config")
[[ ${#broken_key} -eq 64 ]] || fail "[config] no identity key in the copied profile"
sed -i "s/\"$broken_key\"/\"$broken_key/" "$broken_config" # without its closing quote
broken_sum=$(sha256sum <"$broken_config")
broken_files=$(ls -A "$work_dir/profile-broken/haychat")
broken_status=0
"$client_bin" --headless --server "$server_address" --config-dir "$work_dir/profile-broken" \
	--name "$nickname_d" </dev/null >"$work_dir/broken.out" 2>"$work_dir/broken.err" ||
	broken_status=$?
((broken_status == 1)) || fail "[config] a client on a broken config exited with $broken_status"
broken_pattern="^\\{\"event\":\"startup_failed\",\"message\":\"HayChat did not start: "
broken_pattern+="[^{}]*/profile-broken/haychat/config\\.json \\(near line 1, column [0-9]+: "
broken_pattern+="[^{}]*private_key[^{}]*\",\"failure\":\"ConfigUnreadable\"\\}\$"
[[ "$(cat "$work_dir/broken.out")" =~ $broken_pattern ]] ||
	fail "[config] unexpected output on a broken config: $(cat "$work_dir/broken.out")"
for ((at = 0; at + 8 <= ${#broken_key}; at++)); do
	if grep -Fq -- "${broken_key:at:8}" "$work_dir/broken.out" "$work_dir/broken.err"; then
		fail "[config] a part of the identity key was printed"
	fi
done
# The lock file came with the copy.
[[ "$(sha256sum <"$broken_config")" == "$broken_sum" &&
	"$(ls -A "$work_dir/profile-broken/haychat")" == "$broken_files" ]] ||
	fail "[config] the client changed the profile it could not read"
echo "    a client on a broken config.json: exit 1, $(cat "$work_dir/broken.out")"
# #307: what a client does not know in config.json it keeps when it saves, and names in its log
# without the value; and it does not start on a profile that a newer client has saved.
copy_profile d newer
newer_config="$work_dir/profile-newer/haychat/config.json"
later_key=$(printf '5c%.0s' {1..32})
sed -i -e "s/^{/{\"later_key\":\"$later_key\",/" \
	-e "s/\"servers\":\[{/&\"later_server_key\":[\"$later_key\"],/" \
	-e "s/\"display_name\":\"$nickname_d\"/\"display_name\":\"Somebody\"/" "$newer_config"
[[ "$(grep -o "$later_key" "$newer_config" | wc -l)" == 2 ]] &&
	grep -Fq '"display_name":"Somebody"' "$newer_config" ||
	fail "[config] could not add entries to the copied profile"
"$client_bin" --headless --server "$server_address" --config-dir "$work_dir/profile-newer" \
	--name "$nickname_d" </dev/null >"$work_dir/newer.out" 2>"$work_dir/newer.err" ||
	fail "[config] a client did not start on entries it does not know: $(cat "$work_dir/newer.out")"
grep -Fq "\"display_name\":\"$nickname_d\"" "$newer_config" &&
	grep -Fq "\"later_server_key\":[\"$later_key\"]}" "$newer_config" &&
	grep -Eq "\"later_key\":\"$later_key\"\}\$" "$newer_config" ||
	fail "[config] a save lost entries the client does not know"
grep -Fq "later_key, servers[0].later_server_key" "$work_dir/newer.err" ||
	fail "[config] the log does not name the entries the client does not know"
if grep -Fq "${later_key:0:8}" "$work_dir/newer.out" "$work_dir/newer.err"; then
	fail "[config] the value of an entry the client does not know was printed"
fi
sed -i 's/"config_version":[0-9]*,/"config_version":1000,/' "$newer_config"
newer_sum=$(sha256sum <"$newer_config")
newer_status=0
"$client_bin" --headless --server "$server_address" --config-dir "$work_dir/profile-newer" \
	--name "Another name" </dev/null >"$work_dir/newer.out" 2>"$work_dir/newer.err" ||
	newer_status=$?
newer_pattern="^\\{\"event\":\"startup_failed\",\"message\":\"HayChat did not start: this "
newer_pattern+="profile was used by a newer HayChat, [^{}]*\",\"failure\":\"ConfigNewer\"\\}\$"
[[ $newer_status == 1 && "$(cat "$work_dir/newer.out")" =~ $newer_pattern ]] ||
	fail "[config] a newer profile: exit $newer_status, $(cat "$work_dir/newer.out")"
[[ "$(sha256sum <"$newer_config")" == "$newer_sum" ]] ||
	fail "[config] the client changed the profile of a newer one"
echo "    unknown entries are kept; a newer profile: exit 1, $(cat "$work_dir/newer.out")"
expect_ok d1 wait room_list 5000
expect_ok d1 wait conversations 5000
expect_room_unread d1 2 "after reconnecting"
expect_dm_unread d1 1 "after reconnecting"

start_client d2 "$nickname_d"
expect_connected d2
expect_ok d2 wait room_list 5000
expect_ok d2 wait conversations 5000
expect_room_unread d2 2 "on a second session"
# The reader loads what it reads; without MESSAGE_ID, `read` marks the newest loaded message.
expect_ok d1 history "$room_id"
expect_ok d1 wait room_history 5000
expect_ok d1 dm-history "$user_c"
expect_ok d1 wait direct_history 5000
marker_start=$(wc -l <"$work_dir/d2.out")
expect_ok d1 read room "$room_id"
expect_ok d1 read dm "$user_c"
for target in "room\",\"conversationID\":$room_id," "dm\",\"conversationID\":$user_c,"; do
	marker_pattern="^\\{\"event\":\"read_marker\",\"serverID\":1,\"kind\":\"$target"
	marker_pattern+="\"lastReadMessageId\":[0-9]+,\"unreadCount\":0\\}$"
	marker_line=$(wait_for_match d2 "$marker_pattern" "$marker_start") ||
		fail "[read] the second session did not receive a read_marker ($target)"
	echo "    d2< $marker_line"
	wait_for_match d1 "$marker_pattern" 0 >/dev/null ||
		fail "[read] the session that read did not receive its own read_marker ($target)"
done
expect_room_unread d2 0 "after the other session read it"
expect_dm_unread d2 0 "after the other session read it"

# The cleared state is the server's, so a session started afterwards lists it too.
start_client d3 "$nickname_d"
expect_connected d3
expect_ok d3 wait room_list 5000
expect_ok d3 wait conversations 5000
expect_room_unread d3 0 "on a new session after the read"
expect_dm_unread d3 0 "on a new session after the read"
stop_client c
stop_client d1
stop_client d2
stop_client d3
echo "==> [harness] read state passed"

stop_client a
stop_client b2
echo "==> [harness] passed"
