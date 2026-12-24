#!/usr/bin/env bash
set -euo pipefail

# Live proof of pictures in the chat (#142, docs/plan/2026-12-24-image-previews.md sections 4 to 6)
# with headless clients (docs/testing-harness.md "Pictures"). A headless client has no window, so
# picture-view says which conversation is in view, and the picture_* events and the `pictures`
# command say what is in memory, with its SHA-256. In parts 1 to 5 no picture is decoded, so the
# large ones are random bytes with a picture's name, sent --as-is. What the window makes of it all
# is in dev/ui-pictures-smoke.sh.
#
#   1. unknown:   A, a stranger to B, sends a photo in an encrypted direct message. In view it
#                 waits for B (rule ask) and nothing loads. A, who wrote it, has it loaded. B
#                 answers, and it loads: the bytes are the photo's. After a restart B's answer in
#                 the history is enough (the harness does not save config.json). B switches A off:
#                 A's next photo waits, also after B writes again, until B switches A on. The
#                 messages state the photos' sizes as shown (protocol 52), sealed here, signed in
#                 #general below, and still do in the history.
#   2. public:    registration is Open, so a photo in #general waits. A closes sign-up and it
#                 loads; A opens it again: the loaded one stays, and the next photo waits until B
#                 chooses Always load pictures here for the room.
#   3. slots:     an encrypted room with four large pictures in view and three saves asked for as
#                 soon as two pictures are loading, which is one more than the four downloads a
#                 session may have. The third save has its slot before another has ended, because
#                 a picture gave way, no more than two pictures load at once, and all seven files
#                 arrive whole. Meanwhile A and B measure their chat's echo as dev/attachment-proof.sh does.
#   4. save:      saving a loaded picture writes the file from memory.
#   5. gone:      A, an admin, removes a picture while B loads it: B stops, and nothing of it is
#                 loaded. A picture that is loaded goes when it is removed, when its message is
#                 deleted, and with the room when A takes B out of it. A ban drops the rest.
#   6. shown:     C decodes the pictures in view (picture-decode). Each format arrives with the
#                 pixels it should have, a large one fitted into the space in the chat. One whose
#                 message states another size gets that space and no more, and one whose own header
#                 lies cannot be shown, after which the next is. Then C runs the decoder's test
#                 build, which crashes when a "picture" asks for it: after three of A's, A's next
#                 picture waits for C, who may still ask for it, while D's loads by itself.
#
# It needs registration to be Open when it starts, which is what dev/live-proof.sh's server is, and
# puts it back also when it fails. It builds the picture decoder next to its client: nothing loads
# where pictures cannot be shown.
#
# Usage: dev/picture-proof.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=60
smoke_label=pictures
p95_limit_ms=${ATTACHMENT_PROOF_P95_LIMIT_MS:-250}

work_dir=$(mktemp -d -t haychat-pictures.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}
original_mode=""

declare -A client_pid=()
declare -A client_fd=()

proof_psql() {
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" "$@"
}

on_exit() {
	local status=$? client
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	# Whatever happened, the next proof finds the server in the mode it started in.
	if [[ -n "$original_mode" ]]; then
		proof_psql -c "UPDATE server_settings SET registration_mode = $original_mode" \
			>/dev/null || echo "could not restore the registration mode" >&2
	fi
	[[ $status -eq 0 ]] || print_client_output
	rm -rf -- "$work_dir"
	exit "$status"
}
trap on_exit EXIT

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

# json_field LINE KEY: the value of a string or number field of one JSON line.
json_field() {
	local line=$1 key=$2
	sed -nE "s/.*\"$key\":(\"([^\"]*)\"|([-0-9.e+]+)).*/\2\3/p" <<<"$line"
}

lines() {
	wc -l <"$work_dir/$1.out"
}

sha_of() {
	sha256sum "$1" | cut -d' ' -f1
}

