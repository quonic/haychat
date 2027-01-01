#!/usr/bin/env bash
set -euo pipefail

# Live proof of message reports (protocol 48, #267) with six headless clients
# (docs/testing-harness.md) against a running server: A owns the rooms (an admin), B writes, C
# reports, D is an admin who is in #general only, E gets Manage messages in #general, and F is
# reported, kicked and banned.
#
#   1. encrypted:   C reports B's message in an encrypted room D is not in. D is told, lists it
#                   and reads it verified, with the reason. B deletes the message: the report
#                   keeps its text and says the message is gone, and C can no longer report it.
#   2. files:       (#316) an encrypted message with a file is reported and D saves the file from
#                   the report and compares it. B deletes the message: B, C and E cannot have the
#                   file any more, and B and C are told exactly what they are when nobody reported
#                   it, but it is still on the server's disk and D saves it again. D closes the
#                   report and it is gone, also for D. The same with a plaintext one in #general.
#   3. direct:      C reports B's encrypted direct message, then B edits it: the first report
#                   still reads the words C saw. C reports the edit as well, and D reads both.
#  3a. own file:    (#316) A, an admin like D, is reported and removes the file from their own
#                   message: A and C are told what they are without a report, and D saves the
#                   file until the report is closed, in the encrypted room D is not in and in
#                   #general, where D hears of the removal.
#   4. moderator:   E is told of a report of B's message in #general, and of nothing else that is
#                   open. E closes it with a note, which A and D see in the closed list. E sees
#                   and closes neither a report about E nor one about A, an admin; A does not
#                   get the one about A. While C has E's role, E does not get a report about C;
#                   once A takes it away, E's client asks again by itself and has it. E's role gets
#                   Kick and Ban people: E kicks and bans F, whom it reads a report about, and the
#                   moderation log names both. Without the role E's reports are gone.
#   5. refusals:    the same version twice, one's own message.
#   6. forged:      a report with a key that does not open the message, of an encrypted room and
#                   of a direct message, and reports the database was made to say something else
#                   in: D reads "not verified" and no text.
#
# B, whose messages are reported, prints nothing about reports, and the server's log names no
# text, reason or note.
#
# The server may hold open reports from before, as under --all, where dev/ui-smoke.sh leaves one:
# counts start from those, and lists are compared without them.
#
# dev/live-proof.sh --reports (and --all) runs it against its throwaway server. It needs bash,
# coreutils, sha256sum and psql (make-admin.sql and the altered reports, through the
# HAYCHAT_DATABASE_* variables). HAYCHAT_SERVER_LOG names the server's log to check, and
# HAYCHAT_ATTACHMENT_DIR its files.
#
# Usage: dev/message-report-proof.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=10
smoke_label=reports

work_dir=$(mktemp -d -t haychat-reports.XXXXXX)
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

lines() {
	wc -l <"$work_dir/$1.out"
}

# expect_event CLIENT REGEX START WHY: waits for a matching line after START and prints it;
# the line is in last_event.
expect_event() {
	local client=$1 pattern=$2 start=$3 why=$4 line
	line=$(wait_for_match "$client" "$pattern" "$start") || fail "$why"
	echo "    $client< $line"
	last_event=$line
}

# json_field LINE KEY: a string or number field of a JSON line.
json_field() {
	local line=$1 key=$2
	sed -nE "s/.*\"$key\":(\"([^\"]*)\"|([-0-9.e+]+)).*/\2\3/p" <<<"$line"
}

run_sql() {
	command -v psql >/dev/null 2>&1 || fail "the report proof needs psql on PATH"
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
		-c "$1" || fail "SQL failed: $1"
}

