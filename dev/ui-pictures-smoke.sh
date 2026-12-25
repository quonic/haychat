#!/usr/bin/env bash
set -euo pipefail

# Smoke test for pictures in the real window (#142, docs/plan/2026-12-24-image-previews.md
# section 6; docs/testing-harness.md, "GUI Automation"), beside dev/ui-smoke.sh, which has the rest
# of the window. A headless "bob" sends pictures, and alice's window runs from a generated
# --ui-script on SDL's offscreen video driver. The picture is one of four coloured quarters, the
# last of them transparent, and its colours are read back from the screenshots.
#
#   1. In #general, a Public room while anyone can sign up, bob's picture waits for alice. She goes
#      to it with Alt+Up, opens its menu with Shift+F10, and shows it with Return. The message
#      above it stays where it was.
#   2. With Load pictures automatically off in Settings, those in bob's own room wait too, and she
#      shows one with its button. With the setting on again the others come by themselves: one that
#      ends early says that it cannot be shown.
#   3. A GIF of three colours plays, stands still and draws nothing while a menu is open, goes on,
#      and is stopped by a click and let go on from its menu. With Play GIFs off, the one that bob
#      sends then stands until the setting is on again.
#   4. A click shows a picture larger, with every pixel it has, below HayChat's own bar, from which
#      she saves it. With Alt+Up, Return and Left she gets to the GIF, which plays there until
#      Space stops it.
#   5. She removes a picture from its menu, as an admin, and bob deletes the message of the one that
#      she looks at larger: both are gone from the window, and so is the larger view.
#
# alice takes a screenshot (BMP) at each step, kept as those of dev/ui-smoke.sh are.
#
# dev/live-proof.sh --ui runs it against its throwaway server.
#
# Usage: dev/ui-pictures-smoke.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=30
smoke_label=ui-pictures

work_dir=$(mktemp -d -t haychat-ui-pictures.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}
screenshot_dir=${HAYCHAT_UI_SCREENSHOT_DIR:-}
if [[ -z "$screenshot_dir" ]]; then
	screenshot_dir=$(mktemp -d -t haychat-ui-shots.XXXXXX)
fi
mkdir -p -- "$screenshot_dir"
screenshot_dir=$(cd -- "$screenshot_dir" && pwd)

declare -A client_pid=()
declare -A client_fd=()
gui_pid=""

on_exit() {
	local status=$? client
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	[[ -z "$gui_pid" ]] || kill "$gui_pid" 2>/dev/null || true
	if [[ $status -ne 0 ]]; then
		print_client_output
		echo "---- alice's window ----" >&2
		cat "$work_dir/window.out" "$work_dir/window.err" >&2 2>/dev/null || true
	fi
	rm -rf -- "$work_dir"
	exit "$status"
}
trap on_exit EXIT

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

# json_field LINE KEY: the value of a string or number field of one JSON line.
json_field() {
	sed -nE "s/.*\"$2\":(\"([^\"]*)\"|([-0-9.e+]+)).*/\2\3/p" <<<"$1"
}

quarters() {
	python3 -I "$repo_dir/dev/tools/picture-quarters.py" "$@"
}

# bob_sends ROOM FILE TEXT: bob sends FILE as it is with TEXT. Its message ends up in sent_message.
bob_sends() {
	local room=$1 file=$2 text=$3 start line blob
	start=$(wc -l <"$work_dir/bob.out")
	expect_ok bob "attach-upload $room --as-is $file"
	line=$(wait_for_match bob '^\{"event":"attachment_done",.*"direction":"upload"' "$start") ||
		fail "bob's upload of $file did not finish"
	blob=$(json_field "$line" blobID)
	expect_ok bob "send $room --attach $blob $text"
	line=$(wait_for_match bob "^\\{\"event\":\"room_chat\",.*\"blobID\":\"$blob\"" "$start") ||
		fail "bob's message with $file did not come back"
	sent_message=$(json_field "$line" messageID)
}