# expect_event CLIENT REGEX START: waits for a matching line after START and prints it.
expect_event() {
	local client=$1 pattern=$2 start=$3 line
	line=$(wait_for_match "$client" "$pattern" "$start") || fail "client $client: no $pattern"
	echo "    $client< $line" >&2
	printf '%s\n' "$line"
}

# expect_none CLIENT REGEX START: no line after START matches.
expect_none() {
	local client=$1 pattern=$2 start=$3 line
	line=$(tail -n "+$((start + 1))" "$work_dir/$client.out" | grep -E -m1 -- "$pattern" || true)
	[[ -z "$line" ]] || fail "client $client: did not expect $line"
}

user_id() {
	local client=$1 nickname=$2
	expect_ok "$client" users >&2
	[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$nickname\", ]] ||
		fail "client $client's users do not list $nickname"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# send_file TARGET FILE [OPTION]: A uploads FILE and sends it with a message to a room or @USER,
# and B hears of it. The message's ID ends up in sent_message, and the size that it states for its
# picture in sent_size.
send_file() {
	local target=$1 file=$2 option=${3:-} start id line blob
	start=$(lines a)
	expect_ok a "attach-upload $target ${option:+$option }$file"
	id=$(json_field "$last_result" id)
	line=$(expect_event a "\"event\":\"attachment_done\",\"serverID\":[0-9]+,\"id\":$id," "$start")
	blob=$(json_field "$line" blobID)
	sent_blob=$blob
	start=$(lines b)
	if [[ "$target" == @* ]]; then
		expect_ok a "dm ${target#@} --attach $blob"
		line=$(expect_event b "\"event\":\"direct_message\".*\"blobID\":\"$blob\"" "$start")
		sent_message=$(json_field "$line" id)
	else
		expect_ok a "send $target --attach $blob"
		line=$(expect_event b "\"event\":\"room_(chat|opened)\".*\"blobID\":\"$blob\"" "$start")
		sent_message=$(json_field "$line" messageID)
	fi
	sent_size=$(size_in "$line")
}

# size_in LINE: the picture's size that the (last) file in a message's JSON states.
size_in() {
	echo "$(json_field "$1" width)x$(json_field "$1" height)"
}

# expect_size WHAT SIZE EXPECTED
expect_size() {
	[[ "$2" == "$3" ]] || fail "$1: expected the picture's size to be $3, got $2"
}

# picture_of CLIENT MESSAGE: what `pictures` lists for the message's first file.
picture_of() {
	local client=$1 message=$2 line
	line=$(client_command "$client" pictures) || fail "client $client: no answer to pictures"
	grep -oE "\{\"roomID\":[^}]*\"messageID\":$message,[^}]*\}" <<<"$line" || true
}

# expect_picture CLIENT MESSAGE RULE STATUS
expect_picture() {
	local client=$1 message=$2 rule=$3 status=$4 picture
	picture=$(picture_of "$client" "$message")
	echo "    $client: ${picture:-message $message has no picture}"
	[[ "$picture" == *"\"rule\":\"$rule\",\"status\":\"$status\""* ]] ||
		fail "client $client: expected message $message to be $rule and $status"
}

# expect_loaded CLIENT MESSAGE FILE START: the picture came into memory, and it is FILE.
expect_loaded() {
	local client=$1 message=$2 file=$3 start=$4 line
	line=$(expect_event "$client" "\"event\":\"picture_loaded\".*\"messageID\":$message," "$start")
	[[ "$(json_field "$line" sha256)" == "$(sha_of "$file")" &&
		"$(json_field "$line" size)" == "$(stat -c %s "$file")" ]] ||
		fail "client $client: the picture of message $message is not $file: $line"
}

# expect_waiting CLIENT MESSAGE: in view for a second, it still waits for the user.
expect_waiting() {
	local client=$1 message=$2 start
	start=$(lines "$client")
	expect_ok "$client" sleep 1000
	expect_none "$client" '"event":"picture_loaded"' "$start"
	expect_picture "$client" "$message" ask none
}

set_mode() {
	local mode=$1 client starts
	declare -A starts=([a]=$(lines a) [b]=$(lines b))
	expect_ok a registration-mode "$mode"
	for client in a b; do
		expect_event "$client" \
			"^\\{\"event\":\"registration_mode\",\"serverID\":[0-9]+,\"mode\":\"$mode\"\\}$" \
			"${starts[$client]}" >/dev/null
	done
}

# send_line CLIENT COMMAND...: sends a command without waiting; prints the output line count
# before it.
send_line() {
	local client=$1 start
	shift
	start=$(lines "$client")
	printf '%s\n' "$*" >&"${client_fd[$client]}"
	echo "$start"
}

# latency_result LABEL CLIENT START COUNT: the chat-latency result after START.
latency_result() {
	local label=$1 client=$2 start=$3 count=$4 line p95
	line=$(wait_for_line "$client" '"cmd":"chat-latency"' "$start") ||
		fail "no chat-latency result from $client ($label)"
	[[ "$line" == '{"ok":true,'* && "$(json_field "$line" received)" == "$count" ]] ||
		fail "chat-latency failed on $client: $line"
	p95=$(json_field "$line" p95MS)
	printf '[pictures] latency %-9s client %s: p50 %.1f ms p95 %.1f ms max %.1f ms\n' \
		"$label" "$client" "$(json_field "$line" p50MS)" "$p95" "$(json_field "$line" maxMS)"
	if [[ $label != baseline ]] && awk -v p="$p95" -v l="$p95_limit_ms" 'BEGIN{exit !(p > l)}'; then
		fail "client $client p95 $p95 ms during $label is over ${p95_limit_ms} ms"
	fi
}

cd "$repo_dir"
command -v psql >/dev/null 2>&1 || fail "the picture proof needs psql on PATH"
original_mode=$(proof_psql -c "SELECT registration_mode FROM server_settings")
[[ "$original_mode" == 1 ]] || fail "registration must be Open, found mode '$original_mode'"

echo "==> [pictures] building the client and the picture decoder"
odin build client -out:"$client_bin"
odin build picture-decoder -o:speed -out:"$work_dir/haychat-picture-decoder"
crashing_decoder="$work_dir/hc-pic-crashes"
odin build picture-decoder -o:speed -define:HAYCHAT_TEST_PICTURE_ATTEMPTS=true \
	-out:"$crashing_decoder"

photo_dir="$repo_dir/client/picture/testdata"
start_client a "pic-a-$run_tag"
start_client b "pic-b-$run_tag"
expect_connected a
expect_connected b
make_admin "pic-a-$run_tag"
reconnect_client a
a_id=$(user_id b "pic-a-$run_tag")
b_id=$(user_id a "pic-b-$run_tag")

# decoder_ready CLIENT: the first question starts the decoder's check, which takes a moment.
decoder_ready() {
	local client=$1 deadline=$((SECONDS + command_timeout_secs))
	while true; do
		expect_ok "$client" pictures
		[[ "$last_result" == *'"decoder":"Checking"'* ]] || break
		((SECONDS < deadline)) || break
		sleep 0.1
	done
	[[ "$last_result" == *'"decoder":"Ready"'* ]] ||
		fail "client $client cannot show pictures here: $last_result"
}
decoder_ready a
decoder_ready b

echo "==> [pictures] 1. a direct conversation loads nothing until B has written"
start=$(lines b)
expect_ok a "dm $b_id look at this"
expect_event b '"event":"direct_message".*"content":"look at this"}' "$start" >/dev/null
# A photo goes without its details (#287), so B gets the cleaned one.
send_file "@$b_id" "$photo_dir/photo.jpg"
direct_message=$sent_message
# The file says 24x16 and to turn it.
expect_size "a sealed message" "$sent_size" 16x24
expect_ok b "picture-view @$a_id"
expect_waiting b "$direct_message"
astart=$(lines a)
expect_ok a "picture-view @$b_id"
expect_loaded a "$direct_message" "$photo_dir/photo.clean.jpg" "$astart"
start=$(lines b)
expect_ok b "dm $a_id nice"
expect_loaded b "$direct_message" "$photo_dir/photo.clean.jpg" "$start"
expect_picture b "$direct_message" auto loaded
start=$(lines b)
expect_ok b "picture-view off"
expect_ok b sleep 300
expect_none b '"event":"picture_dropped"' "$start"

terminate_client b
rm -- "$work_dir/b.in"
start_client b "pic-b-$run_tag"
expect_connected b
start=$(lines b)
expect_ok b "dm-history $a_id"
line=$(expect_event b '"event":"direct_history"' "$start")
expect_size "the history" "$(size_in "$line")" 16x24
expect_ok b "picture-view @$a_id"
expect_loaded b "$direct_message" "$photo_dir/photo.clean.jpg" "$start"
# Switched off by the user it stays off, also when they write.
expect_ok b "picture-auto @$a_id off"
expect_ok b "dm $a_id stop it"
send_file "@$b_id" "$photo_dir/photo.png"
expect_waiting b "$sent_message"
start=$(lines b)
expect_ok b "picture-auto @$a_id on"
expect_loaded b "$sent_message" "$photo_dir/photo.clean.png" "$start"

echo "==> [pictures] 2. a Public room waits while anyone can sign up"
send_file 1 "$photo_dir/photo.png"
first_public=$sent_message
expect_size "a signed message" "$sent_size" 16x24
expect_ok b "picture-view 1"
expect_waiting b "$first_public"
# But not for A, whose own it is.
astart=$(lines a)
expect_ok a "picture-view 1"
expect_loaded a "$first_public" "$photo_dir/photo.clean.png" "$astart"
expect_picture a "$first_public" auto loaded
expect_ok a "picture-view off"
start=$(lines b)
set_mode invite
expect_loaded b "$first_public" "$photo_dir/photo.clean.png" "$start"
set_mode open
send_file 1 "$photo_dir/photo.webp"
second_public=$sent_message
expect_waiting b "$second_public"
expect_picture b "$first_public" ask loaded
start=$(lines b)
expect_ok b "picture-auto 1 on"
expect_loaded b "$second_public" "$photo_dir/photo.clean.webp" "$start"

echo "==> [pictures] 3. four pictures and three saves at once in an encrypted room"
start=$(lines a)
expect_ok a room-create "text,admin-invite,encrypted,managers=none" "pictures-$run_tag"
line=$(expect_event a "\"event\":\"room_created\".*\"name\":\"pictures-$run_tag\"" "$start")
room_id=$(json_field "$line" roomID)
expect_event a "\"event\":\"room_log\",\"serverID\":[0-9]+,\"roomID\":$room_id,\"status\":\"verified\",\"logVersion\":1," \
	"$start" >/dev/null
start=$(lines b)
expect_ok a room-add "$room_id" "$b_id"
expect_event b "\"event\":\"room_log\",\"serverID\":[0-9]+,\"roomID\":$room_id,\"status\":\"verified\",\"logVersion\":2," \
	"$start" >/dev/null
declare -a memes=() memes_sent=() saves=() saves_sent=()
for index in 0 1 2; do
	saves+=("$work_dir/save-$index.bin")
	head -c $((10 * 1024 * 1024 + index)) /dev/urandom >"${saves[index]}"
	send_file "$room_id" "${saves[index]}"
	saves_sent+=("$sent_message")
done
for index in 0 1 2 3; do
	memes+=("$work_dir/meme-$index.png")
	head -c $((6 * 1024 * 1024 + index)) /dev/urandom >"${memes[index]}"
	send_file "$room_id" "${memes[index]}" --as-is
	expect_size "a file that is no picture" "$sent_size" 0x0
	memes_sent+=("$sent_message")
done

for client in a b; do
	start=$(send_line "$client" "chat-latency 1 40 50")
	latency_result baseline "$client" "$start" 40
done
transfers_start=$(lines b)
expect_ok b "picture-view $room_id"
most_loading=0
# count_loading: how many pictures load now, in loading, and the most there were in most_loading.
count_loading() {
	pictures_line=$(client_command b pictures) || fail "no answer to pictures"
	loading=$({ grep -oF '"status":"loading"' <<<"$pictures_line" || true; } | wc -l)
	((loading <= most_loading)) || most_loading=$loading
}
deadline=$((SECONDS + command_timeout_secs))
# With bytes there, the server has answered both.
until count_loading && ((loading == 2)) &&
	[[ "$pictures_line" =~ \"status\":\"loading\",\"asked\":false,\"bytes\":[1-9] ]]; do
	((SECONDS < deadline)) || fail "two pictures never loaded at once"
	sleep 0.05
done
declare -a save_ids=()
for index in 0 1 2; do
	expect_ok b "attach-download $room_id ${saves_sent[index]} 0 $work_dir/saved-$index.bin"
	save_ids+=("$(json_field "$last_result" id)")
done
# The server answers a download it has a slot for with a first progress line. The third save has
# that answer before any other has ended: it did not wait, a picture gave way. (The bytes come one
# file after the other: a session's downloads share its pace.)
for index in 0 1 2; do
	expect_event b "\"event\":\"attachment_progress\",\"serverID\":[0-9]+,\"id\":${save_ids[index]}," \
		"$transfers_start" >/dev/null
done
# first_line REGEX: where B's first matching line since the pictures came into view is, or 0.
first_line() {
	local found
	found=$(tail -n "+$((transfers_start + 1))" "$work_dir/b.out" | grep -nE -m1 -- "$1" || true)
	found=${found%%:*}
	echo "${found:-0}"
}
first_ended=$(first_line '"event":"attachment_(done|error)"')
third_started=$(first_line "\"event\":\"attachment_progress\",\"serverID\":[0-9]+,\"id\":${save_ids[2]},")
((first_ended == 0 || third_started < first_ended)) ||
	fail "the third save waited for another transfer to end"
count_loading
((loading <= 1)) || fail "expected a picture to give its slot to the third save"
start_a=$(send_line a "chat-latency 1 120 50")
start_b=$(send_line b "chat-latency 1 120 50")
latency_result transfers a "$start_a" 120
latency_result transfers b "$start_b" 120
for index in 0 1 2; do
	expect_event b "\"event\":\"attachment_done\",\"serverID\":[0-9]+,\"id\":${save_ids[index]}," \
		"$transfers_start" >/dev/null
	cmp "$work_dir/saved-$index.bin" "${saves[index]}" || fail "save $index differs"
done
deadline=$((SECONDS + command_timeout_secs))
while true; do
	count_loading
	((loading > 0)) || break
	((SECONDS < deadline)) || fail "the pictures did not finish loading"
	sleep 0.1
done
for index in 0 1 2 3; do
	expect_loaded b "${memes_sent[index]}" "${memes[index]}" "$transfers_start"
done
((most_loading == 2)) || fail "expected at most two pictures at once, saw $most_loading"

echo "==> [pictures] 4. saving a loaded picture"
start=$(lines b)
expect_ok b "attach-download $room_id ${memes_sent[0]} 0 $work_dir/saved-meme.png"
expect_event b '"event":"attachment_done".*saved-meme.png' "$start" >/dev/null
cmp "$work_dir/saved-meme.png" "${memes[0]}" || fail "the picture saved from memory differs"

echo "==> [pictures] 5. pictures that go"
# Removed while it loads: a picture of this size takes more than a second.
start=$(lines b)
head -c $((9 * 1024 * 1024)) /dev/urandom >"$work_dir/removed.png"
send_file "$room_id" "$work_dir/removed.png" --as-is
removed_message=$sent_message
deadline=$((SECONDS + command_timeout_secs))
until [[ "$(picture_of b "$removed_message")" =~ \"status\":\"loading\".*\"bytes\":[1-9] ]]; do
	((SECONDS < deadline)) || fail "the picture never loaded"
	sleep 0.05
done
expect_ok a "attach-remove $sent_blob"
expect_event b "\"event\":\"picture_dropped\".*\"messageID\":$removed_message,.*\"was\":\"loading\"" \
	"$start" >/dev/null
expect_ok b sleep 3000
expect_none b "\"event\":\"picture_loaded\".*\"messageID\":$removed_message," "$start"
expect_picture b "$removed_message" none none
# expect_dropped MESSAGE START: the loaded picture of MESSAGE is gone.
expect_dropped() {
	expect_event b "\"event\":\"picture_dropped\".*\"messageID\":$1,.*\"was\":\"loaded\"" "$2" \
		>/dev/null
	[[ "$(picture_of b "$1")" != *'"status":"loaded"'* ]] || fail "message $1 is still loaded"
}
start=$(lines b)
expect_ok a msg-delete "$room_id" "${memes_sent[0]}"
expect_dropped "${memes_sent[0]}" "$start"
start=$(lines b)
line=$(picture_of b "${memes_sent[1]}")
expect_ok a "attach-remove $(json_field "$line" blobID)"
expect_dropped "${memes_sent[1]}" "$start"
start=$(lines b)
expect_ok a room-remove "$room_id" "$b_id"
expect_dropped "${memes_sent[2]}" "$start"
expect_dropped "${memes_sent[3]}" "$start"
expect_picture b "$direct_message" auto loaded
start=$(lines b)
expect_ok a admin-ban "$b_id" the end of the picture proof
expect_dropped "$direct_message" "$start"
expect_dropped "$first_public" "$start"
expect_dropped "$second_public" "$start"

echo "==> [pictures] 6. decoded pictures"
decoded_dir="$repo_dir/picture-decoder/testdata"
quarters="$work_dir/quarters.png"
quarters() {
	python3 -I "$repo_dir/dev/tools/picture-quarters.py" "$@"
}
quarters make 920x640 "$quarters"
start_client c "pic-c-$run_tag"
start_client d "pic-d-$run_tag"
expect_connected c
expect_connected d
decoder_ready c
start=$(lines a)
expect_ok a room-create "text,admin-invite" "shown-$run_tag"
line=$(expect_event a "\"event\":\"room_created\".*\"name\":\"shown-$run_tag\"" "$start")
room_id=$(json_field "$line" roomID)
for client in c d; do
	start=$(lines "$client")
	expect_ok a room-add "$room_id" "$(user_id a "pic-$client-$run_tag")"
	expect_event "$client" \
		"\"event\":\"room_membership\",.*\"roomID\":$room_id,.*\"joined\":true" "$start" >/dev/null
done

# post SENDER FILE [SIZE]: SENDER sends FILE as it is to the room, and with SIZE the message states
# that one for it. The message's ID ends up in sent_message.
post() {
	local sender=$1 file=$2 size=${3:-} start id line blob
	start=$(lines "$sender")
	expect_ok "$sender" "attach-upload $room_id --as-is $file"
	id=$(json_field "$last_result" id)
	line=$(expect_event "$sender" \
		"\"event\":\"attachment_done\",\"serverID\":[0-9]+,\"id\":$id," "$start")
	blob=$(json_field "$line" blobID)
	[[ -z "$size" ]] || expect_ok "$sender" "attach-picture-size $blob $size"
	start=$(lines c)
	expect_ok "$sender" "send $room_id --attach $blob"
	line=$(expect_event c "\"event\":\"room_(chat|opened)\".*\"blobID\":\"$blob\"" "$start")
	sent_message=$(json_field "$line" messageID)
}

# expect_shown MESSAGE START SIZE REAL_SIZE [SHA256]: C decoded that picture into SIZE.
expect_shown() {
	local message=$1 start=$2 size=$3 real=$4 sha=${5:-} line
	line=$(expect_event c "\"event\":\"picture_shown\".*\"messageID\":$message," "$start")
	[[ "$(size_in "$line")" == "$size" &&
		"$(json_field "$line" realWidth)x$(json_field "$line" realHeight)" == "$real" ]] ||
		fail "expected $size of a picture of $real: $line"
	[[ -z "$sha" || "$(json_field "$line" sha256)" == "$sha" ]] ||
		fail "the pixels are not the picture's: $line"
	shown_line=$line
}

# expect_broken MESSAGE START: C cannot show it, and does not try again.
expect_broken() {
	local message=$1 start=$2 line
	line=$(expect_event c "\"event\":\"picture_failed\".*\"messageID\":$message," "$start")
	[[ "$(json_field "$line" error)" == "This picture could not be shown" ]] ||
		fail "expected a picture that cannot be shown: $line"
}

first_pixels() {
	head -c $((32 * 24 * 4)) "$1" | sha256sum | cut -d' ' -f1
}

expect_ok c picture-decode on
expect_ok c "picture-view $room_id"
start=$(lines c)
post a "$decoded_dir/png-rgba.png"
expect_shown "$sent_message" "$start" 32x24 32x24 "$(first_pixels "$decoded_dir/png-rgba.rgba")"
post a "$decoded_dir/gif-keep.gif"
expect_shown "$sent_message" "$start" 32x24 32x24 "$(first_pixels "$decoded_dir/gif-keep.rgba")"
[[ "$shown_line" == *'"animated":true'* ]] || fail "expected more than one picture: $shown_line"
post a "$decoded_dir/webp-lossless.webp"
expect_shown "$sent_message" "$start" 32x24 32x24 \
	"$(first_pixels "$decoded_dir/webp-lossless.rgba")"
# Decoders of JPEG round differently, so only its size is compared: 24x16, to be turned.
post a "$photo_dir/photo.jpg"
expect_shown "$sent_message" "$start" 16x24 16x24
post a "$quarters"
expect_shown "$sent_message" "$start" 460x320 920x640 "$(quarters sha256 460x320)"

echo "    a message that lies about its picture's size"
start=$(lines c)
post a "$quarters" 65535x1
expect_picture c "$sent_message" too_large none
post a "$quarters" 9000x9
expect_shown "$sent_message" "$start" 1x1 920x640
post a "$quarters" 46x32
expect_shown "$sent_message" "$start" 46x32 920x640 "$(quarters sha256 46x32)"

echo "    a picture whose own header lies, and one that ends early"
quarters claim 460x320 "$quarters" "$work_dir/lie.png"
head -c 3000 "$quarters" >"$work_dir/cut.png"
start=$(lines c)
for file in lie cut; do
	post a "$work_dir/$file.png"
	expect_broken "$sent_message" "$start"
done
post a "$quarters"
expect_shown "$sent_message" "$start" 460x320 920x640

echo "    three that crash the decoder"
terminate_client c
rm -- "$work_dir/c.in"
export HAYCHAT_PICTURE_DECODER=$crashing_decoder
start_client c "pic-c-$run_tag"
unset HAYCHAT_PICTURE_DECODER
expect_connected c
decoder_ready c
expect_ok c picture-decode on
expect_ok c "picture-view $room_id"
printf 'HAYCHAT_TEST_ATTEMPT\015' >"$work_dir/crash.png" # 13 is Attempt.BadWrite
for _ in 1 2 3; do
	start=$(lines c)
	post a "$work_dir/crash.png"
	expect_broken "$sent_message" "$start"
done
post a "$quarters"
expect_waiting c "$sent_message"
start=$(lines c)
expect_ok c "picture-show $room_id $sent_message 0"
expect_shown "$sent_message" "$start" 460x320 920x640
start=$(lines c)
post d "$quarters"
expect_shown "$sent_message" "$start" 460x320 920x640

echo "==> [pictures] ok"
