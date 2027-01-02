#!/usr/bin/env bash
set -euo pipefail

# Smoke test for GUI automation (docs/testing-harness.md, "GUI automation"). It builds the
# client, starts a headless "bob" (the stdio harness), and runs the real GUI window as "alice"
# from a generated --ui-script on SDL's offscreen video driver, so no display is needed:
#
#   1. alice waits for #general, clicks it and the composer, types a message, presses Return,
#      and waits until the message is drawn in the transcript; bob must receive it
#   2. bob finds alice with `users` and sends her a direct message; alice waits until bob's
#      row appears in the Direct Messages section, clicks it, and asserts the message is shown
#   3. alice types a reply and presses Return; bob must receive it as a direct_message
#   4. alice is an admin (her profile connects once headlessly first, so the account exists
#      for deploy/sql/make-admin.sql): she clicks "+ New room", types a name, clicks Create,
#      and waits until the room is drawn; bob must receive room_membership and list it
#   5. alice clicks "Join voice" in #general and waits for the voice bar's "Voice connected";
#      bob must see her in #general's voice participants. She mutes (bob sees her muted),
#      unmutes, opens Settings → Voice while joined and picks "No microphone (listen only)"
#      (#320): bob sees her muted, the voice bar says why, Unmute does nothing and says why too.
#      She picks the system default again, which comes muted, unmutes (bob sees it), and leaves
#      voice (bob sees the room's voice empty). The window runs on SDL's dummy audio driver
#      (SDL_AUDIO_DRIVER), so the device engine opens without sound hardware.
#   6. context menus: alice right-clicks her #general message, clicks "Copy message", right-
#      clicks the empty composer, clicks "Paste" and sends it again (bob must receive it a
#      second time). bob then posts in alice's new room, which she is not viewing; she waits
#      for its unread badge, right-clicks the channel and clicks "Mark as read". A second
#      headless session of alice's account (her profile) must get the read_marker for it.
#   7. admin (plan P4): alice right-clicks bob in Members and clicks "Make admin"; bob's harness
#      must see account_updated with isAdmin true without reconnecting. She removes the role
#      again (another admin cannot be banned), clicks "Ban…" in his menu, which opens Server
#      settings → Admin with the ban confirmation, types a reason and confirms; bob must get
#      session_ended "banned" with that reason. She unbans him with the Admin section's Unban
#      and bob's `reconnect` signs in again. bob joins #general's voice; alice right-clicks his
#      voice row and mutes him for herself from the menu, which also holds his volume slider.
#      Last, she edits her room to "Voice" in the room form (a note replaces the composer),
#      then to "Text", and Join voice disappears from its header and its menu; bob's room list
#      must show the room as text-only (roomType 1). She opens Server settings from the rail
#      button's menu, scrolls to the Admin section's rooms list and opens the first room's
#      Permissions page from its row (#112).
#   8. access modes (protocol 15): alice creates an Admin invite room from the room form (Who
#      can join: Admin invite), invites bob from his member menu (Invite to room… → Invite to
#      #room), and opens the room's Members page from its channel menu, which offers Leave
#      room; bob must receive room_membership for it and list it with access 3.
#   9. encryption keys (protocol 16): alice opens bob's Verify encryption… dialog from his
#      member menu, waits for his key (the safety number and "Not verified yet."), clicks Mark
#      as verified and closes the dialog. Her key store file must then hold bob verified.
#  10. encrypted direct messages (protocol 17): bob's message in step 2 and alice's reply are
#      end-to-end encrypted, so alice's pane shows the lock badge (step 2). dave, a headless
#      account whose key bundle SQL removed, cannot be encrypted to: alice opens his
#      conversation, sees the banner saying why instead of a composer, turns on "Send without
#      encryption", accepts the first-time confirmation, sees the red "Unencrypted: the server
#      can read this" label, and sends with "Send unencrypted"; her message shows the
#      "Unencrypted" badge and dave receives it unencrypted with a valid signature.
#  11. encrypted rooms (protocol 18): alice opens the room form, picks Admin invite, sees
#      "Encrypt this room" on by default with herself checked as a manager, and creates
#      the room. Its Members page opens with the verified member list: alice as member and
#      manager, the Managers and Admins sections, and the room's SQL row is encrypted.
#      Protocol 19: alice sends a message there; the header shows the lock, the message
#      carries the lock badge, and its SQL row is sealed with an empty content.
#      Then (#70) she searches the Admin section's accounts for bob in upper case, which lists
#      him alone with "1 of N accounts", sees nobody left with the Admins filter on top, and
#      clears the filter.
#  12. roles (protocol 23): in Server settings → Admin alice clicks "New role…", names the
#      role, ticks Create invites and Manage messages (protocol 45, #154) and creates it; SQL
#      must find the role with those permissions. The new role ranks lowest: she picks the one
#      above it in the list and moves it below with Alt+Down, then back with its Up button
#      (protocol 47, #113), and bob must get both orders. After step 13 she opens #general's
#      Permissions page and gives another role Manage messages there; Everyone's cell for it
#      does nothing.
#  13. registration (protocol 25): before the window opens, headless erin asks to sign up with
#      an operator's code (deploy/sql/create-invite.sql) while the server is briefly in
#      Invite + approval mode, so her request waits. alice's sidebar gear shows the approver
#      badge ("⚙ N") and Sign-up requests "N pending"; she switches the registration mode and
#      back (bob sees both registration_mode events), creates an invite code with "New
#      invite…" and "Create code" (the code and "Copy link" are shown once; SQL must find it
#      under her account), and approves erin's request, which drops the badge; erin, still
#      connected, is signed up at once. Another visit lists pending requests only; under All
#      (#107) she sees erin's approval and an older request that SQL made her decline, with
#      who, when and why.
#  14. attachments (attachments plan F4): in #general alice attaches a file (`attach-file`, as
#      if picked in the open dialog) and drops one far over the size limit on the window
#      (`drop-file`), which is refused before its upload and stays as a failed chip while Send
#      waits; she removes the failed chip, the
#      upload finishes and she sends the file with a line of text. bob must list it signed and
#      save it with a matching hash. bob sends alice an encrypted file in their direct
#      conversation; she saves it through its card (`save-path` answers the save dialog) and
#      its hash must match. Then the server loses bob's stored file (the script deletes it) and
#      bob's own download finds out: alice's card turns to "This file is no longer on the
#      server" (#167). Admin alice removes her own file from its card's menu with a
#      reason: her card shows "Attachment removed by an admin", bob hears attachment_removed
#      and his history lists it removed. Last she opens Admin → Storage and
#      (protocol 29) Removed files, which lists her removal with its reason.
#      Retry (#140): she attaches a file that does not exist yet, whose chip fails and offers
#      Retry; the script creates it, bob says so in #general, and Retry uploads it. bob must
#      get it with the right hash.
#      Photos (#287): she attaches a photo, whose chip says that its details were removed, and
#      a damaged one, whose chip asks first; she attaches that one as it is and sends both. bob
#      must get the cleaned photo and the damaged one byte for byte. In the room they stand as
#      pictures (#142), which load; dev/ui-pictures-smoke.sh has the rest of those. Then she
#      turns the setting off in Settings → Files, sees the photo's chip without the note, and
#      turns it on again.
#      A queued direct message with a file (#136): `hold-keys on` keeps gail's encryption key
#      from alice, who has never talked to her. alice attaches a file and sends it, and then a
#      second message: both wait as "Waiting to send: …". `hold-keys off` lets the key in, and
#      gail must get both encrypted, in order, and save the file with the right hash.
#  15. editing and deleting messages (#76 M3): in #general alice sends a message, edits it from
#      its menu ("Editing message" bar, Ctrl+A, new text, Return) and again with Up in the empty
#      composer; bob must print both edits verified. She rests the pointer on "(edited)"
#      (`hover`) and the history shows the original and both edits. She deletes the message
#      from its menu (the confirmation names its files and edit history) and it reads "Message
#      deleted"; as an admin she deletes bob's #general message, which reads "Removed by the
#      server", and bob prints both tombstones (removedByServer false, then true). Last she
#      edits and deletes a message in her encrypted conversation with bob, who prints the
#      verified edit and the signed tombstone. bob's row in Direct Messages shows each version
#      and the tombstone on its second line (#157).
#      The history from the keyboard (#157): bob edits a message of his until its history is
#      longer than the popover; alice has a draft in the composer, opens the history with
#      Ctrl+Up, scrolls to the last edit, closes it with Esc and sends the draft, which bob
#      receives whole. A second Ctrl+Up opens her own message's history. While she edits that
#      message, Ctrl+Up opens its history and Esc closes only that.
#  16. video (#208): alice joins #general's voice again, where bob is; bob shares a pattern
#      camera and alice's grid shows his tile with pictures. She turns her own (pattern) camera
#      on from the voice bar (her self view joins the grid), focuses bob's tile and returns to
#      the grid with Esc. bob shares a pattern screen: its tile offers Watch, which focuses it.
#      Settings → Video shows her camera's self view. In Server settings → Admin → Video she
#      saves a lower streams-per-room limit (bob hears video_settings) and then the old one,
#      and Current load (protocol 37, #237) shows the server's video load.
#      Last she looks at another room and back: bob's camera is paused while nobody watches it
#      (V11, his video_bitrate) and resumed when she returns. The screen she watches goes on in the
#      picture-in-picture meanwhile (#225) and pauses only when she closes that. In Settings it is
#      back, and a click on it goes to the call. The window's camera driver is SDL's dummy one, so
#      no camera is ever opened. After her window has closed, one of the smallest size shows bob's
#      camera in the picture-in-picture over a direct conversation, a menu over that, hides it and
#      goes back to the call by it.
#      The sound of a shared screen (#226), from test sources only: bob's screen gets a tone, whose
#      sign alice turns off and on (his video_bitrate of the kind sound says paused and not). She
#      shares a pattern screen: the first click on Sound asks, Share sound sends it, and bob lists
#      it. With her next screen it comes along, and a note says so; Turn off ends it. A source that
#      cannot be opened and the admin's switch each say why there is no sound. The smallest window
#      has the button, the note and the sign, too.
#  17. settings file (#68): at the end of Settings → General alice writes a settings file
#      (`save-path`), which must hold no key, and imports another (`attach-file`) through its
#      confirmation: one change, and a server that is not added while its box is empty.
#      Key backup (#84): in Settings → Keys alice is refused a short passphrase, writes a backup
#      (`save-path` answers the dialog), and opens it again (`attach-file`): "Only add the
#      messages this computer lacks" (#85) finds nothing lacking. There is nothing to restore,
#      since the computer is one of the account's.
#      Several computers (#86): in Settings → Devices alice names her computer, looks at the words
#      that HayChat suggests, and gives her account a passphrase of her own. Her profile was copied
#      for step 20's other session, which becomes a device by itself then, and the window says that
#      one was added. A wrong passphrase is refused, the page for whoever forgot it is shown, and
#      the file of Add a computer… and the key backup are written with the right one.
#      After her window has closed, a second one with an empty profile restores that file from its
#      first-run screen: it asks whether the old computer is still in use, its button is dead until
#      that is answered and the box is ticked, and it signs in as alice and opens bob's old
#      encrypted message. No output shows the passphrase. There Settings → Storage lists what the
#      window keeps of the server (#85), and deletes it, and "Only add…" brings it back from the
#      backup, and Settings → Devices lists both computers. bob adds a device too. Then alice's
#      first computer says that one was added, shows bob's in their conversation and in the dialog
#      that compares keys, and removes the restored one with her passphrase, as one that she does
#      not use any more; the dialog does nothing before that is answered. Then she says that it was
#      stolen after all. That one says at its next start that it was removed. Its messages can be
#      read there, with the names of who wrote them, and then deleted with all that HayChat has
#      there. A file that is not HayChat's stays. Another copy of alice's profile, from before the
#      passphrase, is started last and says that it is a device of its own. It gets the locked key
#      from her other computers, and no profile of hers has the account's key without the
#      passphrase then.
#      A stolen laptop of hana's lets gail into two encrypted rooms and marks her as verified.
#      hana removes it in her window as stolen, with and without a day in the dialog, and tells
#      her contacts, which bob must get. Her window asks about both rooms, also after a restart.
#      It takes gail out of the room where hana is a manager, and in the other one it offers to
#      write to the other member, alice, who gets that message. And it asks hana to compare
#      gail's numbers again.
#  18. a second start on a profile (#168): a plain window (no script) runs on a fresh profile;
#      starting the client on it again exits at once with code 0, and the first window says it
#      was asked to come to the front. With a headless client on the profile nobody answers:
#      the second start gives up after a few seconds with the error and code 1.
#      Links (#311): of two haychat:// links in a row the plain window takes both, but only the
#      first brings it to the front. In a scripted window whose clock is held, a link's dialog
#      appears by itself: a click on Join does nothing until half a second has passed without one.
#      The plain window also takes links that cannot be used, to say so (#348).
#  19. moderation (protocol 45, #154): a window of carol's, who is no admin. bob's message in
#      #general offers her no Delete message… until alice's account gives her the role from step
#      13: the entry appears in the menu she has open. She deletes bob's message, which goes from
#      her transcript (bob prints its tombstone with removedByServer true), sees no entry on an
#      admin's message, and loses it from an open menu when the role goes.
#      Then (protocol 47, #113) the role gets Ban people. She opens Ban… on dave, where nothing
#      happens until a reason is written, and bans him: dave must get session_ended "banned"
#      with the reason, and the moderation log must name her. Ban… on the admin does nothing.
#      Then (protocol 58, #230) the role has Kick people as well: she joins #general's voice and
#      stops the video of bob, who shares his camera and screen, from his tile's menu. bob must get
#      both ends with her reason. She turns her own (pattern) camera on, alice's account stops it
#      with a long reason, and her voice bar says so, and how long it lasts when she tries again.
#  20. reports (protocol 48, #267): before the windows open, carol wrote a message in #general and
#      bob reported it with a reason. Between steps 15 and 16 alice reads it on Admin → Reports,
#      verified, with its reason; she deletes the message from there (two clicks) and the report
#      still shows its text; she closes the report with a note, which leaves the open list, and
#      finds it under Closed and kicks carol from there, which the moderation log must have. She
#      looks carol up in the log (#303): the kick is what was done to her, and she did nothing. In
#      step 19, after her role went and before it returns with Ban people, carol reports bob's
#      message from its menu: the dialog shows the message and says what the report sends to
#      whom, and answers that it was filed. alice's other session must then list it, verified.
#  21. a name that somebody else set (#86): SQL renames heidi's account without the lock. Her
#      window keeps that name through its sign-in, Server settings → Profile says which one the
#      server has, and the button there gets her own back, which SQL must find.
#  22. a new account (#468): in Settings → Devices heidi opens the page for it, where the button does
#      nothing before the box is ticked. She backs her account up first, makes the new one, and is
#      on the same server under another name. In step 17 alice's copied profile shows what the
#      page says to an admin who has other computers.
#  23. a new account for an old one (#467): judy, an admin, has ivan's old account with a role and
#      in an encrypted room, and his new one without either. In her window she presses Has a new
#      account… in the old one's row, chooses the new one, goes back, chooses it again, reads what
#      would change, and presses Replace account. The result names the encrypted room, and Add
#      there lets the new account in: its client must get the role, the name and the room.
#
# Under --all the server holds every earlier proof's accounts, so the Admin section is several
# screens long: the script reaches each control with `scroll-until`, never by a fixed scroll.
#
# alice takes a screenshot (BMP) at each step. They are kept after the run, in
# HAYCHAT_UI_SCREENSHOT_DIR when it is set and in a new temporary directory otherwise, and the
# script prints their paths. `magick FILE.bmp FILE.png` converts one.
#
# dev/live-proof.sh --ui runs it against its throwaway server. SDL_VIDEO_DRIVER may be set to
# use another driver (for example `wayland` to watch the window on a desktop).
#
# Usage: dev/ui-smoke.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=30
smoke_label=ui

work_dir=$(mktemp -d -t haychat-ui-smoke.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)
screenshot_dir=${HAYCHAT_UI_SCREENSHOT_DIR:-}
if [[ -z "$screenshot_dir" ]]; then
	screenshot_dir=$(mktemp -d -t haychat-ui-shots.XXXXXX)
fi
mkdir -p -- "$screenshot_dir"
screenshot_dir=$(cd -- "$screenshot_dir" && pwd)

declare -A client_pid=()
declare -A client_fd=()
gui_pid=""
watched_pid=""

# The client whose window runs: alice until step 19, then carol.
gui_name=alice

print_gui_output() {
	echo "---- GUI $gui_name stdout ----" >&2
	cat "$work_dir/$gui_name.out" >&2 || true
	echo "---- GUI $gui_name stderr ----" >&2
	cat "$work_dir/$gui_name.err" >&2 || true
	echo "---- end GUI output ----" >&2
}

on_exit() {
	local status=$? client
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	if [[ -n "$gui_pid" ]]; then
		kill "$gui_pid" 2>/dev/null || true
	fi
	if [[ -n "$original_mode" ]]; then
		ui_psql -c "UPDATE server_settings SET registration_mode = $original_mode" >/dev/null ||
			echo "could not restore the registration mode" >&2
	fi
	if [[ $status -ne 0 ]]; then
		print_client_output
		if [[ -f "$work_dir/$gui_name.out" ]]; then
			print_gui_output
		fi
	fi
	rm -rf -- "$work_dir"
	exit "$status"
}
trap on_exit EXIT

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

cd "$repo_dir"
echo "==> [ui] building the client"
odin build client -out:"$client_bin"
# The echo canceller's wrapper (#171) next to the client, as the release ships it, so the GUI's
# defaults (echo cancellation and WebRTC's noise suppression on) run on the dummy audio driver.
deploy/build-linux-webrtc-apm.sh "$(dirname -- "$client_bin")"
# The video wrapper (#206) too, for step 16's pattern camera and screen in both clients.
deploy/build-linux-video.sh "$(dirname -- "$client_bin")" >/dev/null
# And the picture decoder (#142), without which every picture is a file card.
odin build picture-decoder -o:speed -out:"$(dirname -- "$client_bin")/haychat-picture-decoder"