user_id() {
	expect_ok "$1" users >&2
	[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$2\", ]] || fail "$1 does not see $2"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

cd "$repo_dir"
echo "==> [ui-pictures] building the client and the picture decoder"
odin build client -out:"$client_bin"
odin build picture-decoder -o:speed -out:"$work_dir/haychat-picture-decoder"

quarters make 920x640 "$work_dir/quarters.png"
quarters make 300x90 "$work_dir/small.png"
head -c 200 "$work_dir/small.png" >"$work_dir/broken.png"
animated="$work_dir/colours.gif"
# Wider than the chat shows it, so that the larger view decodes it once more.
quarters gif 1000x200 "$animated" 400 ff0000 00ff00 0000ff

echo "==> [ui-pictures] alice, an admin, makes a room for bob; bob sends pictures"
start_client bob "ui-pic-bob-$run_tag"
expect_connected bob
expect_ok bob wait room_list 5000
start_client alice "ui-pic-alice-$run_tag"
expect_connected alice
make_admin "ui-pic-alice-$run_tag"
reconnect_client alice
start=$(wc -l <"$work_dir/alice.out")
room="ui-pictures-$run_tag"
expect_ok alice room-create "text,admin-invite" "$room"
line=$(wait_for_match alice "^\\{\"event\":\"room_created\",.*\"name\":\"$room\"" "$start") ||
	fail "alice's room was not created"
room_id=$(json_field "$line" roomID)
start=$(wc -l <"$work_dir/bob.out")
expect_ok alice room-add "$room_id" "$(user_id alice "ui-pic-bob-$run_tag")"
wait_for_match bob "^\\{\"event\":\"room_membership\",.*\"roomID\":$room_id,.*\"joined\":true" \
	"$start" >/dev/null || fail "bob did not get into alice's room"
stop_client alice

public_text="public picture $run_tag"
bob_sends 1 "$work_dir/quarters.png" "$public_text"
public_message=$sent_message
bob_sends "$room_id" "$work_dir/broken.png" "ends early $run_tag"
broken_message=$sent_message
bob_sends "$room_id" "$animated" "moves $run_tag"
animated_message=$sent_message
quarters_text="four quarters $run_tag"
bob_sends "$room_id" "$work_dir/quarters.png" "$quarters_text"
quarters_message=$sent_message

script="$work_dir/pictures.uis"
cat >"$script" <<EOF
# Generated by dev/ui-pictures-smoke.sh for run $run_tag.
wait-text "# general" 15000
click "# general"
# The picture waits for her, and the keyboard reaches what the mouse does.
wait-id 15000 room-file-picture-waiting 1 1 $public_message 0
hover "$public_text"
screenshot $screenshot_dir/pictures-01-waiting.bmp
key Alt+Up
screenshot $screenshot_dir/pictures-02-picked.bmp
key Shift+F10
wait-text "Always load pictures here" 5000
assert-text "Show picture"
screenshot $screenshot_dir/pictures-03-menu.bmp
key Escape
wait-gone "Always load pictures here" 5000
key Return
wait-id 15000 room-file-picture 1 1 $public_message 0
hover-id room-file-picture 1 1 $public_message 0
screenshot $screenshot_dir/pictures-04-shown.bmp
hover "$public_text"
key Escape
# Off for all, and one with its button.
click-id rail-settings
click-id settings-tab 0
scroll-until "Load pictures automatically" 760 400 3 20000
click-id settings-pictures-load
screenshot $screenshot_dir/pictures-05-setting-off.bmp
click-id rail-settings
click "# $room"
wait-id 15000 room-file-picture-waiting 1 $room_id $quarters_message 0
wait 1000
wait-id 1000 room-file-picture-waiting 1 $room_id $quarters_message 0
click-id room-file-picture-show 1 $room_id $quarters_message 0
wait-id 15000 room-file-picture 1 $room_id $quarters_message 0
wait-id 1000 room-file-picture-waiting 1 $room_id $animated_message 0
screenshot $screenshot_dir/pictures-06-button.bmp
# On again: the others come by themselves.
click-id rail-settings
scroll-until "Load pictures automatically" 760 400 3 20000
click-id settings-pictures-load
click-id rail-settings
wait-id 15000 room-file-picture 1 $room_id $animated_message 0
wait-id 15000 room-file-picture-failed 1 $room_id $broken_message 0
assert-text "This picture could not be shown"
hover-id room-file-picture 1 $room_id $quarters_message 0
screenshot $screenshot_dir/pictures-07-loaded.bmp
# The GIF plays.
wait-id 5000 room-file-picture-pause 1 $room_id $animated_message 0
wait-gone "Pause GIF" 5000
screenshot $screenshot_dir/pictures-08-plays-1.bmp
wait 400
screenshot $screenshot_dir/pictures-08-plays-2.bmp
wait 400
screenshot $screenshot_dir/pictures-08-plays-3.bmp
# Not under a menu.
right-click-id room-file-picture 1 $room_id $quarters_message 0
wait-text "Copy file name" 5000
wait 300
screenshot $screenshot_dir/pictures-09-menu-1.bmp
wait 301
wait 1200
screenshot $screenshot_dir/pictures-09-menu-2.bmp
key Escape
wait-gone "Copy file name" 5000
# A click stops it.
click-id room-file-picture-pause 1 $room_id $animated_message 0
wait-id 5000 room-file-picture-play 1 $room_id $animated_message 0
hover-id room-file-picture 1 $room_id $quarters_message 0
assert-text "Play GIF"
wait 302
screenshot $screenshot_dir/pictures-10-stopped-1.bmp
wait 303
wait 1201
screenshot $screenshot_dir/pictures-10-stopped-2.bmp
# Its menu lets it go on.
right-click-id room-file-picture 1 $room_id $animated_message 0
wait-text "Copy file name" 5000
screenshot $screenshot_dir/pictures-11-gif-menu.bmp
key Down
key Return
wait-id 5000 room-file-picture-pause 1 $room_id $animated_message 0
hover-id room-file-picture-pause 1 $room_id $animated_message 0
wait-text "Pause GIF" 5000
wait 304
screenshot $screenshot_dir/pictures-12-goes-on-1.bmp
wait 400
screenshot $screenshot_dir/pictures-12-goes-on-2.bmp
wait 400
screenshot $screenshot_dir/pictures-12-goes-on-3.bmp
# With the setting off, one that comes while she looks stands still. What she clicked goes on.
click-id rail-settings
scroll-until "Play GIFs" 760 400 3 20000
click-id settings-pictures-play
screenshot $screenshot_dir/pictures-13-play-off.bmp
click-id rail-settings
wait-id 5000 room-file-picture-pause 1 $room_id $animated_message 0
wait-text "later $run_tag" 30000
wait-count 1 "Play GIF" 15000
wait-id 5000 room-file-picture-pause 1 $room_id $animated_message 0
screenshot $screenshot_dir/pictures-14-live.bmp
click-id rail-settings
scroll-until "Play GIFs" 760 400 3 20000
click-id settings-pictures-play
click-id rail-settings
wait-text "later $run_tag" 5000
wait-gone "Play GIF" 5000
# Larger, with a click, and saved from there.
click-id room-file-picture-larger 1 $room_id $quarters_message 0
wait-id 15000 picture-large-decoded 1 $room_id $quarters_message 0
hover-id picture-large 1 $room_id $quarters_message 0
screenshot $screenshot_dir/pictures-15-larger.bmp
save-path $work_dir/saved.png
click-id picture-large-save
wait-text "Saved as saved.png" 15000
screenshot $screenshot_dir/pictures-16-larger-saved.bmp
key Escape
wait-gone "Close" 5000
# With the keyboard: the newest, a GIF, and two to the left the other one.
key Alt+Up
key Return
wait-text "Close" 5000
wait-text "Pause GIF" 5000
key Left
wait-id 15000 picture-large-decoded 1 $room_id $quarters_message 0
key Left
wait-id 15000 picture-large-decoded 1 $room_id $animated_message 0
# It first stands still until what it showed in the chat is a second old.
wait 1100
screenshot $screenshot_dir/pictures-17-larger-gif-1.bmp
wait 400
screenshot $screenshot_dir/pictures-17-larger-gif-2.bmp
wait 400
screenshot $screenshot_dir/pictures-17-larger-gif-3.bmp
key Space
wait-text "Play GIF" 5000
wait 305
screenshot $screenshot_dir/pictures-18-larger-stopped-1.bmp
wait 306
wait 1202
screenshot $screenshot_dir/pictures-18-larger-stopped-2.bmp
key Space
wait-text "Pause GIF" 5000
click-id picture-large-close
wait-gone "Close" 5000
# Removed by her, and deleted by bob.
right-click-id room-file-picture 1 $room_id $quarters_message 0
wait-text "Remove attachment…" 5000
click "Remove attachment…"
wait-text "Reason (optional)" 5000
click-id attachment-remove-confirm 1
wait-text "Attachment removed by an admin" 10000
screenshot $screenshot_dir/pictures-19-removed.bmp
key Alt+Up
key Return
wait-text "Close" 5000
screenshot $screenshot_dir/pictures-20-larger.bmp
wait-gone "Close" 30000
wait-text "Message deleted" 5000
screenshot $screenshot_dir/pictures-21-deleted.bmp
quit
EOF
expected_shots=()
while read -r command file _; do
	[[ "$command" != screenshot ]] || expected_shots+=("$file")
done <"$script"
rm -f -- "${expected_shots[@]}"

echo "==> [ui-pictures] starting alice's window (SDL_VIDEO_DRIVER=${SDL_VIDEO_DRIVER:-offscreen})"
SDL_VIDEO_DRIVER=${SDL_VIDEO_DRIVER:-offscreen} SDL_AUDIO_DRIVER=${SDL_AUDIO_DRIVER:-dummy} \
	SDL_CAMERA_DRIVER=dummy timeout 240 "$client_bin" --ui-script "$script" \
	--config-dir "$work_dir/profile-alice" --window 1280x800 \
	>"$work_dir/window.out" 2>"$work_dir/window.err" &
gui_pid=$!

wait_for_shot() {
	local attempt
	for ((attempt = 0; attempt < 900; attempt++)); do
		! grep -Fq -- "/$1.bmp\"" "$work_dir/window.out" || return 0
		kill -0 "$gui_pid" 2>/dev/null || fail "alice's window exited before $1"
		sleep 0.1
	done
	fail "alice's window never took $1"
}

wait_for_shot pictures-13-play-off
bob_sends "$room_id" "$animated" "later $run_tag"
wait_for_shot pictures-20-larger
expect_ok bob msg-delete "$room_id" "$sent_message"

gui_status=0
wait "$gui_pid" || gui_status=$?
gui_pid=""
sed 's/^/    alice< /' "$work_dir/window.out"
[[ $gui_status -eq 0 ]] || fail "the GUI script exited with status $gui_status"
grep -Fqx '{"event":"ui_script_done","failed":0,"skipped":0}' "$work_dir/window.out" ||
	fail "the GUI script did not report every command as done"

# script_result COMMAND LINE_OF_SCRIPT_TEXT [NUMBER]: the result of the NUMBERth such script line.
script_result() {
	local text=$1 number=${2:-1} line
	line=$(grep -nFx -- "$text" "$script" | sed -n "${number}p" | cut -d: -f1)
	grep -E "^\\{\"ok\":true,\"cmd\":\"[a-z-]+\",\"line\":$line," "$work_dir/window.out"
}

# expect_quarters SHOT SCRIPT_LINE [SIZE]: around the point that this hover found, the middle of the
# picture, SHOT has its colours, and gray behind the transparent quarter. The middle of a picture
# of 460x320 points is 230 and 160 from its edge; SIZE is how many times as large it is.
expect_quarters() {
	local shot=$1 size=${3:-1} result x y colours
	result=$(script_result "$2")
	x=$(json_field "$result" x)
	y=$(json_field "$result" y)
	x=${x%.*}
	y=${y%.*}
	colours=$(quarters pixels "$screenshot_dir/$shot.bmp" \
		"$((x - 115 * size)),$((y - 80 * size))" "$((x + 115 * size)),$((y - 80 * size))" \
		"$((x - 115 * size)),$((y + 80 * size))" "$((x + 115 * size)),$((y + 80 * size))" \
		"$((x - 230 * size + 2)),$((y - 160 * size + 2))" \
		"$((x + 230 * size - 2)),$((y + 160 * size - 2))")
	echo "    $shot: $colours"
	[[ "$colours" == "ff0000 00ff00 0000ff 757575 ff0000 757575" ]] ||
		fail "$shot does not show the picture"
}

echo "==> [ui-pictures] the screenshots show the pictures"
expect_quarters pictures-04-shown "hover-id room-file-picture 1 1 $public_message 0"
expect_quarters pictures-07-loaded "hover-id room-file-picture 1 $room_id $quarters_message 0"
hover_larger="hover-id picture-large 1 $room_id $quarters_message 0"
expect_quarters pictures-15-larger "$hover_larger" 2
# Sharp: the chat's picture, drawn twice as large, would mix the colours where they meet. And the
# bar is above it, as it is over every other picture.
result=$(script_result "$hover_larger")
x=$(json_field "$result" x)
y=$(json_field "$result" y)
x=${x%.*}
y=${y%.*}
middle=$(quarters pixels "$screenshot_dir/pictures-15-larger.bmp" \
	"$((x - 1)),$((y - 100))" "$x,$((y - 100))")
echo "    where the colours meet: $middle"
[[ "$middle" == "ff0000 00ff00" ]] || fail "the larger picture has not every pixel"
bars=$(for shot in 15-larger 17-larger-gif-1 20-larger; do
	quarters pixels "$screenshot_dir/pictures-$shot.bmp" "$x,3"
done | sort -u)
[[ "$bars" =~ ^[0-9a-f]{6}$ ]] || fail "the larger view has not the same bar everywhere: $bars"
cmp -- "$work_dir/quarters.png" "$work_dir/saved.png" || fail "the saved picture is another"
# The middle of the GIF, from the row of its widget in the script.
result=$(script_result "click-id room-file-picture-pause 1 $room_id $animated_message 0")
gif_at=$(json_field "$result" x),$(json_field "$result" y)
# Beside the menu, and not on the label.
gif_colours() {
	local shot
	for shot in "$@"; do
		quarters pixels "$screenshot_dir/$shot.bmp" "$gif_at"
	done
}
# expect_colours COUNT SHOT...: the GIF has so many colours in these, all of them its own.
expect_colours() {
	local count=$1 colours
	shift
	colours=$(gif_colours "$@" | sort -u | paste -sd' ')
	echo "    $*: $colours"
	[[ "$colours" =~ ^(ff0000|00ff00|0000ff)( (ff0000|00ff00|0000ff))*$ ]] ||
		fail "the GIF is not in $*"
	if [[ "$count" == 1 ]]; then
		[[ "$colours" != *" "* ]] || fail "the GIF moved: $*"
	else
		[[ "$colours" == *" "* ]] || fail "the GIF did not move: $*"
	fi
}
expect_colours 2 pictures-08-plays-{1,2,3}
expect_colours 1 pictures-09-menu-{1,2}
expect_colours 1 pictures-10-stopped-{1,2}
expect_colours 2 pictures-12-goes-on-{1,2,3}
# The larger view has it in the same middle as the picture before.
gif_at="$((x - 50)),$((y - 30))"
expect_colours 2 pictures-17-larger-gif-{1,2,3}
expect_colours 1 pictures-18-larger-stopped-{1,2}
# While it stands, the window draws nothing for it: what it draws in 1.2 s is the caret's.
for lines in "301 1200" "303 1201" "306 1202"; do
	from=$(json_field "$(script_result "wait ${lines% *}")" frame)
	to=$(json_field "$(script_result "wait ${lines#* }")" frame)
	echo "    $((to - from)) frames in 1.2 s"
	((to - from <= 3)) || fail "a GIF that stands still draws the window"
done
before=$(json_field "$(script_result "hover \"$public_text\"" 1)" y)
after=$(json_field "$(script_result "hover \"$public_text\"" 2)" y)
[[ -n "$before" && "$before" == "$after" ]] ||
	fail "the message moved from $before to $after when its picture came"

echo "==> [ui-pictures] screenshots written:"
for shot in "${expected_shots[@]}"; do
	[[ -f "$shot" ]] || fail "$shot is missing"
	echo "    $shot"
done
stop_client bob
echo "==> [ui-pictures] passed"
