#!/usr/bin/env bash
set -euo pipefail

# Live proof of the admin actions and room types (protocol 14) with two headless clients, two
# more for the moderators (step 9) and three for the new accounts (step 10)
# (docs/testing-harness.md) against a running server:
#
#   1. role:    A is made an admin with deploy/sql/make-admin.sql while connected: its harness
#               prints account_updated isAdmin true on the same session (#75). A makes B an
#               admin: B's harness prints account_updated isAdmin true without reconnecting,
#               and A sees user_updated. A revokes it again (admins cannot be kicked or banned).
#   2. rename:  A's own name in capitals is refused for B (#304). A renames B and locks the name:
#               B sees account_updated with the new name, and B's reconnect (still asking for its
#               old display name) signs in under it.
#   3. kick:    A kicks B: B prints session_ended kicked and does not reconnect by itself; its
#               `reconnect` signs in again.
#   4. ban:     A bans B: B prints session_ended banned, its reconnect is refused with
#               connect_failed failure Banned, and A's `users` shows B banned. A unbans B and
#               B's reconnect signs in. Then the same with SQL alone (#75): an UPDATE of users
#               ends B's session as banned, with its reason, and A sees both the ban and its end.
#   5. types:   A creates a room for text and voice, B joins its voice, A makes it text-only:
#               B prints voice_left "voice is disabled in this room", and B's next voice-join
#               is refused with the same reason.
#   6. roles:   (protocol 23) B cannot create a room or a role. A creates a role with
#               manage-rooms and gives it to B: B sees role_updated, user_updated and
#               account_updated with the permission, and creates a room. A deletes the role:
#               B sees role_deleted and account_updated without it, and its next room-create is
#               refused again.
#   7. room permissions: (protocol 24) A makes a Public room read-only (everyone may only
#               speak): B's room_list shows myPermissions ["speak"] and the server refuses B's
#               message. A grants a role SendMessages there and gives it to B: B's room_list
#               shows send again and its message reaches A. A creates a Role room for that role:
#               B joins it without being added, cannot leave it, and leaves it when A takes the
#               role away.
#   8. room managers: (protocol 31, #73) B is an admin again and lists every room. A creates an
#               Admin invite room without joining it, renames it, changes its grants and
#               deletes it: B, never in the room, sees admin_room_changed for each and a fresh
#               admin_rooms without asking again.
#   9. moderators: (protocol 47, #113) A gives B and C a role that may kick, ban, rename and
#               manage roles. B kicks D (no roles) with a reason; its ban of D without a reason
#               is refused, the one with a reason ends D's session, and B's admin_bans names
#               it. B is refused against C (the same rank), A (an admin) and itself, makes a
#               role of its own rank's permissions, cannot put another one in, moves it above
#               its neighbour but not above its own, and gives it to D. B cannot read the
#               moderation log; A reads all of it, newest first, and (protocol 51, #303) what
#               was done to D, what B did, and what B did to D. Then SQL makes more banned
#               accounts than two pages hold, and A's admin-bans brings every one of them.
#  10. new account: (protocol 62, #467) O has a role, two rooms and an encrypted one, and has
#               written something. Its owner makes a new account, N. Nobody but A may ask; A's
#               question changes nothing. A's change ends O's session with the reason, O cannot
#               sign in again, and N, online all the time, has O's name, role and rooms at once.
#               A is told that it manages the encrypted room, lets N in, and N reads there. The
#               log has one entry about both. Then A's own account is lost: make-admin.sql makes
#               the new one, M, an admin, which takes A's place itself.
#
# dev/live-proof.sh --admin (and --all) runs it against its throwaway server. It needs bash,
# coreutils, psql (for make-admin.sql through the HAYCHAT_DATABASE_* variables), and libopus
# for step 5's voice join.
#
# Usage: dev/admin-proof.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=10
smoke_label=admin

work_dir=$(mktemp -d -t haychat-admin.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}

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

# lines CLIENT: how many lines the client has printed, for waits that must see a new line.
lines() {
	wc -l <"$work_dir/$1.out"
}

# expect_event CLIENT REGEX START WHY: waits for a matching line after START and prints it.
expect_event() {
	local client=$1 pattern=$2 start=$3 why=$4 line
	line=$(wait_for_match "$client" "$pattern" "$start") || fail "$why"
	echo "    $client< $line"
}

# expect_refusal CLIENT MESSAGE START WHY: a protocol_error with exactly MESSAGE.
expect_refusal() {
	local pattern="^\\{\"event\":\"protocol_error\",\"serverID\":1,\"message\":\"$2\","
	expect_event "$1" "$pattern" "$3" "$4"
}

# refused CLIENT MESSAGE COMMAND...: the server refuses CLIENT's command with exactly MESSAGE.
refused() {
	local client=$1 message=$2 start
	shift 2
	start=$(lines "$client")
	expect_ok "$client" "$@"
	expect_refusal "$client" "$message" "$start" "client $client's '$*' was not refused"
}