# user_id CLIENT NICKNAME: the account's ID from the client's users.
user_id() {
	local client=$1 nickname=$2
	expect_ok "$client" users >&2
	[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$nickname\", ]] ||
		fail "client $client's users do not list $nickname"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# said SENDER READER ROOM TEXT [ATTACH_BLOB]: SENDER posts TEXT and READER reads it; its ID in
# message_id. It waits for the sender's own copy too, so the next command can name it.
said() {
	local sender=$1 reader=$2 room=$3 text=$4 blob=${5:-} pattern senderStart readerStart
	pattern="^\\{\"event\":\"room_(chat|opened)\",.*\"roomID\":$room,.*\"content\":\"$text\"\\}$"
	senderStart=$(lines "$sender")
	readerStart=$(lines "$reader")
	if [[ -n "$blob" ]]; then
		expect_ok "$sender" send "$room" --attach "$blob" "$text"
	else
		expect_ok "$sender" send "$room" "$text"
	fi
	expect_event "$sender" "$pattern" "$senderStart" "client $sender did not see its own \"$text\""
	expect_event "$reader" "$pattern" "$readerStart" "client $reader did not read \"$text\""
	message_id=$(json_field "$last_event" messageID)
}

# told CLIENT CLOSED START WHY: the next message_report_changed; its report in report_id.
told() {
	local client=$1 closed=$2 start=$3 why=$4
	expect_event "$client" \
		"^\\{\"event\":\"message_report_changed\",\"serverID\":1,\"reportID\":[0-9]+,\"closed\":$closed," \
		"$start" "$why"
	report_id=$(json_field "$last_event" reportID)
}

# filed CLIENT STATUS ARGS...: CLIENT runs msg-report ARGS and is answered STATUS.
filed() {
	local client=$1 status=$2 start
	shift 2
	start=$(lines "$client")
	expect_ok "$client" msg-report "$@"
	expect_event "$client" \
		"^\\{\"event\":\"message_report_result\",.*\"status\":\"$status\",\"noHandler\":false\\}$" \
		"$start" "client $client's report was not answered $status"
}

# reads CLIENT REPORT REGEX WHY [LIST]: CLIENT asks for its open (or LIST) reports; REPORT is
# among them, once its sender's key arrived, and its fields match REGEX (up to its files).
reads() {
	local client=$1 report=$2 pattern=$3 why=$4 list=${5:-open} start
	start=$(lines "$client")
	expect_ok "$client" reports "$list"
	expect_event "$client" \
		"^\\{\"event\":\"message_report(s|_checked)\",.*\"id\":$report,\"kind\":[^{}]*$pattern" \
		"$start" "$why"
}

# listed CLIENT LIST REPORT...: exactly these are what CLIENT gets in LIST, newest first, leaving
# out the reports from before this proof.
listed() {
	local client=$1 list=$2 start got
	shift 2
	start=$(lines "$client")
	expect_ok "$client" reports "$list"
	expect_event "$client" "^\\{\"event\":\"message_reports\"," "$start" \
		"client $client got no list of its $list reports"
	got=$(grep -oE '"id":[0-9]+,"kind"' <<<"$last_event" | grep -oE '[0-9]+' |
		awk -v earlier="$earlier_report" '$1 > earlier' | paste -sd' ' || true)
	[[ "$got" == "$*" ]] || fail "client $client lists $list reports \"$got\", not \"$*\""
}

verified() {
	printf '"check":"verified","verdict":"verified","content":"%s"' "$1"
}

cd "$repo_dir"
echo "==> [reports] building the client"
odin build client -out:"$client_bin"

nickname_a="report-a-$run_tag"
nickname_b="report-b-$run_tag"
nickname_c="report-c-$run_tag"
nickname_d="report-d-$run_tag"
nickname_e="report-e-$run_tag"
nickname_f="report-f-$run_tag"

echo "==> [reports] A and D become admins; the others sign in"
start_client a "$nickname_a"
start_client b "$nickname_b"
start_client c "$nickname_c"
start_client d "$nickname_d"
start_client e "$nickname_e"
start_client f "$nickname_f"
for client in a b c d e f; do
	expect_connected "$client"
	expect_ok "$client" wait room_list 5000
done
# None of them is about A or D, new accounts, so both handle every one.
earlier_report=$(run_sql "SELECT COALESCE(max(id), 0) FROM message_reports")
earlier_open=$(run_sql "SELECT count(*) FROM message_reports WHERE closed_at IS NULL")
for client in a d; do
	nickname="nickname_$client"
	start=$(lines "$client")
	make_admin "${!nickname}"
	expect_event "$client" "^\\{\"event\":\"account_updated\",.*\"isAdmin\":true," "$start" \
		"client $client did not hear it is an admin"
	expect_event "$client" \
		"^\\{\"event\":\"message_report_count\",.*\"openCount\":$earlier_open\\}$" "$start" \
		"client $client, an admin now, did not count the $earlier_open reports already open"
done
user_a=$(user_id a "$nickname_a")
user_b=$(user_id a "$nickname_b")
user_c=$(user_id a "$nickname_c")
user_e=$(user_id a "$nickname_e")
user_f=$(user_id a "$nickname_f")
for pair in "a $user_b $user_c" "b $user_a $user_c" "c $user_a $user_b"; do
	read -r client first second <<<"$pair"
	for user in $first $second; do
		start=$(lines "$client")
		expect_ok "$client" user-keys "$user"
		expect_event "$client" \
			"^\\{\"event\":\"user_keys\",.*\"userID\":$user,.*\"canEncrypt\":true," "$start" \
			"client $client cannot encrypt to user $user"
	done
done

echo "==> [reports] 1. encrypted room: an admin outside it reads the reported message"
start=$(lines a)
expect_ok a room-create "text,member-invite,full,encrypted,managers=none" "report-secret-$run_tag"
expect_event a "^\\{\"event\":\"room_created\",.*\"name\":\"report-secret-$run_tag\"," "$start" \
	"client a did not receive room_created"
secret_room=$(json_field "$last_event" roomID)
# A signs each entry on the one before it, so it has to have that one back from the server.
secret_log="^\\{\"event\":\"room_log\",\"serverID\":1,\"roomID\":$secret_room,\"status\":\"verified\",\"logVersion\""
expect_event a "$secret_log:1," "$start" "client a did not verify the log of its new room"
version=1
for client in b c; do
	user="user_$client"
	version=$((version + 1))
	astart=$(lines a)
	start=$(lines "$client")
	expect_ok a room-add "$secret_room" "${!user}"
	expect_event "$client" "$secret_log:$version," "$start" \
		"client $client did not verify the encrypted room's log"
	expect_event a "$secret_log:$version," "$astart" "client a did not see client $client added"
done
said b c "$secret_room" "awful words $run_tag"
awful=$message_id
dstart=$(lines d)
filed c filed room "$secret_room" "$awful" "please look at this $run_tag"
told d false "$dstart" "client d was not told of the report"
awful_report=$report_id
reads d "$awful_report" "$(verified "awful words $run_tag")" \
	"client d did not read the reported message verified"
[[ "$last_event" == *"\"roomID\":$secret_room,\"roomName\":\"report-secret-$run_tag\",\"senderID\":$user_b,"* &&
	"$last_event" == *"\"encrypted\":true,\"messageDeleted\":false,"* &&
	"$last_event" == *"\"reporterID\":$user_c,\"reason\":\"please look at this $run_tag\","* ]] ||
	fail "the report does not say where, who and why: $last_event"
expect_ok d rooms
[[ "$last_result" != *"report-secret-$run_tag"* ]] || fail "client d is in the encrypted room"
start=$(lines c)
expect_ok b msg-delete "$secret_room" "$awful"
expect_event c "^\\{\"event\":\"message_deleted\",.*\"messageID\":$awful,.*\"removedByServer\":false\\}$" \
	"$start" "client c did not see the message deleted"
reads d "$awful_report" "\"messageDeleted\":true,$(verified "awful words $run_tag")" \
	"the report did not keep the deleted message"
left=$(run_sql "SELECT count(*) FROM chat_messages WHERE id = $awful AND sealed IS NOT NULL")
[[ "$left" == 0 ]] || fail "the deleted message is still stored outside its report"
result=$(client_command c msg-report room "$secret_room" "$awful")
[[ "$result" == '{"ok":false,'* ]] || fail "client c could report a tombstone: $result"
echo "==> [reports] encrypted room passed"

echo "==> [reports] 2. files: they stay for D after B deleted the message, and go with the report"
file="$work_dir/evidence.bin"
head -c 200000 /dev/urandom >"$file"

# message_with_file ROOM TEXT [SENDER]: B, or SENDER, sends TEXT with the file and C reads it; its
# ID in message_id, the file's in blob and its place on the server's disk in stored ("" when that
# is not known).
message_with_file() {
	local room=$1 text=$2 sender=${3:-b} start
	start=$(lines "$sender")
	expect_ok "$sender" attach-upload "$room" "$file"
	expect_event "$sender" "\"event\":\"attachment_done\"," "$start" \
		"client $sender's upload did not finish"
	blob=$(json_field "$last_event" blobID)
	said "$sender" c "$room" "$text" "$blob"
	stored=${HAYCHAT_ATTACHMENT_DIR:+$HAYCHAT_ATTACHMENT_DIR/blobs/${blob:0:2}/$blob}
	[[ -z "$stored" || -f "$stored" ]] || fail "client $sender's file is not at $stored"
}

# gone_from_disk WHY: the file at $stored goes within the time for a command.
gone_from_disk() {
	local deadline=$((SECONDS + command_timeout_secs))
	while [[ -n "$stored" && -e "$stored" ]]; do
		((SECONDS < deadline)) || fail "$1: $stored is still there"
		sleep 0.1
	done
}

# refused_the_file CLIENT [WHY]: CLIENT asks for the file and is told that it went with its message,
# or WHY.
refused_the_file() {
	local client=$1 why=${2:-The message with this file was deleted} start
	start=$(lines "$client")
	expect_ok "$client" attach-download "$blob" "$work_dir/$client-gone.bin"
	expect_event "$client" "\"event\":\"attachment_error\",.*\"direction\":\"download\",.*\"error\":\"$why\"" \
		"$start" "client $client was not refused the file"
	[[ ! -e "$work_dir/$client-gone.bin" ]] || fail "client $client saved a file that is gone"
}

# told_since CLIENT LINE CLIENT LINE: what both printed after those lines, without its numbers.
told_since() {
	while (($# > 0)); do
		tail -n "+$(($2 + 1))" "$work_dir/$1.out" | sed "s/^/$1 /"
		shift 2
	done | sed -E "s#$work_dir##g; s/[0-9a-f]{32,}/ID/g; s/[0-9]+/N/g"
}

# deleted_by_b ROOM: B deletes the message and neither B nor C can have its file. All that both
# are told of it is in told_of_delete.
deleted_by_b() {
	local room=$1 client
	local -A since=()
	for client in b c; do
		since[$client]=$(lines "$client")
	done
	expect_ok b msg-delete "$room" "$message_id"
	for client in b c; do
		expect_event "$client" "^\\{\"event\":\"message_deleted\",.*\"messageID\":$message_id,.*\"removedByServer\":false\\}$" \
			"${since[$client]}" "client $client did not see the message deleted"
		expect_event "$client" "^\\{\"event\":\"attachment_removed\",.*\"blobID\":\"$blob\",.*\"kind\":\"message_deleted\"\\}$" \
			"${since[$client]}" "client $client did not hear that the file is gone"
		refused_the_file "$client"
	done
	told_of_delete=$(told_since b "${since[b]}" c "${since[c]}")
}

# removed_by_a: A removes the file from their own message, and neither A nor C can have it. All
# that both are told of it is in told_of_removal, with what A, an admin, reads in the removal log.
removed_by_a() {
	local client why="Attachment removed by an admin"
	local -A since=()
	for client in a c; do
		since[$client]=$(lines "$client")
	done
	expect_ok a attach-remove "$blob" a mistake
	expect_event a "^\\{\"event\":\"admin_result\",.*\"action\":\"attachment-remove\",.*\"blobID\":\"$blob\"" \
		"${since[a]}" "client a was not told that the file is removed"
	for client in a c; do
		expect_event "$client" "^\\{\"event\":\"attachment_removed\",.*\"blobID\":\"$blob\",.*\"kind\":\"admin\"\\}$" \
			"${since[$client]}" "client $client did not hear that the file is removed"
		refused_the_file "$client" "$why"
	done
	expect_ok a attach-removals
	expect_event a "^\\{\"event\":\"attachment_removals\",.*\"blobID\":\"$blob\"" "${since[a]}" \
		"client a does not see the removal in the log"
	# The newest entry: how many follow it depends on the run before.
	since[log]=$(sed -E 's/^(.*"entries":\[\{[^}]*\}).*/\1/; s/"removedAt":"[^"]*"//' \
		<<<"$last_event" | sed -E 's/[0-9a-f]{32}/ID/g; s/[0-9]+/N/g')
	told_of_removal=$(told_since a "${since[a]}" c "${since[c]}" |
		grep -v '"event":"attachment_removals"')$'\n'${since[log]}
}

# saves_reported WHY: D saves the file through its report, and it is what B sent.
saves_reported() {
	local start
	start=$(lines d)
	expect_ok d report-download "$file_report" 0 "$work_dir/saved.bin"
	expect_event d "\"event\":\"attachment_(done|error)\"," "$start" "$1"
	[[ "$last_event" == *'"event":"attachment_done",'* ]] || fail "$1"
	cmp -s "$file" "$work_dir/saved.bin" || fail "the file client d saved is not client b's"
	rm -f -- "$work_dir/saved.bin"
}

for room in "$secret_room" 1; do
	message_with_file "$room" "nobody minds this file $run_tag"
	deleted_by_b "$room"
	gone_from_disk "nobody reported the message"
	told_unreported=$told_of_delete

	message_with_file "$room" "look at my file $run_tag"
	dstart=$(lines d)
	# C has only so many reports in an hour.
	reporter=c
	[[ "$room" == "$secret_room" ]] || reporter=e
	filed "$reporter" filed room "$room" "$message_id"
	told d false "$dstart" "client d was not told of the report with a file"
	file_report=$report_id
	reads d "$file_report" "$(verified "look at my file $run_tag"),\"files\":\\[\\{\"index\":0,\"name\":\"evidence.bin\",.*\"size\":200000,\"removed\":false" \
		"client d did not see the reported file"
	saves_reported "client d could not save the reported file"
	deleted_by_b "$room"
	[[ "$told_of_delete" == "$told_unreported" ]] ||
		fail "what clients are told shows that the message was reported: $(diff \
			<(printf '%s\n' "$told_unreported") <(printf '%s\n' "$told_of_delete") || true)"
	if [[ "$room" == "$secret_room" ]]; then
		refused_the_file e "Attachment not found"
	else
		refused_the_file e
	fi
	reads d "$file_report" "\"messageDeleted\":true,$(verified "look at my file $run_tag"),\"files\":\\[\\{\"index\":0,.*\"removed\":false" \
		"the report does not say that its file is there still"
	saves_reported "client d could not save the file after client b deleted the message"
	[[ -z "$stored" || -f "$stored" ]] || fail "the reported file is not at $stored any more"

	dstart=$(lines d)
	expect_ok d report-close "$file_report" "seen"
	told d true "$dstart" "client d did not hear the report was closed"
	gone_from_disk "the last open report about it is closed"
	reads d "$file_report" "\"messageDeleted\":true,$(verified "look at my file $run_tag"),\"files\":\\[\\{\"index\":0,.*\"removed\":true" \
		"the closed report does not say that its file is gone" closed
	result=$(client_command d report-download "$file_report" 0 "$work_dir/gone.bin")
	[[ "$result" == '{"ok":false,'* && ! -e "$work_dir/gone.bin" ]] ||
		fail "client d could still save the file of a closed report: $result"
done
echo "==> [reports] files passed"

echo "==> [reports] 3. direct messages: the version that was seen, before and after an edit"
cstart=$(lines c)
start=$(lines b)
expect_ok b dm "$user_c" "nasty words $run_tag"
expect_event c "^\\{\"event\":\"direct_message\",.*\"protection\":\"encrypted\",\"content\":\"nasty words $run_tag\"\\}$" \
	"$cstart" "client c did not get b's encrypted direct message"
nasty=$(json_field "$last_event" id)
expect_event b "^\\{\"event\":\"direct_message\",\"serverID\":1,\"id\":$nasty," "$start" \
	"client b did not see its own direct message"
dstart=$(lines d)
filed c filed dm "$user_b" "$nasty" "in private"
told d false "$dstart" "client d was not told of the direct message's report"
nasty_report=$report_id
cstart=$(lines c)
expect_ok b dm-edit "$user_c" "$nasty" "kind words $run_tag"
expect_event c "^\\{\"event\":\"message_edited\",.*\"messageID\":$nasty,.*\"content\":\"kind words $run_tag\"\\}$" \
	"$cstart" "client c did not see the edit"
reads d "$nasty_report" "\"edited\":false,\"encrypted\":true,\"messageDeleted\":false,$(verified "nasty words $run_tag")" \
	"the report does not show the words from before the edit"
dstart=$(lines d)
filed c filed dm "$user_b" "$nasty"
told d false "$dstart" "client d was not told of the edit's report"
kind_report=$report_id
reads d "$kind_report" "\"edited\":true,\"encrypted\":true,\"messageDeleted\":false,$(verified "kind words $run_tag")" \
	"client d did not read the reported edit"
filed c already_reported dm "$user_b" "$nasty" --original
listed d open "$kind_report" "$nasty_report" "$awful_report"
expect_ok d status
[[ "$last_result" == *"\"openReports\":$((earlier_open + 3))}"* ]] ||
	fail "client d does not count 3 more open reports than the $earlier_open before"
echo "==> [reports] direct messages passed"

# Everything so far was about B, who must know nothing of it. (Later steps let B report.)
# The proof's own names and directory have the word in them, so they go first.
leak=$(sed -E "s#report-[a-z]+-$run_tag##g; s#$work_dir##g" "$work_dir/b.out" |
	grep -i -m1 report || true)
[[ -z "$leak" ]] || fail "client b, whose messages were reported, printed: $leak"

echo "==> [reports] 3a. an admin removes the file from their own reported message"
for room in "$secret_room" 1; do
	why="Attachment removed by an admin"
	message_with_file "$room" "nobody minds a's file $run_tag" a
	removed_by_a
	gone_from_disk "nobody reported a's message"
	told_unreported=$told_of_removal

	message_with_file "$room" "look at a's file $run_tag" a
	dstart=$(lines d)
	reporter=b
	[[ "$room" == "$secret_room" ]] || reporter=e
	filed "$reporter" filed room "$room" "$message_id"
	told d false "$dstart" "client d was not told of the report about a"
	file_report=$report_id
	reads d "$file_report" "$(verified "look at a's file $run_tag"),\"files\":\\[\\{\"index\":0,[^{}]*\"removed\":false" \
		"client d did not see a's reported file"
	dstart=$(lines d)
	removed_by_a
	[[ "$told_of_removal" == "$told_unreported" ]] ||
		fail "what a and c are told shows that a's message was reported: $(diff \
			<(printf '%s\n' "$told_unreported") <(printf '%s\n' "$told_of_removal") || true)"
	if [[ "$room" == "$secret_room" ]]; then
		refused_the_file e "Attachment not found"
	else
		refused_the_file e "$why"
		expect_event d "\"event\":\"attachment_removed\",.*\"blobID\":\"$blob\"" "$dstart" \
			"client d, who is in the room, did not hear of the removal"
	fi
	saves_reported "client d could not save the file after client a removed it"
	reads d "$file_report" "\"messageDeleted\":false,$(verified "look at a's file $run_tag"),\"files\":\\[\\{\"index\":0,[^{}]*\"removed\":false" \
		"the report does not say that a's file is there still"
	saves_reported "client d could not save a's file with the report read again"
	[[ -z "$stored" || -f "$stored" ]] || fail "a's reported file is not at $stored any more"
	dstart=$(lines d)
	expect_ok d report-close "$file_report" "seen"
	told d true "$dstart" "client d did not hear the report about a was closed"
	gone_from_disk "the last open report about a's message is closed"
	reads d "$file_report" "\"messageDeleted\":false,$(verified "look at a's file $run_tag"),\"files\":\\[\\{\"index\":0,[^{}]*\"removed\":true" \
		"the closed report does not say that a's file is gone" closed
done
echo "==> [reports] an admin's own file passed"

echo "==> [reports] 4. moderator: E handles #general, and nothing about itself or an admin"
start=$(lines a)
expect_ok a roles-save 0 none "report-hall-$run_tag"
expect_event a "^\\{\"event\":\"admin_result\",.*\"action\":\"role-save\"," "$start" \
	"client a got no admin_result for the role"
hall_role=$(json_field "$last_event" roleID)
everyone=send,speak,attach-files,share-camera,share-screen
expect_ok a room-permissions-set 1 "$everyone" "$hall_role=manage-messages"
estart=$(lines e)
expect_ok a roles-assign "$user_e" "$hall_role"
expect_event e "^\\{\"event\":\"message_report_count\",.*\"openCount\":[0-9]+\\}$" "$estart" \
	"client e, a moderator now, did not ask for its open reports"
# Those from before in #general; the lists below show that none of this proof's is among them.
earlier_hall=$(json_field "$last_event" openCount)
listed e open
said b c 1 "spam $run_tag"
spam=$message_id
estart=$(lines e)
filed c filed room 1 "$spam" "advertising"
told e false "$estart" "client e was not told of the report in #general"
spam_report=$report_id
reads e "$spam_report" "\"encrypted\":false,\"messageDeleted\":false,$(verified "spam $run_tag")" \
	"client e did not read the report"
listed e open "$spam_report"
said e b 1 "from the moderator $run_tag"
dstart=$(lines d)
filed b filed room 1 "$message_id" "abuses the role"
told d false "$dstart" "client d was not told of the report about e"
about_e=$report_id
said a b 1 "from the admin $run_tag"
dstart=$(lines d)
filed b filed room 1 "$message_id"
told d false "$dstart" "client d was not told of the report about a"
about_a=$report_id
listed e open "$spam_report"
listed a open "$about_e" "$spam_report" "$kind_report" "$nasty_report" "$awful_report"
listed d open "$about_a" "$about_e" "$spam_report" "$kind_report" "$nasty_report" "$awful_report"
for report in "$about_e" "$about_a" "$nasty_report"; do
	start=$(lines e)
	expect_ok e report-close "$report" "nothing to see"
	expect_event e "^\\{\"event\":\"protocol_error\",\"serverID\":1,\"message\":\"Report not found\"," \
		"$start" "client e was not refused closing report $report"
done
dstart=$(lines d)
expect_ok e report-close "$spam_report" "warned b $run_tag"
told d true "$dstart" "client d did not hear the report was closed"
[[ "$report_id" == "$spam_report" ]] || fail "client d heard of report $report_id, not $spam_report"
reads d "$spam_report" "$(verified "spam $run_tag"),\"files\":\\[\\],.*\"closedByID\":$user_e,\"closedAt\":\"[^\"]+\",\"note\":\"warned b $run_tag\"" \
	"client d does not see who closed it and why" closed
expect_ok e status
[[ "$last_result" == *"\"openReports\":$earlier_hall}"* ]] ||
	fail "client e still counts the closed report"

# Rank (#113): two moderators with one role do not handle reports about each other.
estart=$(lines e)
cstart=$(lines c)
expect_ok a roles-assign "$user_c" "$hall_role"
expect_event c "^\\{\"event\":\"message_report_count\"," "$cstart" \
	"client c, a moderator now, did not ask for its open reports"
# E has the list, so it asks for that and not for the count alone.
expect_event e "^\\{\"event\":\"message_reports\",.*\"openCount\":$earlier_hall[,}]" "$estart" \
	"client e did not ask again with another moderator beside it"
said c b 1 "from an equal $run_tag"
dstart=$(lines d)
filed b filed room 1 "$message_id" "of one rank"
told d false "$dstart" "client d was not told of the report about c"
about_c=$report_id
listed e open
start=$(lines e)
expect_ok e report-close "$about_c"
expect_event e "^\\{\"event\":\"protocol_error\",\"serverID\":1,\"message\":\"Report not found\"," \
	"$start" "client e was not refused closing a report about its equal"
estart=$(lines e)
expect_ok a roles-assign "$user_c" none
expect_event e \
	"^\\{\"event\":\"message_reports\",.*\"openCount\":$((earlier_hall + 1))[,}]" "$estart" \
	"client e did not ask again once client c ranked below it"
listed e open "$about_c"
dstart=$(lines d)
expect_ok e report-close "$about_c"
told d true "$dstart" "client d did not hear that e closed the report about c"

# Kick and ban whom a report is about: like any other, they are in the moderation log.
estart=$(lines e)
expect_ok a roles-save "$hall_role" kick-members,ban-members "report-hall-$run_tag"
expect_event e "^\\{\"event\":\"account_updated\",.*\"kick-members\"" "$estart" \
	"client e's role did not get Kick people"
said f c 1 "worse $run_tag"
estart=$(lines e)
filed c filed room 1 "$message_id"
told e false "$estart" "client e was not told of the report about f"
about_f=$report_id
reads e "$about_f" "\"senderID\":$user_f,.*$(verified "worse $run_tag")" \
	"client e did not read the report about f"
for action in kick ban; do
	start=$(lines f)
	expect_ok e "admin-$action" "$user_f" "$action after report $about_f"
	expect_event f \
		"^\\{\"event\":\"session_ended\",.*\"reason\":\"$action after report $about_f\"" "$start" \
		"client f's session was not ended by the $action"
	[[ "$action" == ban ]] || reconnect_client f
done
start=$(lines a)
expect_ok a moderation-log
expect_event a "^\\{\"event\":\"moderation_log\"," "$start" "client a got no moderation log"
# The two newest entries. No head in this pipe: under --all the page is full, and head would end
# grep with SIGPIPE.
logged=$(grep -oE '\{"id":[0-9]+,"action"[^}]*\}' <<<"$last_event" |
	sed -E 's/.*"action":"([^"]*)".*"actorID":([0-9]+),.*"targetID":([0-9]+),.*"reason":"([^"]*)".*/\1 \2 \3 \4/')
logged=$(head -n 2 <<<"$logged")
[[ "$logged" == "ban $user_e $user_f ban after report $about_f
kick $user_e $user_f kick after report $about_f" ]] ||
	fail "the moderation log does not end with e's kick and ban of f: $logged"
# What a banned account said is still reported, and still E's to handle.
listed e open "$about_f"
expect_ok e report-close "$about_f" "banned"
stop_client f

# A closed report does not block a new one, and the one who files may handle it as well.
estart=$(lines e)
filed c filed room 1 "$spam" "again"
told e false "$estart" "client e was not told of the second report"
again_report=$report_id
# Being told of it is not having it: the client asks for the list after that, and deletes only what
# is in there.
listed e open "$again_report"
start=$(lines c)
expect_ok e report-delete "$again_report"
expect_event c "^\\{\"event\":\"message_deleted\",.*\"messageID\":$spam,.*\"removedByServer\":true\\}$" \
	"$start" "client c did not see the moderator's delete"
reads e "$again_report" "\"messageDeleted\":true,$(verified "spam $run_tag")" \
	"the report does not outlive the moderator's delete"
start=$(lines e)
expect_ok a roles-assign "$user_e" none
expect_event e "^\\{\"event\":\"room_list\"," "$start" "client e got no room list without the role"
expect_ok e status
[[ "$last_result" == *'"openReports":0}'* ]] || fail "client e keeps its reports without the role"
result=$(client_command e reports open)
[[ "$result" == *"handles no reports"* ]] || fail "client e may still ask for reports: $result"
echo "==> [reports] moderator passed"

echo "==> [reports] 5. refusals"
said c b 1 "my own $run_tag"
result=$(client_command c msg-report room 1 "$message_id")
[[ "$result" == *"This is your own message"* ]] || fail "client c could report itself: $result"
said b c 1 "twice $run_tag"
filed c filed room 1 "$message_id"
filed c already_reported room 1 "$message_id"
echo "==> [reports] refusals passed"

echo "==> [reports] 6. forged reports read \"not verified\" and show no text"
said b c "$secret_room" "never opened $run_tag"
dstart=$(lines d)
filed c filed room "$secret_room" "$message_id" --forge-key
told d false "$dstart" "client d was not told of the forged report"
reads d "$report_id" '"check":"not_verified","verdict":"wrong_key","content":""' \
	"a report with a key that does not open the message was not refused by client d"
# The same for an encrypted direct message. B reports it: C has used up its reports of this hour.
bstart=$(lines b)
expect_ok c dm "$user_b" "never opened either $run_tag"
expect_event b "^\\{\"event\":\"direct_message\",.*\"protection\":\"encrypted\",\"content\":\"never opened either $run_tag\"\\}$" \
	"$bstart" "client b did not get c's encrypted direct message"
unopened=$(json_field "$last_event" id)
dstart=$(lines d)
filed b filed dm "$user_c" "$unopened" --forge-key
told d false "$dstart" "client d was not told of the forged direct message's report"
reads d "$report_id" '"check":"not_verified","verdict":"wrong_key","content":""' \
	"a direct message's report with a key that does not open it was not refused by client d"
if grep -qF "never opened" "$work_dir/d.out"; then
	fail "client d printed the text of a report whose key does not open it"
fi
said b c 1 "harmless $run_tag"
dstart=$(lines d)
filed c filed room 1 "$message_id"
told d false "$dstart" "client d was not told of the plaintext report"
altered=$report_id
reads d "$altered" "$(verified "harmless $run_tag")" "client d did not read the report"
run_sql "UPDATE message_reports SET content = 'altered $run_tag' WHERE id = $altered"
reads d "$altered" '"check":"not_verified","verdict":"not_signed","content":""' \
	"client d believed words the server changed"
run_sql "UPDATE message_reports SET content = 'harmless $run_tag', sender_user_id = $user_e
	WHERE id = $altered"
reads d "$altered" '"check":"not_verified","verdict":"not_signed","content":""' \
	"client d believed another sender's name"
if grep -qF "altered $run_tag" "$work_dir/d.out"; then
	fail "client d printed the words the server made up"
fi
echo "==> [reports] forged reports passed"

if [[ -n "${HAYCHAT_SERVER_LOG:-}" ]]; then
	[[ -s "$HAYCHAT_SERVER_LOG" ]] || fail "no server log at $HAYCHAT_SERVER_LOG"
	grep -qF "Report $spam_report filed" "$HAYCHAT_SERVER_LOG" ||
		fail "the server's log does not mention report $spam_report"
	for text in "awful words" "nasty words" "spam" "please look at this" "advertising" "warned b"; do
		if grep -qF -- "$text $run_tag" "$HAYCHAT_SERVER_LOG"; then
			fail "the server's log carries a report's text: $text"
		fi
	done
	echo "==> [reports] the server's log names reports by ID only"
fi

for client in a b c d e; do
	stop_client "$client"
done
echo "==> [reports] all steps passed"