nickname_alice="ui-alice-$run_tag"
nickname_bob="ui-bob-$run_tag"
room_message="ui smoke room $run_tag"
dm_message="ui smoke dm from bob $run_tag"
reply_message="ui smoke reply from alice $run_tag"
admin_room="ui-room-$run_tag"
unread_message="ui smoke unread from bob $run_tag"
moderator_reason="ui smoke moderator $run_tag"
# Step 19's video stops: carol's reason for bob, and alice's for carol, about as long as one gets.
stop_video_reason="ui smoke no video $run_tag"
long_stop_reason="ui smoke $run_tag: this room is for the meeting that is running here, and a"
long_stop_reason+=" camera that shows the whole office with the screens of everybody behind you is"
long_stop_reason+=" not what the others joined for; ask one of us before you turn it on again"
stopped_text="A moderator stopped your video. You can share again in"
ban_reason="ui smoke ban $run_tag"
access_room="ui-invite-$run_tag"
nickname_dave="ui-dave-$run_tag"
plain_message="ui smoke unencrypted to dave $run_tag"
encrypted_room="ui-secret-$run_tag"
encrypted_room_message="ui smoke sealed room message $run_tag"
# Step 17's rooms of hana's: she is a manager of the first and a member of the second.
nickname_hana="ui-hana-$run_tag"
# As long as a name can get, 64 bytes.
hanas_laptop="My old laptop from the office, the black one $run_tag"
hanas_message="ui smoke a word to hana $run_tag"
lost_own_room="ui-lost-own-$run_tag"
lost_room="ui-lost-$run_tag"
gui_role="ui-role-$run_tag"
nickname_erin="ui-erin-$run_tag"
# Step 14's files: alice's (8 MiB, so the chip is still uploading for its screenshot), one far
# over any size limit (sparse: refused from its size alone, never read), and bob's (6 MiB).
alice_file_name="ui-file-$run_tag.bin"
alice_file="$work_dir/$alice_file_name"
head -c $((8 * 1024 * 1024)) /dev/urandom >"$alice_file"
alice_file_sha=$(sha256sum "$alice_file" | cut -d' ' -f1)
huge_file="$work_dir/ui-huge-$run_tag.bin"
truncate -s 2G "$huge_file"
bob_file_name="ui-bob-file-$run_tag.bin"
bob_file="$work_dir/$bob_file_name"
head -c $((6 * 1024 * 1024)) /dev/urandom >"$bob_file"
bob_file_sha=$(sha256sum "$bob_file" | cut -d' ' -f1)
alice_saved="$work_dir/alice-saved-$run_tag.bin"
# The file Retry finds (created only once its chip failed), and the one that waits for a key.
late_file_name="ui-late-$run_tag.bin"
late_file="$work_dir/$late_file_name"
photo_dir="$repo_dir/client/picture/testdata"
photo_file="$photo_dir/photo.jpg"
photo_message="two photos $run_tag"
damaged_photo="$work_dir/ui-damaged-$run_tag.jpg"
head -c 2000 "$photo_file" >"$damaged_photo"
late_ready="ui smoke the file is there $run_tag"
late_message="ui smoke retried file $run_tag"
nickname_gail="ui-gail-$run_tag"
queued_file_name="ui-queued-$run_tag.bin"
queued_file="$work_dir/$queued_file_name"
head -c $((200 * 1024)) /dev/urandom >"$queued_file"
queued_file_sha=$(sha256sum "$queued_file" | cut -d' ' -f1)
queued_message="ui smoke queued with a file $run_tag"
queued_after="ui smoke queued after it $run_tag"
file_message="ui smoke file from alice $run_tag"
bob_file_message="ui smoke file from bob $run_tag"
remove_reason="ui smoke removal $run_tag"
# Step 15's messages (#76 M3).
edit_target="ui smoke edit me $run_tag"
edit_first="ui smoke edited once $run_tag"
edit_second="ui smoke edited twice $run_tag"
bob_doomed="ui smoke bob says $run_tag"
dm_edit_target="ui smoke dm edit me $run_tag"
dm_edited="ui smoke dm edited $run_tag"
# bob's message with a history longer than the popover (#157), and alice's draft meanwhile.
history_edits=20
history_text="ui smoke history $run_tag version"
kept_draft="ui smoke draft kept $run_tag"
# Step 19's messages in #general, and the role alice gives Manage messages there.
moderated_message="ui smoke bob spams $run_tag"
kept_message="ui smoke bob stays $run_tag"
admin_message="ui smoke admin says $run_tag"
mods_role="ui-mods-$run_tag"
# Step 18: carol's message, which bob reports and alice handles, and carol's report of
# kept_message.
reported_message="ui smoke carol insults $run_tag"
report_reason="ui smoke insult $run_tag"
report_note="ui smoke dealt with $run_tag"
report_kick_reason="ui smoke kick $run_tag"
carol_reason="ui smoke unwanted $run_tag"
# Step 16's streams-per-room limit: the server's, and the one alice saves for a moment.
video_limit_original=""
video_limit=""
# What the window says about the sound of a shared screen (client/sound_ui.odin).
sound_shares_text="Everybody who watches your screen hears everything this computer plays, also \
notifications and other calls. Only the voices from HayChat are left out."
sound_ended_text="HayChat does not get the sound of this computer any more, so nobody hears it \
now. Click Sound to try again."
sound_missing_text="Your screen is shared without sound. Sharing sound is turned off on this \
server. An admin can turn it on."
# Step 17's settings files: the one alice exports, and the one she imports.
settings_export="$work_dir/alice-settings.json"
settings_import="$work_dir/other-settings.json"
# Step 17's backup and its passphrase, which no output may show.
key_backup="$work_dir/alice.hckeys"
added_backup="$work_dir/alice-computer.hckeys"
key_passphrase="ui smoke passphrase $run_tag"
# The registration mode the server had, restored on exit whatever happens (step 13 changes it).
original_mode=""

# ui_psql ARGS...: psql against the server's database, like make_admin.
ui_psql() {
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" "$@"
}

# run_sql SQL: runs statements against the server's database.
run_sql() {
	command -v psql >/dev/null 2>&1 || fail "the UI smoke test needs psql on PATH"
	ui_psql -c "$1" || fail "SQL failed: $1"
}

echo "==> [ui] starting headless bob"
start_client bob "$nickname_bob"
if ! connected_line=$(wait_for_line bob '{"event":"connected",' 0); then
	fail "bob could not connect"