# save_role CLIENT PERMISSIONS NAME: CLIENT creates a role; its ID is in role_id.
save_role() {
	local start line
	start=$(lines "$1")
	expect_ok "$1" roles-save 0 "$2" "$3"
	line=$(wait_for_match "$1" "^\\{\"event\":\"admin_result\",.*\"action\":\"role-save\"," \
		"$start") || fail "client $1 got no admin_result for the role $3"
	[[ "$line" =~ \"roleID\":([0-9]+)[,}] ]] || fail "the admin_result for $3 has no roleID"
	role_id=${BASH_REMATCH[1]}
}

# user_id NICKNAME: the ID of an account A sees online.
user_id() {
	expect_ok a users
	[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$1\",\"isOnline\":true, ]] ||
		fail "client a's users do not list $1 online"
}

# admin_sql SQL: a statement an operator runs against the server's database (as make_admin).
admin_sql() {
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
		-c "$1" || fail "SQL failed: $1"
}

cd "$repo_dir"
echo "==> [admin] building the client"
odin build client -out:"$client_bin"

nickname_a="adm-a-$run_tag"
nickname_b="adm-b-$run_tag"
renamed_b="adm-r-$run_tag"

echo "==> [admin] A becomes an admin; B signs in"
start_client a "$nickname_a"
expect_connected a
start_a=$(lines a)
make_admin "$nickname_a"
expect_event a "^\\{\"event\":\"account_updated\",.*\"isAdmin\":true," "$start_a" \
	"client a did not see that make-admin.sql made it an admin"
expect_ok a status
[[ "$last_result" == *'"connected":true'* && "$last_result" == *'"isAdmin":true,'* ]] ||
	fail "client a is not an admin on the session it had: $last_result"
[[ $(grep -cF '{"event":"connected",' "$work_dir/a.out") == 1 ]] ||
	fail "client a reconnected to become an admin"
start_client b "$nickname_b"
expect_connected b
expect_ok b wait room_list 5000
expect_event a "^\\{\"event\":\"presence\",.*\"nickname\":\"$nickname_b\",\"isOnline\":true\\}$" \
	0 "client a never saw $nickname_b come online"
expect_ok a users
[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$nickname_b\",\"isOnline\":true, ]] ||
	fail "client a's users do not list $nickname_b online"
user_b=${BASH_REMATCH[1]}

echo "==> [admin] role: A makes B an admin, B sees it without reconnecting"
start_a=$(lines a)
start_b=$(lines b)
expect_ok a admin-role "$user_b" on
expect_event a "^\\{\"event\":\"admin_result\",.*\"action\":\"role\",\"userID\":$user_b," \
	"$start_a" "client a got no admin_result for the grant"
expect_event b "^\\{\"event\":\"account_updated\",.*\"isAdmin\":true," "$start_b" \
	"client b did not see account_updated isAdmin true"
expect_event a "^\\{\"event\":\"user_updated\",.*\"id\":$user_b,.*\"isAdmin\":true," "$start_a" \
	"client a did not see user_updated for b's role"
expect_ok b status
[[ "$last_result" == *'"connected":true'* && "$last_result" == *'"isAdmin":true,'* ]] ||
	fail "client b's status is not an admin on the same session: $last_result"
# Admins cannot be kicked or banned (D6), so the role goes again before the next steps.
start_b=$(lines b)
expect_ok a admin-role "$user_b" off
expect_event b "^\\{\"event\":\"account_updated\",.*\"isAdmin\":false," "$start_b" \
	"client b did not see account_updated isAdmin false"
echo "==> [admin] role passed"

echo "==> [admin] rename: a name that looks like A's is refused, also with other letters (#304)"
refused a "That name is already in use on this server" admin-rename "$user_b" lock "${nickname_a^^}"

echo "==> [admin] rename: A renames B and locks it; B's reconnect keeps it"
start_a=$(lines a)
start_b=$(lines b)
expect_ok a admin-rename "$user_b" lock "$renamed_b"
expect_event a "^\\{\"event\":\"admin_result\",.*\"action\":\"rename\",\"userID\":$user_b," \
	"$start_a" "client a got no admin_result for the rename"
renamed_pattern="^\\{\"event\":\"account_updated\",.*\"nickname\":\"$renamed_b\","
renamed_pattern+="\"nicknameLocked\":true,\"permissions\":\\[\\],"
expect_event b "$renamed_pattern" "$start_b" "client b did not see its new locked name"
expect_event a "^\\{\"event\":\"user_updated\",.*\"id\":$user_b,\"nickname\":\"$renamed_b\"," \
	"$start_a" "client a did not see user_updated with b's new name"
expect_ok b wait connected 0
expect_ok b reconnect
expect_ok b wait connected 8000
connected_b=$(tail -n +"$((start_b + 1))" "$work_dir/b.out" | grep -F '{"event":"connected",' |
	tail -n 1)
echo "    b< $connected_b"
locked_name="\"nickname\":\"$renamed_b\",\"isAdmin\":false,\"nicknameLocked\":true,"
locked_name+="\"permissions\":[],"
[[ "$connected_b" == *"$locked_name"* ]] ||
	fail "client b's reconnect did not keep the locked name $renamed_b: $connected_b"
echo "==> [admin] rename passed"

echo "==> [admin] kick: B's session ends and it waits for reconnect"
start_a=$(lines a)
start_b=$(lines b)
expect_ok a admin-kick "$user_b" proof kick
kicked_pattern="^\\{\"event\":\"session_ended\",.*\"kind\":\"kicked\","
kicked_pattern+=".*\"reason\":\"proof kick\","
expect_event b "$kicked_pattern" "$start_b" "client b did not see session_ended kicked"
expect_event a "^\\{\"event\":\"presence\",.*\"userID\":$user_b,.*\"isOnline\":false\\}$" \
	"$start_a" "client a did not see b go offline"
# Not retried by itself: two seconds later b is still stopped.
expect_ok b sleep 2000
expect_ok b status
[[ "$last_result" == *'"connection":"failed"'* ]] ||
	fail "client b reconnected by itself after a kick: $last_result"
reconnect_client b
echo "==> [admin] kick passed"

echo "==> [admin] ban: B's session ends and its reconnect is refused; an unban lets it back"
start_a=$(lines a)
start_b=$(lines b)
expect_ok a admin-ban "$user_b" proof ban
banned_pattern="^\\{\"event\":\"session_ended\",.*\"kind\":\"banned\","
banned_pattern+=".*\"reason\":\"proof ban\","
expect_event b "$banned_pattern" "$start_b" "client b did not see session_ended banned"
expect_event a "^\\{\"event\":\"user_updated\",.*\"id\":$user_b,.*\"isBanned\":true," \
	"$start_a" "client a did not see user_updated with b banned"
expect_ok a users
[[ "$last_result" =~ \{\"id\":$user_b,[^}]*\"isBanned\":true, ]] ||
	fail "client a's users do not show b banned: $last_result"
start_b=$(lines b)
expect_ok b reconnect
refused_pattern="^\\{\"event\":\"connect_failed\",.*"
refused_pattern+="\"detail\":\"This account is banned from this server: proof ban\","
refused_pattern+="\"failure\":\"Banned\",\"retryable\":false,"
expect_event b "$refused_pattern" "$start_b" "client b's reconnect was not refused as banned"
start_a=$(lines a)
expect_ok a admin-unban "$user_b"
expect_event a "^\\{\"event\":\"user_updated\",.*\"id\":$user_b,.*\"isBanned\":false," \
	"$start_a" "client a did not see user_updated with b unbanned"
reconnect_client b
start_a=$(lines a)
start_b=$(lines b)
admin_sql "UPDATE users SET banned_at = now(), ban_reason = 'sql ban' WHERE id = $user_b"
expect_event b "^\\{\"event\":\"session_ended\",.*\"kind\":\"banned\",.*\"reason\":\"sql ban\"," \
	"$start_b" "client b's session did not end for a ban made with SQL"
expect_event a "^\\{\"event\":\"user_updated\",.*\"id\":$user_b,.*\"isBanned\":true," \
	"$start_a" "client a did not see b banned with SQL"
start_a=$(lines a)
admin_sql "UPDATE users SET banned_at = NULL, ban_reason = '' WHERE id = $user_b"
expect_event a "^\\{\"event\":\"user_updated\",.*\"id\":$user_b,.*\"isBanned\":false," \
	"$start_a" "client a did not see b unbanned with SQL"
reconnect_client b
echo "==> [admin] ban passed"

echo "==> [admin] room types: a room made text-only ends its voice and refuses joins"
room_name="adm-room-$run_tag"
start_a=$(lines a)
start_b=$(lines b)
expect_ok a room-create both "$room_name" "admin proof"
created_line=$(wait_for_match a "^\\{\"event\":\"room_created\",.*\"name\":\"$room_name\"," \
	"$start_a") || fail "client a did not receive room_created"
echo "    a< $created_line"
[[ "$created_line" =~ \"roomID\":([0-9]+), ]] || fail "room_created has no roomID"
room=${BASH_REMATCH[1]}
[[ "$created_line" == *'"roomType":3,'* ]] || fail "the new room is not text and voice"
expect_event b "^\\{\"event\":\"room_list\",.*\"name\":\"$room_name\"" "$start_b" \
	"client b's room list never listed $room_name"
expect_ok b voice-join "$room"
expect_event b "^\\{\"event\":\"voice_status\",.*\"roomID\":$room,\"status\":\"joined\"," \
	"$start_b" "client b did not join the room's voice"
start_b=$(lines b)
expect_ok a room-edit "$room" text "$room_name" "admin proof"
text_only_reason="\"roomID\":$room,\"reason\":\"voice is disabled in this room\"\\}$"
expect_event b "^\\{\"event\":\"voice_left\",\"serverID\":1,$text_only_reason" \
	"$start_b" "client b was not removed from the text-only room's voice"
expect_event b "^\\{\"event\":\"room_edited\",.*\"roomID\":$room,.*\"roomType\":1,\"access\":1," \
	"$start_b" "client b did not see the room become text-only"
start_b=$(lines b)
expect_ok b voice-join "$room"
expect_event b "^\\{\"event\":\"voice_join_rejected\",\"serverID\":1,$text_only_reason" \
	"$start_b" "client b's voice join of a text-only room was not refused"
expect_ok b voice-leave
echo "==> [admin] room types passed"

echo "==> [admin] roles: a role with manage-rooms lets B create a room until it is deleted"
role_name="adm-role-$run_tag"
start_b=$(lines b)
expect_ok b room-create text "adm-refused-$run_tag"
expect_event b '^\{"event":"protocol_error",.*"message":"Room management permission required"' \
	"$start_b" "client b created a room without a role"
start_b=$(lines b)
expect_ok b roles-save 0 manage-rooms "adm-b-role-$run_tag"
expect_refusal b "You do not have permission to manage roles" "$start_b" \
	"client b saved a role without Manage roles"
start_a=$(lines a)
start_b=$(lines b)
expect_ok a roles-save 0 manage-rooms "$role_name"
role_line=$(wait_for_match a "^\\{\"event\":\"admin_result\",.*\"action\":\"role-save\"," \
	"$start_a") || fail "client a got no admin_result for the role"
echo "    a< $role_line"
[[ "$role_line" =~ \"roleID\":([0-9]+)[,}] ]] || fail "the role's admin_result has no roleID"
role_id=${BASH_REMATCH[1]}
expect_event b "^\\{\"event\":\"role_updated\",.*\"id\":$role_id,\"name\":\"$role_name\"," \
	"$start_b" "client b did not see the new role"
start_b=$(lines b)
expect_ok a roles-assign "$user_b" "$role_id"
expect_event a "^\\{\"event\":\"admin_result\",.*\"action\":\"role-assign\",\"userID\":$user_b," \
	"$start_a" "client a got no admin_result for the assignment"
expect_event b "^\\{\"event\":\"user_updated\",.*\"id\":$user_b,.*\"roleIds\":\\[$role_id\\]" \
	"$start_b" "client b did not see its new role in user_updated"
expect_event b '^\{"event":"account_updated",.*"permissions":\["manage-rooms"\],' \
	"$start_b" "client b did not see account_updated with manage-rooms"
expect_ok b status
[[ "$last_result" == *'"permissions":["manage-rooms"]'* ]] ||
	fail "client b's status does not show manage-rooms: $last_result"
start_b=$(lines b)
role_room="adm-b-room-$run_tag"
expect_ok b room-create text "$role_room" "made through a role"
expect_event b "^\\{\"event\":\"room_created\",.*\"name\":\"$role_room\"," "$start_b" \
	"client b could not create a room with the role"
start_b=$(lines b)
expect_ok a roles-delete "$role_id"
expect_event b "^\\{\"event\":\"role_deleted\",\"serverID\":1,\"roleID\":$role_id\\}$" \
	"$start_b" "client b did not see the role deleted"
expect_event b '^\{"event":"account_updated",.*"permissions":\[\],' "$start_b" \
	"client b did not lose manage-rooms with the role"
start_b=$(lines b)
expect_ok b room-create text "adm-refused-again-$run_tag"
expect_event b '^\{"event":"protocol_error",.*"message":"Room management permission required"' \
	"$start_b" "client b still created a room after the role was deleted"
echo "==> [admin] roles passed"

echo "==> [admin] room permissions: a read-only room, a role that may send, a role room"
quiet_room="adm-quiet-$run_tag"
start_a=$(lines a)
start_b=$(lines b)
expect_ok a room-create both "$quiet_room" "read only"
quiet_pattern="^\\{\"event\":\"room_created\",.*\"name\":\"$quiet_room\","
created_line=$(wait_for_match a "$quiet_pattern" "$start_a") ||
	fail "client a did not receive room_created for $quiet_room"
[[ "$created_line" =~ \"roomID\":([0-9]+), ]] || fail "room_created has no roomID"
quiet=${BASH_REMATCH[1]}
expect_event b "^\\{\"event\":\"room_list\",.*\"name\":\"$quiet_room\"" "$start_b" \
	"client b's room list never listed $quiet_room"
start_a=$(lines a)
start_b=$(lines b)
expect_ok a room-permissions-set "$quiet" speak
stored_pattern="^\\{\"event\":\"room_permissions\",\"serverID\":1,\"roomID\":$quiet,"
stored_pattern+="\"everyone\":\\[\"speak\"\\],"
expect_event a "$stored_pattern" "$start_a" "client a did not see the read-only grants stored"
quiet_listed="\"name\":\"$quiet_room\",[^}]*\"myPermissions\":\\[\"speak\"\\]"
expect_event b "^\\{\"event\":\"room_list\",.*$quiet_listed" "$start_b" \
	"client b's room list did not show $quiet_room read-only"
start_b=$(lines b)
expect_ok b send "$quiet" "not allowed here"
# Protocol 42 (#137): the refusal names the message it answers.
[[ "$last_result" =~ \"clientMessageID\":\"([0-9a-f]{32})\" ]] || fail "no ID in $last_result"
refusal='^\{"event":"protocol_error",.*"message":"You cannot send messages in this room",'
expect_event b "$refusal\"clientMessageID\":\"${BASH_REMATCH[1]}\"\\}$" \
	"$start_b" "the server took b's message in a read-only room"
speaker_role="adm-speakers-$run_tag"
start_a=$(lines a)
expect_ok a roles-save 0 none "$speaker_role"
save_pattern="^\\{\"event\":\"admin_result\",.*\"action\":\"role-save\","
role_line=$(wait_for_match a "$save_pattern" "$start_a") ||
	fail "client a got no admin_result for the speakers role"
[[ "$role_line" =~ \"roleID\":([0-9]+)[,}] ]] || fail "the speakers role has no roleID"
speakers=${BASH_REMATCH[1]}
start_a=$(lines a)
expect_ok a room-permissions-set "$quiet" speak "$speakers=send"
grant_pattern="^\\{\"event\":\"room_permissions\",.*\"roleID\":$speakers,"
grant_pattern+="\"permissions\":\\[\"send\"\\]"
expect_event a "$grant_pattern" "$start_a" "client a did not see the speakers' grant stored"
start_b=$(lines b)
expect_ok a roles-assign "$user_b" "$speakers"
speaking_listed="\"name\":\"$quiet_room\",[^}]*"
speaking_listed+="\"myPermissions\":\\[\"send\",\"speak\"\\]"
expect_event b "^\\{\"event\":\"room_list\",.*$speaking_listed" "$start_b" \
	"client b's room list did not show it may send with the role"
start_a=$(lines a)
expect_ok b send "$quiet" "allowed with the role"
chat_pattern="^\\{\"event\":\"room_chat\",.*\"roomID\":$quiet,.*"
chat_pattern+="\"content\":\"allowed with the role\""
expect_event a "$chat_pattern" "$start_a" "client a did not get b's message once b held the role"
crew_room="adm-crew-$run_tag"
start_a=$(lines a)
start_b=$(lines b)
expect_ok a room-create "text,roles=$speakers" "$crew_room" "role room"
crew_pattern="^\\{\"event\":\"room_created\",.*\"name\":\"$crew_room\","
crew_line=$(wait_for_match a "$crew_pattern" "$start_a") ||
	fail "client a did not receive room_created for the role room"
echo "    a< $crew_line"
[[ "$crew_line" =~ \"roomID\":([0-9]+), ]] || fail "the role room has no roomID"
crew=${BASH_REMATCH[1]}
[[ "$crew_line" == *'"access":4,'* && "$crew_line" == *'"isMember":false,'* ]] ||
	fail "the role room is not a Role room without its creator: $crew_line"
joined_pattern="^\\{\"event\":\"room_membership\",\"serverID\":1,\"roomID\":$crew,"
joined_pattern+="\"joined\":true,\"userID\":$user_b\\}$"
expect_event b "$joined_pattern" "$start_b" "client b did not join the role room through its role"
expect_event b "^\\{\"event\":\"room_list\",.*\"name\":\"$crew_room\"" "$start_b" \
	"client b's room list never listed the role room"
start_b=$(lines b)
expect_ok b room-leave "$crew"
role_refusal='^\{"event":"protocol_error",.*"message":"This room.s members come from its '
role_refusal+='access roles"'
expect_event b "$role_refusal" "$start_b" "client b left a role room by hand"
start_b=$(lines b)
expect_ok a roles-assign "$user_b" none
left_pattern="^\\{\"event\":\"room_membership\",\"serverID\":1,\"roomID\":$crew,"
left_pattern+="\"joined\":false,\"userID\":$user_b\\}$"
expect_event b "$left_pattern" "$start_b" "client b did not leave the role room when the role went"
expect_ok a roles-delete "$speakers"
echo "==> [admin] room permissions passed"

echo "==> [admin] room managers: B's admin list follows A's changes to a room B is not in"
start_b=$(lines b)
expect_ok a admin-role "$user_b" on
expect_event b "^\\{\"event\":\"account_updated\",.*\"isAdmin\":true," "$start_b" \
	"client b did not become an admin again"
start_b=$(lines b)
expect_ok b admin-rooms
expect_event b '^\{"event":"admin_rooms",' "$start_b" "client b got no admin_rooms"
hidden_room="adm-hidden-$run_tag"
start_a=$(lines a)
start_b=$(lines b)
expect_ok a room-create "text,admin-invite,no-join" "$hidden_room" "not for b"
hidden_line=$(wait_for_match a "^\\{\"event\":\"room_created\",.*\"name\":\"$hidden_room\"," \
	"$start_a") || fail "client a did not receive room_created for $hidden_room"
[[ "$hidden_line" =~ \"roomID\":([0-9]+), ]] || fail "room_created has no roomID"
hidden=${BASH_REMATCH[1]}
changed_prefix="^\\{\"event\":\"admin_room_changed\",\"serverID\":1,\"roomID\":$hidden,"
expect_event b "$changed_prefix\"change\":\"created\"\\}$" "$start_b" \
	"client b was not told of the room a created"
hidden_listed="\"name\":\"$hidden_room\",[^}]*\\},\"isMember\":false,\"memberCount\":0"
expect_event b "^\\{\"event\":\"admin_rooms\",.*$hidden_listed" "$start_b" \
	"client b's admin list did not take the new room without being asked"
renamed_room="adm-renamed-$run_tag"
start_b=$(lines b)
expect_ok a room-edit "$hidden" text "$renamed_room" "still not for b"
expect_event b "$changed_prefix\"change\":\"edited\"\\}$" "$start_b" \
	"client b was not told of the rename"
expect_event b "^\\{\"event\":\"admin_rooms\",.*\"name\":\"$renamed_room\"" "$start_b" \
	"client b's admin list did not take the new name"
start_b=$(lines b)
expect_ok a room-permissions-set "$hidden" send
expect_event b "$changed_prefix\"change\":\"permissions\"\\}$" "$start_b" \
	"client b was not told of the room's new grants"
expect_event b '^\{"event":"admin_rooms",' "$start_b" \
	"client b's admin list was not fetched after the new grants"
start_b=$(lines b)
expect_ok a room-delete "$hidden"
expect_event b "$changed_prefix\"change\":\"deleted\"\\}$" "$start_b" \
	"client b was not told of the deletion"
# A list fetched before the deletion may still arrive; the proof waits for one without the room.
removed_line=""
deadline=$((SECONDS + command_timeout_secs))
while [[ -z "$removed_line" ]] && ((SECONDS < deadline)); do
	removed_line=$(tail -n "+$((start_b + 1))" "$work_dir/b.out" |
		grep -E '^\{"event":"admin_rooms",.*\}$' | grep -vF "\"id\":$hidden," | head -n 1 ||
		true)
	[[ -n "$removed_line" ]] || sleep 0.1
done
[[ -n "$removed_line" ]] ||
	fail "client b's admin list was not fetched without the deleted room"
echo "    b< ${removed_line:0:120}..."
start_b=$(lines b)
expect_ok a admin-role "$user_b" off
expect_event b "^\\{\"event\":\"account_updated\",.*\"isAdmin\":false," "$start_b" \
	"client b did not stop being an admin"
echo "==> [admin] room managers passed"

echo "==> [admin] moderators: a role that kicks and bans whoever ranks below it"
nickname_c="adm-c-$run_tag"
nickname_d="adm-d-$run_tag"
start_client c "$nickname_c"
expect_connected c
start_client d "$nickname_d"
expect_connected d
expect_event a "^\\{\"event\":\"presence\",.*\"nickname\":\"$nickname_d\",\"isOnline\":true\\}$" \
	0 "client a never saw $nickname_d come online"
user_id "$nickname_c"
user_c=${BASH_REMATCH[1]}
user_id "$nickname_d"
user_d=${BASH_REMATCH[1]}
expect_ok a status
[[ "$last_result" =~ \"userID\":([0-9]+), ]] || fail "client a's status has no userID"
user_a=${BASH_REMATCH[1]}
mods_role="adm-mods-$run_tag"
save_role a kick-members,ban-members,rename-members,manage-roles "$mods_role"
mods=$role_id
start_b=$(lines b)
start_c=$(lines c)
expect_ok a roles-assign "$user_b" "$mods"
expect_ok a roles-assign "$user_c" "$mods"
expect_event b '^\{"event":"account_updated",.*"permissions":\[[^]]*"ban-members"' "$start_b" \
	"client b did not become a moderator"
expect_event c '^\{"event":"account_updated",.*"permissions":\[[^]]*"ban-members"' "$start_c" \
	"client c did not become a moderator"

start_d=$(lines d)
expect_ok b admin-kick "$user_d" "moderator's kick"
kicked_pattern="^\\{\"event\":\"session_ended\",.*\"kind\":\"kicked\","
kicked_pattern+=".*\"reason\":\"moderator's kick\","
expect_event d "$kicked_pattern" "$start_d" "client d was not kicked by the moderator"
reconnect_client d
refused b "A ban needs a reason" admin-ban "$user_d"
start_b=$(lines b)
start_d=$(lines d)
expect_ok b admin-ban "$user_d" "moderator's ban"
banned_pattern="^\\{\"event\":\"session_ended\",.*\"kind\":\"banned\","
banned_pattern+=".*\"reason\":\"moderator's ban\","
expect_event d "$banned_pattern" "$start_d" "client d was not banned by the moderator"
# d is told why, not by whom.
if tail -n "+$((start_d + 1))" "$work_dir/d.out" | grep -E 'session_ended|connect_failed' |
	grep -qF -- "$renamed_b"; then
	fail "client d was told who banned it"
fi
expect_event b "^\\{\"event\":\"admin_result\",.*\"action\":\"ban\",\"userID\":$user_d," \
	"$start_b" "client b got no admin_result for its ban"
start_b=$(lines b)
expect_ok b admin-bans
ban_listed="\"userID\":$user_d,\"reason\":\"moderator's ban\",[^}]*"
ban_listed+="\"bannedByID\":$user_b,\"bannedByName\":\"$renamed_b\""
expect_event b "^\\{\"event\":\"admin_bans\",.*$ban_listed" "$start_b" \
	"client b's bans do not show why and by whom d is banned"
outranked_ban="You can only ban or unban people who rank below you"
refused b "$outranked_ban" admin-ban "$user_c" "same rank"
refused b "$outranked_ban" admin-ban "$user_a" "an admin"
refused b "You can only kick people who rank below you" admin-kick "$user_c"
refused b "You can only kick people who rank below you" admin-kick "$user_a"
refused b "You cannot ban yourself" admin-ban "$user_b" "myself"
refused b "Admin permission required" admin-role "$user_d" on
start_a=$(lines a)
expect_ok b admin-unban "$user_d" "served"
expect_event a "^\\{\"event\":\"user_updated\",.*\"id\":$user_d,.*\"isBanned\":false," \
	"$start_a" "client a did not see d unbanned by the moderator"
reconnect_client d

# Roles below its own: what it may put in, where it may move them, whom it may give them to.
below_outranked="You can only manage roles that rank below your own"
helpers_role="adm-helpers-$run_tag"
save_role b kick-members "adm-watch-$run_tag"
watch=$role_id
save_role b rename-members "$helpers_role"
helpers=$role_id
refused b "You can only add or remove permissions that you have yourself" \
	roles-save "$helpers" rename-members,manage-rooms "$helpers_role"
refused b "$below_outranked" roles-save "$mods" manage-roles "$mods_role"
refused b "$below_outranked" roles-move "$helpers" top
start_a=$(lines a)
expect_ok b roles-move "$helpers" "$mods"
expect_event a "^\\{\"event\":\"role_list\",.*\"id\":$mods,.*\"id\":$helpers,.*\"id\":$watch," \
	"$start_a" "client a did not see the new order of the roles"
start_d=$(lines d)
expect_ok b roles-assign "$user_d" "$helpers"
expect_event d '^\{"event":"account_updated",.*"permissions":\["rename-members"\],' "$start_d" \
	"client d did not get the moderator's role"
refused b "You can only give roles that rank below your own" roles-assign "$user_d" "$mods"
refused b "You can only change the roles of people who rank below you" \
	roles-assign "$user_c" none
refused b "You cannot change your own roles" roles-assign "$user_b" "$mods,$helpers"

# The log: every step above that changed something, for admins only.
refused b "Admin permission required" moderation-log
start_a=$(lines a)
expect_ok a moderation-log
log_line=$(wait_for_match a '^\{"event":"moderation_log","serverID":1,"beforeID":0,' "$start_a") ||
	fail "client a got no moderation log"
# The newest entries, one per line as "action target reason", down to B's kick.
logged=$(grep -oE '\{"id":[0-9]+,"action"[^}]*\}' <<<"$log_line" |
	sed -E 's/.*"action":"([^"]*)".*"actorID":([0-9]+),.*"targetID":([0-9]+),.*"reason":"([^"]*)".*/\1 \2 \3 \4/')
expected="set-roles $user_b $user_d 
move-role $user_b 0 
create-role $user_b 0 
create-role $user_b 0 
unban $user_b $user_d served
ban $user_b $user_d moderator's ban
kick $user_b $user_d moderator's kick
set-roles $user_a $user_c 
set-roles $user_a $user_b 
create-role $user_a 0 "
[[ "$(head -n 10 <<<"$logged")" == "$expected" ]] ||
	fail "the moderation log is not what happened: $(head -n 10 <<<"$logged")"
echo "    a< the 10 newest of $(wc -l <<<"$logged") entries are what happened"
[[ "$log_line" == *"\"actorName\":\"$renamed_b\",\"targetID\":$user_d,\"targetName\":\"$nickname_d\""* ]] ||
	fail "the moderation log does not name who did what to whom"

# One person's part of it (#303): "action reason" of each entry.
expect_log_part() {
	local options=$1 pattern=$2 expected=$3 what=$4 start part line
	start=$(lines a)
	# shellcheck disable=SC2086 # one or two words
	expect_ok a moderation-log $options
	pattern="^\\{\"event\":\"moderation_log\",.*\"beforeID\":0,$pattern,"
	line=$(wait_for_match a "$pattern" "$start") || fail "client a got no moderation log of $what"
	part=$(grep -oE '\{"id":[0-9]+,"action"[^}]*\}' <<<"$line" |
		sed -E 's/.*"action":"([^"]*)".*"reason":"([^"]*)".*/\1 \2/; s/ $//')
	[[ "$(head -n "$(wc -l <<<"$expected")" <<<"$part")" == "$expected" ]] ||
		fail "the moderation log of $what is not that: $part"
	echo "    a< $(wc -l <<<"$part") entries of $what"
}
expect_log_part "about=$user_d" "\"aboutID\":$user_d,\"byID\":0" "set-roles
unban served
ban moderator's ban
kick moderator's kick" "what was done to d"
expect_log_part "by=$user_b" "\"aboutID\":0,\"byID\":$user_b" "set-roles
move-role
create-role
create-role
unban served
ban moderator's ban
kick moderator's kick" "what b did"
expect_log_part "about=$user_d by=$user_b" "\"aboutID\":$user_d,\"byID\":$user_b" "set-roles
unban served
ban moderator's ban
kick moderator's kick" "what b did to d"
expect_ok a roles-delete "$helpers"
expect_ok a roles-delete "$watch"
start_b=$(lines b)
expect_ok a roles-delete "$mods"
expect_event b '^\{"event":"account_updated",.*"permissions":\[\],' "$start_b" \
	"client b stayed a moderator without the role"
refused b "You do not have permission to kick people" admin-kick "$user_d"

# More bans than two pages hold (#303). The accounts are only in the database: an INSERT is
# announced to nobody, and they are gone again before the next proof.
many_bans=1003
admin_sql "INSERT INTO users (nickname, banned_at, ban_reason)
	SELECT 'adm-many-$run_tag-' || n, now(), 'one of many' FROM generate_series(1, $many_bans) n"
start_a=$(lines a)
expect_ok a admin-bans
last_page='^\{"event":"admin_bans",.*"beforeID":[1-9][0-9]*,"hasMore":false,'
wait_for_match a "$last_page" "$start_a" >/dev/null || fail "client a did not get the last bans"
ban_pages=$(tail -n "+$((start_a + 1))" "$work_dir/a.out" | grep -c '^{"event":"admin_bans",')
listed_bans=$(tail -n "+$((start_a + 1))" "$work_dir/a.out" | grep '^{"event":"admin_bans",' |
	grep -oE '"userID":[0-9]+,"reason":"one of many"' | sort -u | wc -l)
admin_sql "DELETE FROM users WHERE nickname LIKE 'adm-many-$run_tag-%'"
[[ "$listed_bans" == "$many_bans" && "$ban_pages" == 3 ]] ||
	fail "client a got $listed_bans of $many_bans bans on $ban_pages pages"
echo "    a< $many_bans bans on $ban_pages pages"
echo "==> [admin] moderators passed"

echo "==> [admin] new account: N takes the place of O"
nickname_o="adm-o-$run_tag"
nickname_n="adm-n-$run_tag"
start_client o "$nickname_o"
expect_connected o
expect_event a "^\\{\"event\":\"presence\",.*\"nickname\":\"$nickname_o\",\"isOnline\":true\\}$" \
	0 "client a never saw $nickname_o come online"
user_id "$nickname_o"
user_o=${BASH_REMATCH[1]}
save_role a kick-members "adm-keepers-$run_tag"
keepers=$role_id
start_o=$(lines o)
expect_ok a roles-assign "$user_o" "$keepers"
expect_event o '^\{"event":"account_updated",.*"permissions":\["kick-members"\],' "$start_o" \
	"client o did not get its role"

# new_room OPTIONS NAME: A creates a room and adds O; its ID is in new_room_id.
new_room() {
	local start_a start_o line
	start_a=$(lines a)
	expect_ok a room-create "$1" "$2"
	line=$(wait_for_match a "^\\{\"event\":\"room_created\",.*\"name\":\"$2\"," "$start_a") ||
		fail "client a did not receive room_created for $2"
	[[ "$line" =~ \"roomID\":([0-9]+), ]] || fail "room_created for $2 has no roomID"
	new_room_id=${BASH_REMATCH[1]}
	if [[ "$1" == *encrypted* ]]; then
		wait_for_match a "^\\{\"event\":\"room_log\",.*\"roomID\":$new_room_id,.*\"logVersion\":1," \
			"$start_a" >/dev/null || fail "client a did not create the log of $2"
	fi
	start_o=$(lines o)
	expect_ok a room-add "$new_room_id" "$user_o"
	wait_for_match o "^\\{\"event\":\"room_membership\",.*\"roomID\":$new_room_id,\"joined\":true," \
		"$start_o" >/dev/null || fail "client o was not added to $2"
}
new_room "text,admin-invite,full" "adm-first-$run_tag"
first_room=$new_room_id
new_room "text,member-invite" "adm-second-$run_tag"
second_room=$new_room_id
new_room "text,admin-invite,encrypted,managers=none" "adm-vault-$run_tag"
vault=$new_room_id
start_a=$(lines a)
expect_ok o send "$first_room" "from the old account"
expect_event a "^\\{\"event\":\"room_chat\",.*\"roomID\":$first_room,.*\"from the old account\"" \
	"$start_a" "client a did not get o's message"

start_client n "$nickname_n"
expect_connected n
expect_ok n wait room_list 5000
expect_event a "^\\{\"event\":\"presence\",.*\"nickname\":\"$nickname_n\",\"isOnline\":true\\}$" \
	0 "client a never saw $nickname_n come online"
user_id "$nickname_n"
user_n=${BASH_REMATCH[1]}
start_a=$(lines a)
expect_ok a admin-new-accounts
expect_event a "^\\{\"event\":\"admin_new_accounts\",.*\"accounts\":\\[\\{\"userID\":$user_n,\"createdAt\":\"20" \
	"$start_a" "n is not the newest account"
refused b "Admin permission required" admin-new-accounts
refused b "Admin permission required" admin-replace-account "$user_o" "$user_n"
refused b "Admin permission required" admin-replace-account "$user_o" "$user_n" confirm
refused n "Admin permission required" admin-replace-account "$user_o" "$user_n" confirm
refused a "This is the account you are using right now. Sign in with your new account and do it there, or ask another admin." \
	admin-replace-account "$user_a" "$user_n" confirm

# What A is told: the same for the question and the change.
told="\"name\":\"$nickname_o\",\"oldName\":\"$nickname_o \\(old\\)\",\"roleIDs\":\\[$keepers\\],"
told+="\"becomesAdmin\":false,\"restricted\":false,\"restrictedChanged\":false,\"roomsAdded\":2,"
told+="\"wasBanned\":false,\"inviteCodes\":0,"
told+="\"encryptedRooms\":\\[\\{\"roomID\":$vault,\"name\":\"adm-vault-$run_tag\","
told+="\"managerIDs\":\\[$user_a\\],\"membersCanAdd\":false,\"youCanAdd\":true\\}\\],"
told+="\"failedRoomIDs\":\\[\\]\\}$"
told_prefix="^\\{\"event\":\"admin_replaced_account\",\"serverID\":1,\"oldID\":$user_o,\"newID\":$user_n,"
start_a=$(lines a)
start_o=$(lines o)
start_n=$(lines n)
expect_ok a admin-replace-account "$user_o" "$user_n"
expect_event a "$told_prefix\"confirmed\":false,$told" "$start_a" "client a got no answer"
# Their next answers would come after it.
refused n "Admin permission required" admin-new-accounts
refused o "Admin permission required" admin-new-accounts
if tail -n "+$((start_o + 1))" "$work_dir/o.out" | grep -E 'session_ended|account_updated' ||
	tail -n "+$((start_n + 1))" "$work_dir/n.out" | grep -E 'room_membership|account_updated'; then
	fail "the question changed something"
fi

start_a=$(lines a)
start_o=$(lines o)
start_n=$(lines n)
expect_ok a admin-replace-account "$user_o" "$user_n" confirm
expect_event a "$told_prefix\"confirmed\":true,$told" "$start_a" "client a was not told of the change"
replaced_reason="You have a new account on this server"
expect_event o "^\\{\"event\":\"session_ended\",.*\"kind\":\"banned\",.*\"reason\":\"$replaced_reason\"," \
	"$start_o" "client o's session did not end"
got_role="^\\{\"event\":\"account_updated\",.*\"nickname\":\"$nickname_o\",.*"
got_role+="\"permissions\":\\[\"kick-members\"\\],"
expect_event n "$got_role" "$start_n" "client n did not get o's name and role"
for room in "$first_room" "$second_room"; do
	expect_event n "^\\{\"event\":\"room_membership\",.*\"roomID\":$room,\"joined\":true," \
		"$start_n" "client n did not join o's room $room"
done
expect_event n "^\\{\"event\":\"room_list\",.*\"name\":\"adm-first-$run_tag\".*\"name\":\"adm-second-$run_tag\"" \
	"$start_n" "client n's room list does not have o's rooms"
[[ $(grep -cF '{"event":"connected",' "$work_dir/n.out") == 1 ]] ||
	fail "client n reconnected to have them"
start_a=$(lines a)
expect_ok n send "$second_room" "from the new account"
expect_event a "^\\{\"event\":\"room_chat\",.*\"roomID\":$second_room,.*\"from the new account\"" \
	"$start_a" "client a did not get n's message in o's room"
# It came by itself with the room: its signature waited for the old account's key.
expect_ok n history "$first_room"
expect_event n "^\\{\"event\":\"(room_history|room_opened)\",.*\"senderID\":$user_o,.*\"from the old account\"" \
	0 "the old message is not the old account's"

# The old account is out, and stays out.
last_result=$(client_command o send "$first_room" "still here") || fail "no result for client o"
[[ "$last_result" == '{"ok":false,'* ]] || fail "client o could still write: $last_result"
start_o=$(lines o)
expect_ok o reconnect
refused_pattern="^\\{\"event\":\"connect_failed\",.*"
refused_pattern+="\"detail\":\"This account is banned from this server: $replaced_reason\","
refused_pattern+="\"failure\":\"Banned\",\"retryable\":false,"
expect_event o "$refused_pattern" "$start_o" "client o could sign in again"

# The encrypted room: O is out of its log, and A lets N in as it lets in anybody.
start_n=$(lines n)
expect_ok a room-add "$vault" "$user_n"
in_vault="^\\{\"event\":\"room_log\",.*\"roomID\":$vault,.*\"status\":\"verified\",.*"
in_vault+="\"members\":\\[$user_a,$user_n\\],\"managers\":\\[$user_a\\],"
expect_event n "$in_vault" "$start_n" "client n is not in the encrypted room in o's place"
start_n=$(lines n)
expect_ok a send "$vault" "welcome back"
expect_event n "^\\{\"event\":\"room_(chat|opened)\",.*\"roomID\":$vault,.*\"welcome back\"" \
	"$start_n" "client n cannot read in the encrypted room"

# replaced_entry CLIENT ACTOR OLD NEW NEW_NAME ROLES ROOMS: the one entry of the log about OLD.
replaced_entry() {
	local start line
	start=$(lines "$1")
	expect_ok "$1" moderation-log "about=$4"
	line=$(wait_for_match "$1" "^\\{\"event\":\"moderation_log\",.*\"aboutID\":$4," "$start") ||
		fail "client $1 got no moderation log of account $4"
	[[ "$line" =~ \"action\":\"replace-account\",[^}]*\"actorID\":$2,[^}]*\"targetID\":$3,[^}]*\"rolesAdded\":\"$6\",[^}]*\"newID\":$4,\"newUserName\":\"$5\",\"roomsAdded\":$7\} ]] ||
		fail "the log does not say who took whose place: $line"
	echo "    $1< ${BASH_REMATCH[0]}"
	[[ $(grep -o '"action":"' <<<"$line" | wc -l) == 1 ]] ||
		fail "the log has more than one entry about the new account: $line"
}
replaced_entry a "$user_a" "$user_o" "$user_n" "$nickname_n" "adm-keepers-$run_tag" 2
expect_ok a roles-delete "$keepers"

echo "==> [admin] new account: the only admin lost theirs"
nickname_m="adm-m-$run_tag"
start_client m "$nickname_m"
expect_connected m
start_m=$(lines m)
make_admin "$nickname_m"
expect_event m "^\\{\"event\":\"account_updated\",.*\"isAdmin\":true," "$start_m" \
	"client m did not become an admin"
expect_ok m status
[[ "$last_result" =~ \"userID\":([0-9]+), ]] || fail "client m's status has no userID"
user_m=${BASH_REMATCH[1]}
start_a=$(lines a)
start_m=$(lines m)
expect_ok m admin-replace-account "$user_a" "$user_m" confirm
expect_event m "^\\{\"event\":\"admin_replaced_account\",.*\"confirmed\":true,\"name\":\"$nickname_a\"," \
	"$start_m" "client m did not take a's place"
expect_event a "^\\{\"event\":\"session_ended\",.*\"reason\":\"$replaced_reason\"," "$start_a" \
	"client a's session did not end"
expect_event m "^\\{\"event\":\"account_updated\",.*\"isAdmin\":true,.*\"nickname\":\"$nickname_a\"" \
	"$start_m" "client m does not have a's name"
admin_sql "DO \$\$ BEGIN IF (SELECT string_agg(h.user_id::text, ',') FROM user_server_roles h
	JOIN server_roles r ON r.id = h.role_id WHERE r.builtin AND h.user_id IN ($user_a, $user_m))
	<> '$user_m' THEN RAISE EXCEPTION 'the old account is still an admin'; END IF; END \$\$"
echo "==> [admin] new account passed"

stop_client m
stop_client n
stop_client o
stop_client d
stop_client c
stop_client b
stop_client a
echo "==> [admin] passed"