fi
[[ "$connected_line" =~ \"userID\":([0-9]+), ]] || fail "bob's connected event has no userID"
user_bob=${BASH_REMATCH[1]}
echo "    bob< $connected_line"
expect_ok bob wait room_list 5000

# The admin role needs an account to grant it to, so alice's profile signs in once headlessly
# (creating the account under her key) before her window opens with the same profile.
echo "==> [ui] creating alice's account and making her an admin"
start_client alice-setup "$nickname_alice" alice
expect_connected alice-setup
stop_client alice-setup
make_admin "$nickname_alice"

# dave stays signed in for the whole run with his key bundle removed behind the server's back:
# his client published it once per session, so nobody can fetch it until he signs in again.
echo "==> [ui] starting headless dave, whose encryption key the server no longer has"
start_client dave "$nickname_dave"
if ! dave_connected=$(wait_for_line dave '{"event":"connected",' 0); then
	fail "dave could not connect"
fi
[[ "$dave_connected" =~ \"userID\":([0-9]+), ]] || fail "dave's connected event has no userID"
user_dave=${BASH_REMATCH[1]}
expect_ok dave wait room_list 5000
for ((attempt = 0; attempt < 50; attempt++)); do
	[[ $(run_sql "SELECT count(*) FROM user_encryption_keys WHERE user_id = $user_dave") == 1 ]] &&
		break
	sleep 0.1
done
run_sql "DELETE FROM user_encryption_keys WHERE user_id = $user_dave" >/dev/null
expect_ok dave users
[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$nickname_alice\", ]] ||
	fail "dave's users do not list $nickname_alice"
user_alice_for_dave=${BASH_REMATCH[1]}
# dave pins alice, so he can check her signature.
expect_ok dave user-keys "$user_alice_for_dave"

# gail only waits for the messages alice queues for her in step 14.
echo "==> [ui] starting headless gail, whose key alice never asked for"
start_client gail "$nickname_gail"
if ! gail_connected=$(wait_for_line gail '{"event":"connected",' 0); then
	fail "gail could not connect"
fi
[[ "$gail_connected" =~ \"userID\":([0-9]+), ]] || fail "gail's connected event has no userID"
user_gail=${BASH_REMATCH[1]}

# carol's account, whose window opens after alice's (step 19), and the role she is given then: it
# exists before the windows open so that its ID can go into alice's script.
nickname_carol="ui-carol-$run_tag"
start_client carol-setup "$nickname_carol" carol
if ! carol_connected=$(wait_for_line carol-setup '{"event":"connected",' 0); then
	fail "carol could not connect"
fi
[[ "$carol_connected" =~ \"userID\":([0-9]+), ]] || fail "carol's connected event has no userID"
user_carol=${BASH_REMATCH[1]}
# Step 20's report, filed before the window opens so that its ID can go into alice's script.
expect_ok carol-setup wait room_list 5000
report_start=$(wc -l <"$work_dir/bob.out")
expect_ok carol-setup send 1 "$reported_message"
reported_line=$(wait_for_match bob \
	"^\\{\"event\":\"room_chat\",.*\"content\":\"$reported_message\"\\}$" "$report_start") ||
	fail "[reports] bob did not receive carol's message"
[[ "$reported_line" =~ \"messageID\":([0-9]+), ]] || fail "[reports] no ID in $reported_line"
reported_message_id=${BASH_REMATCH[1]}
stop_client carol-setup
expect_ok bob msg-report room 1 "$reported_message_id" "$report_reason"
wait_for_match bob '^\{"event":"message_report_result",.*"status":"filed",' "$report_start" \
	>/dev/null || fail "[reports] bob's report of carol's message was not filed"
report_id=$(run_sql "SELECT id FROM message_reports WHERE chat_message_id = $reported_message_id
	AND reporter_user_id = $user_bob")
[[ "$report_id" =~ ^[0-9]+$ ]] || fail "[reports] bob's report has no ID: '$report_id'"
mods_role_id=$(run_sql "INSERT INTO server_roles (name, permissions) VALUES ('$mods_role', 0)
	RETURNING id")
[[ "$mods_role_id" =~ ^[0-9]+$ ]] || fail "the role $mods_role has no ID: '$mods_role_id'"

# erin's sign-up request waits for alice's approval in the window, so its ID can go into the
# script. The server is in Invite + approval mode only while she asks.
echo "==> [ui] erin asks to sign up in Invite + approval mode; alice will approve her"
original_mode=$(run_sql "SELECT registration_mode FROM server_settings")
[[ "$original_mode" =~ ^[123]$ ]] || fail "unexpected registration mode '$original_mode'"
pending_before=$(run_sql "SELECT count(*) FROM registration_requests WHERE status = 1")
pending_with_erin=$((pending_before + 1))
# The gear's badge counts what waits for alice: sign-up requests and open reports (#267). Under
# --all an earlier proof may have left reports open; none is about her.
gear_badge=$((pending_with_erin + $(run_sql "SELECT count(*) FROM message_reports
	WHERE closed_at IS NULL")))
run_sql "UPDATE server_settings SET registration_mode = 3" >/dev/null
erin_code=$(ui_psql -v uses=1 -v days=1 -v note="ui smoke $run_tag" \
	-f deploy/sql/create-invite.sql | tail -n 1) || fail "create-invite.sql failed"
start_client_at erin "$nickname_erin" "$server_address" --invite-code "$erin_code" \
	--reason "ui smoke applicant $run_tag"
erin_pending=$(wait_for_match erin '^\{"event":"registration_result",.*"status":"pending",') ||
	fail "[registration] erin's sign-up request is not pending"
echo "    erin< $erin_pending"
run_sql "UPDATE server_settings SET registration_mode = $original_mode" >/dev/null
request_erin=$(run_sql "SELECT id FROM registration_requests
	WHERE nickname = '$nickname_erin' AND status = 1")
[[ "$request_erin" =~ ^[0-9]+$ ]] || fail "[registration] erin's request has no ID"
# A request alice declined before this run, for the list under All (#107).
nickname_frank="ui-frank-$run_tag"
run_sql "INSERT INTO registration_requests (public_key, nickname, reason, invite_id, status,
		decided_by_user_id, decision_reason, decided_at)
	SELECT decode(md5('1-$run_tag') || md5('2-$run_tag'), 'hex'), '$nickname_frank',
		'ui smoke stranger', q.invite_id, 3, u.id, 'not today', '2026-01-02 03:04:05+00'
	FROM registration_requests q, users u
	WHERE q.id = $request_erin AND u.nickname = '$nickname_alice'" >/dev/null
frank_decision="Declined by you · 2026-01-02 03:04 UTC · Reason: not today"
# Every account the Admin section lists; erin's comes only with her approval.
account_count=$(run_sql "SELECT count(*) FROM users")
# The first room of the Admin section's list (by name): the rooms alice makes sort after it.
first_room=$(run_sql "SELECT id || ':' || name FROM rooms ORDER BY name LIMIT 1")
first_room_id=${first_room%%:*}
first_room_name=${first_room#*:}
# The mode alice switches to in the window, and the sentence each mode shows under the picker.
other_mode=2
[[ "$original_mode" == 2 ]] && other_mode=3
mode_texts=(
	""
	"Anyone may sign up on this server; an invite code can give you roles or a room."
	"This server needs an invite code to sign up"
	"This server needs an invite code and approval to sign up"
)
mode_words=("" open invite approval)
# Step 16 lowers the streams-per-room limit for a moment and puts the server's back.
video_limit_original=$(run_sql "SELECT video_max_streams_per_room FROM server_settings")
[[ "$video_limit_original" =~ ^[0-9]+$ ]] ||
	fail "unexpected video_max_streams_per_room '$video_limit_original'"
video_limit=$((video_limit_original > 5 ? video_limit_original - 1 : video_limit_original + 1))
if ((pending_before == 0)); then
	badge_after_approval="wait-gone \"1 pending\" 10000"
else
	badge_after_approval="wait-text \"$pending_before pending\" 10000"
fi
# Step 14 deletes bob's stored file behind the server's back, when this script can reach it
# (dev/live-proof.sh exports HAYCHAT_ATTACHMENT_DIR); alice's card then says why it is gone.
missing_card=""
if [[ -n "${HAYCHAT_ATTACHMENT_DIR:-}" ]]; then
	missing_card="wait-text \"This file is no longer on the server\" 60000
wait-gone \"Save…\" 5000
screenshot $screenshot_dir/49-file-missing.bmp"
fi

# alice's profile is fresh, so its only server gets ID 1; the DM composer's widget ID is
# idOf("dm-input", serverID, peerUserID).
script="$work_dir/alice.uis"
cat >"$script" <<EOF
# Generated by dev/ui-smoke.sh for run $run_tag.
wait-text "# general" 15000
screenshot $screenshot_dir/01-connected.bmp
click "# general"
click "Message #general (Enter to send, Shift+Enter for newline)"
type "$room_message"
screenshot $screenshot_dir/02-room-typed.bmp
key Return
wait-text "$room_message" 10000
screenshot $screenshot_dir/03-room-sent.bmp
# bob's row is drawn twice once his message arrives: under Direct Messages and under Members.
wait-count 2 "$nickname_bob" 30000
screenshot $screenshot_dir/04-dm-received.bmp
click "$nickname_bob"
wait-text "$dm_message" 10000
assert-text "$dm_message"
# The row in Direct Messages shows it under bob's name too (#157).
wait-count 2 "$dm_message" 5000
# bob's message is end-to-end encrypted (protocol 17): it carries the lock badge.
wait-text "🔒" 5000
screenshot $screenshot_dir/05-dm-open.bmp
click-id dm-input 1 $user_bob
type "$reply_message"
key Return
wait-text "$reply_message" 10000
screenshot $screenshot_dir/06-dm-replied.bmp
# Server settings from the sidebar header's gear: bob is listed in the Voice section, and
# Mute for me toggles (local only; the server is not told).
click-id server-settings 1
wait-text "Display name on this server" 5000
click-id server-voice-mute 1 $user_bob
wait-text "Muted for me" 5000
screenshot $screenshot_dir/06b-server-settings.bmp
click-id server-voice-mute 1 $user_bob
wait-text "Mute for me" 5000
click-id server-settings-close 1
# alice signed in as an admin, so the Channels header offers "+ New room".
click "+ New room"
click "e.g. random"
type "$admin_room"
screenshot $screenshot_dir/07-new-room-form.bmp
click-id room-editor-submit
wait-text "# $admin_room" 10000
screenshot $screenshot_dir/08-room-created.bmp
# Voice in #general (room 1 on server 1): the header button, the voice bar, mute, settings.
click "# general"
click-id room-voice 1 1
wait-text "Voice connected: #general on $server_address" 15000
screenshot $screenshot_dir/09-voice-connected.bmp
click-id voice-mute
wait-text "Unmute" 5000
screenshot $screenshot_dir/10-voice-muted.bmp
click-id voice-mute
wait-text "Mute" 5000
click-id rail-settings
click "Voice"
wait-text "No microphone (listen only)" 5000
screenshot $screenshot_dir/11-voice-settings.bmp
scroll-until "Your input in voice. Leave voice to test your microphone." 760 400 1 10000
scroll 760 400 -100
click "No microphone (listen only)"
screenshot $screenshot_dir/11b-voice-listen-only.bmp
scroll-until "You chose no microphone. Choose one above to test it." 760 400 1 10000
# The gear closes settings again (the section scrolls; its Done button is below the fold).
click-id rail-settings
wait-text "You listen only: Settings → Voice is set to no microphone." 5000
click-id voice-mute
hover-id voice-mute
# Scripts do not see a tooltip, which comes after half a second: the picture has it.
wait 800
assert-text "Unmute"
screenshot $screenshot_dir/11c-voice-cannot-unmute.bmp
click-id rail-settings
click "Voice"
scroll 760 400 -100
click-id voice-input-device 0
wait-text "Microphone found: System audio recording device. You are muted." 5000
click-id rail-settings
click-id voice-mute
wait-text "Mute" 5000
click-id voice-leave
wait-text "Join voice" 5000
screenshot $screenshot_dir/12-voice-left.bmp
# Context menus: copy the message from its menu, paste it with the composer's own menu (the
# right-click focuses the composer), and send it again.
right-click "$room_message"
wait-text "Copy message" 5000
screenshot $screenshot_dir/13-message-menu.bmp
click "Copy message"
right-click "Message #general (Enter to send, Shift+Enter for newline)"
wait-text "Paste" 5000
click "Paste"
# The composer applies the paste on its next frame; its text is not findable, so just wait.
wait 300
key Return
wait-count 2 "$room_message" 10000
screenshot $screenshot_dir/14-message-pasted.bmp
# bob posts in the new room once alice is in #general: its unread badge is the only "1" drawn.
wait-text "1" 30000
right-click "# $admin_room"
wait-text "Mark as read" 5000
screenshot $screenshot_dir/15-channel-menu.bmp
click "Mark as read"
screenshot $screenshot_dir/16-channel-read.bmp
# Admin: make bob an admin from his Members row. The menu is rebuilt every frame, so once the
# server's user_updated arrives his entry reads "Remove admin".
right-click-id dm-member 1 $user_bob
wait-text "Make admin" 5000
screenshot $screenshot_dir/17-member-admin-menu.bmp
click "Make admin"
right-click-id dm-member 1 $user_bob
wait-text "Remove admin" 10000
screenshot $screenshot_dir/18-bob-admin.bmp
# Another admin cannot be banned (D6): remove the role, then ban from the same menu. Ban… opens
# Server settings → Admin with the confirmation open and scrolled into view.
click "Remove admin"
right-click-id dm-member 1 $user_bob
wait-text "Make admin" 10000
click "Ban…"
wait-text "Ban $nickname_bob" 5000
wait 500
click-id admin-confirm-text 1 $user_bob
type "$ban_reason"
screenshot $screenshot_dir/19-ban-confirm.bmp
click-id admin-confirm 1 $user_bob
# The server's answer is shown under his row, which keeps its place (sorted by name).
wait-text "Banned $nickname_bob" 10000
wait 300
screenshot $screenshot_dir/20-bob-banned.bmp
click-id admin-member-ban 1 $user_bob
wait-text "Unbanned $nickname_bob" 10000
wait 300
screenshot $screenshot_dir/21-bob-unbanned.bmp
click-id server-settings-close 1
# bob signs in again and joins #general's voice: his name is then drawn a third time (after his
# conversation and Members rows), under the channel. His voice row's menu mutes him for alice
# only and holds his volume.
wait-count 3 "$nickname_bob" 30000
right-click-id voice-participant 1 1 $user_bob
wait-text "Mute for me" 5000
screenshot $screenshot_dir/22-participant-menu.bmp
click "Mute for me"
right-click-id voice-participant 1 1 $user_bob
wait-text "Unmute for me" 5000
key Escape
wait-gone "Unmute for me" 5000
# Room types, from the room form: alice's room becomes voice only (a note replaces the
# composer), then text only (Join voice goes from its header and its menu).
click "# $admin_room"
wait-text "Join voice" 5000
right-click "# $admin_room"
click "Edit room…"
wait-text "Text and voice" 5000
click-id room-type 2
click-id room-editor-submit
wait-text "This room is voice only" 10000
assert-text "Join voice"
screenshot $screenshot_dir/23-room-voice-only.bmp
right-click "# $admin_room"
click "Edit room…"
wait-text "Type" 5000
click-id room-type 1
screenshot $screenshot_dir/24-room-type-text.bmp
click-id room-editor-submit
wait-text "Message #$admin_room (Enter to send, Shift+Enter for newline)" 10000
wait-gone "Join voice" 5000
screenshot $screenshot_dir/25-room-text-only.bmp
right-click "# $admin_room"
wait-text "Copy room name" 5000
assert-text "Mark as read"
wait-gone "Join voice" 1000
screenshot $screenshot_dir/26-text-only-menu.bmp
key Escape
# Server settings from the rail button's menu, scrolled down to the Admin section's rooms list
# (Storage follows it). Under --all the server has every earlier proof's accounts, so the page
# is long and its length depends on them: scroll-until, never a fixed scroll.
right-click-id rail-server 1
click "Server settings"
wait-text "Display name on this server" 5000
scroll-until "Create room…" 760 400 3 30000
scroll-until "Permissions…" 760 400 1 10000
screenshot $screenshot_dir/27-admin-rooms.bmp
# The room's Permissions page straight from its row (#112).
click-id admin-room-permissions 1 $first_room_id
wait-text "Permissions of #$first_room_name" 5000
wait-text "Everyone" 10000
screenshot $screenshot_dir/27b-room-permissions.bmp
click "# general"
wait-gone "Permissions of #$first_room_name" 5000
# Access modes: an Admin invite room from the form, bob invited from his member menu, and the
# room's Members page from its channel menu.
click "+ New room"
click "e.g. random"
type "$access_room"
click-id room-access 3
wait-text "Only admins add and remove people. Members can leave." 5000
# An invite room is encrypted by default (protocol 18); this one is the plain invite room.
wait-text "Encrypt this room: on" 5000
click-id room-editor-encrypt
wait-text "Encrypt this room: off" 5000
screenshot $screenshot_dir/28-access-room-form.bmp
click-id room-editor-submit
wait-text "# $access_room" 10000
right-click-id dm-member 1 $user_bob
click "Invite to room…"
click "Invite to #$access_room"
wait-text "Added $nickname_bob to #$access_room." 10000
right-click "# $access_room"
click "Members…"
wait-text "Members of #$access_room" 5000
wait-text "Leave room" 5000
screenshot $screenshot_dir/29-room-members.bmp
click "Close"
# Encryption keys (protocol 16): bob's Verify encryption… dialog from his member menu fetches
# his bundle and shows the safety number; Mark as verified pins him verified.
right-click-id dm-member 1 $user_bob
click "Verify encryption…"
wait-text "Verify encryption with $nickname_bob" 5000
wait-text "Not verified yet." 10000
screenshot $screenshot_dir/30-verify-dialog.bmp
click-id verify-mark 1 $user_bob
wait-text "Verified. The keys match what you compared." 5000
screenshot $screenshot_dir/31-verified.bmp
click-id verify-close 1 $user_bob
wait-gone "Verify encryption with $nickname_bob" 5000
# Encrypted direct messages (protocol 17): dave has no key on the server, so his conversation
# shows why instead of a composer, with the Send without encryption switch.
click "$nickname_dave"
wait-text "$nickname_dave has not set up encryption yet, so messages to $nickname_dave cannot be encrypted." 10000
screenshot $screenshot_dir/32-fallback-banner.bmp
click-id dm-fallback-switch 1 $user_dave
wait-text "Turn on" 5000
screenshot $screenshot_dir/33-fallback-confirm.bmp
click "Turn on"
wait-text "Unencrypted: the server can read this" 5000
click-id dm-input 1 $user_dave
type "$plain_message"
click "Send unencrypted"
wait-text "$plain_message" 10000
wait-text "Unencrypted" 5000
screenshot $screenshot_dir/34-fallback-sent.bmp
# Encrypted rooms (protocol 18): Encrypt this room is on by default for an invite room, with
# alice checked as a manager (bob is no longer an admin); the Members page that opens shows the
# verified member list.
click "+ New room"
click "e.g. random"
type "$encrypted_room"
click-id room-access 3
wait-text "Encrypt this room: on" 5000
# The managers list makes the form taller than the window: it and Create are below the fold.
scroll 760 400 100
wait-text "[x] $nickname_alice (you)" 5000
screenshot $screenshot_dir/35-encrypted-room-form.bmp
click-id room-editor-submit
wait-text "Members of #$encrypted_room" 10000
wait-text "Managers" 10000
wait-text "$nickname_alice (you) (manager) · You" 10000
screenshot $screenshot_dir/36-encrypted-room-members.bmp
click "Close"
# The one who makes a room with managers joins it as one of them, and only the channel list that the
# client then asks for has it.
wait-text "# $encrypted_room" 10000
# Sender chains (protocol 19): alice's message in the encrypted room is sealed with her chain;
# the header and the message carry the lock (member list lines do not).
click "# $encrypted_room"
wait-text "🔒 # $encrypted_room" 10000
click "Message #$encrypted_room (Enter to send, Shift+Enter for newline)"
type "$encrypted_room_message"
key Return
wait-text "$encrypted_room_message" 15000
wait-text "🔒" 5000
screenshot $screenshot_dir/37-encrypted-room-message.bmp
# The approver badge (D18) on the sidebar gear: erin's request waited before the window opened.
wait-text "⚙ $gear_badge" 10000
screenshot $screenshot_dir/38-approver-badge.bmp
# The accounts of the Admin section (#70): a search in either case, a role on top of it that
# leaves nobody, and Clear filter.
click-id server-settings 1
wait-text "Display name on this server" 5000
scroll-until "Only banned" 760 400 2 30000
click-id admin-members-search 1
type "UI-BOB-$run_tag"
# The count is under the filter, which may be at the bottom of the view.
scroll-until "1 of $account_count accounts" 760 400 1 10000
scroll-until "Make admin" 760 400 1 10000
wait-id 5000 admin-member-ban 1 $user_bob
screenshot $screenshot_dir/38b-members-search.bmp
click "Admins"
wait-text "No account matches." 5000
assert-text "0 of $account_count accounts"
screenshot $screenshot_dir/38c-members-no-match.bmp
click-id admin-members-clear 1
wait-text "$account_count of $account_count accounts" 5000
# Roles (protocol 23): a new role with Create invites and (protocol 45) Manage messages from
# Server settings → Admin → Roles.
scroll-until "New role…" 760 400 2 30000
click-id admin-role-new 1
scroll-until "Room keepers" 760 400 2 10000
click-id admin-role-name 1 0
type "$gui_role"
scroll-until "Create invites" 760 400 2 10000
click-id admin-role-permission 1 0 2
scroll-until "Manage messages" 760 400 2 10000
click-id admin-role-permission 1 0 9
# What the permission lets the role do, under its checkbox.
scroll-until "Delete messages of people who rank below them, in the rooms they are in, and handle reports on them." 760 400 2 10000
scroll-until "Create" 760 400 2 10000
screenshot $screenshot_dir/39-role-form.bmp
click-id admin-role-save 1 0
# The form closes on the server's answer and the role takes its place; scrolling before then
# (a slow runner) moves past where the role appears. The form was taller than what takes its
# place, so back up to the list's top first.
wait-gone "New role" 10000
scroll-until "New role…" 760 400 -2 10000
scroll-until "$gui_role" 760 400 2 10000
screenshot $screenshot_dir/40-role-created.bmp
# The order of the roles (protocol 47): $mods_role is the one above the new role. Down with the
# keyboard, then up again with its button.
click-id admin-role-select 1 $mods_role_id
key Alt+Down
wait-text "Moved the role $mods_role" 10000
screenshot $screenshot_dir/40b-role-moved.bmp
click-id admin-role-up 1 $mods_role_id
wait 1000
screenshot $screenshot_dir/40c-role-moved-back.bmp
# Registration (protocol 25): the mode picker, there and back.
scroll-until "Invite + approval" 760 400 2 10000
click-id admin-registration-mode 1 $other_mode
wait-text "${mode_texts[$other_mode]}" 10000
screenshot $screenshot_dir/41-registration-mode.bmp
click-id admin-registration-mode 1 $original_mode
wait-text "${mode_texts[$original_mode]}" 10000
# Invites: a code made with the form's defaults is shown once, with Copy and Copy link.
scroll-until "New invite…" 760 400 2 10000
click-id admin-invite-new 1
scroll-until "Create code" 760 400 2 10000
click-id admin-invite-create 1
scroll-until "Copy link" 760 400 -2 10000
screenshot $screenshot_dir/42-invite-created.bmp
click-id admin-invite-done 1
wait-gone "Copy link" 5000
# Sign-up requests: the badge counts erin, and Approve drops it.
scroll-until "$nickname_erin" 760 400 2 10000
wait-text "$pending_with_erin pending" 5000
screenshot $screenshot_dir/43-signup-requests.bmp
click-id admin-request-approve 1 $request_erin
$badge_after_approval
# erin's new account joins the list above, which pushes her request down.
scroll-until "Approved" 760 400 2 10000
screenshot $screenshot_dir/44-request-approved.bmp
click-id server-settings-close 1
# Another visit starts with the pending requests. All (#107) adds the decided ones: the one alice
# declined, which only the server knows, and erin's, which the server dropped with her sign-up.
click-id server-settings 1
wait-text "Display name on this server" 5000
scroll-until "All" 760 400 2 30000
wait-gone "$nickname_frank" 5000
click "All"
scroll-until "$frank_decision" 760 400 2 10000
screenshot $screenshot_dir/44b-requests-all.bmp
scroll-until "Approved" 760 400 1 10000
assert-text "$nickname_erin"
click-id server-settings-close 1
# Manage messages (protocol 45, #154) in #general for a role, on the room's Permissions page.
# Everyone cannot have it (permission bit 7 of role 0): that click does nothing, or the server
# would refuse the save.
right-click "# general"
click "Edit room…"
wait-text "Permissions…" 5000
click "Permissions…"
wait-text "Permissions of #general" 5000
wait-text "Everyone" 10000
click-id room-permission 0 7
scroll-until "$mods_role" 760 400 2 10000
click-id room-permission $mods_role_id 7
wait 300
screenshot $screenshot_dir/44c-manage-messages.bmp
scroll-until "Save" 760 400 2 10000
click-id room-permissions-save
scroll-until "Saved the room's permissions." 760 400 -2 10000
screenshot $screenshot_dir/44d-manage-messages-saved.bmp
# Attachments (F4). The native dialogs cannot be driven: attach-file adds a file as if it was
# picked, save-path answers the next Save…; drop-file drops one on the window
# (SDL_EVENT_DROP_FILE). Chip indexes count from 0 in the order added.
click "# general"
wait-text "Message #general (Enter to send, Shift+Enter for newline)" 5000
attach-file $alice_file
drop-file $huge_file
wait-text "Attachment is too large" 5000
wait-text "Waiting for 1 upload to finish…" 5000
screenshot $screenshot_dir/45-composer-chips.bmp
click-id room-file-chip-remove 1 1 1
wait-gone "Attachment is too large" 5000
wait-gone "Waiting for 1 upload to finish…" 30000
click "Message #general (Enter to send, Shift+Enter for newline)"
type "$file_message"
screenshot $screenshot_dir/46-composer-ready.bmp
click-id room-send 1 1
wait-text "$file_message" 10000
wait-text "Save…" 10000
assert-text "$alice_file_name"
screenshot $screenshot_dir/47-file-card.bmp
# Retry (#140): the file is not there yet, so its chip fails; once bob says it is, Retry on the
# chip uploads it.
attach-file $late_file
wait-text "Cannot read the file" 5000
wait-text "Retry or remove the file that could not be uploaded to send" 5000
screenshot $screenshot_dir/47b-chip-retry.bmp
wait-text "$late_ready" 60000
click-id room-file-chip-retry 1 1 0
wait-gone "Cannot read the file" 5000
wait-gone "Waiting for 1 upload to finish…" 30000
click "Message #general (Enter to send, Shift+Enter for newline)"
type "$late_message"
click-id room-send 1 1
wait-text "$late_message" 10000
wait-text "$late_file_name" 10000
screenshot $screenshot_dir/47c-retried-file.bmp
# Photos (#287): one goes without its details and its chip says so; a damaged one waits until
# she attaches it as it is. The composer sends both. Then the setting, off and on again.
attach-file $photo_file
wait-text "1.7 KB · details removed" 30000
attach-file $damaged_photo
wait-text "Not cleaned" 30000
wait-text "Details could not be removed from a photo: attach it as it is, or remove it" 5000
screenshot $screenshot_dir/47d-photo-chips.bmp
click-id room-file-chip-retry 1 1 1
wait-gone "Not cleaned" 5000
wait-gone "Waiting for 1 upload to finish…" 30000
click "Message #general (Enter to send, Shift+Enter for newline)"
type "$photo_message"
screenshot $screenshot_dir/47e-photos-ready.bmp
click-id room-send 1 1
wait-gone "1.7 KB · details removed" 10000
wait-text "$photo_message" 10000
# In the message they are pictures (#142). Anyone can sign up on this server, but these are her own,
# so they load by themselves, and of the damaged one nothing can be shown.
wait-text "This picture could not be shown" 20000
wait-gone "Show picture (1.7 KB)" 5000
screenshot $screenshot_dir/47e-photos-sent.bmp
click-id rail-settings
click-id settings-tab 4
wait-text "Remove location and camera details from photos" 5000
screenshot $screenshot_dir/47f-files-settings.bmp
click-id settings-photo-details
click-id rail-settings
attach-file $photo_file
wait-text "3.3 KB" 30000
screenshot $screenshot_dir/47g-photo-kept-whole.bmp
click-id room-file-chip-remove 1 1 0
click-id rail-settings
click-id settings-tab 4
click-id settings-photo-details
screenshot $screenshot_dir/47h-files-settings-on.bmp
click-id rail-settings
# bob saves it, then sends alice an encrypted file in their conversation.
click-id dm-conversation 1 $user_bob
wait-text "$bob_file_name" 120000
save-path $alice_saved
click "Save…"
wait-text "Cancel" 5000
screenshot $screenshot_dir/48-file-saving.bmp
wait-text "Saved as $(basename "$alice_saved")" 30000
screenshot $screenshot_dir/49-file-saved.bmp
$missing_card
# A direct message with a file, queued while the peer's key is on its way (#136): hold-keys
# keeps gail's key back, both messages wait in view, and go out in order once it is let in.
hold-keys on
click "$nickname_gail"
wait-text "Setting up encryption…" 10000
attach-file $queued_file
wait-gone "Waiting for 1 upload to finish…" 30000
click-id dm-input 1 $user_gail
type "$queued_message"
key Return
wait-text "Waiting to send: 📎 $queued_file_name · $queued_message" 5000
click-id dm-input 1 $user_gail
type "$queued_after"
key Return
wait-text "Waiting to send: $queued_after" 5000
wait 500
assert-text "Setting up encryption…"
assert-text "Waiting to send: 📎 $queued_file_name · $queued_message"
screenshot $screenshot_dir/49b-dm-queued.bmp
hold-keys off
wait-gone "Waiting to send: 📎 $queued_file_name · $queued_message" 10000
wait-text "$queued_message" 10000
wait-text "$queued_file_name" 10000
wait-text "$queued_after" 10000
wait-gone "Setting up encryption…" 5000
screenshot $screenshot_dir/49c-dm-queue-sent.bmp
# Admin: remove her own file from its card's menu, with a reason. The photos stand below it.
click "# general"
wait-text "$photo_message" 10000
scroll-until "$alice_file_name" "$photo_message" -1 10000
right-click "$alice_file_name"
wait-text "Remove attachment…" 5000
screenshot $screenshot_dir/50-file-menu.bmp
click "Remove attachment…"
wait-text "Reason (optional)" 5000
click-id attachment-remove-reason 1
type "$remove_reason"
screenshot $screenshot_dir/51-remove-confirm.bmp
click-id attachment-remove-confirm 1
wait-gone "Reason (optional)" 10000
wait-text "Attachment removed by an admin" 10000
screenshot $screenshot_dir/52-file-removed.bmp
# Admin → Storage, at the end of the Admin section.
click-id server-settings 1
wait-text "Display name on this server" 5000
scroll-until "Free space" 760 400 3 60000
screenshot $screenshot_dir/53-admin-storage.bmp
# Removed files (protocol 29, #138), after Storage: her removal, newest first, with its reason.
scroll-until "Reason: $remove_reason" 760 400 3 60000
assert-text "Removed files"
assert-text "$alice_file_name"
screenshot $screenshot_dir/54-removed-files.bmp
click-id server-settings-close 1
# Editing and deleting messages (#76 M3). Edit message from the menu opens the "Editing
# message" bar with the text in its own field; Ctrl+A and typing replace it. The transcript is
# still where the removed file is: back to its end.
click "# general"
wait-text "$photo_message" 10000
scroll 760 400 100
click "Message #general (Enter to send, Shift+Enter for newline)"
type "$edit_target"
key Return
wait-text "$edit_target" 10000
right-click "$edit_target"
wait-text "Edit message" 5000
screenshot $screenshot_dir/55-message-menu.bmp
click "Edit message"
wait-text "Editing message" 5000
screenshot $screenshot_dir/56-editing.bmp
key Ctrl+A
type "$edit_first"
key Return
wait-gone "Editing message" 5000
wait-text "$edit_first" 10000
wait-text "(edited)" 5000
screenshot $screenshot_dir/57-edited.bmp
# Up in the empty composer edits her newest message again.
click "Message #general (Enter to send, Shift+Enter for newline)"
key Up
wait-text "Editing message" 5000
key Ctrl+A
type "$edit_second"
key Return
wait-text "$edit_second" 10000
wait-gone "$edit_first" 10000
# Resting on "(edited)" opens the history: the original and both edits, oldest first (the
# newest is drawn twice, in the transcript and in the history).
hover "(edited)"
wait-text "Edit history" 5000
wait-text "Original" 5000
wait-text "$edit_target" 5000
wait-text "$edit_first" 5000
wait-count 2 "$edit_second" 5000
screenshot $screenshot_dir/58-edit-history.bmp
hover 640 80
wait-gone "Edit history" 5000
# The history from the keyboard (#157), of bob's newest message, whose history does not fit. The
# original is on top; scroll-until over the popover's title reaches the last edit. The popover is
# under or over its message, depending on how full #general is, so no coordinate would do.
wait-text "$history_text $history_edits" 120000
click "Message #general (Enter to send, Shift+Enter for newline)"
type "$kept_draft"
key Ctrl+Up
wait-text "Edit history" 5000
wait-text "Original" 10000
assert-text "Esc to close"
wait-gone "Edit $history_edits" 1000
screenshot $screenshot_dir/58b-history-long.bmp
scroll-until "Edit $history_edits" "Edit history" 2 10000
wait-gone "Original" 5000
screenshot $screenshot_dir/58c-history-scrolled.bmp
# Page Up goes back; the next older edited message is alice's own.
key PageUp
key PageUp
key PageUp
wait-text "Original" 5000
key Ctrl+Up
wait-text "$edit_first" 5000
wait-text "$edit_target" 5000
screenshot $screenshot_dir/58d-history-older.bmp
key Escape
wait-gone "Edit history" 5000
# The draft is still in the composer, which still has the keyboard: bob receives it.
key Return
wait-text "$kept_draft" 10000
# While she edits a message, Ctrl+Up opens its history; Esc closes that, not the edit.
right-click "$edit_second"
click "Edit message"
wait-text "Editing message" 5000
key Ctrl+Up
wait-text "Edit history" 5000
wait-text "$edit_target" 5000
screenshot $screenshot_dir/58e-history-while-editing.bmp
key Escape
wait-gone "Edit history" 5000
assert-text "Editing message"
key Escape
wait-gone "Editing message" 5000
# Delete her message from its menu: a confirmation, then the tombstone.
right-click "$edit_second"
click "Delete message…"
wait-text "Delete message" 5000
screenshot $screenshot_dir/59-delete-confirm.bmp
click-id message-delete-confirm 1
wait-text "Message deleted" 10000
wait-gone "$edit_second" 5000
screenshot $screenshot_dir/60-deleted.bmp
# As an admin, delete bob's message: members see "Removed by the server".
wait-text "$bob_doomed" 120000
right-click "$bob_doomed"
click "Delete message…"
wait-text "Delete message" 5000
screenshot $screenshot_dir/61-admin-delete-confirm.bmp
click-id message-delete-confirm 1
wait-text "Removed by the server" 10000
wait-gone "$bob_doomed" 5000
screenshot $screenshot_dir/62-admin-deleted.bmp
# A direct message: the conversation with bob is end-to-end encrypted, so the edit is sealed.
click-id dm-conversation 1 $user_bob
click-id dm-input 1 $user_bob
# Up opens her newest message here for editing; Esc leaves it unchanged.
key Up
wait-text "Editing message" 5000
key Escape
wait-gone "Editing message" 5000
click-id dm-input 1 $user_bob
type "$dm_edit_target"
key Return
wait-text "$dm_edit_target" 10000
right-click "$dm_edit_target"
click "Edit message"
wait-text "Editing message" 5000
key Ctrl+A
type "$dm_edited"
key Return
wait-text "(edited)" 10000
# In the transcript and in bob's row, whose preview follows the edit and then the delete.
wait-count 2 "$dm_edited" 10000
screenshot $screenshot_dir/63-dm-edited.bmp
right-click "$dm_edited"
click "Delete message…"
wait-text "Delete message" 5000
click-id message-delete-confirm 1
wait-count 2 "Message deleted" 10000
wait-gone "$dm_edited" 5000
screenshot $screenshot_dir/64-dm-deleted.bmp
# Reports (#267): bob's report of carol's message, at the top of the Admin section.
click-id server-settings 1
wait-text "Display name on this server" 5000
scroll-until "$report_reason" 760 400 2 60000
wait-text "$reported_message" 10000
wait-text "Verified: $nickname_carol signed this. You have not compared keys with them." 10000
assert-text "From $nickname_carol · reported by $nickname_bob"
screenshot $screenshot_dir/64b-report.bmp
# Delete the message from its report, with a second click: the report keeps its own copy.
click-id admin-report-delete 1 $report_id
wait-text "Delete for everyone" 5000
click-id admin-report-delete 1 $report_id
wait-gone "Delete for everyone" 10000
assert-text "$reported_message"
screenshot $screenshot_dir/64c-reported-message-deleted.bmp
click-id admin-report-close 1 $report_id
# The report is at the window's edge: the page scrolls the note and its button into view.
wait-text "What was done about it" 5000
type "$report_note"
wait-text "Close report" 5000
screenshot $screenshot_dir/64d-report-close.bmp
key Return
wait-gone "$reported_message" 10000
scroll-until "Closed" 760 400 -2 30000
click-id admin-reports-closed 1
scroll-until "$report_note" 760 400 2 30000
assert-text "$reported_message"
screenshot $screenshot_dir/64e-report-closed.bmp
# Kick who wrote it, from the report: the Members table's confirmation, scrolled into view.
click-id admin-report-kick 1 $report_id
wait-text "Kick $nickname_carol" 5000
wait 500
click-id admin-confirm-text 1 $user_carol
type "$report_kick_reason"
screenshot $screenshot_dir/64f-report-kick.bmp
click-id admin-confirm 1 $user_carol
wait-text "Kicked $nickname_carol" 10000
# The moderation log of one person (#303): carol, found by name, then both sides of her part.
scroll-until "Search for a person" 760 400 3 60000
click-id admin-moderation-search 1
type "$nickname_carol"
wait-id 5000 admin-moderation-person 1 $user_carol
screenshot $screenshot_dir/64g-moderation-search.bmp
click-id admin-moderation-person 1 $user_carol
wait-text "Only what was done to $nickname_carol." 5000
scroll-until "You kicked $nickname_carol" 760 400 1 10000
screenshot $screenshot_dir/64h-moderation-person.bmp
click-id admin-moderation-side 1 1
wait-text "Only what was done by $nickname_carol." 5000
wait-text "Nothing was done by $nickname_carol." 10000
screenshot $screenshot_dir/64i-moderation-by-person.bmp
click-id admin-moderation-everybody 1
wait-text "Search for a person" 5000
click-id server-settings-close 1
# Video (#208). The camera is a test pattern (video-source), never a real one. bob is still in
# #general's voice (step 7); alice joins, and bob shares his camera once 65 is taken.
video-source camera pattern:640x360@15
click "# general"
click-id room-voice 1 1
wait-text "Voice connected: #general on $server_address" 15000
screenshot $screenshot_dir/65-video-voice.bmp
# bob's tile (video-tile SERVER ROOM USER KIND, 0 a camera) shows pictures, not a note.
wait-id 60000 video-tile 1 1 $user_bob 0
wait-gone "Waiting for video" 30000
screenshot $screenshot_dir/66-video-grid.bmp
# Her own camera from the voice bar: her self view joins the grid.
click-id voice-camera
wait-text "Camera on" 30000
wait-id 10000 video-tile 1 1 $user_alice_for_dave 0
wait-gone "Waiting for video" 30000
screenshot $screenshot_dir/67-video-self-view.bmp
# A click focuses bob's tile on the stage; Esc returns to the grid.
click-id video-tile 1 1 $user_bob 0
wait-text "Click or press Esc for the grid" 5000
screenshot $screenshot_dir/68-video-focus.bmp
key Escape
wait-gone "Click or press Esc for the grid" 5000
screenshot $screenshot_dir/69-video-grid-again.bmp
# bob shares a pattern screen: a Watch tile (V5), and watching focuses it.
wait-id 60000 video-watch 1 1 $user_bob 1
screenshot $screenshot_dir/70-video-watch.bmp
click-id video-watch 1 1 $user_bob 1
wait-text "Click or press Esc for the grid" 5000
wait-gone "Waiting for video" 30000
screenshot $screenshot_dir/71-video-screen.bmp
key Escape
wait-gone "Click or press Esc for the grid" 5000
# The sound of bob's screen (#226): the sign on its tile, which turns it off and on, and its volume.
wait-id 30000 video-sound 1 1 $user_bob
hover-id video-sound 1 1 $user_bob
# A script does not see a tooltip: the picture has it.
wait 800
screenshot $screenshot_dir/71a-sound-heard.bmp
# The server tells bob of a pause at most every 500 ms: he is to hear that she listens first.
wait 1500
click-id video-sound 1 1 $user_bob
wait-text "🔇 sound off" 5000
# The click was the sign's, not the tile's.
wait-gone "Click or press Esc for the grid" 5000
screenshot $screenshot_dir/71b-sound-off.bmp
click-id video-sound 1 1 $user_bob
wait-gone "🔇 sound off" 5000
right-click-id video-tile 1 1 $user_bob 1
wait-text "Screen volume: 100 %" 5000
screenshot $screenshot_dir/71c-sound-menu.bmp
key Escape
wait-gone "Screen volume: 100 %" 5000
# Her own screen: what the menu of Screen offers, and the question before the first time.
video-source screen pattern:1280x720@5
sound-source tone:440
right-click-id voice-screen
wait-text "Share sound" 5000
screenshot $screenshot_dir/71d-sound-screen-menu.bmp
key Escape
wait-gone "Share sound" 5000
click-id voice-screen
wait-text "Sharing" 30000
hover-id voice-screen-sound
wait 800
screenshot $screenshot_dir/71e-sound-button.bmp
click-id voice-screen-sound
wait-text "$sound_shares_text" 5000
screenshot $screenshot_dir/71f-sound-question.bmp
click-id voice-sound-cancel
wait-gone "$sound_shares_text" 5000
click-id voice-screen-sound
click-id voice-sound-share
wait-text "Sound on" 30000
wait-id 10000 video-sound 1 1 $user_alice_for_dave
screenshot $screenshot_dir/71g-sound-on.bmp
# The next screen has the sound again, and says so.
click-id voice-screen
wait-gone "Sound on" 5000
click-id voice-screen
wait-text "The sound of this computer is shared too." 30000
screenshot $screenshot_dir/71h-sound-came-along.bmp
click-id voice-sound-off
wait-gone "The sound of this computer is shared too." 5000
# A source that is not there, as when the computer's sound ends by itself.
sound-source file:$work_dir/no-such-sound.f32
click-id voice-screen-sound
wait-text "$sound_ended_text" 15000
screenshot $screenshot_dir/71i-sound-ended.bmp
sound-source tone:440
click-id voice-screen-sound
wait-text "Sound on" 30000
screenshot $screenshot_dir/71j-sound-again.bmp
# An admin's other session turns sound off for the server now. The screens go on.
wait-text "Sharing sound is turned off on this server" 30000
hover-id voice-screen-sound
wait 800
screenshot $screenshot_dir/71k-sound-server-off.bmp
click-id voice-screen
wait-gone "Sharing" 5000
click-id voice-screen
wait-text "$sound_missing_text" 30000
screenshot $screenshot_dir/71l-sound-missing.bmp
click-id voice-screen
wait-gone "Sharing" 5000
# Time for the shell to turn it on again.
wait-id 30000 video-sound 1 1 $user_bob
# Settings → Video while her camera is on shows its self view.
click-id rail-settings
click-id settings-tab 2
wait-text "Your camera is on in voice: this is what others see." 5000
screenshot $screenshot_dir/72-video-settings.bmp
click-id rail-settings
# Admin → Video (after Member logs): a lower streams-per-room limit, saved, then the old one.
click-id server-settings 1
wait-text "Display name on this server" 5000
scroll-until "Streams per room" 760 400 3 60000
click-id admin-video-field 1 0
key Ctrl+A
type "$video_limit"
scroll-until "Server key" 760 400 2 30000
click-id admin-video-save 1
wait-text "Saved." 10000
# The sound of a shared screen (#226) has a switch and a bitrate there.
scroll-until "Allow sound with a shared screen" 760 400 -2 30000
wait-text "Allow sound with a shared screen" 5000
# Current load (protocol 37, #237): bob's camera and screen, asked for while the screen is open.
scroll-until "Budget in use" 760 400 2 30000
wait-text "Sound bitrate (kbit/s)" 5000
screenshot $screenshot_dir/73-admin-video.bmp
scroll-until "Streams per room" 760 400 -2 30000
click-id admin-video-field 1 0
key Ctrl+A
type "$video_limit_original"
scroll-until "Server key" 760 400 2 30000
click-id admin-video-save 1
wait-text "Saved." 10000
click-id server-settings-close 1
# V11: another room pauses bob's camera; back in #general it resumes. The screen she watches goes on
# in the picture-in-picture (#225) until she closes that.
click "# general"
wait-id 10000 video-tile 1 1 $user_bob 0
wait 3000
screenshot $screenshot_dir/73b-video-general.bmp
click "# $admin_room"
wait-id 10000 video-pip-stream 1 1 $user_bob 1
wait 3000
wait-gone "Waiting for video" 30000
screenshot $screenshot_dir/74-video-pip.bmp
# Time for the shell to look at what bob was told before the click pauses his screen.
wait 2000
click-id video-pip-close
wait 3000
screenshot $screenshot_dir/74b-video-pip-closed.bmp
click "# general"
wait-id 10000 video-tile 1 1 $user_bob 0
wait 3000
screenshot $screenshot_dir/75-video-back.bmp
click-id rail-settings
click-id settings-tab 2
wait-id 10000 video-pip-stream 1 1 $user_bob 1
scroll-until "Show a small picture of the call" 760 500 2 20000
screenshot $screenshot_dir/75a-video-pip-settings.bmp
click-id video-pip
wait-id 10000 video-tile 1 1 $user_bob 0
click-id voice-leave
wait-text "Join voice" 5000
# Settings file (#68), at the end of the General page.
click-id rail-settings
wait-text "Add a server" 5000
scroll 700 400 40
wait 200
save-path $settings_export
click-id settings-export
wait-text "Saved to $settings_export" 5000
screenshot $screenshot_dir/75b-settings-file.bmp
attach-file $settings_import
wait-text "•  Input gain: 150% (now 100%)" 5000
assert-text "•  192.0.2.68:4000, no key: HayChat trusts the first one it sees, named \"Elsewhere\""
screenshot $screenshot_dir/75c-settings-import.bmp
scroll 700 400 40
wait 200
click-id settings-import-confirm
wait-text "The settings are imported." 5000
screenshot $screenshot_dir/75d-settings-imported.bmp
# Key backup (#84). attach-file and save-path answer the Keys page's file dialogs while it is
# shown. The page is longer than the window: the pointer scrolls to its end for the restore. The
# messages of alice's encrypted direct conversation go along (#85), which is what the box is for.
click-id settings-tab 3
wait-text "Back up your keys" 5000
wait-id 20000 keys-export-messages
click-id keys-export-passphrase
type "too short"
click-id keys-export
wait-text "The passphrase needs at least 12 characters." 5000
screenshot $screenshot_dir/76-keys-short.bmp
# Settings → Devices (#86): a name for this computer, and the words that HayChat suggests for the
# file of another one. They are on the screenshot only.
click-id settings-tab 6
wait-text "Your computers" 5000
click-id devices-rename 0
wait-text "What do you call this computer?" 5000
click-id devices-name
key Ctrl+A
type "Desktop"
screenshot $screenshot_dir/80-devices-name.bmp
click-id devices-name-save
wait-text "Desktop" 5000
screenshot $screenshot_dir/80b-devices.bmp
click-id devices-add
wait-text "Use your account on another computer" 5000
wait-id 5000 keys-other-words
click-id keys-other-words
wait 200
screenshot $screenshot_dir/80c-devices-add.bmp
click-id keys-done
# The account's passphrase: alice takes one of her own. Then this computer has a key of its own and
# signs in again, and the account's key is there only behind the passphrase. Her other session, on a
# copy of the profile from before, becomes a device by itself, which the notice says here.
wait-id 5000 passphrase-protect
click-id passphrase-protect
wait-text "Your passphrase. Write it down." 5000
screenshot $screenshot_dir/80e-devices-protect.bmp
click-id passphrase-own
wait-id 5000 passphrase-new
click-id passphrase-new
type "$key_passphrase"
click-id passphrase-repeat
type "$key_passphrase"
screenshot $screenshot_dir/80f-devices-protect-own.bmp
click-id passphrase-confirm
wait-text "Your account has its passphrase now." 30000
wait-text "A device was added to your account." 20000
# That one is online on this server, so the two can hear of each other.
wait-gone "It is on none of this computer's servers." 10000
screenshot $screenshot_dir/80g-devices-protected.bmp
wait 700
click-id device-notice 7
wait-gone "A device was added to your account." 5000
click-id passphrase-try
wait-text "Do you still know your account's passphrase?" 5000
click-id passphrase-current
type "not her passphrase"
click-id passphrase-confirm
wait-text "This is not your account's passphrase." 30000
screenshot $screenshot_dir/80h-devices-try.bmp
click-id passphrase-forgotten
wait-id 5000 passphrase-choose
screenshot $screenshot_dir/80i-devices-forgotten.bmp
click-id passphrase-cancel
wait-text "Your computers" 5000
# Files are written with that passphrase, typed once.
click-id devices-add
wait-id 5000 keys-export-passphrase
click-id keys-export-passphrase
type "$key_passphrase"
save-path $added_backup
click-id keys-export
wait-text "Saved to $added_backup" 30000
wait 700
screenshot $screenshot_dir/80d-devices-saved.bmp
click-id keys-add-computer-done
wait-text "Your computers" 5000
click-id settings-tab 3
wait-text "Back up your keys" 5000
wait-id 20000 keys-export-messages
click-id keys-export-passphrase
type "$key_passphrase"
save-path $key_backup
click-id keys-export
wait-text "Saved to $key_backup" 30000
screenshot $screenshot_dir/77-keys-saved.bmp
attach-file $key_backup
scroll 700 400 40
wait 200
click-id keys-import-passphrase
type "$key_passphrase"
screenshot $screenshot_dir/78-keys-restore.bmp
click-id keys-restore
wait-text "Use this backup?" 30000
click-id keys-add-messages
wait-text "No messages were added. This computer has them already." 30000
screenshot $screenshot_dir/78b-keys-nothing-added.bmp
# This computer is one of the account's, so the rest of the file is not for it.
scroll 700 400 40
wait 200
click-id keys-import-passphrase
type "$key_passphrase"
click-id keys-restore
wait-text "Use this backup?" 30000
assert-text "This computer is already a device of this account, so there is nothing to restore."
screenshot $screenshot_dir/79-keys-active.bmp
click-id keys-confirm-cancel
quit
EOF

cat >"$settings_import" <<'EOF'
{"format": "haychat-settings", "version": 1, "voice_input_gain": 1.5,
 "servers": [{"host": "192.0.2.68", "port": 4000, "name": "Elsewhere"}]}
EOF

# Step 21's window: the account has another name on the server than the one set here.
nickname_heidi="ui-heidi-$run_tag"
renamed_heidi="ui-other-$run_tag"
rename_script="$work_dir/rename.ui"
cat >"$rename_script" <<EOF
wait-text "# general" 15000
click-id server-settings 1
wait-text "This server has you as \\"$renamed_heidi\\"." 5000
screenshot $screenshot_dir/98-other-name.bmp
click "Use \\"$nickname_heidi\\""
wait-gone "This server has you as \\"$renamed_heidi\\"." 5000
wait-text "Connected as $nickname_heidi" 15000
screenshot $screenshot_dir/99-own-name.bmp
quit
EOF

# Step 22's window: the same account, whose only computer this is, makes room for a new one.
new_account_backup="$work_dir/heidi.hckeys"
new_account_script="$work_dir/new-account.ui"
cat >"$new_account_script" <<EOF
wait-text "# general" 15000
click-id rail-settings
click-id settings-tab 6
scroll-until "Make a new account…" 700 400 2 20000
screenshot $screenshot_dir/100-new-account-list.bmp
click-id devices-new-account
wait-text "Make a new account on this computer?" 5000
wait 700
screenshot $screenshot_dir/100a-new-account.bmp
# Without the box the button does nothing.
scroll-until "Cancel" 700 400 2 20000
wait 700
screenshot $screenshot_dir/100b-new-account-end.bmp
click-id new-account-confirm
wait 300
wait-text "Make a new account on this computer?" 300
scroll-until "Back up the old account first…" 700 400 2 20000
click-id new-account-backup
wait-text "Back up the old account" 5000
wait-id 5000 keys-own-passphrase
screenshot $screenshot_dir/100c-new-account-backup.bmp
click-id keys-own-passphrase
wait-id 5000 keys-export-repeat
click-id keys-export-passphrase
type "$key_passphrase"
click-id keys-export-repeat
type "$key_passphrase"
save-path $new_account_backup
click-id keys-export
wait-text "Saved to $new_account_backup" 60000
wait 700
screenshot $screenshot_dir/100d-new-account-saved.bmp
click-id new-account-go-on
scroll-until "The old account is saved in $new_account_backup" 700 400 2 20000
scroll-until "Cancel" 700 400 2 20000
click-id new-account-accept
wait 700
screenshot $screenshot_dir/100e-new-account-ready.bmp
click-id new-account-confirm
wait-text "You have a new account on this computer." 15000
wait 700
screenshot $screenshot_dir/100f-new-account-done.bmp
click-id new-account-done
wait-text "Your computers" 5000
click-id rail-settings
wait-text "Connected as $nickname_heidi 2" 15000
wait-text "# general" 15000
screenshot $screenshot_dir/100g-new-account-in.bmp
quit
EOF

# Step 23's window; what it clicks is known only when ivan's accounts are there, so it is written
# then, and its pictures are named here.
nickname_judy="ui-judy-$run_tag"
nickname_ivan="ui-ivan-$run_tag"
nickname_new_ivan="ui-new-ivan-$run_tag"
ivans_role="ui-helpers-$run_tag"
ivans_room="ui-ivans-$run_tag"
replace_script="$work_dir/replace.ui"
replace_shots=(
	"$screenshot_dir/105-replace-account-choose.bmp"
	"$screenshot_dir/106-replace-account-check.bmp"
	"$screenshot_dir/107-replace-account-done.bmp"
	"$screenshot_dir/108-replace-account-added.bmp"
	"$screenshot_dir/109-replace-account-log.bmp"
)

# Step 17's second window: a new profile on its first-run screen.
restore_script="$work_dir/restore.ui"
cat >"$restore_script" <<EOF
wait-text "Welcome to HayChat" 15000
click-id settings-restore-keys
wait-id 5000 keys-choose
attach-file $added_backup
wait-text "$added_backup" 5000
click-id keys-import-passphrase
type "$key_passphrase"
screenshot $screenshot_dir/82-first-run-restore.bmp
key Return
wait-text "Restore this backup?" 30000
wait-text "HayChat will connect to:" 1000
wait-text "Is the computer this backup came from still in use?" 1000
screenshot $screenshot_dir/82b-first-run-confirm.bmp
scroll 700 400 40
wait 200
# Without the answer the button does nothing, nor without the box.
click-id keys-accept
click-id keys-confirm
wait 500
assert-text "Restore this backup?"
click-id keys-writer-in-use
click-id keys-accept
click-id keys-confirm
wait 500
assert-text "Restore this backup?"
click-id keys-accept
screenshot $screenshot_dir/82c-first-run-answered.bmp
click-id keys-confirm
wait-gone "Restore this backup?" 30000
wait-id 30000 keys-done
screenshot $screenshot_dir/83-first-run-restored.bmp
wait 700
click-id keys-done
wait-text "# general" 15000
wait-id 15000 dm-conversation 1 $user_bob
click-id dm-conversation 1 $user_bob
wait-text "$dm_message" 15000
screenshot $screenshot_dir/84-first-run-direct.bmp
# The message cache (#85): what was just read is kept, and can be deleted in Settings → Storage.
click-id rail-settings
click-id settings-tab 5
wait-text "Messages on this device" 5000
# The page hears of new files within ten seconds.
wait-id 20000 storage-delete 0
screenshot $screenshot_dir/84b-storage.bmp
click-id storage-delete 0
wait-id 5000 storage-delete-confirm 0
screenshot $screenshot_dir/84c-storage-confirm.bmp
click-id storage-delete-cancel 0
wait-id 5000 storage-delete 0
click-id storage-delete 0
wait-id 5000 storage-delete-confirm 0
click-id storage-delete-confirm 0
wait-text "No messages are kept on this device yet." 10000
screenshot $screenshot_dir/84d-storage-empty.bmp
# The backup is of this very account now, so its messages can come back without the rest of it.
click-id settings-tab 3
wait-text "Back up your keys" 5000
attach-file $key_backup
scroll 700 400 40
wait 200
click-id keys-import-passphrase
type "$key_passphrase"
click-id keys-restore
wait-text "Use this backup?" 30000
screenshot $screenshot_dir/84e-keys-add.bmp
click-id keys-add-messages
# What was added is told where the page begins.
wait-id 30000 keys-export-passphrase
wait 1000
screenshot $screenshot_dir/84f-keys-added.bmp
click-id settings-tab 5
wait-id 20000 storage-delete 0
click-id settings-tab 6
wait-id 5000 devices-remove 1
wait-text "Desktop" 1000
screenshot $screenshot_dir/84g-devices-two.bmp
click-id rail-settings
wait-text "$dm_message" 5000
quit
EOF

# alice's own computer after that: another one was added, and bob's account has one more as well,
# which is dated from long before alice's computer knew him (#442).
devices_script="$work_dir/devices.uis"
bob_dated=$(($(date +%s) - 100 * 86400))
bob_dated_day=$(date -u -d "@$bob_dated" +%F)
cat >"$devices_script" <<EOF
wait-text "# general" 15000
wait-text "A device was added to your account." 15000
screenshot $screenshot_dir/85a-devices-notice.bmp
wait 700
click-id device-notice 7
wait-gone "A device was added to your account." 5000
wait-id 15000 dm-conversation 1 $user_bob
click-id dm-conversation 1 $user_bob
wait-text "$nickname_bob added a device, dated $bob_dated_day." 15000
screenshot $screenshot_dir/85b-devices-contact.bmp
right-click-id dm-member 1 $user_bob
click "Verify encryption…"
wait-text "Verify encryption with $nickname_bob" 5000
wait 500
screenshot $screenshot_dir/85c-devices-verify.bmp
click "Close"
wait-gone "Verify encryption with $nickname_bob" 5000
click-id rail-settings
click-id settings-tab 6
wait-id 5000 devices-remove 2
click-id devices-remove 2
wait-text "Was it lost or stolen?" 5000
screenshot $screenshot_dir/85d-devices-remove.bmp
wait 700
# Without the answer the button does nothing.
click-id devices-remove-confirm
wait 300
assert-text "Was it lost or stolen?"
click-id remove-unused
wait-id 5000 passphrase-current
click-id passphrase-current
type "$key_passphrase"
screenshot $screenshot_dir/85e-devices-remove-unused.bmp
click-id devices-remove-confirm
wait-text "It is removed. Your contacts hear of it from the server." 30000
screenshot $screenshot_dir/85f-devices-removed.bmp
# Later alice finds out that it was stolen.
click-id devices-past
wait-text "Removed computers" 5000
wait-id 5000 removed-lost 0
wait 700
screenshot $screenshot_dir/85g-devices-past.bmp
click-id removed-lost 0
wait-text "It was lost or stolen" 5000
click-id passphrase-current
type "$key_passphrase"
screenshot $screenshot_dir/85h-devices-later-lost.bmp
wait 700
click-id devices-remove-confirm
wait-id 30000 contacts-send
wait-text "Tell your contacts now?" 1000
# The server has the list, and the key on that computer is behind the passphrase.
wait-text "The device is locked out." 15000
screenshot $screenshot_dir/85i-devices-locked-out.bmp
wait 700
click-id contacts-later
wait-id 5000 devices-past
wait 700
click-id devices-past
# The contacts can be told later as well.
wait-id 5000 removed-tell 0
wait 700
screenshot $screenshot_dir/85j-devices-past-lost.bmp
click-id removed-tell 0
wait-id 5000 contacts-send
wait 700
click-id contacts-later
wait-id 5000 devices-past
wait 1000
quit
EOF

# And the restored one after it was removed: what is on it can be read, and deleted.
removed_script="$work_dir/removed.uis"
cat >"$removed_script" <<EOF
wait-text "This computer was removed from your account." 20000
screenshot $screenshot_dir/86-removed-notice.bmp
wait 700
click-id device-notice 16
wait-text "The messages on this computer" 5000
wait-id 5000 kept-open 0
wait 300
screenshot $screenshot_dir/86b-removed-kept.bmp
click "$nickname_bob"
wait-text "$dm_message" 15000
screenshot $screenshot_dir/86c-removed-kept-messages.bmp
click-id kept-list
wait-id 5000 kept-back
click-id kept-back
wait-text "This computer was removed from your account." 5000
screenshot $screenshot_dir/86d-removed-tab.bmp
click-id device-notice 15
wait-text "Delete everything on this computer?" 5000
screenshot $screenshot_dir/86e-removed-delete.bmp
click-id delete-cancel
wait-gone "Delete everything on this computer?" 5000
click-id device-notice 15
wait-text "Delete everything on this computer?" 5000
wait 700
click-id delete-everything
wait-text "Everything that HayChat had on this computer is deleted." 30000
wait-id 5000 delete-close
wait 300
screenshot $screenshot_dir/86f-removed-deleted.bmp
quit
EOF

# A copy of alice's profile from before her account had a passphrase, which was away since.
late_script="$work_dir/late.uis"
cat >"$late_script" <<EOF
# Her first computer has its place now, and a passphrase, which this one asks about before it takes
# it. It was her, though she says no at first.
wait-text "Was it you who set a new passphrase for your account?" 20000
wait 700
screenshot $screenshot_dir/81-devices-offered.bmp
click-id device-notice 2
wait-text "Somebody else can use your account." 5000
wait 700
screenshot $screenshot_dir/81a-devices-not-mine.bmp
scroll-until "It was me after all" 700 400 2 20000
wait 700
click-id not-mine-back
wait-text "A computer on your account may not be yours." 5000
wait 300
screenshot $screenshot_dir/81d-devices-not-mine-list.bmp
scroll-until "What you have to do…" 700 400 2 20000
screenshot $screenshot_dir/81f-devices-not-mine-section.bmp
click-id passphrase-not-mine
wait-text "Somebody else can use your account." 5000
scroll-until "It was me after all" 700 400 2 20000
wait 700
screenshot $screenshot_dir/81g-devices-not-mine-end.bmp
click-id not-mine-it-was-me
wait-text "This computer is now a device of its own." 5000
screenshot $screenshot_dir/81-devices-copied.bmp
wait 700
click-id device-notice 5
wait-text "Your computers" 5000
screenshot $screenshot_dir/81b-devices-copied-list.bmp
click-id rail-settings
wait-gone "This computer is now a device of its own." 5000
wait-text "# general" 15000
wait 1000
screenshot $screenshot_dir/81c-devices-copied-next.bmp
# It has the locked key since she said so, and deletes the one that it came with.
click-id rail-settings
click-id settings-tab 6
scroll-until "Change it…" 700 400 2 20000
wait-gone "The key that is still on this computer without one" 15000
screenshot $screenshot_dir/81e-devices-copied-locked.bmp
# What the page about a new account says to an admin with other computers. She does not want one.
scroll-until "Make a new account…" 700 400 2 20000
screenshot $screenshot_dir/81h-devices-new-account.bmp
click-id devices-new-account
wait-text "Make a new account on this computer?" 5000
wait 700
screenshot $screenshot_dir/81i-new-account-admin.bmp
scroll-until "Cancel" 700 400 2 20000
wait 700
screenshot $screenshot_dir/81j-new-account-admin-end.bmp
click-id new-account-cancel
wait-text "Your computers" 5000
quit
EOF

# hana's laptop was stolen. It let gail into two rooms, and marked her as verified. hana is no admin,
# and her account has no passphrase.
stolen_script="$work_dir/stolen.uis"
cat >"$stolen_script" <<EOF
wait-text "# general" 15000
wait-id 15000 dm-conversation 1 $user_bob
click-id rail-settings
click-id settings-tab 6
wait-id 5000 devices-remove 1
click-id devices-remove 1
wait-text "Was it lost or stolen?" 5000
screenshot $screenshot_dir/82g-stolen-remove.bmp
click-id remove-lost
wait-id 5000 remove-day
screenshot $screenshot_dir/82h-stolen-lost.bmp
click-id remove-day
wait-id 5000 remove-day-text
click-id remove-day-text
# Today stands there.
key Ctrl+A
type "$(date -u -d yesterday +%F)"
wait 200
screenshot $screenshot_dir/82i-stolen-day.bmp
click-id remove-no-day
wait 700
click-id devices-remove-confirm
wait-id 30000 contacts-send
wait-text "Tell your contacts now?" 1000
# Whoever has it can come back with the account's key.
wait-text "$hanas_laptop is removed from your account." 1000
wait 700
screenshot $screenshot_dir/82j-stolen-locked-out.bmp
click-id contacts-send
wait-text "What a lost computer did" 10000
wait-id 10000 lost-undo 1
wait 500
screenshot $screenshot_dir/82k-stolen-what-it-did.bmp
quit
EOF

# Her computer at home at its next start.
lost_script="$work_dir/lost.uis"
lost_notice="Somebody else may have done that. This computer writes nothing there until you have said"
lost_notice+=" what may stay."
cat >"$lost_script" <<EOF
wait-text "$lost_notice" 20000
screenshot $screenshot_dir/87-lost-notice.bmp
wait 700
click-id device-notice 14
wait-text "What a lost computer did" 5000
wait-id 5000 lost-undo 1
wait 700
screenshot $screenshot_dir/87b-lost-page.bmp
wait-text "Contacts to compare again" 5000
click-id lost-undo 0
# hana is a manager there, so her computer signs it, and nothing is left to say about that room.
wait-gone "All of these may stay" 5000
wait-gone "HayChat is undoing this." 30000
wait 300
screenshot $screenshot_dir/87c-lost-one-undone.bmp
click-id rail-settings
wait-text "# $lost_room" 5000
click "# $lost_room"
wait-id 5000 room-lost 2
wait-text "What you send here waits for now." 5000
wait 700
screenshot $screenshot_dir/87d-lost-strip.bmp
click-id room-lost 2
wait-id 10000 room-lost 4
wait 700
screenshot $screenshot_dir/87e-lost-strip-undo.bmp
click-id room-lost 4
wait-id 5000 tell-send
wait 300
screenshot $screenshot_dir/87f-lost-tell.bmp
click-id tell-send
wait-text "Your message is on its way." 5000
wait-id 5000 lost-compare 0
wait 700
click-id lost-compare 0
wait-text "Verify encryption with $nickname_gail" 5000
wait 500
screenshot $screenshot_dir/87g-lost-compare.bmp
click "Close"
wait-gone "Verify encryption with $nickname_gail" 5000
click-id lost-read 0
wait-gone "Contacts to compare again" 5000
screenshot $screenshot_dir/87h-lost-told.bmp
click-id lost-back
wait-id 5000 devices-lost
wait 300
screenshot $screenshot_dir/87i-lost-passphrase.bmp
quit
EOF

# The smallest window (step 16): bob's camera over his conversation with alice, and the sound of her
# screen and of his.
small_script="$work_dir/small.uis"
cat >"$small_script" <<EOF
# Generated by dev/ui-smoke.sh for run $run_tag.
wait-text "# general" 15000
click "# general"
# The button waits for the connection.
wait-id 20000 room-voice 1 1
click-id room-voice 1 1
wait-id 60000 video-tile 1 1 $user_bob 0
wait-gone "Waiting for video" 30000
# His conversation is the first row that says so, further down than the window shows.
scroll-until "verified" 180 200 1 20000
click-id dm-conversation 1 $user_bob
wait-id 10000 video-pip-stream 1 1 $user_bob 0
wait 1000
wait-gone "Waiting for video" 30000
screenshot $screenshot_dir/81a-video-pip-small.bmp
hover-id video-pip
wait-text "Go to #general on $server_address" 5000
screenshot $screenshot_dir/81b-video-pip-hover.bmp
right-click-id dm-input 1 $user_bob
wait-text "Paste" 5000
screenshot $screenshot_dir/81c-video-pip-menu.bmp
key Escape
wait-gone "Paste" 5000
click-id video-pip
wait-id 10000 video-tile 1 1 $user_bob 0
wait-gone "Waiting for video" 30000
click-id dm-conversation 1 $user_bob
click-id video-pip-close
wait 500
screenshot $screenshot_dir/81d-video-pip-small-closed.bmp
video-source screen pattern:640x360@5
sound-source tone:440
click-id voice-screen
wait-text "The sound of this computer is shared too." 30000
screenshot $screenshot_dir/81e-sound-small.bmp
click-id voice-screen
wait-gone "The sound of this computer is shared too." 10000
# The rooms are above his conversation again.
scroll-until "# general" 180 200 -1 20000
click "# general"
wait-id 60000 video-watch 1 1 $user_bob 1
click-id video-watch 1 1 $user_bob 1
wait-id 30000 video-sound 1 1 $user_bob
wait-gone "Waiting for video" 30000
screenshot $screenshot_dir/81f-sound-small-stage.bmp
scroll-until "verified" 180 200 1 20000
click-id dm-conversation 1 $user_bob
wait-id 10000 video-pip-stream 1 1 $user_bob 1
wait-id 5000 video-sound 1 1 $user_bob
wait 1000
screenshot $screenshot_dir/81g-sound-pip.bmp
click-id video-sound 1 1 $user_bob
wait 500
screenshot $screenshot_dir/81h-sound-pip-off.bmp
click-id voice-leave
quit
EOF

# carol's window (step 19). The menu is rebuilt every frame, so Delete message… comes and goes in
# the open one as alice's account assigns and removes the role, once 85 and 89 are taken.
carol_script="$work_dir/carol.uis"
cat >"$carol_script" <<EOF
# Generated by dev/ui-smoke.sh for run $run_tag.
wait-text "# general" 15000
click "# general"
wait-text "$moderated_message" 30000
wait-text "$admin_message" 30000
wait-text "$kept_message" 30000
right-click "$moderated_message"
wait-text "Copy message" 5000
wait-gone "Delete message…" 1000
screenshot $screenshot_dir/85-member-menu.bmp
wait-text "Delete message…" 60000
screenshot $screenshot_dir/86-moderator-menu.bmp
click "Delete message…"
wait-text "Delete message" 5000
screenshot $screenshot_dir/87-moderator-confirm.bmp
click-id message-delete-confirm 1
wait-gone "$moderated_message" 10000
assert-text "Removed by the server"
screenshot $screenshot_dir/88-moderator-deleted.bmp
right-click "$admin_message"
wait-text "Copy message" 5000
wait-gone "Delete message…" 1000
key Escape
wait-gone "Copy message" 5000
right-click "$kept_message"
wait-text "Delete message…" 5000
screenshot $screenshot_dir/89-moderator-menu-again.bmp
wait-gone "Delete message…" 60000
assert-text "Copy message"
screenshot $screenshot_dir/90-role-gone-menu.bmp
key Escape
assert-text "$kept_message"
# She reports it (step 20): the dialog shows what she reports and says who gets what.
right-click "$kept_message"
wait-text "Report message…" 5000
click "Report message…"
wait-text "Report message" 5000
wait-count 2 "$kept_message" 5000
type "$carol_reason"
screenshot $screenshot_dir/91-report-dialog.bmp
click-id message-report-send 1
wait-text "Thank you. The report was filed. You are not told what becomes of it." 10000
screenshot $screenshot_dir/92-report-filed.bmp
click-id message-report-cancel 1
wait-gone "Report message" 5000
assert-text "$kept_message"
# Ban people (protocol 47): the entry appears in dave's open menu once the role holds it.
right-click-id dm-member 1 $user_dave
wait-text "Ban…" 60000
screenshot $screenshot_dir/93-moderator-member-menu.bmp
click "Ban…"
wait-text "Reason (required)" 5000
wait 500
screenshot $screenshot_dir/94-moderator-ban-no-reason.bmp
# Without a reason there is nothing to click, and Return in the empty field sends nothing.
click-id admin-confirm-text 1 $user_dave
key Return
wait 500
assert-text "Reason (required)"
type "$moderator_reason"
screenshot $screenshot_dir/95-moderator-ban-reason.bmp
click-id admin-confirm 1 $user_dave
wait-text "Banned $nickname_dave" 10000
screenshot $screenshot_dir/96-moderator-banned.bmp
click-id server-settings-close 1
# An admin outranks her: the entry is there, but does nothing.
right-click-id dm-member 1 $user_alice_for_dave
wait-text "Ban…" 5000
screenshot $screenshot_dir/97-moderator-admin-menu.bmp
click "Ban…"
wait 500
wait-gone "Reason (required)" 1000
key Escape
# Stop video (protocol 58, #230), which needs Kick people: from the menu of bob's tile.
video-source camera pattern:640x360@15
click "# general"
click-id room-voice 1 1
wait-id 60000 video-tile 1 1 $user_bob 0
wait-gone "Waiting for video" 30000
right-click-id video-tile 1 1 $user_bob 0
wait-text "Stop video…" 5000
screenshot $screenshot_dir/97a-stop-video-menu.bmp
click "Stop video…"
wait-text "Stop the video of $nickname_bob" 5000
assert-text "Reason (optional)"
wait 500
click-id admin-confirm-text 1 $user_bob
type "$stop_video_reason"
screenshot $screenshot_dir/97b-stop-video-confirm.bmp
click-id admin-confirm 1 $user_bob
wait-text "$nickname_bob cannot share video for 10 minutes" 10000
wait 300
screenshot $screenshot_dir/97c-stop-video-done.bmp
click-id server-settings-close 1
click "# general"
wait 500
screenshot $screenshot_dir/97d-stop-video-room.bmp
# Her own camera, which alice's other session stops: the voice bar says why, and for how long.
click-id voice-camera
wait-text "Camera on" 30000
right-click-id video-tile 1 1 $user_carol 0
wait-text "Stop video (this is yours)" 5000
screenshot $screenshot_dir/97e-stop-video-own.bmp
key Escape
wait-text "$stopped_text 10 minutes. Reason: $long_stop_reason" 60000
wait 300
screenshot $screenshot_dir/97f-video-stopped.bmp
click-id voice-camera
wait 500
wait-gone "Camera on" 5000
wait-text "$stopped_text 10 minutes. Reason: $long_stop_reason" 5000
screenshot $screenshot_dir/97g-video-refused.bmp
quit
EOF

# The screenshots the run must write, taken from the GUI scripts themselves so the final check
# cannot drift from them. Any left in a reused HAYCHAT_UI_SCREENSHOT_DIR are removed first, so
# a shot this run failed to write is reported as missing.
expected_shots=()
while IFS= read -r line; do
	[[ "$line" == "screenshot "* ]] || continue
	expected_shots+=("${line#screenshot }")
done < <(cat -- "$script" "$small_script" "$restore_script" "$devices_script" "$removed_script" \
	"$late_script" "$stolen_script" "$lost_script" "$carol_script" "$rename_script" \
	"$new_account_script")
[[ ${#expected_shots[@]} -gt 0 ]] || fail "the GUI script takes no screenshots"
expected_shots+=("${replace_shots[@]}")
rm -f -- "${expected_shots[@]}"

# Anything bob printed before the window opens cannot be about alice's new room.
admin_start=$(wc -l <"$work_dir/bob.out")
echo "==> [ui] starting the GUI as alice (SDL_VIDEO_DRIVER=${SDL_VIDEO_DRIVER:-offscreen})"
# SDL's dummy camera driver: Settings → Video lists cameras, and no real one is ever opened.
SDL_VIDEO_DRIVER=${SDL_VIDEO_DRIVER:-offscreen} SDL_AUDIO_DRIVER=${SDL_AUDIO_DRIVER:-dummy} \
	SDL_CAMERA_DRIVER=dummy \
	"$client_bin" --ui-script "$script" \
	--name "$nickname_alice" --server "$server_address" \
	--config-dir "$work_dir/profile-alice" --window 1280x800 \
	>"$work_dir/alice.out" 2>"$work_dir/alice.err" &
gui_pid=$!
# Until alice has sent her reply, her window must stay up; stop waiting as soon as it exits.
watched_pid=$gui_pid

echo "==> [ui] alice sends to #general from the window, bob receives it"
room_pattern="^\\{\"event\":\"room_chat\",.*\"senderNickname\":\"$nickname_alice\","
room_pattern+=".*\"content\":\"$room_message\"\\}$"
room_line=$(wait_for_match bob "$room_pattern") ||
	fail "[room] bob did not receive alice's room message"
echo "    bob< $room_line"

echo "==> [ui] bob sends alice a direct message, alice opens it in the window"
expect_ok bob users
[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$nickname_alice\",\"isOnline\":true, ]] ||
	fail "[dm] bob's users do not list $nickname_alice as online"
user_alice=${BASH_REMATCH[1]}
expect_ok bob dm "$user_alice" "$dm_message"

echo "==> [ui] alice replies from the window, bob receives it"
# alice may quit as soon as her reply is drawn, so her exit no longer ends the wait.
watched_pid=""
reply_pattern="^\\{\"event\":\"direct_message\",.*\"senderID\":$user_alice,"
reply_pattern+=".*\"content\":\"$reply_message\"\\}$"
reply_line=$(wait_for_match bob "$reply_pattern") ||
	fail "[dm] bob did not receive alice's reply"
echo "    bob< $reply_line"

echo "==> [ui] alice creates a room from the window, bob sees it"
membership_line=$(wait_for_match bob \
	'^\{"event":"room_membership",.*"joined":true,"userID":[0-9]+\}$' "$admin_start") ||
	fail "[admin] bob did not receive room_membership for alice's new room"
echo "    bob< $membership_line"
wait_for_match bob "^\\{\"event\":\"room_list\",.*\"name\":\"$admin_room\"" "$admin_start" \
	>/dev/null ||
	fail "[admin] bob's room list never listed $admin_room"
expect_ok bob rooms
[[ "$last_result" == *"\"name\":\"$admin_room\""* ]] ||
	fail "[admin] bob's rooms do not list $admin_room"
[[ "$last_result" =~ \{\"id\":([0-9]+),\"name\":\"$admin_room\" ]] ||
	fail "[admin] bob's rooms give no ID for $admin_room"
admin_room_id=${BASH_REMATCH[1]}

echo "==> [ui] alice joins voice in #general from the window, bob sees her, muted, then gone"
voice_pattern="^\\{\"event\":\"voice_participants\",.*\"roomID\":1,.*"
voice_pattern+="\\{\"userID\":$user_alice,\"nickname\":\"$nickname_alice\",\"muted\":false,"
voice_line=$(wait_for_match bob "$voice_pattern" "$admin_start") ||
	fail "[voice] bob never saw alice in #general's voice"
echo "    bob< $voice_line"
muted_pattern="^\\{\"event\":\"voice_participants\",.*\"roomID\":1,.*"
muted_pattern+="\\{\"userID\":$user_alice,\"nickname\":\"$nickname_alice\",\"muted\":true,"
muted_line=$(wait_for_match bob "$muted_pattern" "$admin_start") ||
	fail "[voice] bob never saw alice muted"
echo "    bob< $muted_line"
empty_line=$(wait_for_match bob \
	'^\{"event":"voice_participants",.*"roomID":1,.*"participants":\[\]\}$' "$admin_start") ||
	fail "[voice] bob never saw #general's voice empty after alice left"
echo "    bob< $empty_line"
# From her join to that empty list: joined, muted, unmuted, listening only (and still muted with
# the microphone that she picked again), unmuted.
voice_mutes=$(tail -n +"$((admin_start + 1))" "$work_dir/bob.out" |
	grep -E '^\{"event":"voice_participants",.*"roomID":1,' | sed '/"participants":\[\]}$/q' |
	grep -oE "\"userID\":$user_alice,\"nickname\":\"[^\"]*\",\"muted\":(true|false)" |
	sed 's/.*://' | uniq | paste -sd' ') || true
[[ "$voice_mutes" == "false true false true false" ]] ||
	fail "[voice] bob saw alice's mute go $voice_mutes"
echo "    bob saw alice's mute go $voice_mutes"

echo "==> [ui] alice copies her message from its menu and pastes it into the composer"
first_room_line=$(grep -nE -m1 "$room_pattern" "$work_dir/bob.out" | cut -d: -f1)
again_line=$(wait_for_match bob "$room_pattern" "$first_room_line") ||
	fail "[menu] bob did not receive alice's pasted copy of her message"
echo "    bob< $again_line"

echo "==> [ui] bob posts in alice's new room, alice marks it read from the channel's menu"
# A second session of alice's account sees the read marker the server sends every session. It
# runs on a copy of her profile (same identity key): two clients writing one key store would
# overwrite each other's pins (an encrypted room's head, alice's verification of bob).
cp -r -- "$work_dir/profile-alice" "$work_dir/profile-alicewatch"
rm -rf -- "$work_dir/profile-alicewatch/haychat/keys"
cp -r -- "$work_dir/profile-alicewatch" "$work_dir/profile-alicelate"
alice_account_key=$(tr -d ' \n' <"$work_dir/profile-alicelate/haychat/config.json" |
	grep -oE '"private_key":"[0-9a-f]{64}"' | head -n1 | grep -oE '[0-9a-f]{64}')
[[ ${#alice_account_key} -eq 64 ]] || fail "[devices] no account key in the copy of alice's profile"
start_client alice-watch "$nickname_alice" alicewatch
expect_connected alice-watch
expect_ok bob send "$admin_room_id" "$unread_message"
marker_pattern="^\\{\"event\":\"read_marker\",.*\"kind\":\"room\","
marker_pattern+="\"conversationID\":$admin_room_id,.*\"unreadCount\":0\\}$"
marker_line=$(wait_for_match alice-watch "$marker_pattern") ||
	fail "[menu] alice's account never got a read marker for $admin_room"
echo "    alice-watch< $marker_line"

echo "==> [ui] alice makes bob an admin from his member menu, bob sees it without reconnecting"
admin_on=$(wait_for_match bob '^\{"event":"account_updated",.*"isAdmin":true,' "$admin_start") ||
	fail "[admin] bob never got account_updated with isAdmin true"
echo "    bob< $admin_on"
admin_off=$(wait_for_match bob '^\{"event":"account_updated",.*"isAdmin":false,' "$admin_start") ||
	fail "[admin] bob never got account_updated with isAdmin false"
echo "    bob< $admin_off"

echo "==> [ui] alice bans bob from his member menu with a reason"
ban_pattern="^\\{\"event\":\"session_ended\",.*\"kind\":\"banned\",.*\"reason\":\"$ban_reason\""
ban_line=$(wait_for_match bob "$ban_pattern" "$admin_start") ||
	fail "[admin] bob never got session_ended banned with the reason"
echo "    bob< $ban_line"

echo "==> [ui] alice unbans bob in the Admin section, bob signs in again and joins voice"
unbanned_shot="\"file\":\"$screenshot_dir/21-bob-unbanned.bmp\""
for ((attempt = 0; attempt < command_timeout_secs * 5; attempt++)); do
	grep -Fq -- "$unbanned_shot" "$work_dir/alice.out" && break
	kill -0 "$gui_pid" 2>/dev/null || fail "[admin] alice's window exited before the unban"
	sleep 0.2
done
grep -Fq -- "$unbanned_shot" "$work_dir/alice.out" || fail "[admin] alice never unbanned bob"
reconnect_start=$(wc -l <"$work_dir/bob.out")
expect_ok bob reconnect
reconnected=$(wait_for_line bob '{"event":"connected",' "$reconnect_start") ||
	fail "[admin] bob could not sign in again after the unban"
echo "    bob< $reconnected"
expect_ok bob wait room_list 5000
expect_ok bob voice-join 1

# wait_for_shot NAME: waits (up to 4 minutes) until the open window took screenshot NAME.
wait_for_shot() {
	local shot="\"file\":\"$screenshot_dir/$1\"" attempt
	for ((attempt = 0; attempt < 1200; attempt++)); do
		grep -Fq -- "$shot" "$work_dir/$gui_name.out" && return 0
		kill -0 "$gui_pid" 2>/dev/null || fail "$gui_name's window exited before $1"
		sleep 0.2
	done
	fail "$gui_name's window never took $1"
}

echo "==> [ui] alice sends a file to #general from the window; bob saves it and checks it"
wait_for_shot 47-file-card.bmp
file_pattern="^\\{\"event\":\"room_chat\",.*\"senderNickname\":\"$nickname_alice\","
file_pattern+=".*\"name\":\"$alice_file_name\""
file_line=$(wait_for_match bob "$file_pattern" "$reconnect_start") ||
	fail "[files] bob did not receive alice's file"
echo "    bob< $file_line"
[[ "$file_line" == *"\"sha256\":\"$alice_file_sha\""*'"encrypted":false,"removed":false'* ]] ||
	fail "[files] bob's room_chat does not list alice's file as she signed it"
[[ "$file_line" == *"\"protection\":\"plain\",\"content\":\"$file_message\"}" ]] ||
	fail "[files] bob did not verify alice's message with its file"
[[ "$file_line" =~ \"messageID\":([0-9]+), ]] || fail "[files] no message ID in $file_line"
file_message_id=${BASH_REMATCH[1]}
[[ "$file_line" =~ \"blobID\":\"([0-9a-f]{32})\" ]] || fail "[files] no blob ID in $file_line"
alice_blob=${BASH_REMATCH[1]}
bob_saved="$work_dir/bob-saved-$run_tag.bin"
download_start=$(wc -l <"$work_dir/bob.out")
expect_ok bob attach-download 1 "$file_message_id" 0 "$bob_saved"
wait_for_match bob '^\{"event":"attachment_done",.*"direction":"download"' "$download_start" \
	>/dev/null || fail "[files] bob could not save alice's file"
[[ "$(sha256sum "$bob_saved" | cut -d' ' -f1)" == "$alice_file_sha" ]] ||
	fail "[files] bob's copy of alice's file does not match"

echo "==> [ui] a file alice attached too early is there now; she retries its chip (#140)"
wait_for_shot 47b-chip-retry.bmp
head -c $((300 * 1024)) /dev/urandom >"$late_file"
late_file_sha=$(sha256sum "$late_file" | cut -d' ' -f1)
expect_ok bob send 1 "$late_ready"
late_pattern="^\\{\"event\":\"room_chat\",.*\"sha256\":\"$late_file_sha\",\"name\":"
late_pattern+="\"$late_file_name\".*\"content\":\"$late_message\"\\}\$"
late_line=$(wait_for_match bob "$late_pattern" "$reconnect_start") ||
	fail "[files] bob did not receive the file alice retried"
echo "    bob< $late_line"

echo "==> [ui] alice's photo arrives without its details, the damaged one as it is (#287)"
wait_for_shot 47h-files-settings-on.bmp
photo_line=$(wait_for_match bob \
	"^\\{\"event\":\"room_chat\",.*\"content\":\"$photo_message\"\\}\$" "$reconnect_start") ||
	fail "[files] bob did not receive alice's photos"
echo "    bob< $photo_line"
clean_sha=$(sha256sum "$photo_dir/photo.clean.jpg" | cut -d' ' -f1)
damaged_sha=$(sha256sum "$damaged_photo" | cut -d' ' -f1)
[[ "$photo_line" == *"\"sha256\":\"$clean_sha\""*"\"sha256\":\"$damaged_sha\""* ]] ||
	fail "[files] expected the cleaned photo and the damaged one as it is"

echo "==> [ui] bob sends alice an encrypted file; she saves it through its card"
upload_start=$(wc -l <"$work_dir/bob.out")
expect_ok bob attach-upload "@$user_alice" "$bob_file"
upload_line=$(wait_for_match bob '^\{"event":"attachment_done",.*"direction":"upload"' \
	"$upload_start") || fail "[files] bob's upload did not finish"
[[ "$upload_line" == *'"encrypted":true'* ]] || fail "[files] bob's file to alice was not sealed"
[[ "$upload_line" =~ \"blobID\":\"([0-9a-f]{32})\" ]] || fail "[files] no blob in $upload_line"
bob_blob=${BASH_REMATCH[1]}
dm_start=$(wc -l <"$work_dir/bob.out")
expect_ok bob dm "$user_alice" --attach "$bob_blob" "$bob_file_message"
dm_line=$(wait_for_match bob "^\\{\"event\":\"direct_message\",.*\"blobID\":\"$bob_blob\"" \
	"$dm_start") || fail "[files] bob's message with his file did not come back"
[[ "$dm_line" =~ \"id\":([0-9]+),\"senderID\" ]] || fail "[files] no message ID in $dm_line"
bob_file_message_id=${BASH_REMATCH[1]}

if [[ -n "$missing_card" ]]; then
	echo "==> [ui] the server loses bob's file; alice's card says so (#167)"
	wait_for_shot 49-file-saved.bmp
	rm -- "$HAYCHAT_ATTACHMENT_DIR/blobs/${bob_blob:0:2}/$bob_blob"
	missing_start=$(wc -l <"$work_dir/bob.out")
	expect_ok bob attach-download "@$user_alice" "$bob_file_message_id" 0 "$work_dir/bob-again.bin"
	missing_line=$(wait_for_match bob \
		"^\\{\"event\":\"attachment_removed\",.*\"blobID\":\"$bob_blob\",.*\"kind\":\"missing\"" \
		"$missing_start") || fail "[files] bob never heard that the server lost his file"
	echo "    bob< $missing_line"
fi

echo "==> [ui] bob posts in #general for alice to delete as an admin (#76 M3)"
edits_start=$(wc -l <"$work_dir/bob.out")
expect_ok bob send 1 "$bob_doomed"

echo "==> [ui] bob edits a message until its history is longer than the popover (#157)"
wait_for_shot 58-edit-history.bmp
history_start=$(wc -l <"$work_dir/bob.out")
expect_ok bob send 1 "$history_text 0"
history_line=$(wait_for_match bob \
	"^\\{\"event\":\"room_chat\",.*\"content\":\"$history_text 0\"\\}$" "$history_start") ||
	fail "[history] bob did not see his own message"
[[ "$history_line" =~ \"messageID\":([0-9]+), ]] || fail "[history] no ID in $history_line"
history_message_id=${BASH_REMATCH[1]}
for ((version = 1; version <= history_edits; version++)); do
	expect_ok bob msg-edit 1 "$history_message_id" "$history_text $version" >/dev/null
done

echo "==> [ui] video (#208): bob shares a pattern camera, then a pattern screen, in voice"
wait_for_shot 65-video-voice.bmp
video_start=$(wc -l <"$work_dir/bob.out")
expect_ok bob video-source camera pattern:640x360@15
expect_ok bob video-start camera
wait_for_shot 69-video-grid-again.bmp
expect_ok bob video-source screen pattern:1280x720@5
expect_ok bob video-start screen

echo "==> [ui] the sound of the screens (#226), from test sources"
wait_for_shot 71-video-screen.bmp
expect_ok bob sound-source tone:440
expect_ok bob sound-start
# bob_sound PAUSED: after line sound_start, which it moves on to what it found, the server tells him
# that somebody, or nobody, listens.
bob_sound() {
	local pattern line
	pattern="^\\{\"event\":\"video_bitrate\",.*\"kind\":\"sound\",.*\"paused\":$1\\}$"
	line=$(wait_for_match bob "$pattern" "$sound_start") ||
		fail "[sound] bob's sound was not paused=$1"
	echo "    bob< $line"
	line=$(grep -nE -m1 -- "$pattern" <(tail -n "+$((sound_start + 1))" "$work_dir/bob.out"))
	sound_start=$((sound_start + ${line%%:*}))
}
sound_start=$video_start
bob_sound false
wait_for_shot 71a-sound-heard.bmp
bob_sound true
wait_for_shot 71g-sound-on.bmp
alice_sound="^\\{\"event\":\"video_streams\",.*\"userID\":$user_alice,[^}]*\"kind\":\"sound\""
sound_line=$(wait_for_match bob "$alice_sound" "$sound_start") ||
	fail "[sound] bob never heard that alice shares sound"
echo "    bob< $sound_line"
wait_for_shot 71j-sound-again.bmp
expect_ok alice-watch video-settings sound=off
wait_for_shot 71l-sound-missing.bmp
sound_start=$(wc -l <"$work_dir/bob.out")
expect_ok alice-watch video-settings sound=on
wait_for_match bob '^\{"event":"video_settings",.*"screenSoundEnabled":true' "$sound_start" \
	>/dev/null || fail "[sound] bob never heard that sound is on again"
expect_ok bob sound-start

wait_for_shot 73-admin-video.bmp
limit_pattern="^\\{\"event\":\"video_settings\",\"serverID\":1,.*"
limit_pattern+="\"maxStreamsPerRoom\":$video_limit,"
limit_line=$(wait_for_match bob "$limit_pattern" "$video_start") ||
	fail "[video] bob never heard the streams-per-room limit alice saved"
echo "    bob< $limit_line"
limit_at=$(grep -nE -m1 "$limit_pattern" "$work_dir/bob.out" | cut -d: -f1)
restore_pattern="^\\{\"event\":\"video_settings\",\"serverID\":1,.*"
restore_pattern+="\"maxStreamsPerRoom\":$video_limit_original,"
restore_line=$(wait_for_match bob "$restore_pattern" "$limit_at") ||
	fail "[video] bob never heard the limit put back"
echo "    bob< $restore_line"

echo "==> [ui] alice looks at another room: bob's camera pauses (V11), his screen when she closes it"
# Matched in order from 73b on (back in #general, everything resumed): a pause while she looks
# away, then a resume. Leaving voice right after 75 pauses the camera again.
wait_for_shot 73b-video-general.bmp
away_start=$(wc -l <"$work_dir/bob.out")
camera_bitrate='^\{"event":"video_bitrate","serverID":1,"roomID":1,"kind":"camera",'
paused_line=$(wait_for_match bob "$camera_bitrate.*\"paused\":true\}$" "$away_start") ||
	fail "[video] bob's camera was not paused while alice looked at another room"
echo "    bob< $paused_line"
wait_for_shot 74-video-pip.bmp
screen_paused='^\{"event":"video_bitrate","serverID":1,"roomID":1,"kind":"screen",.*"paused":true\}$'
if tail -n "+$((away_start + 1))" "$work_dir/bob.out" | grep -qE "$screen_paused"; then
	fail "[video] bob's screen was paused while alice's picture-in-picture showed it"
fi
screen_line=$(wait_for_match bob "$screen_paused" "$away_start") ||
	fail "[video] bob's screen was not paused after alice closed the picture-in-picture"
echo "    bob< $screen_line"
paused_at=$(tail -n "+$((away_start + 1))" "$work_dir/bob.out" |
	grep -nE -m1 "$camera_bitrate.*\"paused\":true\}$" | cut -d: -f1)
resumed_line=$(wait_for_match bob "$camera_bitrate.*\"paused\":false\}$" \
	"$((away_start + paused_at))") ||
	fail "[video] bob's camera was not resumed when alice came back"
echo "    bob< $resumed_line"
wait_for_shot 75-video-back.bmp

gui_status=0
wait "$gui_pid" || gui_status=$?
gui_pid=""
sed 's/^/    alice< /' "$work_dir/alice.out"
[[ $gui_status -eq 0 ]] || fail "the GUI script exited with status $gui_status"
grep -Fqx '{"event":"ui_script_done","failed":0,"skipped":0}' "$work_dir/alice.out" ||
	fail "the GUI script did not report every command as done"

echo "==> [ui] alice's settings file holds her server and no key; her import is saved"
[[ $(stat -c %a "$settings_export") == 600 ]] || fail "[settings] the file is not mode 600"
grep -Fq "\"host\": \"${server_address%:*}\"" "$settings_export" ||
	fail "[settings] the file does not list the server: $(cat "$settings_export")"
if grep -Eq 'private|encryption|device|token|seed' "$settings_export"; then
	fail "[settings] the file holds what it must not: $(cat "$settings_export")"
fi
alice_config="$work_dir/profile-alice/haychat/config.json"
tr -d ' \n' <"$alice_config" | grep -Eq '"voice_input_gain":1\.5[,}]' ||
	fail "[settings] the imported gain is not in alice's config.json"
if grep -Fq "192.0.2.68" "$alice_config"; then
	fail "[settings] a server was added without its box"
fi

echo "==> [ui] the call's picture-in-picture in the smallest window (#225)"
small_status=0
SDL_VIDEO_DRIVER=${SDL_VIDEO_DRIVER:-offscreen} SDL_AUDIO_DRIVER=${SDL_AUDIO_DRIVER:-dummy} \
	SDL_CAMERA_DRIVER=dummy timeout 120 "$client_bin" --ui-script "$small_script" \
	--config-dir "$work_dir/profile-alice" --window 800x480 \
	>"$work_dir/small.out" 2>"$work_dir/small.err" || small_status=$?
sed 's/^/    small< /' "$work_dir/small.out"
if [[ $small_status -ne 0 ]] ||
	! grep -Fqx '{"event":"ui_script_done","failed":0,"skipped":0}' "$work_dir/small.out"; then
	cat "$work_dir/small.err" >&2
	fail "[video] the smallest window's script exited with status $small_status"
fi

# computer_window NAME SCRIPT PROFILE: a window that runs SCRIPT to its end.
computer_window() {
	local name=$1 status=0
	SDL_VIDEO_DRIVER=${SDL_VIDEO_DRIVER:-offscreen} SDL_AUDIO_DRIVER=${SDL_AUDIO_DRIVER:-dummy} \
		SDL_CAMERA_DRIVER=dummy timeout 120 "$client_bin" --ui-script "$2" \
		--config-dir "$work_dir/profile-$3" --window 1280x800 \
		>"$work_dir/$name.out" 2>"$work_dir/$name.err" || status=$?
	sed "s/^/    $name< /" "$work_dir/$name.out"
	if [[ $status -ne 0 ]] ||
		! grep -Fqx '{"event":"ui_script_done","failed":0,"skipped":0}' "$work_dir/$name.out"; then
		cat "$work_dir/$name.err" >&2
		fail "[devices] the window $name exited with status $status"
	fi
}

echo "==> [ui] a new profile's first-run screen restores the file of Add a computer…"
computer_window restored "$restore_script" restored
for file in "$key_backup" "$added_backup"; do
	[[ $(stat -c %a "$file") == 600 ]] || fail "[keys] $file is not mode 600"
done
# profile_key PROFILE: the account's public key in its config.json.
profile_key() {
	tr -d ' \n' <"$work_dir/profile-$1/haychat/config.json" |
		grep -oE '"public_key":"[0-9a-f]{64}"'
}
[[ -n "$(profile_key alice)" && "$(profile_key restored)" == "$(profile_key alice)" ]] ||
	fail "[keys] the restored profile is not alice's account"
# alice_devices WHERE: how many of her devices the server has with that.
alice_devices() {
	run_sql "SELECT count(*) FROM user_devices WHERE user_id = $user_alice AND $1"
}
count=$(alice_devices "removed_at = 0")
[[ "$count" == 3 ]] || fail "[devices] alice has $count devices, not 3"
if grep -qF -- "$key_passphrase" "$work_dir"/{alice,restored}.{out,err}; then
	fail "[keys] a window printed the passphrase of the backup"
fi

compgen -G "$work_dir/profile-restored/haychat/cache/*/*.hcmsgs" >/dev/null ||
	fail "[keys] the messages of the backup are not in the restored profile"
if compgen -G "$work_dir/profile-*/haychat/*.import-*" >/dev/null; then
	fail "[keys] an import left $(ls -d "$work_dir"/profile-*/haychat/*.import-*)"
fi
compgen -G "$work_dir/profile-alice/haychat/cache/*/*.hcmsgs" >/dev/null ||
	fail "[storage] alice's window kept no messages"

echo "==> [ui] alice's computer hears of the restored one and of bob's, and removes that (#86)"
expect_ok bob device-add-dated "$bob_dated" "$work_dir/profile-bob-laptop/haychat"
computer_window devices "$devices_script" alice
[[ $(alice_devices "removed_at > 0") == 2 && $(alice_devices "removed_at = 0") == 2 ]] ||
	fail "[devices] the restored computer is not removed"
removed_dir="$work_dir/profile-restored/haychat"
echo "alice's own" >"$removed_dir/notes.txt"
computer_window removed "$removed_script" restored
# What HayChat did not make stays.
left=$(cd "$removed_dir" && find . -mindepth 1 | sort | paste -sd' ')
[[ "$left" == "./notes.txt" ]] || fail "[devices] the removed computer still has $left"

# Her other session has the same question since she set the passphrase in her window (#463).
deadline=$((SECONDS + 30))
until expect_ok alice-watch device-status && [[ "$last_result" == *'"offered":"open"'* ]]; do
	((SECONDS < deadline)) || fail "[devices] alice's other session does not ask: $last_result"
	sleep 0.5
done
expect_ok alice-watch device-offered yes

echo "==> [ui] a copy of alice's profile from before her passphrase becomes a device (#86, #463)"
computer_window late "$late_script" alicelate
[[ $(alice_devices "removed_at = 0") == 3 ]] || fail "[devices] the old copy is no device"
# The passphrase was set in alice's window, which is the account's first computer. The others got the
# locked key from there: her other session, which became a device by itself then, and this copy.
for name in alice alicewatch alicelate; do
	if grep -rqiF -- "$alice_account_key" "$work_dir/profile-$name"; then
		fail "[devices] alice's account key is in the profile $name, which has it locked"
	fi
	[[ -s "$work_dir/profile-$name/haychat/account.dat" ]] ||
		fail "[devices] the profile $name of alice's has no locked account key"
done

echo "==> [ui] hana's laptop is stolen, and her window asks what it did in her rooms (#86)"
# log_reaches CLIENT ROOM_ID VERSION: until the client has the room's member log up to there.
log_reaches() {
	wait_for_match "$1" "^\\{\"event\":\"room_log\",.*\"roomID\":$2,.*\"logVersion\":$3," \
		>/dev/null || fail "[lost] $1 never got version $3 of the member log of room $2"
}
# keys_of CLIENT USER_ID: until the client has fetched that account's keys.
keys_of() {
	expect_ok "$1" user-keys "$2"
	wait_for_match "$1" "^\\{\"event\":\"user_keys\",.*\"userID\":$2,.*\"canEncrypt\":true," \
		>/dev/null || fail "[lost] $1 got no keys for user $2"
}
# make_lost_room MANAGERS NAME: alice's other session makes an encrypted room where members may invite
# people, and lets hana in. Its ID is in room_id.
make_lost_room() {
	local line
	expect_ok alice-watch room-create "both,member-invite,encrypted,managers=$1" "$2"
	line=$(wait_for_match alice-watch "^\\{\"event\":\"room_created\",.*\"name\":\"$2\"") ||
		fail "[lost] $2 was not created"
	[[ "$line" =~ \"roomID\":([0-9]+), ]] || fail "[lost] no room ID in $line"
	room_id=${BASH_REMATCH[1]}
	log_reaches alice-watch "$room_id" 1
	expect_ok alice-watch room-add "$room_id" "$user_hana"
	log_reaches hana-laptop "$room_id" 2
}
start_client hana-home "$nickname_hana" hana
hana_line=$(wait_for_line hana-home '{"event":"connected",' 0) || fail "hana could not connect"
[[ "$hana_line" =~ \"userID\":([0-9]+), ]] || fail "hana's connected event has no userID"
user_hana=${BASH_REMATCH[1]}
expect_ok hana-home wait room_list 5000
expect_ok hana-home device-add "$work_dir/profile-hana-laptop/haychat"
[[ "$last_result" =~ \"key\":\"([0-9a-f]{64})\" ]] || fail "[lost] no key in $last_result"
laptop_key=${BASH_REMATCH[1]}
expect_ok hana-home device-name "$laptop_key" "$hanas_laptop"
start_client hana-laptop "$nickname_hana" hana-laptop
expect_connected hana-laptop
keys_of alice-watch "$user_hana"
make_lost_room "$user_hana" "$lost_own_room"
lost_own_id=$room_id
make_lost_room none "$lost_room"
keys_of hana-laptop "$user_gail"
expect_ok hana-laptop room-add "$lost_own_id" "$user_gail"
log_reaches hana-laptop "$lost_own_id" 3
expect_ok hana-laptop room-manager "$lost_own_id" "$user_gail" on
log_reaches hana-laptop "$lost_own_id" 4
expect_ok hana-laptop room-add "$room_id" "$user_gail"
log_reaches hana-laptop "$room_id" 3
expect_ok hana-laptop verify "$user_gail"
# told_gail PATTERN: until hana's computer at home has that about gail from the laptop.
told_gail() {
	local attempt
	for ((attempt = 0; attempt < 75; attempt++)); do
		last_result=$(client_command hana-home device-told "$user_gail") || break
		[[ "$last_result" == *"$1"* ]] && return 0
		sleep 0.2
	done
	fail "[lost] hana's computer does not have $1 about gail: $last_result"
}
told_gail '"verified":true'
stop_client hana-laptop
for name in bob gail; do
	expect_ok "$name" dm "$user_hana" "$hanas_message"
done
wait_for_match hana-home "^\\{\"event\":\"direct_message\",.*\"senderID\":$user_gail," >/dev/null ||
	fail "[lost] hana did not get gail's message"
stop_client hana-home
lost_start=$(wc -l <"$work_dir/alice-watch.out")
stolen_start=$(wc -l <"$work_dir/bob.out")
computer_window stolen "$stolen_script" hana
[[ $(run_sql "SELECT count(*) FROM user_devices WHERE user_id = $user_hana AND removed_at > 0") == 1 ]] ||
	fail "[lost] hana's laptop is not removed"
told_bob="^\\{\"event\":\"direct_message\",.*\"senderID\":$user_hana,.*\"encrypted\":true,"
wait_for_match bob "$told_bob" "$stolen_start" >/dev/null ||
	fail "[lost] bob did not hear from hana that her laptop was lost"
computer_window lost "$lost_script" hana
# hana is a manager of the one room, where her computer took gail out. In the other one alice is.
written="^\\{\"event\":\"direct_(message|opened)\",.*\"protection\":\"encrypted\","
written+="\"content\":\"One of my computers was lost, and it was used to let .*$nickname_gail"
wait_for_match alice-watch "$written" "$lost_start" >/dev/null ||
	fail "[lost] alice did not get what hana wrote to the room's other members"
# gail_in ROOM_ID: whether gail is a member.
gail_in() {
	run_sql "SELECT count(*) FROM room_members WHERE room_id = $1 AND user_id = $user_gail"
}
[[ $(gail_in "$lost_own_id") == 0 && $(gail_in "$room_id") == 1 ]] ||
	fail "[lost] gail should be in $lost_room and not in $lost_own_room"
expect_ok alice-watch room-remove "$room_id" "$user_gail"

echo "==> [ui] alice made her room text-only in the room form, bob lists it as text-only"
expect_ok bob rooms
[[ "$last_result" =~ \{\"id\":$admin_room_id,\"name\":\"$admin_room\",[^}]*\"roomType\":1 ]] ||
	fail "[admin] bob's rooms do not list $admin_room as text-only: $last_result"
expect_ok bob voice-leave

echo "==> [ui] alice made an Admin invite room in the form and invited bob from his menu"
invite_line=$(wait_for_match bob \
	"^\\{\"event\":\"room_membership\",.*\"joined\":true,\"userID\":$user_bob\\}$" \
	"$reconnect_start") || fail "[access] bob was never added to alice's invite room"
echo "    bob< $invite_line"
expect_ok bob rooms
[[ "$last_result" =~ \{\"id\":[0-9]+,\"name\":\"$access_room\",[^}]*\"access\":3, ]] ||
	fail "[access] bob's rooms do not list $access_room as Admin invite: $last_result"

echo "==> [ui] alice verified bob in the Verify encryption… dialog"
key_stores=("$work_dir"/profile-alice/haychat/keys/*.json)
[[ -f "${key_stores[0]}" ]] || fail "[e2ee] alice has no key store file"
# With the passphrase her window got a key of its own in the place of the account's. The mark is still
# one that was made there: with "told_by" it would be another computer's word.
bobs_pin=$(tr -d ' \t\n' <"${key_stores[0]}" | sed 's/{"user_id":/\n&/g' |
	grep "^{\"user_id\":$user_bob,") || fail "[e2ee] alice's key store does not hold bob"
verified_pattern="^\{\"user_id\":$user_bob,\"identity_public_key\":\"[0-9a-f]{64}\",\"verified\":true,"
[[ "$bobs_pin" =~ $verified_pattern && "$bobs_pin" != *'"told_by"'* ]] ||
	fail "[e2ee] alice's key store does not hold bob verified by her window: $bobs_pin"

echo "==> [ui] alice sent dave an unencrypted, signed message through the fallback switch"
plain_pattern="^\\{\"event\":\"direct_message\",.*\"encrypted\":false,\"signed\":true,"
plain_pattern+=".*\"content\":\"$plain_message\"\\}$"
plain_line=$(wait_for_match dave "$plain_pattern") ||
	fail "[e2ee] dave did not receive alice's signed plaintext message"
echo "    dave< $plain_line"

echo "==> [ui] alice created an encrypted room from the form, signed by her as its manager"
encrypted_row=$(run_sql "SELECT r.encrypted || ':' || r.log_version || ':' ||
	(SELECT count(*) FROM room_members m WHERE m.room_id = r.id) || ':' ||
	(SELECT count(*) FROM room_log_managers g WHERE g.room_id = r.id
		AND g.user_id = $user_alice)
	FROM rooms r WHERE r.name = '$encrypted_room'")
# Under --all earlier proofs leave other admins, whom the form names as managers too.
# Since then the server wrote five entries about her computers in the log (#86): the first got a key
# of its own with the passphrase, two copies and the restored one came, and that one went.
[[ "$encrypted_row" == "true:6:1:1" ]] ||
	fail "[e2ee] the encrypted room is not encrypted at version 6 with alice: $encrypted_row"
sealed_rows=$(run_sql "SELECT count(*) || ':' ||
	count(*) FILTER (WHERE c.sealed IS NOT NULL AND c.content = '') || ':' ||
	count(*) FILTER (WHERE position(convert_to('ui smoke sealed', 'UTF8') in c.sealed) > 0)
	FROM chat_messages c JOIN rooms r ON r.id = c.room_id WHERE r.name = '$encrypted_room'")
[[ "$sealed_rows" == "1:1:0" ]] ||
	fail "[e2ee] alice's room message is not one sealed row without its text: $sealed_rows"

echo "==> [ui] alice created a role with Create invites and Manage messages on the Roles page"
role_bits=$(run_sql "SELECT permissions FROM server_roles WHERE name = '$gui_role'")
[[ "$role_bits" == 516 ]] ||
	fail "[roles] $gui_role does not hold Create invites and Manage messages (516): '$role_bits'"

echo "==> [ui] alice moved a role below the new one and back; bob got both orders (#113)"
gui_role_id=$(run_sql "SELECT id FROM server_roles WHERE name = '$gui_role'")
order_pattern="^\\{\"event\":\"role_list\",.*\"id\":"
moved_line=$(wait_for_match bob "$order_pattern$gui_role_id,.*\"id\":$mods_role_id," \
	"$admin_start") || fail "[roles] bob never got the order with $mods_role below $gui_role"
echo "    bob< ${moved_line:0:120}..."
moved_at=$(grep -nF -m1 -- "$moved_line" "$work_dir/bob.out" | cut -d: -f1)
wait_for_match bob "$order_pattern$mods_role_id,.*\"id\":$gui_role_id," "$moved_at" >/dev/null ||
	fail "[roles] bob never got the order with $mods_role above $gui_role again"
role_order=$(run_sql "SELECT string_agg(id::text, ',' ORDER BY position) FROM server_roles
	WHERE id IN ($gui_role_id, $mods_role_id)")
[[ "$role_order" == "$mods_role_id,$gui_role_id" ]] ||
	fail "[roles] the roles did not end in their old order: '$role_order'"

echo "==> [ui] alice gave a role Manage messages in #general, and not everyone (#154)"
grant_bits=$(run_sql "SELECT p.permissions || ':' || (r.everyone_permissions & 128)
	FROM room_role_permissions p JOIN rooms r ON r.id = p.room_id
	WHERE p.room_id = 1 AND p.role_id = $mods_role_id")
[[ "$grant_bits" == "128:0" ]] ||
	fail "[roles] $mods_role does not hold only Manage messages in #general: '$grant_bits'"

echo "==> [ui] alice switched the registration mode and back; bob saw both"
mode_pattern="^\\{\"event\":\"registration_mode\",\"serverID\":1,"
mode_pattern+="\"mode\":\"${mode_words[$other_mode]}\"\\}$"
mode_line=$(wait_for_match bob "$mode_pattern" "$reconnect_start") ||
	fail "[registration] bob never saw the mode become ${mode_words[$other_mode]}"
echo "    bob< $mode_line"
mode_at=$(grep -nE -m1 "$mode_pattern" "$work_dir/bob.out" | cut -d: -f1)
back_pattern="^\\{\"event\":\"registration_mode\",\"serverID\":1,"
back_pattern+="\"mode\":\"${mode_words[$original_mode]}\"\\}$"
back_line=$(wait_for_match bob "$back_pattern" "$mode_at") ||
	fail "[registration] bob never saw the mode go back to ${mode_words[$original_mode]}"
echo "    bob< $back_line"
[[ $(run_sql "SELECT registration_mode FROM server_settings") == "$original_mode" ]] ||
	fail "[registration] the server is not back in mode $original_mode"

echo "==> [ui] alice created an invite code in the window"
invites=$(run_sql "SELECT count(*) FROM invites WHERE created_by_user_id = $user_alice")
[[ "$invites" == 1 ]] || fail "[registration] alice's account has $invites invite codes, not 1"

echo "==> [ui] alice approved erin's request; erin, still connected, is signed up"
erin_created=$(wait_for_match erin '^\{"event":"connected",.*"registered":true') ||
	fail "[registration] erin was not signed up after the approval"
echo "    erin< $erin_created"
# The sign-in that created the account used the approved request up (D14).
[[ $(run_sql "SELECT count(*) FROM registration_requests WHERE id = $request_erin") == 0 ]] ||
	fail "[registration] erin's approved request was not used up by her sign-up"

echo "==> [ui] alice saved bob's file through its card"
[[ -f "$alice_saved" && ! -e "$alice_saved.part" ]] || fail "[files] alice's save left no file"
[[ "$(sha256sum "$alice_saved" | cut -d' ' -f1)" == "$bob_file_sha" ]] ||
	fail "[files] alice's copy of bob's file does not match"

echo "==> [ui] gail got the messages alice queued for her key, in order and encrypted (#136)"
# gail_message TEXT: the line number and the line of alice's message TEXT in gail's output.
gail_message() {
	local pattern="^\\{\"event\":\"direct_message\",.*\"encrypted\":true,\"signed\":true,"
	pattern+=".*\"protection\":\"encrypted\",\"content\":\"$1\"\\}\$"
	wait_for_match gail "$pattern" >/dev/null || return 1
	grep -nE -m1 -- "$pattern" "$work_dir/gail.out"
}
queued_line=$(gail_message "$queued_message") || fail "[files] gail never got the queued file"
after_line=$(gail_message "$queued_after") || fail "[files] gail never got the second message"
echo "    gail< ${queued_line#*:}"
echo "    gail< ${after_line#*:}"
((${queued_line%%:*} < ${after_line%%:*})) || fail "[files] gail got the queue out of order"
[[ "$queued_line" == *"\"name\":\"$queued_file_name\""* ]] ||
	fail "[files] gail's message does not list the queued file"
[[ "$queued_line" =~ \"id\":([0-9]+),\"senderID\" ]] || fail "[files] no message ID in $queued_line"
queued_message_id=${BASH_REMATCH[1]}
gail_saved="$work_dir/gail-saved-$run_tag.bin"
expect_ok gail attach-download "@$user_alice" "$queued_message_id" 0 "$gail_saved"
wait_for_match gail '^\{"event":"attachment_done",.*"direction":"download"' >/dev/null ||
	fail "[files] gail could not save the queued file"
[[ "$(sha256sum "$gail_saved" | cut -d' ' -f1)" == "$queued_file_sha" ]] ||
	fail "[files] gail's copy of the queued file does not match"

echo "==> [ui] alice removed her file from its menu; bob sees it removed"
removed_line=$(wait_for_match bob \
	"^\\{\"event\":\"attachment_removed\",.*\"blobID\":\"$alice_blob\",.*\"kind\":\"admin\"" \
	"$reconnect_start") ||
	fail "[files] bob never heard that alice's file was removed"
echo "    bob< $removed_line"
history_start=$(wc -l <"$work_dir/bob.out")
expect_ok bob history 1
history_line=$(wait_for_match bob "^\\{\"event\":\"room_history\"," "$history_start") ||
	fail "[files] bob got no history"
[[ "$history_line" == *"\"blobID\":\"$alice_blob\""*'"removed":true,"removalKind":"admin"'* ]] ||
	fail "[files] bob's history does not list alice's file removed"

echo "==> [ui] alice edited and deleted messages from the window; bob saw each (#76 M3)"
# expect_bob_event PATTERN WHAT: a line of bob's matching PATTERN since step 15 began.
expect_bob_event() {
	local line
	line=$(wait_for_match bob "$1" "$edits_start") || fail "[edits] $2"
	echo "    bob< $line"
}
edited_pattern="^\\{\"event\":\"message_edited\",\"serverID\":1,\"kind\":\"room\",.*"
edited_pattern+="\"editStatus\":\"verified\",\"editFailure\":\"none\",\"content\":"
expect_bob_event "$edited_pattern\"$edit_first\"\\}$" "bob never saw alice's first edit verified"
expect_bob_event "$edited_pattern\"$edit_second\"\\}$" "bob never saw alice's second edit verified"
deleted_pattern="^\\{\"event\":\"message_deleted\",\"serverID\":1,\"kind\":\"room\","
deleted_pattern+="\"conversationID\":1,.*\"senderID\":"
tombstone_tail=",\"found\":true,\"deleted\":true,\"removedByServer\":"
expect_bob_event "$deleted_pattern$user_alice${tombstone_tail}false\\}$" \
	"bob never saw alice's signed delete"
expect_bob_event "$deleted_pattern$user_bob${tombstone_tail}true\\}$" \
	"bob never saw alice's admin delete of his message as removed by the server"
dm_edited_pattern="^\\{\"event\":\"message_edited\",\"serverID\":1,\"kind\":\"dm\",.*"
dm_edited_pattern+="\"editStatus\":\"verified\",\"editFailure\":\"none\","
dm_edited_pattern+="\"content\":\"$dm_edited\"\\}$"
expect_bob_event "$dm_edited_pattern" "bob never saw alice's sealed DM edit verified"
dm_deleted_pattern="^\\{\"event\":\"message_deleted\",\"serverID\":1,\"kind\":\"dm\",.*"
dm_deleted_pattern+="\"senderID\":$user_alice,\"found\":true,\"deleted\":true,"
dm_deleted_pattern+="\"removedByServer\":false\\}$"
expect_bob_event "$dm_deleted_pattern" "bob never saw alice's signed DM delete"
draft_pattern="^\\{\"event\":\"room_chat\",.*\"content\":\"$kept_draft\"\\}$"
expect_bob_event "$draft_pattern" "alice's draft did not survive the edit history (#157)"

stop_client erin
stop_client gail

# A plain GUI start, not a script. It is kept off any desktop: no display to fall back to for
# the error box, a runtime directory of its own, and no haychat:// registration.
echo "==> [ui] a second start asks the running window to come to the front (#168)"
raise_profile="$work_dir/profile-raise"
raise_runtime="$work_dir/raise-runtime"
mkdir -m 700 -- "$raise_runtime"
# Always in a subshell, which becomes the client, so $! is the window's own process.
start_window() {
	exec env -u DISPLAY -u WAYLAND_DISPLAY HOME="$raise_runtime" XDG_CONFIG_HOME="$raise_profile" \
		XDG_RUNTIME_DIR="$raise_runtime" SDL_VIDEO_DRIVER=offscreen SDL_AUDIO_DRIVER=dummy \
		SDL_CAMERA_DRIVER=dummy "$client_bin" "$@"
}
# wait_for_raise_line LINE: until the plain window has logged LINE.
wait_for_raise_line() {
	local attempt
	for ((attempt = 0; attempt < 100; attempt++)); do
		grep -Fqx -- "$1" "$work_dir/raise.err" && return
		sleep 0.05
	done
	fail "[raise] the window did not log '$1': $(cat "$work_dir/raise.err")"
}
# wait_for_instance FILE: until the window gui_pid takes links and requests; FILE is its stderr.
wait_for_instance() {
	local attempt
	for ((attempt = 0; attempt < 100; attempt++)); do
		[[ "$(cat "$raise_runtime/haychat/instance" 2>/dev/null)" == "$gui_pid" ]] && return
		kill -0 "$gui_pid" 2>/dev/null || fail "[raise] the window exited: $(cat "$1")"
		sleep 0.1
	done
	fail "[raise] the window never took links"
}
# open_link URL: what a browser does with a haychat:// link. The running window must take it.
open_link() {
	local output status=0
	output=$(start_window "$1" 2>&1) || status=$?
	[[ $status -eq 0 && "$output" == *"Passed the link to the running HayChat window"* ]] ||
		fail "[raise] the window did not get the link: status $status, $output"
	[[ "$output" != *$link_secret* ]] || fail "[raise] the log has a link's code: $output"
}
# One headless start writes the profile's config.json, so the window can find its opt-out.
start_client raise-setup "ui-raise-$run_tag" raise
expect_connected raise-setup
stop_client raise-setup
raise_config="$raise_profile/haychat/config.json"
sed -i '0,/{/s//{"register_url_handler": false,/' "$raise_config"
start_window >"$work_dir/raise.out" 2>"$work_dir/raise.err" &
gui_pid=$!
wait_for_instance "$work_dir/raise.err"
second_status=0
second=$(start_window 2>&1) || second_status=$?
echo "    second start: status $second_status${second:+, $second}"
[[ $second_status -eq 0 && "$second" != *"already running"* ]] ||
	fail "[raise] the second start was not answered by the window"
raised="[Info] Another start of HayChat on this profile asked for this window"
wait_for_raise_line "$raised"
[[ $(grep -Fcx -- "$raised" "$work_dir/raise.err") == 1 ]] ||
	fail "[raise] the window was not asked once: $(cat "$work_dir/raise.err")"
link_raised="[Info] A haychat link brought the window to the front"
link_secret=SECRETCODE12
open_link haychat://127.0.0.1:1
wait_for_raise_line "$link_raised"
open_link haychat://127.0.0.1:2
wait_for_raise_line "[Info] Another haychat link so soon only asks for attention"
[[ $(grep -Fcx -- "$link_raised" "$work_dir/raise.err") == 1 ]] ||
	fail "[raise] a second link raised the window again: $(cat "$work_dir/raise.err")"
# A link that cannot be used is the window's to report too, whatever is in it, and the log has
# nothing of its text (#348). In lower case Ⱥ has a byte more.
refused="[Info] Refused a haychat link:"
open_link haychat://a:1/x%5C
wait_for_raise_line "$refused NotHaychat, 18 bytes"
open_link "haychat://$(printf 'a%.0s' {1..600})"
wait_for_raise_line "$refused NotHaychat, 11 bytes"
open_link "haychat://ȺȺȺȺȺȺȺȺ/invite/"
wait_for_raise_line "$refused BadPort, 34 bytes"
open_link "haychat://ȺȺȺȺȺȺȺȺȺȺȺȺhost:1/invite/$link_secret?key=abc"
wait_for_raise_line "$refused BadHost, 68 bytes"
! grep -Fq -- "$link_secret" "$work_dir/raise.err" ||
	fail "[raise] the window logged a link's code: $(cat "$work_dir/raise.err")"
kill "$gui_pid" || fail "[raise] the window exited: $(cat "$work_dir/raise.err")"
wait "$gui_pid" || fail "[raise] the window did not close cleanly"
gui_pid=""

echo "==> [ui] a dialog that a link opened takes no click for half a second (#311)"
# The second click comes a millisecond early and starts the half second again.
cat >"$work_dir/link.ui" <<EOF
clock hold
wait-text "Join" 20000
click-now "Join"
wait 300
assert-text "Join"
clock advance 499
click-now "Join"
wait 300
assert-text "Join"
screenshot "$screenshot_dir/98-link-held.bmp"
clock advance 500
click "Join"
wait-gone "Join"
clock run
screenshot "$screenshot_dir/99-link-taken.bmp"
quit
EOF
start_window --ui-script "$work_dir/link.ui" --window 1280x800 \
	>"$work_dir/link.out" 2>"$work_dir/link.err" &
gui_pid=$!
wait_for_instance "$work_dir/link.err"
open_link haychat://127.0.0.1:1
gui_status=0
wait "$gui_pid" || gui_status=$?
gui_pid=""
sed 's/^/    link< /' "$work_dir/link.out"
if [[ $gui_status -ne 0 ]] ||
	! grep -Fqx '{"event":"ui_script_done","failed":0,"skipped":0}' "$work_dir/link.out"; then
	fail "[raise] the link's script exited with status $gui_status: $(cat "$work_dir/link.err")"
fi
grep -Eq '"port": ?1,' "$raise_config" ||
	fail "[raise] the link that was accepted added no server"

echo "==> [ui] with a headless client on the profile a second start reports it (#168)"
rm -f -- "$work_dir/raise-setup.in"
start_client raise-setup "ui-raise-$run_tag" raise
expect_connected raise-setup
raise_from=$SECONDS
second_status=0
second=$(start_window 2>&1) || second_status=$?
echo "    with a headless client: status $second_status after $((SECONDS - raise_from)) s, $second"
[[ $second_status -eq 1 && "$second" == *"HayChat is already running with this profile"* ]] ||
	fail "[raise] the second start did not report the locked profile"
((SECONDS - raise_from <= 10)) || fail "[raise] the second start waited too long"
[[ -z "$(find "$raise_runtime/haychat" -name 'raise-*')" ]] ||
	fail "[raise] the second start left its request behind"
stop_client raise-setup

echo "==> [ui] a config.json that cannot be read is left alone (#298)"
# A second identity key in the file: which one is the account's?
sed -i '0,/{/s//{"private_key": "",/' "$raise_config"
broken_sum=$(sha256sum <"$raise_config")
broken_status=0
broken=$(start_window 2>&1) || broken_status=$?
echo "    the window: status $broken_status, $broken"
[[ $broken_status -eq 1 && "$broken" == *"HayChat did not start: "*"$raise_config"*"line 1"* &&
	"$broken" == *'"private_key" is there twice'* ]] ||
	fail "[config] the window did not say what is wrong"
echo 'quit' >"$work_dir/broken.ui"
broken_status=0
broken=$("$client_bin" --ui-script "$work_dir/broken.ui" --config-dir "$raise_profile" \
	2>/dev/null) || broken_status=$?
echo "    a script: status $broken_status, $broken"
[[ $broken_status -eq 1 && "$broken" == '{"ok":false,"cmd":"start",'*'is there twice'* ]] ||
	fail "[config] the script did not say what is wrong"
[[ "$(sha256sum <"$raise_config")" == "$broken_sum" ]] ||
	fail "[config] the config that could not be read was changed"

echo "==> [ui] heidi asks for her name on a server that has her under another one (#86)"
start_client heidi "$nickname_heidi" heidi
expect_connected heidi
stop_client heidi
run_sql "UPDATE users SET nickname = '$renamed_heidi' WHERE nickname = '$nickname_heidi'" >/dev/null
rename_status=0
SDL_VIDEO_DRIVER=${SDL_VIDEO_DRIVER:-offscreen} SDL_AUDIO_DRIVER=${SDL_AUDIO_DRIVER:-dummy} \
	SDL_CAMERA_DRIVER=dummy timeout 120 "$client_bin" --ui-script "$rename_script" \
	--config-dir "$work_dir/profile-heidi" --window 1280x800 \
	>"$work_dir/heidi-window.out" 2>"$work_dir/heidi-window.err" || rename_status=$?
sed 's/^/    heidi< /' "$work_dir/heidi-window.out"
if [[ $rename_status -ne 0 ]] ||
	! grep -Fqx '{"event":"ui_script_done","failed":0,"skipped":0}' \
		"$work_dir/heidi-window.out"; then
	cat "$work_dir/heidi-window.err" >&2
	fail "[name] heidi's window exited with status $rename_status"
fi
[[ $(run_sql "SELECT count(*) FROM users WHERE nickname = '$nickname_heidi'") == 1 ]] ||
	fail "[name] the server does not have heidi's own name"

echo "==> [ui] heidi backs her account up and makes a new one (#468)"
computer_window new-account "$new_account_script" heidi
[[ $(stat -c %a "$new_account_backup") == 600 ]] || fail "[new account] the backup is not mode 600"
accounts=$(run_sql "SELECT count(DISTINCT public_key) FROM users
	WHERE nickname IN ('$nickname_heidi', '$nickname_heidi 2')")
[[ "$accounts" == 2 ]] || fail "[new account] the server does not have both of heidi's accounts"

echo "==> [ui] judy puts ivan's new account in the place of his old one (#467)"
start_client judy "$nickname_judy" judy
expect_connected judy
make_admin "$nickname_judy"
wait_for_match judy '^\{"event":"account_updated",.*"isAdmin":true,' >/dev/null ||
	fail "[new account] judy is no admin"
start_client ivan "$nickname_ivan"
expect_connected ivan
start_client new-ivan "$nickname_new_ivan"
expect_connected new-ivan
user_ivan=$(run_sql "SELECT id FROM users WHERE nickname = '$nickname_ivan'")
user_new_ivan=$(run_sql "SELECT id FROM users WHERE nickname = '$nickname_new_ivan'")
role_ivan=$(run_sql "INSERT INTO server_roles (name, permissions) VALUES ('$ivans_role', 0)
	RETURNING id")
run_sql "INSERT INTO user_server_roles (user_id, role_id) VALUES ($user_ivan, $role_ivan)" >/dev/null
# The preview and the result say that it still works.
run_sql "INSERT INTO invites (code_hash, created_by_user_id, max_uses)
	VALUES (sha256('ivan $run_tag'), $user_ivan, 1)" >/dev/null
expect_ok judy room-create text,admin-invite,encrypted,managers=none "$ivans_room"
room_line=$(wait_for_match judy \
	"^\\{\"event\":\"room_log\",.*\"logVersion\":1,.*\"access\":3,") ||
	fail "[new account] judy's encrypted room has no member list"
[[ "$room_line" =~ \"roomID\":([0-9]+), ]] || fail "[new account] no room ID in $room_line"
room_ivan=${BASH_REMATCH[1]}
expect_ok judy room-add "$room_ivan" "$user_ivan"
ivan_joined="^\\{\"event\":\"room_membership\",.*\"roomID\":$room_ivan,\"joined\":true,"
wait_for_match ivan "$ivan_joined" >/dev/null || fail "[new account] ivan is not in $ivans_room"
stop_client judy
cat >"$replace_script" <<EOF
wait-text "# general" 15000
click-id server-settings 1
wait-text "Display name on this server" 5000
scroll-until "Only banned" 760 400 2 30000
click-id admin-members-search 1
type "$nickname_ivan"
scroll-until "Has a new account…" 760 400 1 10000
click-id admin-member-new-account 1 $user_ivan
wait-id 10000 admin-new-account-choice 1 $user_ivan $user_new_ivan
click-id admin-new-account-search 1 $user_ivan
type "NEW-IVAN-$run_tag"
wait 300
screenshot ${replace_shots[0]}
click-id admin-new-account-choice 1 $user_ivan $user_new_ivan
scroll-until "Replace account" 760 400 1 10000
click-id admin-new-account-back 1 $user_ivan
wait-id 5000 admin-new-account-choice 1 $user_ivan $user_new_ivan
click-id admin-new-account-choice 1 $user_ivan $user_new_ivan
scroll-until "Replace account" 760 400 1 10000
wait-text "Only do this if you have seen or heard that it is them, for example in a call." 5000
wait-text "The old account made 1 invite code that still works. If somebody else had this account, revoke it under Invites." 5000
wait 700
screenshot ${replace_shots[1]}
click-id admin-new-account-confirm 1 $user_ivan
wait-id 10000 admin-new-account-add 1 $user_ivan $room_ivan
wait 300
screenshot ${replace_shots[2]}
click-id admin-new-account-add 1 $user_ivan $room_ivan
wait-gone "Add" 10000
wait 300
screenshot ${replace_shots[3]}
click-id admin-new-account-close 1 $user_ivan
scroll-until "Moderation log" 760 400 4 30000
scroll-until "$nickname_ivan" 760 400 2 10000
wait 300
screenshot ${replace_shots[4]}
quit
EOF
new_ivan_start=$(wc -l <"$work_dir/new-ivan.out")
ivan_start=$(wc -l <"$work_dir/ivan.out")
replace_status=0
SDL_VIDEO_DRIVER=${SDL_VIDEO_DRIVER:-offscreen} SDL_AUDIO_DRIVER=${SDL_AUDIO_DRIVER:-dummy} \
	SDL_CAMERA_DRIVER=dummy timeout 120 "$client_bin" --ui-script "$replace_script" \
	--config-dir "$work_dir/profile-judy" --window 1280x800 \
	>"$work_dir/judy-window.out" 2>"$work_dir/judy-window.err" || replace_status=$?
sed 's/^/    judy< /' "$work_dir/judy-window.out"
if [[ $replace_status -ne 0 ]] ||
	! grep -Fqx '{"event":"ui_script_done","failed":0,"skipped":0}' \
		"$work_dir/judy-window.out"; then
	cat "$work_dir/judy-window.err" >&2
	fail "[new account] judy's window exited with status $replace_status"
fi
wait_for_match ivan '^\{"event":"session_ended",.*"kind":"banned",' "$ivan_start" >/dev/null ||
	fail "[new account] ivan's old account is still there"
wait_for_match new-ivan "^\\{\"event\":\"account_updated\",.*\"nickname\":\"$nickname_ivan\"," \
	"$new_ivan_start" >/dev/null || fail "[new account] ivan's new account has not his name"
wait_for_match new-ivan "$ivan_joined" "$new_ivan_start" >/dev/null ||
	fail "[new account] ivan's new account is not in $ivans_room"
[[ $(run_sql "SELECT count(*) FROM user_server_roles
	WHERE user_id = $user_new_ivan AND role_id = $role_ivan") == 1 ]] ||
	fail "[new account] ivan's new account has not his role"
stop_client ivan
stop_client new-ivan

echo "==> [ui] carol, no admin, deletes bob's message with a role's Manage messages (#154)"
moderation_start=$(wc -l <"$work_dir/bob.out")
expect_ok bob send 1 "$moderated_message"
expect_ok alice-watch send 1 "$admin_message"
expect_ok bob send 1 "$kept_message"
# bob left voice after step 16; carol stops these two at the end.
expect_ok bob voice-join 1
wait_for_match bob '^\{"event":"voice_status",.*"status":"joined"' "$moderation_start" >/dev/null ||
	fail "[video] bob did not join #general's voice again"
expect_ok bob video-start camera
expect_ok bob video-start screen
gui_name=carol
SDL_VIDEO_DRIVER=${SDL_VIDEO_DRIVER:-offscreen} SDL_AUDIO_DRIVER=${SDL_AUDIO_DRIVER:-dummy} \
	SDL_CAMERA_DRIVER=dummy \
	"$client_bin" --ui-script "$carol_script" \
	--name "$nickname_carol" --server "$server_address" \
	--config-dir "$work_dir/profile-carol" --window 1280x800 \
	>"$work_dir/carol.out" 2>"$work_dir/carol.err" &
gui_pid=$!
wait_for_shot 85-member-menu.bmp
expect_ok alice-watch roles-assign "$user_carol" "$mods_role_id"
wait_for_shot 89-moderator-menu-again.bmp
expect_ok alice-watch roles-assign "$user_carol" none
wait_for_shot 90-role-gone-menu.bmp
ban_start=$(wc -l <"$work_dir/dave.out")
expect_ok alice-watch roles-save "$mods_role_id" ban-members,kick-members "$mods_role"
wait_for_line alice-watch '"action":"role-save"' >/dev/null ||
	fail "[moderation] $mods_role did not get Ban people"
stop_start=$(wc -l <"$work_dir/bob.out")
expect_ok alice-watch roles-assign "$user_carol" "$mods_role_id"
wait_for_shot 97e-stop-video-own.bmp
expect_ok alice-watch admin-stop-video "$user_carol" "$long_stop_reason"
gui_status=0
wait "$gui_pid" || gui_status=$?
gui_pid=""
sed 's/^/    carol< /' "$work_dir/carol.out"
[[ $gui_status -eq 0 ]] || fail "carol's GUI script exited with status $gui_status"
grep -Fqx '{"event":"ui_script_done","failed":0,"skipped":0}' "$work_dir/carol.out" ||
	fail "carol's GUI script did not report every command as done"
moderated_line=$(wait_for_match bob "$deleted_pattern$user_bob${tombstone_tail}true\\}$" \
	"$moderation_start") || fail "[moderation] bob never saw carol's delete of his message"
echo "    bob< $moderated_line"
deleted_by=$(run_sql "SELECT count(*) FROM chat_messages
	WHERE room_id = 1 AND deleted_by_user_id = $user_carol AND delete_signature IS NULL")
[[ "$deleted_by" == 1 ]] ||
	fail "[moderation] the server did not store carol's one unsigned delete: '$deleted_by'"

echo "==> [ui] alice deleted carol's reported message and closed the report (#267)"
report_row=$(run_sql "SELECT r.closed_by_user_id || ':' || r.note || ':' ||
	(m.deleted_at IS NOT NULL) FROM message_reports r JOIN chat_messages m ON m.id = r.chat_message_id
	WHERE r.id = $report_id")
[[ "$report_row" == "$user_alice:$report_note:true" ]] ||
	fail "[reports] the report is not closed by alice with her note: '$report_row'"
logged_kick=$(run_sql "SELECT actor_name || ':' || target_name || ':' || reason
	FROM moderation_log WHERE target_user_id = $user_carol AND action = 4 ORDER BY id DESC LIMIT 1")
[[ "$logged_kick" == "$nickname_alice:$nickname_carol:$report_kick_reason" ]] ||
	fail "[reports] the moderation log does not have alice's kick from the report: '$logged_kick'"

echo "==> [ui] alice's other session reads carol's report of bob's message, verified (#267)"
reports_start=$(wc -l <"$work_dir/alice-watch.out")
expect_ok alice-watch reports
carol_report="^\\{\"event\":\"message_report(s|_checked)\",.*\"senderID\":$user_bob,[^{}]*"
carol_report+="\"check\":\"verified\",[^{}]*\"content\":\"$kept_message\",[^{}]*"
carol_report+="\"reporterID\":$user_carol,\"reason\":\"$carol_reason\""
wait_for_match alice-watch "$carol_report" "$reports_start" >/dev/null ||
	fail "[reports] alice's other session does not list carol's report verified"

echo "==> [ui] carol banned dave, with the reason a moderator must give (#113)"
banned_pattern="^\\{\"event\":\"session_ended\",.*\"kind\":\"banned\","
banned_pattern+=".*\"reason\":\"$moderator_reason\","
banned_line=$(wait_for_match dave "$banned_pattern" "$ban_start") ||
	fail "[moderation] dave's session did not end as banned with carol's reason"
echo "    dave< $banned_line"
logged_ban=$(run_sql "SELECT actor_name || ':' || target_name || ':' || reason
	FROM moderation_log WHERE target_user_id = $user_dave ORDER BY id DESC LIMIT 1")
[[ "$logged_ban" == "$nickname_carol:$nickname_dave:$moderator_reason" ]] ||
	fail "[moderation] the log's last entry about dave is not carol's ban: '$logged_ban'"

echo "==> [ui] carol stopped bob's camera and screen, and alice hers, with their reasons (#230)"
for kind in camera screen; do
	stopped_pattern="^\\{\"event\":\"video_ended\",.*\"kind\":\"$kind\",\"reason\":"
	stopped_pattern+="\"$stopped_text 10 minutes\\. Reason: $stop_video_reason\""
	stopped_line=$(wait_for_match bob "$stopped_pattern" "$stop_start") ||
		fail "[video] bob's $kind did not end with carol's reason"
	echo "    bob< $stopped_line"
done
logged_stops=$(run_sql "SELECT string_agg(actor_name || ':' || target_name || ':' || reason, '|'
	ORDER BY id) FROM moderation_log WHERE action = 15 AND target_user_id IN ($user_bob, $user_carol)")
expected_stops="$nickname_carol:$nickname_bob:$stop_video_reason"
expected_stops+="|$nickname_alice:$nickname_carol:$long_stop_reason"
[[ "$logged_stops" == "$expected_stops" ]] ||
	fail "[video] the moderation log does not have both video stops: '$logged_stops'"

stop_client dave
stop_client alice-watch
stop_client bob

echo "==> [ui] screenshots written:"
missing=()
for shot in "${expected_shots[@]}"; do
	if [[ -f "$shot" ]]; then
		echo "    $shot"
	else
		missing+=("$shot")
	fi
done
[[ ${#missing[@]} -eq 0 ]] ||
	fail "${#missing[@]} of ${#expected_shots[@]} screenshots are missing: ${missing[*]}"
echo "==> [ui] passed"
