#!/usr/bin/env bash
set -euo pipefail

# Live proof of the account encryption keys (protocol 16, e2ee-design.md 3, 12.4) with
# headless clients (docs/testing-harness.md) against a running server:
#
#   1. bundles: alice and bob sign in, publish their bundles, and fetch each other's
#               (user-keys): each pins the other unverified, the pinned keys are the ones in the
#               other profile's config.json, and both see the same safety number. alice marks
#               bob verified.
#   2. restart: bob quits and signs in again from the same profile: his encryption key is the
#               same, and alice's fetch still finds him verified, with that key.
#               alice's key store file holds bob's pin.
#   3. swap:    mallory signs in and publishes; then SQL moves mallory's identity key and bundle
#               onto bob's account behind the server's back. alice's next fetch shows bob's key
#               changed (sending blocked), and trust-key pins the new key, unverified.
#   4. dm:      (protocol 17, design 12.4 step 1) carol and dan exchange encrypted direct
#               messages both ways (carol's first one waits for dan's key, then goes out
#               encrypted); both see them opened, and carol's history, after a restart of her
#               client, still opens.
#   5. sql:     (step 2) no message text appears in direct_messages: every row between carol
#               and dan has an envelope, an empty content, and no marker text in the envelope.
#   6. rebuild: (step 6) dan's key store is deleted and his client restarted: his history waits
#               for carol's key, which he pins again, and his old messages open again.
#   7. signed:  (protocol 22, #82, #90) carol's signed plaintext room message reaches dan as
#               plain; then SQL writes a room message and a direct message in carol's name, each
#               once under a signature that is not hers and once with an all-zero one: dan's
#               client shows none of them (hidden, no content) and never prints their text.
#   8. dave:    (step 7) dave's bundle is removed behind the server's back (he published one when
#               he signed in, and stays signed in so his client does not publish again): carol's
#               `dm` to him is refused, and `dm-plain` reaches him with encrypted false and a
#               valid signature on both sides; SQL finds that text, as it should.
#   9. room:    (protocol 18, design 12.4 step 3) admin ra creates an encrypted Admin invite
#               room (its Create entry signed by ra) and adds rb: both verify the member log
#               with ra as manager and both as members. rc, not a member, cannot fetch its log
#               or history, and a message to the room is stored sealed, never readable.
#  10. forged:  (step 5, second half) an unsigned Add of rc inserted into room_log_entries by
#               SQL: ra's and rb's clients refuse the log with the member-list warning.
#  11. managed: (step 9) ra creates a second encrypted room without joining it, adds rb and
#               makes rb a manager; admin re, who is not a manager, is refused by the server
#               when adding rc, removes rb through the server (rb sees "the server removed"),
#               and an add signed by re and inserted by SQL is refused by ra's log check.
#  12. chains:  (protocol 19, step 3) ra and rb exchange sealed messages in a new encrypted
#               room: ra's first one waits for her chain's distribution; rc, not a member, is
#               refused the room's keys and history. A restart of ra's client starts a new chain:
#               every stored message has its own (sender, chain, index), ra's in two chains.
#  13. sql:     (step 2 for rooms) every chat_messages row of the room is sealed with an empty
#               content and no marker text, and its envelopes hold no marker either.
#  14. rebuild: (step 6 for rooms) rb's key store is deleted and his client restarted: the
#               room's history opens again from the envelopes the server keeps.
#  15. join:    (step 8, From join) rb invites rc to a Member invite room: rc reads only what
#               is sent after, and holds no chain from before.
#  16. removal: (step 4) ra removes rb: rb shows the removal, ra's next message is sealed in a
#               chain with no wrap for rb, and rb cannot read the room any more.
#  17. inserted:(step 5, first half) rc is added to room_members by SQL: she fetches the history
#               but holds no chain and opens nothing, and ra refuses her key request.
#  18. full:    (protocol 20, step 8, Full history) ra creates a Full history Member invite
#               room with rb; both send. ra is offline while rb (restarted, so in a new chain)
#               sends again: a chain ra never held. ra invites rc and forwards the two chains
#               she holds; rc reads all three messages, rb's newest chain re-sealed by rb on
#               request (ra answers that she does not hold it). Then, with rb offline, ra
#               invites re: rc, not its sender, forwards rb's newest chain on request. SQL:
#               forward envelopes exist only in the Full history room (none in step 14's From
#               join room, where nothing older opened for rc).
#  19. ban:     (protocol 32, #72) ra adds a new account rd to an encrypted room, where rd
#               opens ra's message, and to a second one whose log SQL then damages. ra bans rd:
#               the server removes rd from the first room (ra sees "the server removed rd" in a
#               new epoch) and names the second in admin_result failedRoomIDs. ra sends during
#               the ban and unbans rd: rd signs in again but is no member, is refused the room's
#               history and keys, never opens the message sent during the ban, and no envelope
#               of the new epoch has a wrap for rd. The damaged room still lists rd.
#  20. forged:  (protocol 34, #78) rc, a member, invites rf with the test-only forged forwards
#               on, so the three chains rc forwards carry wrong keys, validly signed, ahead of
#               every good copy. rf keeps them unchecked, rejects each when its message does
#               not open (room_key "rejected", ClientRejectRoomKeyEnvelope), the server deletes
#               rf's copies, and rf reads all three messages once the other members' copies
#               arrive. (The wrap for an old encryption key is in the server's SQL tests.)
#  21. managers:(protocol 33, #195) ra adds a new account rg to an encrypted Admin invite room
#               with rc, makes rg a manager and steps down, so rg is its only manager. ra bans
#               rg: the server writes its Remove and its RemoveManager (one room_log, "the
#               server removed rg as a manager"), and admin_result says the room has no manager
#               left. ra and rc replay the log without error and keep sending to each other, and
#               an add signed by rc, a member who is no manager, is refused by the server.
#  22. repair:  (protocol 35, #196) rd, no admin, may not check the member logs; ra's check
#               lists the room the ban step damaged (version 3 does not replay: Unsigned; it
#               replays to version 2), refuses a truncation to version 1, and truncates it to
#               version 2: the forged entry is gone and the members are ra and rd. A second
#               room damaged the same way (and given rc in room_members behind the server's
#               back) is truncated by deploy/sql/truncate-room-log.sql, which leaves ra and rd
#               at version 2 and the server finds it intact. Restarted (both refused the damaged
#               log in this run), ra and rd verify the room at version 2; ra adds rc with a
#               signed entry and sends, and rd opens the message.
#  23. pq:      (protocol 40, #247, PQ1) ph's stored bundle loses its ML-KEM key by SQL while
#               ph is offline, like an account whose client has not published version 2: ra
#               cannot encrypt to ph, and ra's chain in their room has no wrap for ph. ph signs
#               in again and publishes version 2, ra pins the ML-KEM key, and ph
#               opens the message sent before (its request answered with ph's wrap). Every
#               envelope stored in the room is version 3, split into core and wraps.
#  24. old:     (#257) ra and ph also exchange direct messages; then SQL turns the envelope of
#               ra's DM and those of ra's chain into version 1 envelopes, as history sealed
#               before protocol 40 has. deploy/sql/delete-v1-history.sql counts them and changes
#               nothing, and with -v confirm=1 deletes them on the running server: ra and ph,
#               still connected, fetch the histories again and see ra's DM and room message as
#               removed by the server, with no text, and ph's, sealed in version 3, as before.
#  25. digests: (protocol 43, #259, #260) ka pins kb, kc and ke and shares an encrypted room
#               with kb. Signing in again, ka is told that all three digests match and fetches no
#               bundle; its next message in the room loads kb's ML-KEM key first, and kb, wrapped
#               for in the new chain, opens it. While ka is offline, SQL puts another account's
#               identity key and bundle on kc and takes the ML-KEM key from ke's and kf's bundles:
#               at the next sign-in ka reports kc's key as changed without being asked, ke (whose
#               pin proves it published version 2) as a withheld key, and kf, which it never
#               pinned, as one that needs to update HayChat; none of the three can be sent to.
#               Once kf signs in again, ka can encrypt to it.
#  26. retry:   (#285) SQL takes a table away for a moment, so the server refuses what needs it, as
#               it does while its database is away: qa's first two DMs to qb, whose key it has to
#               fetch, a room-add of qc, whose key it has to fetch too, and the distribution of
#               its first chain in an encrypted room. Each time the table comes back and qa gets no
#               further command: the DMs, the add and the two room messages go out by themselves,
#               in order, each once and encrypted.
#  27. renewed: (protocol 49, #85) nb makes a new encryption key, but na, nc and nx pin the old
#               one: SQL puts it back until they have. na's message to it is stored, and nb, who
#               no longer has the key, is told so. Then SQL gives the server the new key without
#               telling it: na's edit, nc's message and nx's room key are refused by name
#               (seal_refused), each once; the three fetch nb's bundle and the same edit, message
#               and chain go out again by themselves, in version 3 envelopes that name the new
#               key, and nb opens the message and the room message. Then na has a message waiting
#               for nb's bundle, which the server cannot give it, and is kicked. nb makes another
#               key while na is offline; na signs in again and the message arrives and opens.
#  28. secrets: no client ever printed its encryption private key, and no client wrote the
#               text of an encrypted message to its log (stderr).
#
# dev/live-proof.sh --e2ee (and --all) runs it against its throwaway server. It needs bash,
# coreutils and psql (through the HAYCHAT_DATABASE_* variables).
#
# Usage: dev/e2ee-proof.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=10
smoke_label=e2ee

work_dir=$(mktemp -d -t haychat-e2ee.XXXXXX)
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

expect_event() {
	local client=$1 pattern=$2 start=$3 why=$4 line
	line=$(wait_for_match "$client" "$pattern" "$start") || fail "$why"
	echo "    $client< $line" >&2
	printf '%s\n' "$line"
}

# run_sql SQL: runs statements against the server's database, like make_admin.
run_sql() {
	command -v psql >/dev/null 2>&1 || fail "the e2ee proof needs psql on PATH"
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
		-c "$1" || fail "SQL failed: $1"
}

# config_value PROFILE KEY: a string or number from a profile's config.json.
config_value() {
	local file="$work_dir/profile-$1/haychat/config.json"
	[[ -f "$file" ]] || fail "no config.json for profile $1"
	tr -d '\n' <"$file" | grep -oE "\"$2\":(\"[^\"]*\"|[0-9]+)" | head -n1 | sed -E 's/^[^:]+://; s/"//g'
}

# user_id CLIENT NICKNAME: the account ID of NICKNAME from CLIENT's users.
user_id() {
	local client=$1 nickname=$2
	expect_ok "$client" users >&2
	[[ "$last_result" =~ \{\"id\":([0-9]+),\"nickname\":\"$nickname\", ]] ||
		fail "client $client's users do not list $nickname"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# fetch_keys CLIENT USER_ID: user-keys and the user_keys event that answers it.
fetch_keys() {
	local client=$1 userID=$2 start
	start=$(lines "$client")
	expect_ok "$client" user-keys "$userID" >&2
	expect_event "$client" "^\\{\"event\":\"user_keys\",.*\"userID\":$userID," "$start" \
		"client $client got no user_keys for user $userID"
}

field() {
	local line=$1 name=$2
	[[ "$line" =~ \"$name\":(\"[^\"]*\"|[a-z0-9]+) ]] || fail "no $name in $line"
	local value=${BASH_REMATCH[1]}
	value=${value#\"}
	printf '%s\n' "${value%\"}"
}

# hand_out_as FROM TO: the SQL with which a server hands out the account FROM's key, device list and
# bundle as TO's.
hand_out_as() {
	cat <<-SQL
		CREATE TEMP TABLE swap AS SELECT u.public_key, k.encryption_public_key, k.created_at_unix,
			k.signature, k.kem_algorithm, k.kem_public_key, k.bundle_version, k.device_lists,
			d.added_at FROM users u JOIN user_encryption_keys k ON k.user_id = u.id
			JOIN user_devices d ON d.id = k.device_id WHERE u.id = $1;
		CREATE TEMP TABLE swap_lists AS SELECT list_hash, list, newest FROM user_device_lists
			WHERE user_id = $1;
		UPDATE users SET public_key = NULL WHERE id = $1;
		UPDATE users SET public_key = (SELECT public_key FROM swap) WHERE id = $2;
		UPDATE user_devices SET added_at = (SELECT added_at FROM swap) WHERE user_id = $2;
		INSERT INTO user_device_lists (user_id, list_hash, list, newest)
			SELECT $2, list_hash, list, newest FROM swap_lists;
		UPDATE user_encryption_keys k SET encryption_public_key = s.encryption_public_key,
			created_at_unix = s.created_at_unix, signature = s.signature,
			kem_algorithm = s.kem_algorithm, kem_public_key = s.kem_public_key,
			bundle_version = s.bundle_version, device_lists = s.device_lists FROM swap s
			WHERE k.user_id = $2;
	SQL
}

cd "$repo_dir"
echo "==> [e2ee] building the client"
odin build client -out:"$client_bin"

alice="e2a-$run_tag"
bob="e2b-$run_tag"
mallory="e2m-$run_tag"

echo "==> [e2ee] bundles: alice and bob pin each other and see the same safety number"
start_client a "$alice"
expect_connected a
start_client b "$bob"
expect_connected b
expect_ok a wait room_list 5000
expect_ok b wait room_list 5000
alice_id=$(user_id b "$alice")
bob_id=$(user_id a "$bob")

a_sees_b=$(fetch_keys a "$bob_id")
b_sees_a=$(fetch_keys b "$alice_id")
[[ $(field "$a_sees_b" keyState) == unverified ]] || fail "alice did not pin bob unverified"
[[ $(field "$b_sees_a" keyState) == unverified ]] || fail "bob did not pin alice unverified"
[[ $(field "$a_sees_b" canEncrypt) == true ]] || fail "alice cannot encrypt to bob"
[[ $(field "$a_sees_b" identityPublicKey) == "$(config_value b public_key)" ]] ||
	fail "alice pinned another identity key than bob's"
bob_encryption_key=$(config_value b encryption_public_key)
[[ $(field "$a_sees_b" encryptionPublicKey) == "$bob_encryption_key" ]] ||
	fail "alice pinned another encryption key than bob's"
[[ $(field "$b_sees_a" encryptionPublicKey) == "$(config_value a encryption_public_key)" ]] ||
	fail "bob pinned another encryption key than alice's"
# Protocol 39: every bundle carries an ML-KEM-768 key, held in memory once fetched.
[[ $(field "$a_sees_b" kemAlgorithm) == ml-kem-768 ]] ||
	fail "alice's pin for bob has no ML-KEM key"
[[ $(field "$a_sees_b" kemKeyLoaded) == true ]] || fail "alice did not load bob's ML-KEM key"
bob_kem_seed=$(config_value b encryption_kem_seed)
[[ "$bob_kem_seed" =~ ^[0-9a-f]{128}$ ]] || fail "bob's profile has no ML-KEM seed"
number_a=$(field "$a_sees_b" safetyNumber)
number_b=$(field "$b_sees_a" safetyNumber)
[[ "$number_a" =~ ^([0-9]{5}\ ){11}[0-9]{5}$ ]] || fail "not a safety number: $number_a"
[[ "$number_a" == "$number_b" ]] || fail "safety numbers differ: $number_a vs $number_b"
echo "    both see $number_a"
expect_ok a verify "$bob_id"
[[ $(field "$last_result" keyState) == verified ]] || fail "alice could not verify bob"

echo "==> [e2ee] restart: bob signs in again with the same key; alice still has him verified"
stop_client b
start_client b2 "$bob" b
expect_connected b2
expect_ok b2 wait room_list 5000
[[ $(config_value b encryption_public_key) == "$bob_encryption_key" ]] ||
	fail "bob's encryption key changed across a restart"
[[ $(config_value b encryption_kem_seed) == "$bob_kem_seed" ]] ||
	fail "bob's ML-KEM seed changed across a restart"
again=$(fetch_keys a "$bob_id")
[[ $(field "$again" keyState) == verified ]] || fail "alice lost bob's verified pin"
[[ $(field "$again" encryptionPublicKey) == "$bob_encryption_key" ]] ||
	fail "alice pinned another key of bob's than the one in his profile"
store_files=("$work_dir"/profile-a/haychat/keys/*.json)
[[ -f "${store_files[0]}" ]] || fail "alice has no key store file"
grep -Eq "\"user_id\": ?$bob_id," "${store_files[0]}" ||
	fail "alice's key store has no pin for bob"
grep -Eq '"format": ?12' "${store_files[0]}" || fail "alice's key store is not format 12"
grep -Eq '"kem_public_key_sha256": ?"[0-9a-f]{64}"' "${store_files[0]}" ||
	fail "alice's key store has no ML-KEM digest for bob"
mode=$(stat -c %a "${store_files[0]}")
[[ "$mode" == 600 ]] || fail "alice's key store is mode $mode, not 600"
stop_client b2

echo "==> [e2ee] swap: the server hands out mallory's key as bob's"
start_client m "$mallory"
expect_connected m
expect_ok m wait room_list 5000
mallory_id=$(user_id a "$mallory")
mallory_identity=$(config_value m public_key)
stop_client m
run_sql "BEGIN;
$(hand_out_as $mallory_id $bob_id)
COMMIT;" >/dev/null
swapped=$(fetch_keys a "$bob_id")
[[ $(field "$swapped" keyState) == key_changed ]] || fail "alice did not see bob's key change"
[[ $(field "$swapped" canEncrypt) == false ]] || fail "alice could still encrypt to bob"
[[ $(field "$swapped" identityPublicKey) == "$(config_value b public_key)" ]] ||
	fail "alice's pin for bob moved without her"
[[ $(field "$swapped" message) == "$bob's key changed" ]] || fail "no key-changed sentence"
expect_ok a trust-key "$bob_id"
[[ $(field "$last_result" keyState) == unverified ]] || fail "trust-key did not pin the new key"
[[ $(field "$last_result" identityPublicKey) == "$mallory_identity" ]] ||
	fail "trust-key pinned another key than the one offered"

echo "==> [e2ee] dm: carol and dan exchange encrypted direct messages both ways"
carol="e2c-$run_tag"
dan="e2d-$run_tag"
dave="e2v-$run_tag"
marker_one="e2ee-marker-one-$run_tag"
marker_two="e2ee-marker-two-$run_tag"
plain_text="e2ee-plain-to-dave-$run_tag"
start_client c "$carol"
expect_connected c
start_client d "$dan"
expect_connected d
expect_ok c wait room_list 5000
expect_ok d wait room_list 5000
carol_id=$(user_id d "$carol")
dan_id=$(user_id c "$dan")
# carol never fetched dan's key: her message waits for it, then goes out encrypted.
start=$(lines c)
expect_ok c dm "$dan_id" "$marker_one"
[[ "$last_result" == *'"queued":true'* || "$last_result" == *'"encrypted":true'* ]] ||
	fail "carol's dm was neither encrypted nor queued: $last_result"
expect_event c "^\\{\"event\":\"direct_queue\",.*\"peerUserID\":$dan_id,\"state\":\"sent\"" \
	"$start" "carol's queued message never went out" >/dev/null
encrypted_pattern() {
	printf '%s' "^\\{\"event\":\"direct_message\",.*\"encrypted\":true,\"signed\":true,"
	printf '%s' "\"decryptError\":\"\",\"protection\":\"encrypted\",\"content\":\"$1\"\\}$"
}
expect_event c "$(encrypted_pattern "$marker_one")" "$start" \
	"carol did not see her own message opened" >/dev/null
expect_event d "$(encrypted_pattern "$marker_one")" 0 \
	"dan did not open carol's message" >/dev/null
start=$(lines c)
expect_ok d dm "$carol_id" "$marker_two"
[[ "$last_result" == *'"encrypted":true'* ]] || fail "dan's reply was not encrypted: $last_result"
expect_event c "$(encrypted_pattern "$marker_two")" "$start" \
	"carol did not open dan's reply" >/dev/null

echo "==> [e2ee] dm: a message with a file waits for the key like others (#136)"
# eve never fetched dan's key either: her file is uploaded sealed, and the message that names it
# is queued and goes out with it.
eve="e2q-$run_tag"
marker_file="e2ee-marker-file-$run_tag"
queued_file="$work_dir/queued-$run_tag.bin"
head -c 150000 /dev/urandom >"$queued_file"
start_client q "$eve"
expect_connected q
expect_ok q wait room_list 5000
eve_id=$(user_id d "$eve")
start=$(lines q)
expect_ok q attach-upload "@$dan_id" "$queued_file"
uploaded=$(expect_event q '^\{"event":"attachment_done",.*"direction":"upload"' "$start" \
	"eve's upload did not finish")
[[ "$uploaded" == *'"encrypted":true'* ]] || fail "eve's file was not sealed: $uploaded"
[[ "$uploaded" =~ \"blobID\":\"([0-9a-f]{32})\" ]] || fail "no blob ID in $uploaded"
queued_blob=${BASH_REMATCH[1]}
dstart=$(lines d)
expect_ok q dm "$dan_id" --attach "$queued_blob" "$marker_file"
[[ "$last_result" == *'"queued":true'* ]] ||
	fail "eve's message with a file was not queued: $last_result"
queue_sent="^\\{\"event\":\"direct_queue\",.*\"peerUserID\":$dan_id,\"state\":\"sent\","
expect_event q "$queue_sent\"count\":1,\"files\":1," "$start" \
	"eve's queued message never went out with its file" >/dev/null
with_file=$(expect_event d "$(encrypted_pattern "$marker_file")" "$dstart" \
	"dan did not open eve's queued message")
[[ "$with_file" == *"\"blobID\":\"$queued_blob\""* ]] ||
	fail "dan's message does not list eve's file: $with_file"
[[ "$with_file" =~ \"id\":([0-9]+),\"senderID\" ]] || fail "no message ID in $with_file"
expect_ok d attach-download "@$eve_id" "${BASH_REMATCH[1]}" 0 "$work_dir/queued-saved.bin"
expect_event d '^\{"event":"attachment_done",.*"direction":"download"' "$dstart" \
	"dan could not save eve's file" >/dev/null
cmp -s "$queued_file" "$work_dir/queued-saved.bin" || fail "dan's copy of eve's file differs"
stop_client q

echo "==> [e2ee] dm: carol's history opens after a restart of her client"
stop_client c
start_client c2 "$carol" c
expect_connected c2
expect_ok c2 wait room_list 5000
start=$(lines c2)
expect_ok c2 dm-history "$dan_id"
history=$(expect_event c2 "^\\{\"event\":\"direct_history\",.*\"peerUserID\":$dan_id," "$start" \
	"carol got no history page after her restart")
for marker in "$marker_one" "$marker_two"; do
	[[ "$history" == *"\"protection\":\"encrypted\",\"content\":\"$marker\""* ]] ||
		fail "carol's history after a restart does not open $marker: $history"
done

echo "==> [e2ee] sql: no message text in direct_messages"
rows=$(run_sql "SELECT count(*) || '/' ||
	count(*) FILTER (WHERE envelope IS NOT NULL AND content = '') || '/' ||
	count(*) FILTER (WHERE position(convert_to('e2ee-marker', 'UTF8') in envelope) > 0
		OR position('e2ee-marker' in content) > 0)
	FROM direct_messages WHERE sender_user_id IN ($carol_id, $dan_id)
	AND recipient_user_id IN ($carol_id, $dan_id)")
[[ "$rows" == "2/2/0" ]] ||
	fail "expected 2 encrypted rows with empty content and no marker text, got $rows"

echo "==> [e2ee] rebuild: dan loses his key store; his old messages open again"
stop_client d
rm -f -- "$work_dir"/profile-d/haychat/keys/*.json
start_client d2 "$dan" d
expect_connected d2
expect_ok d2 wait room_list 5000
start=$(lines d2)
expect_ok d2 dm-history "$carol_id"
expect_event d2 "^\\{\"event\":\"direct_history\",.*\"peerUserID\":$carol_id," "$start" \
	"dan got no history page after losing his key store" >/dev/null
for marker in "$marker_one" "$marker_two"; do
	pattern="^\\{\"event\":\"direct_(history|opened)\",.*\"protection\":\"encrypted\","
	pattern+="\"content\":\"$marker\""
	expect_event d2 "$pattern" "$start" "dan's history did not open $marker again" >/dev/null
done

echo "==> [e2ee] signed: messages the server writes in carol's name are never shown"
genuine_text="e2ee-genuine-room-$run_tag"
forged_text="e2ee-forged-$run_tag"
dstart=$(lines d2)
expect_ok c2 send 1 "$genuine_text"
plain_room_pattern="^\\{\"event\":\"room_(chat|opened)\",\"serverID\":[0-9]+,\"roomID\":1,.*"
plain_room_pattern+="\"protection\":\"plain\",\"content\":\"$genuine_text\"\\}$"
expect_event d2 "$plain_room_pattern" "$dstart" \
	"dan did not read carol's signed room message" >/dev/null
run_sql "INSERT INTO chat_messages (room_id, sender_user_id, content, client_message_id,
		signature) VALUES
	(1, $carol_id, '$forged_text-room-bad', decode(md5('room-bad-$run_tag'), 'hex'),
		decode(repeat('ab', 64), 'hex')),
	(1, $carol_id, '$forged_text-room-none', decode(md5('room-none-$run_tag'), 'hex'),
		decode(repeat('00', 64), 'hex'));
	INSERT INTO direct_messages (sender_user_id, recipient_user_id, content, client_message_id,
		signature) VALUES
	($carol_id, $dan_id, '$forged_text-dm-bad', decode(md5('dm-bad-$run_tag'), 'hex'),
		decode(repeat('ab', 64), 'hex')),
	($carol_id, $dan_id, '$forged_text-dm-none', decode(md5('dm-none-$run_tag'), 'hex'),
		decode(repeat('00', 64), 'hex'))" >/dev/null
dstart=$(lines d2)
expect_ok d2 history 1
history=$(expect_event d2 "^\\{\"event\":\"room_history\",\"serverID\":[0-9]+,\"roomID\":1," \
	"$dstart" "dan got no history page of #general")
[[ "$history" == *"\"protection\":\"plain\",\"content\":\"$genuine_text\""* ]] ||
	fail "dan's history does not show carol's signed message: $history"
for reason in bad_signature unsigned; do
	hidden="\"decryptError\":\"$reason\",\"epoch\":0,\"protection\":\"hidden\",\"content\":\"\""
	[[ "$history" == *"$hidden"* ]] ||
		fail "dan's history does not hide the forged room message ($reason): $history"
done
dstart=$(lines d2)
expect_ok d2 dm-history "$carol_id"
history=$(expect_event d2 "^\\{\"event\":\"direct_history\",.*\"peerUserID\":$carol_id," \
	"$dstart" "dan got no direct history with carol")
for reason in bad_signature unsigned; do
	hidden="\"decryptError\":\"$reason\",\"protection\":\"hidden\",\"content\":\"\""
	[[ "$history" == *"$hidden"* ]] ||
		fail "dan's history does not hide the forged direct message ($reason): $history"
done
if grep -qF -- "$forged_text" "$work_dir/d2.out"; then
	fail "dan's client printed the text of a forged message"
fi

echo "==> [e2ee] dave: no key, so dm is refused and dm-plain arrives signed"
start_client v "$dave"
expect_connected v
expect_ok v wait room_list 5000
dave_id=$(user_id c2 "$dave")
for ((attempt = 0; attempt < 50; attempt++)); do
	[[ $(run_sql "SELECT count(*) FROM user_encryption_keys WHERE user_id = $dave_id") == 1 ]] &&
		break
	sleep 0.1
done
run_sql "DELETE FROM user_encryption_keys WHERE user_id = $dave_id" >/dev/null
dave_keys=$(fetch_keys c2 "$dave_id")
[[ $(field "$dave_keys" keyState) == not_set_up ]] ||
	fail "carol does not see dave without a key: $dave_keys"
reply=$(client_command c2 dm "$dave_id" "should not go out")
[[ "$reply" == '{"ok":false,'*"has not set up encryption yet"* ]] ||
	fail "carol's encrypted dm to dave was not refused: $reply"
fetch_keys v "$carol_id" >/dev/null
start=$(lines c2)
vstart=$(lines v)
expect_ok c2 dm-plain "$dave_id" "$plain_text"
[[ "$last_result" == *'"encrypted":false,"queued":false'* ]] ||
	fail "carol's dm-plain did not go out unencrypted: $last_result"
plain_pattern="^\\{\"event\":\"direct_message\",.*\"encrypted\":false,\"signed\":true,"
plain_pattern+="\"decryptError\":\"\",\"protection\":\"signed\",\"content\":\"$plain_text\"\\}$"
expect_event c2 "$plain_pattern" "$start" "carol's own fallback message is not signed" >/dev/null
expect_event v "$plain_pattern" "$vstart" "dave did not receive a signed plaintext" >/dev/null
stored=$(run_sql "SELECT count(*) FROM direct_messages WHERE sender_user_id = $carol_id
	AND recipient_user_id = $dave_id AND content = '$plain_text' AND envelope IS NULL
	AND octet_length(signature) = 64 AND octet_length(client_message_id) = 16")
[[ "$stored" == 1 ]] || fail "SQL does not find the fallback message's text and signature"
stop_client v
stop_client c2
stop_client d2

echo "==> [e2ee] room: admin ra creates an encrypted room and adds rb"
room_alice="e2ra-$run_tag"
room_erin="e2re-$run_tag"
room_bob="e2rb-$run_tag"
room_carol="e2rc-$run_tag"
start_client ra "$room_alice"
expect_connected ra
make_admin "$room_alice"
reconnect_client ra
start_client re "$room_erin"
expect_connected re
make_admin "$room_erin"
reconnect_client re
start_client rb "$room_bob"
expect_connected rb
start_client rc "$room_carol"
expect_connected rc
for client in ra re rb rc; do
	expect_ok "$client" wait room_list 5000
done
ra_id=$(user_id rb "$room_alice")
re_id=$(user_id ra "$room_erin")
rb_id=$(user_id ra "$room_bob")
rc_id=$(user_id ra "$room_carol")
fetch_keys ra "$rb_id" >/dev/null
fetch_keys ra "$rc_id" >/dev/null

# room_log_line CLIENT ROOM_ID FIELDS START: waits for a room_log of ROOM_ID whose status and
# version start like FIELDS.
room_log_line() {
	expect_event "$1" "^\\{\"event\":\"room_log\",\"serverID\":[0-9]+,\"roomID\":$2,$3" "$4" \
		"client $1 never reported room $2's log as $3"
}

# room_message CLIENT ROOM_ID MARKER START: waits for an opened room message (live room_chat or
# room_opened, encrypted) carrying MARKER.
room_message() {
	local pattern="^\\{\"event\":\"room_(chat|opened)\",\"serverID\":[0-9]+,\"roomID\":$2,.*"
	pattern+="\"encrypted\":true,\"decryptError\":\"\",\"epoch\":[0-9]+,\"protection\":\"encrypted\","
	pattern+="\"content\":\"$3\"\\}$"
	expect_event "$1" "$pattern" "$4" "client $1 did not open room $2's message $3"
}

start=$(lines ra)
expect_ok ra users >/dev/null
expect_ok ra room-create "text,admin-invite,encrypted,managers=none" "secret-$run_tag"
created=$(expect_event ra "^\\{\"event\":\"room_created\",.*\"name\":\"secret-$run_tag\"" \
	"$start" "ra never got room_created for the encrypted room")
[[ "$created" == *'"isMember":false,"encrypted":true,"logVersion":0,"myPermissions":'* ]] ||
	fail "the encrypted room did not start empty at version 0: $created"
room_id=$(field "$created" roomID)
first=$(room_log_line ra "$room_id" '"status":"verified","logVersion":1,' "$start")
[[ "$first" == *"\"members\":[$ra_id],\"managers\":[$ra_id],"* ]] ||
	fail "ra's verified Create does not name ra member and manager: $first"
expect_event ra "^\\{\"event\":\"room_membership\",.*\"roomID\":$room_id,\"joined\":true" \
	"$start" "ra never joined the encrypted room" >/dev/null

start=$(lines ra)
bstart=$(lines rb)
expect_ok ra room-add "$room_id" "$rb_id"
second=$(room_log_line ra "$room_id" '"status":"verified","logVersion":2,' "$start")
[[ "$second" == *"\"members\":[$ra_id,$rb_id],"* && "$second" == *"added $room_bob"* ]] ||
	fail "ra's log does not show rb added: $second"
bob_log=$(room_log_line rb "$room_id" '"status":"verified","logVersion":2,' "$bstart")
[[ "$bob_log" == *"\"members\":[$ra_id,$rb_id],\"managers\":[$ra_id],"* ]] ||
	fail "rb's verified log differs: $bob_log"
store_files=("$work_dir"/profile-rb/haychat/keys/*.json)
grep -q '"log_head_hash"' "${store_files[0]}" || fail "rb's key store holds no room head"

echo "==> [e2ee] room: rc, not a member, can fetch neither the log nor the history"
cstart=$(lines rc)
expect_ok rc room-log "$room_id"
expect_event rc '^\{"event":"protocol_error",.*"message":"Not a room member"' "$cstart" \
	"rc was not refused the room's log" >/dev/null
cstart=$(lines rc)
expect_ok rc history "$room_id"
expect_event rc '^\{"event":"protocol_error",.*"message":"Not a room member"' "$cstart" \
	"rc was not refused the room's history" >/dev/null
expect_ok ra users >/dev/null
# Since protocol 19 a message to the room is sealed: whatever is stored is never readable.
start=$(lines ra)
expect_ok ra send "$room_id" "plaintext-in-encrypted-$run_tag"
[[ "$last_result" == *'"encrypted":true'* ]] || fail "ra's room message was not encrypted"
room_message ra "$room_id" "plaintext-in-encrypted-$run_tag" "$start" >/dev/null
chat=$(run_sql "SELECT count(*) || '/' || count(*) FILTER (WHERE sealed IS NULL OR content <> ''
	OR position(convert_to('plaintext-in-encrypted', 'UTF8') in sealed) > 0)
	FROM chat_messages WHERE room_id = $room_id")
[[ "$chat" == "1/0" ]] || fail "expected one sealed row and nothing readable, got $chat"

echo "==> [e2ee] forged: an unsigned Add of rc inserted by SQL is refused by ra and rb"
expect_ok ra room-log-entry "$room_id" add "$rc_id" unsigned
forged_hex=$(field "$last_result" entry)
forged_version=$(field "$last_result" version)
run_sql "INSERT INTO room_log_entries (room_id, version, entry)
	VALUES ($room_id, $forged_version, decode('$forged_hex', 'hex'));
	UPDATE rooms SET log_version = $forged_version WHERE id = $room_id;" >/dev/null
for client in ra rb; do
	start=$(lines "$client")
	expect_ok "$client" room-log "$room_id"
	refused=$(room_log_line "$client" "$room_id" '"status":"failed",' "$start")
	[[ "$refused" == *'"logError":"Unsigned","warning":"This room'"'"'s member list was changed on the server"'* ]] ||
		fail "client $client did not refuse the unsigned add: $refused"
done

echo "==> [e2ee] managed: ra creates a room without joining; re is not a manager"
start=$(lines ra)
expect_ok ra room-create "text,admin-invite,encrypted,no-join,managers=none" "managed-$run_tag"
created=$(expect_event ra "^\\{\"event\":\"room_created\",.*\"name\":\"managed-$run_tag\"" \
	"$start" "ra never got room_created for the managed room")
managed_id=$(field "$created" roomID)
first=$(room_log_line ra "$managed_id" '"status":"verified","logVersion":1,' "$start")
[[ "$first" == *'"members":[],'* ]] || fail "the managed room has members: $first"
bstart=$(lines rb)
expect_ok ra room-add "$managed_id" "$rb_id"
room_log_line ra "$managed_id" '"status":"verified","logVersion":2,' "$start" >/dev/null
room_log_line rb "$managed_id" '"status":"verified","logVersion":2,' "$bstart" >/dev/null
fetch_keys rb "$ra_id" >/dev/null
expect_ok ra room-manager "$managed_id" "$rb_id" on
third=$(room_log_line rb "$managed_id" '"status":"verified","logVersion":3,' "$bstart")
[[ "$third" == *"\"managers\":[$ra_id,$rb_id],"* && "$third" == *"made $room_bob a manager"* ]] ||
	fail "rb does not see himself made a manager: $third"

estart=$(lines re)
expect_ok re admin-rooms
room_log_line re "$managed_id" '"status":"verified","logVersion":3,' "$estart" >/dev/null
fetch_keys re "$rc_id" >/dev/null
fetch_keys re "$rb_id" >/dev/null
fetch_keys re "$ra_id" >/dev/null
estart=$(lines re)
expect_ok re room-add "$managed_id" "$rc_id"
expect_event re '^\{"event":"protocol_error",.*"message":"You may not make this change to the member list"' \
	"$estart" "the server did not refuse re's add" >/dev/null
bstart=$(lines rb)
estart=$(lines re)
expect_ok re room-remove "$managed_id" "$rb_id"
removed=$(room_log_line rb "$managed_id" '"status":"verified","logVersion":4,' "$bstart")
[[ "$removed" == *'"members":[],'* && "$removed" == *"the server removed $room_bob"* ]] ||
	fail "rb does not see the server's removal: $removed"
room_log_line re "$managed_id" '"status":"verified","logVersion":4,' "$estart" >/dev/null
expect_ok re room-log-entry "$managed_id" add "$rc_id"
forged_hex=$(field "$last_result" entry)
forged_version=$(field "$last_result" version)
run_sql "INSERT INTO room_log_entries (room_id, version, entry)
	VALUES ($managed_id, $forged_version, decode('$forged_hex', 'hex'));
	UPDATE rooms SET log_version = $forged_version WHERE id = $managed_id;" >/dev/null
start=$(lines ra)
expect_ok ra room-log "$managed_id"
refused=$(room_log_line ra "$managed_id" '"status":"failed",' "$start")
[[ "$refused" == *'"logError":"NotAuthorized"'* ]] ||
	fail "ra's log check did not refuse re's add: $refused"
echo "==> [e2ee] chains: messages in an encrypted room are sealed and open for both members"
chat_one="e2ee-room-marker-one-$run_tag"
chat_two="e2ee-room-marker-two-$run_tag"
chat_three="e2ee-room-marker-three-$run_tag"
start=$(lines ra)
expect_ok ra room-create "text,admin-invite,encrypted,managers=none" "chains-$run_tag"
created=$(expect_event ra "^\\{\"event\":\"room_created\",.*\"name\":\"chains-$run_tag\"" \
	"$start" "ra never got room_created for the chains room")
chat_id=$(field "$created" roomID)
room_log_line ra "$chat_id" '"status":"verified","logVersion":1,' "$start" >/dev/null
bstart=$(lines rb)
expect_ok ra room-add "$chat_id" "$rb_id"
room_log_line ra "$chat_id" '"status":"verified","logVersion":2,' "$start" >/dev/null
room_log_line rb "$chat_id" '"status":"verified","logVersion":2,' "$bstart" >/dev/null
start=$(lines ra)
bstart=$(lines rb)
expect_ok ra send "$chat_id" "$chat_one"
[[ "$last_result" == *'"encrypted":true,"queued":true}' ]] ||
	fail "ra's first message did not wait for its chain: $last_result"
expect_event ra "^\\{\"event\":\"room_queue\",.*\"roomID\":$chat_id,\"state\":\"sent\",\"count\":1" \
	"$start" "ra's queued message never went out" >/dev/null
room_message ra "$chat_id" "$chat_one" "$start" >/dev/null
room_message rb "$chat_id" "$chat_one" "$bstart" >/dev/null
start=$(lines ra)
expect_ok rb send "$chat_id" "$chat_two"
room_message ra "$chat_id" "$chat_two" "$start" >/dev/null
expect_ok rb room-keys "$chat_id"
[[ "$last_result" == *'"epoch":2,'*'"sending":true,"sendingEpoch":2,'*'"distribution":"stored"'* ]] ||
	fail "rb's chain state is not a stored epoch 2 chain: $last_result"
[[ "$last_result" != *chain_key* && "$last_result" != *startKey* ]] ||
	fail "room-keys printed key material: $last_result"

echo "==> [e2ee] chains: rc, not a member, gets neither history nor keys"
cstart=$(lines rc)
expect_ok rc room-keys "$chat_id" fetch
expect_event rc '^\{"event":"protocol_error",.*"message":"Not a room member"' "$cstart" \
	"rc was not refused the room's keys" >/dev/null
cstart=$(lines rc)
expect_ok rc history "$chat_id"
expect_event rc '^\{"event":"protocol_error",.*"message":"Not a room member"' "$cstart" \
	"rc was not refused the room's history" >/dev/null

echo "==> [e2ee] chains: a restart of the sender starts a new chain, never reusing an index"
stop_client ra
start_client ra2 "$room_alice" ra
expect_connected ra2
expect_ok ra2 wait room_list 5000
bstart=$(lines rb)
astart=$(lines ra2)
expect_ok ra2 send "$chat_id" "$chat_three"
room_message ra2 "$chat_id" "$chat_three" "$astart" >/dev/null
room_message rb "$chat_id" "$chat_three" "$bstart" >/dev/null
positions=$(run_sql "SELECT count(*) || '/' ||
	count(DISTINCT (sender_user_id, chain_id, chain_index)) || '/' ||
	count(DISTINCT chain_id) FILTER (WHERE sender_user_id = $ra_id)
	FROM chat_messages WHERE room_id = $chat_id")
[[ "$positions" == "3/3/2" ]] ||
	fail "expected 3 messages at 3 distinct chain positions, ra's in 2 chains, got $positions"

echo "==> [e2ee] sql: no room message text in chat_messages"
rows=$(run_sql "SELECT count(*) || '/' ||
	count(*) FILTER (WHERE sealed IS NOT NULL AND content = '') || '/' ||
	count(*) FILTER (WHERE position(convert_to('e2ee-room-marker', 'UTF8') in sealed) > 0
		OR position('e2ee-room-marker' in content) > 0)
	FROM chat_messages WHERE room_id = $chat_id")
[[ "$rows" == "3/3/0" ]] ||
	fail "expected 3 sealed rows with empty content and no marker text, got $rows"
envelopes=$(run_sql "SELECT count(*) FROM room_key_envelopes WHERE room_id = $chat_id
	AND position(convert_to('e2ee-room-marker', 'UTF8') in envelope) = 0")
[[ "$envelopes" -ge 3 ]] || fail "expected at least 3 stored envelopes, got $envelopes"

echo "==> [e2ee] rebuild: rb loses his key store; the room's messages open again"
stop_client rb
rm -f -- "$work_dir"/profile-rb/haychat/keys/*.json
start_client rb2 "$room_bob" rb
expect_connected rb2
expect_ok rb2 wait room_list 5000
bstart=$(lines rb2)
expect_ok rb2 history "$chat_id"
for marker in "$chat_one" "$chat_two" "$chat_three"; do
	pattern="^\\{\"event\":\"room_(history|opened)\",.*\"protection\":\"encrypted\","
	pattern+="\"content\":\"$marker\""
	expect_event rb2 "$pattern" "$bstart" "rb's history did not open $marker again" >/dev/null
done

echo "==> [e2ee] from join: rb invites rc to a Member invite room; rc reads only what follows"
before_join="e2ee-room-marker-before-join-$run_tag"
after_join="e2ee-room-marker-after-join-$run_tag"
start=$(lines ra2)
expect_ok ra2 room-create "text,member-invite,from-join,encrypted,managers=none" \
	"invite-$run_tag"
created=$(expect_event ra2 "^\\{\"event\":\"room_created\",.*\"name\":\"invite-$run_tag\"" \
	"$start" "ra never got room_created for the invite room")
invite_id=$(field "$created" roomID)
room_log_line ra2 "$invite_id" '"status":"verified","logVersion":1,' "$start" >/dev/null
bstart=$(lines rb2)
fetch_keys ra2 "$rb_id" >/dev/null
expect_ok ra2 room-add "$invite_id" "$rb_id"
room_log_line rb2 "$invite_id" '"status":"verified","logVersion":2,' "$bstart" >/dev/null
start=$(lines ra2)
bstart=$(lines rb2)
expect_ok ra2 send "$invite_id" "$before_join"
room_message rb2 "$invite_id" "$before_join" "$bstart" >/dev/null
fetch_keys rb2 "$rc_id" >/dev/null
cstart=$(lines rc)
bstart=$(lines rb2)
expect_ok rb2 room-add "$invite_id" "$rc_id"
room_log_line rb2 "$invite_id" '"status":"verified","logVersion":3,' "$bstart" >/dev/null
room_log_line rc "$invite_id" '"status":"verified","logVersion":3,' "$cstart" >/dev/null
cstart=$(lines rc)
expect_ok rb2 send "$invite_id" "$after_join"
room_message rc "$invite_id" "$after_join" "$cstart" >/dev/null
cstart=$(lines rc)
expect_ok rc history "$invite_id"
history=$(expect_event rc "^\\{\"event\":\"room_history\",.*\"roomID\":$invite_id," "$cstart" \
	"rc got no history page of the invite room")
[[ "$history" != *"$before_join"* ]] || fail "rc read a message from before she joined"
expect_ok rc room-keys "$invite_id"
[[ "$last_result" != *'"epoch":2,"senderID"'* ]] ||
	fail "rc holds a chain from before she joined: $last_result"

echo "==> [e2ee] removal: ra removes rb; what follows has no key for rb"
bstart=$(lines rb2)
astart=$(lines ra2)
expect_ok ra2 room-remove "$chat_id" "$rb_id"
removed=$(room_log_line rb2 "$chat_id" '"status":"verified","logVersion":3,' "$bstart")
[[ "$removed" == *"removed $room_bob"* ]] || fail "rb does not show his removal: $removed"
room_log_line ra2 "$chat_id" '"status":"verified","logVersion":3,' "$astart" >/dev/null
after_removal="e2ee-room-marker-after-removal-$run_tag"
astart=$(lines ra2)
expect_ok ra2 send "$chat_id" "$after_removal"
room_message ra2 "$chat_id" "$after_removal" "$astart" >/dev/null
wrapped=$(run_sql "SELECT count(*) FILTER (WHERE $rb_id = ANY (recipient_user_ids)) || '/' ||
	count(*) FROM room_key_envelopes WHERE room_id = $chat_id AND epoch = 3")
[[ "$wrapped" == 0/* && "$wrapped" != "0/0" ]] ||
	fail "expected epoch 3 envelopes without a wrap for rb, got $wrapped"
bstart=$(lines rb2)
expect_ok rb2 history "$chat_id"
expect_event rb2 '^\{"event":"protocol_error",.*"message":"Not a room member"' "$bstart" \
	"rb could still read the room after his removal" >/dev/null
if grep -qF -- "$after_removal" "$work_dir/rb2.out"; then
	fail "rb saw a message sent after his removal"
fi

echo "==> [e2ee] inserted member: rc added to room_members by SQL reads nothing"
run_sql "INSERT INTO room_members (room_id, user_id, joined_at)
	VALUES ($chat_id, $rc_id, '2000-01-01')" >/dev/null
cstart=$(lines rc)
astart=$(lines ra2)
expect_ok rc history "$chat_id"
history=$(expect_event rc "^\\{\"event\":\"room_history\",.*\"roomID\":$chat_id," "$cstart" \
	"rc, inserted by SQL, got no history page")
[[ "$history" == *'"encrypted":true'* ]] || fail "rc's history has no sealed messages: $history"
expect_event ra2 "^\\{\"event\":\"room_key_request\",.*\"roomID\":$chat_id,.*\"requesterID\":$rc_id,.*\"outcome\":\"refused\"" \
	"$astart" "ra did not refuse rc's key request" >/dev/null
expect_ok rc room-keys "$chat_id"
[[ "$last_result" == *'"chains":[]'* ]] || fail "rc holds a chain of the room: $last_result"
for marker in "$chat_one" "$chat_three" "$after_removal"; do
	if grep -F -- "$marker" "$work_dir/rc.out" | grep -q '"protection":"encrypted"'; then
		fail "rc, inserted by SQL, opened $marker"
	fi
done

# start_unsynced CLIENT NAME PROFILE: a client that lacks what it did not show, since the message sync
# does not fetch it: its key store, which has to be there, says that it is from a newer build, so
# it is read and not written.
start_unsynced() {
	local keys="$work_dir/profile-$3/haychat/keys"
	cp -r -- "$keys" "$work_dir/keys-of-$3"
	sed -i -E 's/("format": *)[0-9]+/\1999/' "$keys"/*.json
	start_client "$@"
}

# synced_again PROFILE: its next client syncs, with the key store from before start_unsynced.
synced_again() {
	cp -- "$work_dir/keys-of-$1"/*.json "$work_dir/profile-$1/haychat/keys/"
}

echo "==> [e2ee] full: a Full history room forwards older chains to new members"
full_bob_one="e2ee-room-marker-full-bob-one-$run_tag"
full_alice="e2ee-room-marker-full-alice-$run_tag"
full_bob_two="e2ee-room-marker-full-bob-two-$run_tag"
# key_line CLIENT ROOM_ID FIELDS START: a room_key_request (or with KIND, another event) line.
key_line() {
	expect_event "$1" "^\\{\"event\":\"room_key_request\",\"serverID\":[0-9]+,\"roomID\":$2,$3" "$4" \
		"client $1 never reported a key request in room $2 like $3"
}
start=$(lines ra2)
expect_ok ra2 room-create "text,member-invite,full,encrypted,managers=none" "full-$run_tag"
created=$(expect_event ra2 "^\\{\"event\":\"room_created\",.*\"name\":\"full-$run_tag\"" \
	"$start" "ra never got room_created for the Full history room")
full_id=$(field "$created" roomID)
room_log_line ra2 "$full_id" '"status":"verified","logVersion":1,' "$start" >/dev/null
bstart=$(lines rb2)
expect_ok ra2 room-add "$full_id" "$rb_id"
room_log_line rb2 "$full_id" '"status":"verified","logVersion":2,' "$bstart" >/dev/null
# rb and then ra send in epoch 2; each opens the other's message, so ra holds rb's first chain.
astart=$(lines ra2)
bstart=$(lines rb2)
expect_ok rb2 send "$full_id" "$full_bob_one"
room_message ra2 "$full_id" "$full_bob_one" "$astart" >/dev/null
room_message rb2 "$full_id" "$full_bob_one" "$bstart" >/dev/null
bstart=$(lines rb2)
expect_ok ra2 send "$full_id" "$full_alice"
room_message rb2 "$full_id" "$full_alice" "$bstart" >/dev/null
# ra goes offline; rb restarts (a new run, so a new chain) and sends: ra never holds that one.
stop_client ra2
stop_client rb2
start_client rb3 "$room_bob" rb
expect_connected rb3
expect_ok rb3 wait room_list 5000
bstart=$(lines rb3)
expect_ok rb3 send "$full_id" "$full_bob_two"
room_message rb3 "$full_id" "$full_bob_two" "$bstart" >/dev/null
chains=$(run_sql "SELECT count(DISTINCT chain_id) FROM chat_messages
	WHERE room_id = $full_id AND sender_user_id = $rb_id")
[[ "$chains" == 2 ]] || fail "expected rb's messages in two chains, got $chains"
start_unsynced unsynced "$room_alice" ra
expect_connected unsynced
expect_ok unsynced wait room_list 5000
astart=$(lines unsynced)
expect_ok unsynced room-log "$full_id"
room_log_line unsynced "$full_id" '"status":"verified","logVersion":2,' "$astart" >/dev/null
expect_ok unsynced room-keys "$full_id"
held=$(grep -o '"senderID"' <<<"$last_result" | wc -l)
[[ "$held" == 2 ]] || fail "expected ra to hold exactly two chains of the room: $last_result"

echo "==> [e2ee] full: ra invites rc and forwards the chains she holds"
fetch_keys unsynced "$rc_id" >/dev/null
astart=$(lines unsynced)
cstart=$(lines rc)
expect_ok unsynced room-add "$full_id" "$rc_id"
room_log_line rc "$full_id" '"status":"verified","logVersion":3,' "$cstart" >/dev/null
own=$(key_line unsynced "$full_id" "\"epoch\":2,\"senderID\":$ra_id,.*\"requesterID\":$rc_id,\"outcome\":\"stored\"" \
	"$astart")
[[ "$own" == *'"forwarderID":0}' ]] || fail "ra's own chain was not re-sealed as a SenderKey: $own"
forwarded=$(key_line unsynced "$full_id" "\"epoch\":2,\"senderID\":$rb_id,.*\"requesterID\":$rc_id,\"outcome\":\"stored\"" \
	"$astart")
[[ "$forwarded" == *"\"forwarderID\":$ra_id}" ]] || fail "rb's chain was not forwarded by ra: $forwarded"
cstart=$(lines rc)
expect_ok rc history "$full_id"
for marker in "$full_bob_one" "$full_alice" "$full_bob_two"; do
	pattern="^\\{\"event\":\"room_(history|opened)\",.*\"protection\":\"encrypted\","
	pattern+="\"content\":\"$marker\""
	expect_event rc "$pattern" "$cstart" "rc did not read $marker from before she joined" \
		>/dev/null
done
# rb's newest chain came from rb on request; ra was asked too and does not hold it.
key_line rb3 "$full_id" ".*\"requesterID\":$rc_id,\"outcome\":\"stored\",.*\"forwarderID\":0}" \
	"$bstart" >/dev/null
key_line unsynced "$full_id" ".*\"senderID\":$rb_id,.*\"requesterID\":$rc_id,\"outcome\":\"not_held\"" \
	"$astart" >/dev/null

echo "==> [e2ee] full: with rb offline, rc forwards rb's chain to re on request"
stop_client rb3
fetch_keys unsynced "$re_id" >/dev/null
astart=$(lines unsynced)
cstart=$(lines rc)
estart=$(lines re)
expect_ok unsynced room-add "$full_id" "$re_id"
room_log_line re "$full_id" '"status":"verified","logVersion":4,' "$estart" >/dev/null
key_line unsynced "$full_id" "\"epoch\":2,\"senderID\":$rb_id,.*\"requesterID\":$re_id,\"outcome\":\"stored\"" \
	"$astart" >/dev/null
estart=$(lines re)
expect_ok re history "$full_id"
for marker in "$full_bob_one" "$full_alice" "$full_bob_two"; do
	pattern="^\\{\"event\":\"room_(history|opened)\",.*\"protection\":\"encrypted\","
	pattern+="\"content\":\"$marker\""
	expect_event re "$pattern" "$estart" "re did not read $marker from before he joined" \
		>/dev/null
done
by_carol=$(key_line rc "$full_id" ".*\"senderID\":$rb_id,.*\"requesterID\":$re_id,\"outcome\":\"stored\"" \
	"$cstart")
[[ "$by_carol" == *"\"forwarderID\":$rc_id}" ]] || fail "rc did not forward rb's chain: $by_carol"
stop_client unsynced
synced_again ra
start_client ra3 "$room_alice" ra
expect_connected ra3
expect_ok ra3 wait room_list 5000

echo "==> [e2ee] full: forwards exist only in the Full history room"
forwards=$(run_sql "SELECT count(*) FILTER (WHERE room_id = $full_id) || '/' || count(*) || '/' ||
	count(*) FILTER (WHERE room_id = $invite_id)
	FROM room_key_envelopes WHERE forwarder_user_id IS NOT NULL")
[[ "$forwards" =~ ^([0-9]+)/([0-9]+)/0$ && "${BASH_REMATCH[1]}" == "${BASH_REMATCH[2]}" &&
	"${BASH_REMATCH[1]}" -ge 3 ]] ||
	fail "expected at least 3 forwards, all in the Full history room, got $forwards"
history_check=$(run_sql "SELECT history_visibility FROM rooms WHERE id = $invite_id")
[[ "$history_check" == 1 ]] || fail "the From join room is not From join: $history_check"

echo "==> [e2ee] ban: a ban removes rd from its encrypted rooms; unbanned, rd opens nothing new"
room_dan="e2rd-$run_tag"
start_client rd "$room_dan"
expect_connected rd
expect_ok rd wait room_list 5000
rd_id=$(user_id ra3 "$room_dan")
fetch_keys ra3 "$rd_id" >/dev/null
start=$(lines ra3)
expect_ok ra3 room-create "text,admin-invite,encrypted,managers=none" "ban-$run_tag"
created=$(expect_event ra3 "^\\{\"event\":\"room_created\",.*\"name\":\"ban-$run_tag\"" \
	"$start" "ra never got room_created for the ban room")
ban_id=$(field "$created" roomID)
room_log_line ra3 "$ban_id" '"status":"verified","logVersion":1,' "$start" >/dev/null
dstart=$(lines rd)
expect_ok ra3 room-add "$ban_id" "$rd_id"
room_log_line rd "$ban_id" '"status":"verified","logVersion":2,' "$dstart" >/dev/null
before_ban="e2ee-room-marker-before-ban-$run_tag"
during_ban="e2ee-room-marker-during-ban-$run_tag"
dstart=$(lines rd)
expect_ok ra3 send "$ban_id" "$before_ban"
room_message rd "$ban_id" "$before_ban" "$dstart" >/dev/null

# A second room with rd, whose log the server can no longer replay: the ban reports it.
start=$(lines ra3)
expect_ok ra3 room-create "text,admin-invite,encrypted,managers=none" "ban-damaged-$run_tag"
created=$(expect_event ra3 \
	"^\\{\"event\":\"room_created\",.*\"name\":\"ban-damaged-$run_tag\"" \
	"$start" "ra never got room_created for the damaged ban room")
damaged_id=$(field "$created" roomID)
room_log_line ra3 "$damaged_id" '"status":"verified","logVersion":1,' "$start" >/dev/null
expect_ok ra3 room-add "$damaged_id" "$rd_id"
room_log_line ra3 "$damaged_id" '"status":"verified","logVersion":2,' "$start" >/dev/null
expect_ok ra3 room-log-entry "$damaged_id" add "$rc_id" unsigned
forged_hex=$(field "$last_result" entry)
forged_version=$(field "$last_result" version)
run_sql "INSERT INTO room_log_entries (room_id, version, entry)
	VALUES ($damaged_id, $forged_version, decode('$forged_hex', 'hex'));
	UPDATE rooms SET log_version = $forged_version WHERE id = $damaged_id;" >/dev/null

astart=$(lines ra3)
dstart=$(lines rd)
expect_ok ra3 admin-ban "$rd_id" proof ban
expect_event rd '^\{"event":"session_ended",.*"kind":"banned",' "$dstart" \
	"rd did not see session_ended banned" >/dev/null
result=$(expect_event ra3 "^\\{\"event\":\"admin_result\",.*\"action\":\"ban\",\"userID\":$rd_id," \
	"$astart" "ra got no result for the ban")
[[ "$result" == *"removed from 1 encrypted room; 1 encrypted room could not be changed"* &&
	"$result" == *"\"failedRoomIDs\":[$damaged_id]}" ]] ||
	fail "the ban did not report one removal and the damaged room: $result"
removed=$(room_log_line ra3 "$ban_id" '"status":"verified","logVersion":3,' "$astart")
[[ "$removed" == *"\"members\":[$ra_id],"* && "$removed" == *"the server removed $room_dan"* ]] ||
	fail "ra does not see the server's removal of rd: $removed"
astart=$(lines ra3)
expect_ok ra3 send "$ban_id" "$during_ban"
room_message ra3 "$ban_id" "$during_ban" "$astart" >/dev/null
wrapped=$(run_sql "SELECT count(*) FILTER (WHERE $rd_id = ANY (recipient_user_ids)) || '/' ||
	count(*) FROM room_key_envelopes WHERE room_id = $ban_id AND epoch >= 3")
[[ "$wrapped" == 0/* && "$wrapped" != "0/0" ]] ||
	fail "expected envelopes from epoch 3 on without a wrap for rd, got $wrapped"

astart=$(lines ra3)
expect_ok ra3 admin-unban "$rd_id"
expect_event ra3 "^\\{\"event\":\"user_updated\",.*\"id\":$rd_id,.*\"isBanned\":false," \
	"$astart" "ra did not see rd unbanned" >/dev/null
reconnect_client rd
members=$(run_sql "SELECT count(*) FILTER (WHERE room_id = $ban_id) || '/' ||
	count(*) FILTER (WHERE room_id = $damaged_id)
	FROM room_members WHERE user_id = $rd_id")
[[ "$members" == "0/1" ]] ||
	fail "expected rd in the damaged room only after the unban, got $members"
dstart=$(lines rd)
expect_ok rd history "$ban_id"
expect_event rd '^\{"event":"protocol_error",.*"message":"Not a room member"' "$dstart" \
	"the unbanned rd could still read the room's history" >/dev/null
dstart=$(lines rd)
expect_ok rd room-keys "$ban_id" fetch
expect_event rd '^\{"event":"protocol_error",.*"message":"Not a room member"' "$dstart" \
	"the unbanned rd could still fetch the room's keys" >/dev/null
if grep -qF -- "$during_ban" "$work_dir/rd.out"; then
	fail "the unbanned rd saw the message sent during the ban"
fi
stop_client rd

echo "==> [e2ee] forged: rc forwards wrong keys to rf; rf rejects them and reads the history"
room_frank="e2rf-$run_tag"
start_client rf-first "$room_frank" rf
expect_connected rf-first
expect_ok rf-first wait user_list 5000
stop_client rf-first
# With the message sync rf would ask the others for the keys at once.
start_unsynced rf "$room_frank" rf
expect_connected rf
expect_ok rf wait room_list 5000
rf_id=$(user_id rc "$room_frank")
fetch_keys rc "$rf_id" >/dev/null
expect_ok rc room-keys "$full_id" forge-forwards on
[[ "$last_result" == *'"forgeForwards":true}' ]] || fail "rc did not switch forged forwards on"
cstart=$(lines rc)
fstart=$(lines rf)
expect_ok rc room-add "$full_id" "$rf_id"
room_log_line rf "$full_id" '"status":"verified","logVersion":5,' "$fstart" >/dev/null
# rc's three forwards to rf, stored before any other copy.
forged_rows=0
for _ in $(seq 1 100); do
	forged_rows=$(run_sql "SELECT count(*) FROM room_key_envelopes WHERE room_id = $full_id
		AND forwarder_user_id = $rc_id AND $rf_id = ANY (recipient_user_ids)")
	[[ "$forged_rows" == 3 ]] && break
	sleep 0.1
done
[[ "$forged_rows" == 3 ]] || fail "expected rc's three forged forwards to rf, got $forged_rows"
forged_ids=$(run_sql "SELECT string_agg(id::text, ',') FROM room_key_envelopes
	WHERE room_id = $full_id AND forwarder_user_id = $rc_id AND $rf_id = ANY (recipient_user_ids)")
expect_ok rc room-keys "$full_id" forge-forwards off
for marker in "$full_bob_one" "$full_alice" "$full_bob_two"; do
	if grep -F -- "$marker" "$work_dir/rf.out" | grep -q '"protection":"encrypted"'; then
		fail "rf opened $marker before it fetched the history"
	fi
done
fstart=$(lines rf)
expect_ok rf history "$full_id"
for marker in "$full_bob_one" "$full_alice" "$full_bob_two"; do
	pattern="^\\{\"event\":\"room_(history|opened)\",.*\"protection\":\"encrypted\","
	pattern+="\"content\":\"$marker\""
	expect_event rf "$pattern" "$fstart" "rf did not read $marker after rejecting the forgeries" \
		>/dev/null
done
rejected_pattern="^\\{\"event\":\"room_key\",.*\"roomID\":$full_id,.*\"outcome\":\"rejected\","
rejected_pattern+=".*\"forwarderID\":$rc_id\\}$"
rejected=$(tail -n "+$((fstart + 1))" "$work_dir/rf.out" | grep -cE -- "$rejected_pattern" || true)
[[ "$rejected" == 3 ]] || fail "expected rf to reject rc's three forwards, got $rejected"
grep -qF "[E2EE] Rejected key envelope" "$work_dir/rf.err" || fail "rf did not log its rejects"
left=$(run_sql "SELECT count(*) FROM room_key_envelopes WHERE id IN ($forged_ids)")
[[ "$left" == 0 ]] || fail "the server kept $left of the forged copies rf rejected"
expect_ok rf room-keys "$full_id"
held=$(grep -o '"unchecked":false' <<<"$last_result" | wc -l)
[[ "$held" == 3 && "$last_result" != *'"unchecked":true'* ]] ||
	fail "expected rf to hold the three chains, checked: $last_result"
stop_client rf

echo "==> [e2ee] managers: a ban removes the only manager; the room keeps talking, nobody adds"
room_gina="e2rg-$run_tag"
start_client rg "$room_gina"
expect_connected rg
expect_ok rg wait room_list 5000
rg_id=$(user_id ra3 "$room_gina")
fetch_keys ra3 "$rg_id" >/dev/null
fetch_keys ra3 "$rc_id" >/dev/null
fetch_keys rc "$ra_id" >/dev/null
fetch_keys rc "$rg_id" >/dev/null
start=$(lines ra3)
expect_ok ra3 room-create "text,admin-invite,encrypted,managers=none" "ban-manager-$run_tag"
created=$(expect_event ra3 \
	"^\\{\"event\":\"room_created\",.*\"name\":\"ban-manager-$run_tag\"" \
	"$start" "ra never got room_created for the manager room")
manager_id=$(field "$created" roomID)
room_log_line ra3 "$manager_id" '"status":"verified","logVersion":1,' "$start" >/dev/null
expect_ok ra3 room-add "$manager_id" "$rg_id"
room_log_line ra3 "$manager_id" '"status":"verified","logVersion":2,' "$start" >/dev/null
cstart=$(lines rc)
expect_ok ra3 room-add "$manager_id" "$rc_id"
room_log_line rc "$manager_id" '"status":"verified","logVersion":3,' "$cstart" >/dev/null
expect_ok ra3 room-manager "$manager_id" "$rg_id" on
room_log_line ra3 "$manager_id" '"status":"verified","logVersion":4,' "$start" >/dev/null
expect_ok ra3 room-manager "$manager_id" "$ra_id" off
only=$(room_log_line rc "$manager_id" '"status":"verified","logVersion":5,' "$cstart")
[[ "$only" == *"\"managers\":[$rg_id],"* ]] || fail "rg is not the room's only manager: $only"

astart=$(lines ra3)
cstart=$(lines rc)
fstart=$(lines rg)
expect_ok ra3 admin-ban "$rg_id" proof ban
expect_event rg '^\{"event":"session_ended",.*"kind":"banned",' "$fstart" \
	"rg did not see session_ended banned" >/dev/null
result=$(expect_event ra3 "^\\{\"event\":\"admin_result\",.*\"action\":\"ban\",\"userID\":$rg_id," \
	"$astart" "ra got no result for rg's ban")
expected="removed from 1 encrypted room; no longer a manager of 1 encrypted room"
expected+=" (1 now with no manager)"
[[ "$result" == *"$expected"* ]] || fail "the ban did not report the manager set it changed: $result"
for client in ra3 rc; do
	if [[ "$client" == ra3 ]]; then
		from=$astart
	else
		from=$cstart
	fi
	demoted=$(room_log_line "$client" "$manager_id" '"status":"verified","logVersion":7,' "$from")
	[[ "$demoted" == *"\"members\":[$ra_id,$rc_id],\"managers\":[],"* &&
		"$demoted" == *"the server removed $room_gina as a manager"* ]] ||
		fail "$client does not see the room left with no manager: $demoted"
done
stop_client rg
no_manager_ra="e2ee-room-marker-no-manager-ra-$run_tag"
no_manager_rc="e2ee-room-marker-no-manager-rc-$run_tag"
cstart=$(lines rc)
expect_ok ra3 send "$manager_id" "$no_manager_ra"
room_message rc "$manager_id" "$no_manager_ra" "$cstart" >/dev/null
astart=$(lines ra3)
expect_ok rc send "$manager_id" "$no_manager_rc"
room_message ra3 "$manager_id" "$no_manager_rc" "$astart" >/dev/null
fetch_keys rc "$re_id" >/dev/null
cstart=$(lines rc)
expect_ok rc room-add "$manager_id" "$re_id"
expect_event rc '^\{"event":"protocol_error",.*"message":"You may not make this change to the member list"' \
	"$cstart" "the server did not refuse rc's add to a room with no manager" >/dev/null
managers=$(run_sql "SELECT count(*) FROM room_log_managers WHERE room_id = $manager_id")
[[ "$managers" == 0 ]] || fail "expected no log manager left in the database, got $managers"

echo "==> [e2ee] repair: ra finds the damaged room, truncates its log, and its members carry on"
start_client rd2 "$room_dan" rd
expect_connected rd2
expect_ok rd2 wait room_list 5000
dstart=$(lines rd2)
expect_ok rd2 room-log-status
expect_event rd2 '^\{"event":"protocol_error",.*"message":"Admin permission required"' "$dstart" \
	"rd, no admin, could check the member logs" >/dev/null
astart=$(lines ra3)
expect_ok ra3 room-log-status
every=$(expect_event ra3 '^\{"event":"room_log_status",.*"roomID":0,' "$astart" \
	"ra got no member log status")
wanted="{\"roomID\":$damaged_id,\"storedVersion\":$forged_version,"
wanted+="\"entryCount\":$forged_version,\"goodVersion\":2,\"failingVersion\":$forged_version,"
wanted+="\"error\":\"Unsigned\",\"damaged\":true}"
[[ "$every" == *"$wanted"* ]] || fail "the status does not report the damaged room: $every"
astart=$(lines ra3)
expect_ok ra3 room-log-truncate "$damaged_id" 1
expect_event ra3 '^\{"event":"protocol_error",.*"message":"The member list can only be truncated' \
	"$astart" "a truncation below the good version was not refused" >/dev/null
[[ $(run_sql "SELECT log_version FROM rooms WHERE id = $damaged_id") == "$forged_version" ]] ||
	fail "a refused truncation changed the room"
astart=$(lines ra3)
expect_ok ra3 room-log-truncate "$damaged_id" 2
expect_event ra3 \
	"^\\{\"event\":\"admin_result\",.*\"action\":\"room-log-truncate\",.*\"roomID\":$damaged_id\\}" \
	"$astart" "ra got no result for the truncation" >/dev/null
repaired=$(run_sql "SELECT log_version || '/' || (SELECT count(*) FROM room_log_entries
	WHERE room_id = $damaged_id) || '/' || (SELECT string_agg(user_id::text, ',' ORDER BY user_id)
	FROM room_members WHERE room_id = $damaged_id) FROM rooms WHERE id = $damaged_id")
expected_members=$(printf '%s\n' "$ra_id" "$rd_id" | sort -n | paste -sd,)
[[ "$repaired" == "2/2/$expected_members" ]] ||
	fail "expected the log at version 2 with ra and rd, got $repaired"
astart=$(lines ra3)
expect_ok ra3 room-log-status "$damaged_id"
expect_event ra3 "^\\{\"event\":\"room_log_status\",.*\"roomID\":$damaged_id,.*\"damaged\":false\\}\\]\\}" \
	"$astart" "the repaired log is still reported damaged" >/dev/null

# The SQL helper on the server's database: a second room damaged the same way, with carol
# added to room_members behind the server's back; the helper's truncation leaves what the
# server's replay finds.
start=$(lines ra3)
expect_ok ra3 room-create "text,admin-invite,encrypted,managers=none" "repair-sql-$run_tag"
created=$(expect_event ra3 \
	"^\\{\"event\":\"room_created\",.*\"name\":\"repair-sql-$run_tag\"" \
	"$start" "ra never got room_created for the helper's room")
helper_id=$(field "$created" roomID)
room_log_line ra3 "$helper_id" '"status":"verified","logVersion":1,' "$start" >/dev/null
expect_ok ra3 room-add "$helper_id" "$rd_id"
room_log_line ra3 "$helper_id" '"status":"verified","logVersion":2,' "$start" >/dev/null
expect_ok ra3 room-log-entry "$helper_id" add "$rc_id" unsigned
forged_hex=$(field "$last_result" entry)
run_sql "INSERT INTO room_log_entries (room_id, version, entry)
	VALUES ($helper_id, 3, decode('$forged_hex', 'hex'));
	UPDATE rooms SET log_version = 3 WHERE id = $helper_id;
	INSERT INTO room_members (room_id, user_id) VALUES ($helper_id, $rc_id);" >/dev/null
PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -v ON_ERROR_STOP=1 \
	-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
	-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
	-v room_id="$helper_id" -v to_version=2 -f deploy/sql/truncate-room-log.sql >/dev/null ||
	fail "deploy/sql/truncate-room-log.sql did not truncate room $helper_id"
helped=$(run_sql "SELECT log_version || '/' || (SELECT string_agg(user_id::text, ','
	ORDER BY user_id) FROM room_members WHERE room_id = $helper_id) FROM rooms
	WHERE id = $helper_id")
[[ "$helped" == "2/$expected_members" ]] ||
	fail "expected the helper to leave version 2 with ra and rd, got $helped"
astart=$(lines ra3)
expect_ok ra3 room-log-status "$helper_id"
expect_event ra3 "^\\{\"event\":\"room_log_status\",.*\"roomID\":$helper_id,.*\"damaged\":false\\}\\]\\}" \
	"$astart" "the server still finds the helper's room damaged" >/dev/null

# Both clients refused the damaged log in this run (a refusal is final until a restart); after
# one they replay the truncated log against the head they stored, which never went past 2,
# and carry on: ra adds rc with a signed entry and sends, and rd opens it.
stop_client rd2
stop_client ra3
start_client ra4 "$room_alice" ra
expect_connected ra4
expect_ok ra4 wait room_list 5000
room_log_line ra4 "$damaged_id" '"status":"verified","logVersion":2,' 0 >/dev/null
start_client rd3 "$room_dan" rd
expect_connected rd3
expect_ok rd3 wait room_list 5000
room_log_line rd3 "$damaged_id" '"status":"verified","logVersion":2,' 0 >/dev/null
dstart=$(lines rd3)
fetch_keys ra4 "$rc_id" >/dev/null
astart=$(lines ra4)
expect_ok ra4 room-add "$damaged_id" "$rc_id"
room_log_line ra4 "$damaged_id" '"status":"verified","logVersion":3,' "$astart" >/dev/null
room_log_line rd3 "$damaged_id" '"status":"verified","logVersion":3,' "$dstart" >/dev/null
after_repair="e2ee-room-marker-after-repair-$run_tag"
dstart=$(lines rd3)
expect_ok ra4 send "$damaged_id" "$after_repair"
room_message rd3 "$damaged_id" "$after_repair" "$dstart" >/dev/null
stop_client rd3
stop_client ra4

for client in re rc; do
	stop_client "$client"
done

echo "==> [e2ee] pq: no version 2 bundle, no wrap; the key once the account publishes"
# Protocol 40 (#247, PQ1): ph's bundle loses its ML-KEM key behind the server's back while ph is
# offline (as an account whose client has not published version 2 yet): ra's chain goes out
# with no wrap for ph, never an X25519-only one. ph signs in again, publishes version 2, asks
# for the chain and opens the message. Every stored envelope of the room is version 3.
room_pq="e2ph-$run_tag"
start_client ra5 "$room_alice" ra
expect_connected ra5
expect_ok ra5 wait room_list 5000
start_client ph "$room_pq"
expect_connected ph
expect_ok ph wait room_list 5000
ph_id=$(user_id ra5 "$room_pq")
fetch_keys ra5 "$ph_id" >/dev/null
start=$(lines ra5)
expect_ok ra5 room-create "text,admin-invite,encrypted,managers=none" "pq-$run_tag"
created=$(expect_event ra5 "^\\{\"event\":\"room_created\",.*\"name\":\"pq-$run_tag\"" \
	"$start" "ra never got room_created for the pq room")
pq_id=$(field "$created" roomID)
room_log_line ra5 "$pq_id" '"status":"verified","logVersion":1,' "$start" >/dev/null
hstart=$(lines ph)
expect_ok ra5 room-add "$pq_id" "$ph_id"
room_log_line ph "$pq_id" '"status":"verified","logVersion":2,' "$hstart" >/dev/null
stop_client ph
run_sql "UPDATE user_encryption_keys SET kem_algorithm = NULL, kem_public_key = NULL,
	bundle_version = 2
	WHERE user_id = $ph_id" >/dev/null
v1=$(fetch_keys ra5 "$ph_id")
[[ $(field "$v1" canEncrypt) == false ]] ||
	fail "ra can still encrypt to an account whose bundle has no ML-KEM key: $v1"
before_pq="e2ee-room-marker-before-pq-$run_tag"
astart=$(lines ra5)
expect_ok ra5 send "$pq_id" "$before_pq"
room_message ra5 "$pq_id" "$before_pq" "$astart" >/dev/null
wraps=$(run_sql "SELECT count(*) FILTER (WHERE w.user_id = $ra_id) || '/' ||
	count(*) FILTER (WHERE w.user_id = $ph_id)
	FROM room_key_envelopes e JOIN room_key_envelope_wraps w ON w.envelope_id = e.id
	WHERE e.room_id = $pq_id")
[[ "$wraps" == "1/0" ]] || fail "expected ra's chain with ra's wrap only, got $wraps"
start_client ph2 "$room_pq" ph
expect_connected ph2
expect_ok ph2 wait room_list 5000
upgraded=$(fetch_keys ra5 "$ph_id")
[[ $(field "$upgraded" canEncrypt) == true ]] ||
	fail "ra did not take ph's version 2 bundle: $upgraded"
hstart=$(lines ph2)
expect_ok ph2 history "$pq_id"
pattern="^\\{\"event\":\"room_(history|opened)\",.*\"protection\":\"encrypted\","
pattern+="\"content\":\"$before_pq\""
expect_event ph2 "$pattern" "$hstart" "ph never opened the message sent before it published" \
	>/dev/null
versions=$(run_sql "SELECT count(*) FILTER (WHERE get_byte(envelope, 0) = 3) || '/' || count(*)
	FROM room_key_envelopes WHERE room_id = $pq_id")
[[ "${versions%%/*}" == "${versions##*/}" && "${versions##*/}" -ge 2 ]] ||
	fail "expected every envelope of the pq room to be version 3 (two or more), got $versions"
ph_wraps=$(run_sql "SELECT count(*) FROM room_key_envelope_wraps w
	JOIN room_key_envelopes e ON e.id = w.envelope_id
	WHERE e.room_id = $pq_id AND w.user_id = $ph_id")
[[ "$ph_wraps" -ge 1 ]] || fail "ph never got a wrap of ra's chain"

echo "==> [e2ee] old: delete-v1-history.sql leaves tombstones of what version 1 envelopes hold"
# run_v1_helper ARGS...: deploy/sql/delete-v1-history.sql; its notices go to stdout.
run_v1_helper() {
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" \
		"$@" -f deploy/sql/delete-v1-history.sql 2>&1 ||
		fail "deploy/sql/delete-v1-history.sql failed"
}
old_dm="e2ee-room-marker-old-dm-$run_tag"
new_dm="e2ee-room-marker-new-dm-$run_tag"
new_room="e2ee-room-marker-new-room-$run_tag"
fetch_keys ph2 "$ra_id" >/dev/null
hstart=$(lines ph2)
expect_ok ra5 dm "$ph_id" "$old_dm"
old_line=$(expect_event ph2 "$(encrypted_pattern "$old_dm")" "$hstart" "ph did not open ra's DM")
old_dm_id=$(field "$old_line" id)
astart=$(lines ra5)
expect_ok ph2 dm "$ra_id" "$new_dm"
expect_event ra5 "$(encrypted_pattern "$new_dm")" "$astart" "ra did not open ph's DM" >/dev/null
expect_ok ph2 send "$pq_id" "$new_room"
room_message ra5 "$pq_id" "$new_room" "$astart" >/dev/null
old_room_id=$(run_sql "SELECT id FROM chat_messages WHERE room_id = $pq_id
	AND sender_user_id = $ra_id AND deleted_at IS NULL")
old_envelopes=$(run_sql "UPDATE direct_messages SET envelope = set_byte(envelope, 0, 1)
	WHERE id = $old_dm_id;
	WITH old AS (UPDATE room_key_envelopes SET envelope = set_byte(envelope, 0, 1)
		WHERE room_id = $pq_id AND sender_user_id = $ra_id RETURNING 1)
	SELECT count(*) FROM old")
found="1 direct messages, 0 direct message edits, $old_envelopes room key envelopes, "
found+="1 sealed room messages, 0 room message edits, 0 files"
dry_run=$(run_v1_helper)
[[ "$dry_run" == *"would delete: $found"* && "$dry_run" == *"nothing changed"* ]] ||
	fail "the dry run did not count the old history ($found): $dry_run"
kept=$(run_sql "SELECT (SELECT count(*) FROM room_key_envelopes
	WHERE get_byte(envelope, 0) = 1) || '/' || (SELECT count(*) FROM direct_messages
	WHERE id = $old_dm_id AND envelope IS NOT NULL)")
[[ "$kept" == "$old_envelopes/1" ]] || fail "the dry run changed something: $kept"
deleted=$(run_v1_helper -v confirm=1)
echo "$deleted" | grep -oE '(before|deleting|after): .*' | sed 's/^/    /'
[[ "$deleted" == *"deleting: $found"* && "$deleted" == *"after: direct messages 0 version 1"* ]] ||
	fail "the helper did not delete the old history: $deleted"
removed='"deleted":true,"removedByServer":true,[^}]*"content":""\}'
for client in ra5 ph2; do
	peer=$ph_id
	[[ "$client" == ph2 ]] && peer=$ra_id
	start=$(lines "$client")
	expect_ok "$client" dm-history "$peer"
	page=$(expect_event "$client" "^\\{\"event\":\"direct_history\",.*\"peerUserID\":$peer," \
		"$start" "$client got no direct history")
	[[ "$page" =~ \{\"id\":$old_dm_id,[^}]*$removed && "$page" == *"\"content\":\"$new_dm\""* &&
		"$page" != *"$old_dm"* ]] ||
		fail "$client does not show ra's DM removed and ph's as it was: $page"
	start=$(lines "$client")
	expect_ok "$client" history "$pq_id"
	page=$(expect_event "$client" "^\\{\"event\":\"room_history\",.*\"roomID\":$pq_id," "$start" \
		"$client got no room history")
	[[ "$page" =~ \{\"id\":$old_room_id,[^}]*$removed &&
		"$page" == *"\"content\":\"$new_room\""* && "$page" != *"$before_pq"* ]] ||
		fail "$client does not show ra's room message removed and ph's as it was: $page"
done
stop_client ph2
stop_client ra5

echo "==> [e2ee] digests: sign-in compares digests and fetches bundles only when it must"
digests_line() {
	expect_event "$1" '^\{"event":"user_key_digests",' 0 "client $1 got no user_key_digests"
}
digest_alice="e2ka-$run_tag"
start_client ka "$digest_alice"
expect_connected ka
make_admin "$digest_alice"
for name in kb kc kd ke kf; do
	start_client "$name" "e2$name-$run_tag"
	expect_connected "$name"
	expect_ok "$name" wait room_list 5000
done
reconnect_client ka
expect_ok ka wait room_list 5000
kb_id=$(user_id ka "e2kb-$run_tag")
kc_id=$(user_id ka "e2kc-$run_tag")
kd_id=$(user_id ka "e2kd-$run_tag")
ke_id=$(user_id ka "e2ke-$run_tag")
kf_id=$(user_id ka "e2kf-$run_tag")
for user in "$kb_id" "$kc_id" "$ke_id"; do
	fetch_keys ka "$user" >/dev/null
done
start=$(lines ka)
expect_ok ka room-create "text,admin-invite,encrypted,managers=none" "digests-$run_tag"
created=$(expect_event ka "^\\{\"event\":\"room_created\",.*\"name\":\"digests-$run_tag\"" \
	"$start" "ka never got room_created for the digests room")
digests_id=$(field "$created" roomID)
room_log_line ka "$digests_id" '"status":"verified","logVersion":1,' "$start" >/dev/null
bstart=$(lines kb)
expect_ok ka room-add "$digests_id" "$kb_id"
room_log_line kb "$digests_id" '"status":"verified","logVersion":2,' "$bstart" >/dev/null
stop_client ka

start_client ka2 "$digest_alice" ka
expect_connected ka2
line=$(digests_line ka2)
digest_has "$line" matched "$kb_id" "$kc_id" "$ke_id" && [[ $(digest_ids "$line" fetching) == "" &&
	$(digest_ids "$line" missing) == "" && $(digest_ids "$line" outdated) == "" ]] ||
	fail "expected the three pins to match without a fetch: $line"
room_log_line ka2 "$digests_id" '"status":"verified","logVersion":2,' 0 >/dev/null
if grep -q '^{"event":"user_keys",' "$work_dir/ka2.out"; then
	fail "ka fetched a bundle at sign-in although every digest matched"
fi
after_digests="e2ee-room-marker-digests-$run_tag"
start=$(lines ka2)
bstart=$(lines kb)
expect_ok ka2 send "$digests_id" "$after_digests"
loaded=$(expect_event ka2 "^\\{\"event\":\"user_keys\",.*\"userID\":$kb_id," "$start" \
	"ka never fetched kb's bundle for the room key")
[[ $(field "$loaded" kemKeyLoaded) == true && $(field "$loaded" canEncrypt) == true ]] ||
	fail "ka did not load kb's ML-KEM key: $loaded"
room_message kb "$digests_id" "$after_digests" "$bstart" >/dev/null
[[ $(grep -c '^{"event":"user_keys",' "$work_dir/ka2.out") == 1 ]] ||
	fail "ka fetched more than kb's bundle for a room with kb alone"
wraps=$(run_sql "SELECT count(*) FROM room_key_envelopes e
	JOIN room_key_envelope_wraps w ON w.envelope_id = e.id
	WHERE e.room_id = $digests_id AND w.user_id = $kb_id")
[[ "$wraps" == 1 ]] || fail "expected one wrap for kb in ka's chain, got $wraps"
stop_client ka2

for name in kc kd ke kf; do
	stop_client "$name"
done
run_sql "BEGIN;
$(hand_out_as $kd_id $kc_id)
DELETE FROM user_device_lists WHERE user_id IN ($ke_id, $kf_id);
UPDATE user_devices SET added_at = 0 WHERE user_id IN ($ke_id, $kf_id);
UPDATE user_encryption_keys SET kem_algorithm = NULL, kem_public_key = NULL,
	bundle_version = 2, device_lists = ''
	WHERE user_id IN ($ke_id, $kf_id);
COMMIT;" >/dev/null
start_client ka3 "$digest_alice" ka
expect_connected ka3
line=$(digests_line ka3)
digest_has "$line" matched "$kb_id" && [[ $(digest_ids "$line" fetching) == "$kc_id" &&
	$(digest_ids "$line" outdated) == "$ke_id" ]] ||
	fail "expected kb to match, kc fetched and ke outdated: $line"
changed=$(expect_event ka3 "^\\{\"event\":\"user_keys\",.*\"userID\":$kc_id," 0 \
	"ka never fetched kc's changed bundle at sign-in")
[[ $(field "$changed" keyState) == key_changed && $(field "$changed" canEncrypt) == false ]] ||
	fail "ka did not notice kc's key change at sign-in: $changed"
withheld=$(fetch_keys ka3 "$ke_id")
[[ $(field "$withheld" keyState) == not_provided && $(field "$withheld" canEncrypt) == false ]] ||
	fail "ka took a withheld key for an account that has not updated: $withheld"
old=$(fetch_keys ka3 "$kf_id")
[[ $(field "$old" keyState) == outdated && $(field "$old" canEncrypt) == false &&
	$(field "$old" hasPin) == false && $(field "$old" message) == \
	"e2kf-$run_tag needs to update HayChat before you can send encrypted messages" ]] ||
	fail "ka did not see that kf has not updated: $old"
for user in "$kc_id" "$ke_id" "$kf_id"; do
	refused=$(client_command ka3 dm "$user" "never sent $run_tag") || fail "no answer to dm"
	[[ "$refused" == '{"ok":false,'* ]] || fail "ka's dm to user $user was not refused: $refused"
done
start=$(lines ka3)
start_client kf2 "e2kf-$run_tag" kf
expect_connected kf2
updated=$(expect_event ka3 "^\\{\"event\":\"user_keys\",.*\"userID\":$kf_id," "$start" \
	"ka never heard that kf published a version 2 bundle")
[[ $(field "$updated" keyState) == unknown ]] || fail "ka still blocks kf: $updated"
updated=$(fetch_keys ka3 "$kf_id")
[[ $(field "$updated" canEncrypt) == true ]] || fail "ka cannot encrypt to kf yet: $updated"
for name in ka3 kb kf2; do
	stop_client "$name"
done

echo "==> [e2ee] retry: what waits for a key goes out by itself once the server answers again"
# The pauses after refusals are 2, 5 and 15 seconds and up to half as much again.
retry_timeout_secs=30
retry_dm="e2ee-dm-marker-retry-$run_tag"
retry_room="e2ee-room-marker-retry-$run_tag"
# without_table TABLE CLIENT COMMAND...: runs the command with TABLE renamed, waits until the
# server refused a request of the client's, and gives TABLE back.
without_table() {
	local table=$1 client=$2 start
	shift 2
	start=$(lines "$client")
	run_sql "ALTER TABLE $table RENAME TO ${table}_away" >/dev/null
	expect_ok "$client" "$@"
	expect_event "$client" '^\{"event":"protocol_error",' "$start" \
		"client $client got no refusal while $table was away" >/dev/null
	run_sql "ALTER TABLE ${table}_away RENAME TO $table" >/dev/null
}
# expect_once CLIENT TEXT: exactly one direct_message or room message event carries TEXT.
expect_once() {
	local count
	count=$(grep -E '^\{"event":"(direct_message|room_chat)",' "$work_dir/$1.out" |
		grep -cF -- "\"content\":\"$2\"" || true)
	[[ "$count" == 1 ]] || fail "client $1 got \"$2\" $count times"
}
start_client qa "e2qa-$run_tag"
expect_connected qa
make_admin "e2qa-$run_tag"
for name in qb qc; do
	start_client "$name" "e2$name-$run_tag"
	expect_connected "$name"
	expect_ok "$name" wait room_list 5000
done
reconnect_client qa
expect_ok qa wait room_list 5000
qa_id=$(user_id qb "e2qa-$run_tag")
qb_id=$(user_id qa "e2qb-$run_tag")
qc_id=$(user_id qa "e2qc-$run_tag")

start=$(lines qa)
without_table user_encryption_keys qa dm "$qb_id" "$retry_dm one"
[[ "$last_result" == *'"queued":true'* ]] || fail "qa's dm did not wait: $last_result"
command_timeout_secs=$retry_timeout_secs
expect_event qa "^\\{\"event\":\"direct_queue\",.*\"peerUserID\":$qb_id,\"state\":\"sent\",\"count\":1" \
	"$start" "qa's message never went out after the refused fetch" >/dev/null
expect_event qb "$(encrypted_pattern "$retry_dm one")" 0 "qb did not open qa's message" >/dev/null
command_timeout_secs=10
expect_ok qa dm "$qb_id" "$retry_dm two"
expect_event qb "$(encrypted_pattern "$retry_dm two")" 0 "qb did not open the next one" >/dev/null
expect_once qb "$retry_dm one"
rows=$(run_sql "SELECT count(*), count(envelope) FROM direct_messages
	WHERE sender_user_id = $qa_id AND recipient_user_id = $qb_id")
[[ "$rows" == "2|2" ]] || fail "expected two encrypted messages stored for qb, got $rows"

start=$(lines qa)
expect_ok qa room-create "text,admin-invite,encrypted,managers=none" "retry-$run_tag"
created=$(expect_event qa "^\\{\"event\":\"room_created\",.*\"name\":\"retry-$run_tag\"" \
	"$start" "qa never got room_created for the retry room")
retry_id=$(field "$created" roomID)
room_log_line qa "$retry_id" '"status":"verified","logVersion":1,' "$start" >/dev/null
expect_ok qa room-add "$retry_id" "$qb_id"
room_log_line qa "$retry_id" '"status":"verified","logVersion":2,' "$start" >/dev/null
without_table user_encryption_keys qa room-add "$retry_id" "$qc_id"
command_timeout_secs=$retry_timeout_secs
room_log_line qa "$retry_id" '"status":"verified","logVersion":3,' "$start" >/dev/null
room_log_line qc "$retry_id" '"status":"verified","logVersion":3,' 0 >/dev/null

start=$(lines qa)
without_table room_key_envelopes qa send "$retry_id" "$retry_room one"
[[ "$last_result" == *'"encrypted":true,"queued":true}' ]] ||
	fail "qa's room message did not wait for its chain: $last_result"
expect_event qa "^\\{\"event\":\"room_queue\",.*\"roomID\":$retry_id,\"state\":\"sent\",\"count\":1" \
	"$start" "qa's room message never went out after the refused distribution" >/dev/null
expect_ok qa send "$retry_id" "$retry_room two"
for name in qb qc; do
	room_message "$name" "$retry_id" "$retry_room one" 0 >/dev/null
	room_message "$name" "$retry_id" "$retry_room two" 0 >/dev/null
	expect_once "$name" "$retry_room one"
done
command_timeout_secs=10
rows=$(run_sql "SELECT count(*), count(sealed), count(DISTINCT chain_id),
	string_agg(chain_index::text, ',' ORDER BY id) FROM chat_messages WHERE room_id = $retry_id")
[[ "$rows" == "2|2|1|0,1" ]] ||
	fail "expected two sealed messages at indexes 0 and 1 of one chain, got $rows"
for name in qa qb qc; do
	stop_client "$name"
done

echo "==> [e2ee] renewed: seals to a contact's old key are refused and go out again to the new one"
# forget_encryption_key PROFILE: takes the encryption keys out of a stopped client's config.json, so
# its next start makes new ones, signed by the same identity key.
forget_encryption_key() {
	local file="$work_dir/profile-$1/haychat/config.json" old
	old=$(config_value "$1" encryption_public_key)
	sed -i -E 's/"encryption_[a-z_]+": ?("[^"]*"|[0-9]+),?//g' "$file"
	! grep -q '"encryption_' "$file" || fail "profile $1 still has an encryption key"
	# A newer key needs a newer second: the server and every pin refuse one that is not.
	sleep 1.1
	forgotten_key=$old
}
# expect_renewed CLIENT USER_ID KEY START: CLIENT pins KEY as the account's newer encryption key.
expect_renewed() {
	local line
	line=$(expect_event "$1" \
		"^\\{\"event\":\"user_keys\",.*\"userID\":$2,.*\"encryptionPublicKey\":\"$3\"" "$4" \
		"client $1 never fetched user $2's new key")
	[[ $(field "$line" canEncrypt) == true ]] || fail "client $1 cannot use the new key: $line"
}
renewed_dm="e2ee-dm-marker-renewed-$run_tag"
renewed_room="e2ee-room-marker-renewed-$run_tag"
start_client nb "e2nb-$run_tag"
expect_connected nb
expect_ok nb wait room_list 5000
nb_id=$(user_id nb "e2nb-$run_tag")
stop_client nb
run_sql "CREATE TABLE e2ee_old_key AS SELECT * FROM user_encryption_keys
	WHERE user_id = $nb_id" >/dev/null
forget_encryption_key nb
start_client nb2 "e2nb-$run_tag" nb
expect_connected nb2
expect_ok nb2 wait room_list 5000
nb_key=$(config_value nb encryption_public_key)
[[ "$nb_key" =~ ^[0-9a-f]{64}$ && "$nb_key" != "$forgotten_key" ]] ||
	fail "nb did not make a new encryption key"
# put_key TABLE: nb's stored bundle becomes the one kept in TABLE, without the server knowing.
put_key() {
	run_sql "UPDATE user_encryption_keys k SET encryption_public_key = s.encryption_public_key,
		created_at_unix = s.created_at_unix, signature = s.signature,
		kem_algorithm = s.kem_algorithm, kem_public_key = s.kem_public_key FROM $1 s
		WHERE k.user_id = s.user_id" >/dev/null
}
# The others sign in while the server still hands out nb's old key.
run_sql "CREATE TABLE e2ee_new_key AS SELECT * FROM user_encryption_keys
	WHERE user_id = $nb_id" >/dev/null
put_key e2ee_old_key
start_client nx "e2nx-$run_tag"
expect_connected nx
make_admin "e2nx-$run_tag"
for name in na nc; do
	start_client "$name" "e2$name-$run_tag"
	expect_connected "$name"
	expect_ok "$name" wait room_list 5000
done
reconnect_client nx
expect_ok nx wait room_list 5000
na_id=$(user_id nx "e2na-$run_tag")
nc_id=$(user_id nx "e2nc-$run_tag")
for name in na nc nx; do
	line=$(fetch_keys "$name" "$nb_id")
	[[ $(field "$line" encryptionPublicKey) == "$forgotten_key" ]] ||
		fail "$name did not pin nb's old key: $line"
done
start=$(lines nx)
expect_ok nx room-create "text,admin-invite,encrypted,managers=none" "renewed-$run_tag"
created=$(expect_event nx "^\\{\"event\":\"room_created\",.*\"name\":\"renewed-$run_tag\"" \
	"$start" "nx never got room_created for the renewed room")
renewed_id=$(field "$created" roomID)
room_log_line nx "$renewed_id" '"status":"verified","logVersion":1,' "$start" >/dev/null
expect_ok nx room-add "$renewed_id" "$nb_id"
room_log_line nx "$renewed_id" '"status":"verified","logVersion":2,' "$start" >/dev/null
expect_ok nx room-add "$renewed_id" "$nc_id"
room_log_line nx "$renewed_id" '"status":"verified","logVersion":3,' "$start" >/dev/null
for name in nb2 nc; do
	room_log_line "$name" "$renewed_id" '"status":"verified","logVersion":3,' 0 >/dev/null
done
# Sealed to the old key while the server still has it: nb is told why it cannot read it.
bstart=$(lines nb2)
start=$(lines na)
expect_ok na dm "$nb_id" "$renewed_dm before"
sent=$(expect_event na "$(encrypted_pattern "$renewed_dm before")" "$start" \
	"na did not see its own message")
[[ "$sent" =~ \"id\":([0-9]+), ]] || fail "no message ID in $sent"
before_id=${BASH_REMATCH[1]}
unread=$(expect_event nb2 "^\\{\"event\":\"direct_message\",.*\"id\":$before_id," "$bstart" \
	"nb never got the message sealed to its old key")
[[ "$unread" == *'"decryptError":"UnknownWrapKey",'* &&
	"$unread" != *"$renewed_dm"* ]] || fail "nb did not see why it cannot read it: $unread"

# From now on the server has nb's new key, and nobody heard of it. na's edit, nc's message and
# nx's room key are refused by name, and each goes out again by itself.
put_key e2ee_new_key
bstart=$(lines nb2)
declare -A renewed_start=()
for name in na nc nx; do
	renewed_start[$name]=$(lines "$name")
done
expect_ok na dm-edit "$nb_id" "$before_id" "$renewed_dm edited"
expect_ok nc dm "$nb_id" "$renewed_dm refused"
expect_ok nx send "$renewed_id" "$renewed_room refused"
for name in na nc nx; do
	refused=$(expect_event "$name" '^\{"event":"seal_refused",' "${renewed_start[$name]}" \
		"the server never refused $name's seal")
	[[ "$refused" == *"\"userIDs\":[$nb_id]}" ]] ||
		fail "$name's refusal does not name nb: $refused"
	if [[ "$name" == nx ]]; then
		[[ "$refused" == *"\"roomID\":$renewed_id,\"epoch\":3,"* ]] ||
			fail "nx's refusal does not name its chain: $refused"
	else
		[[ $(field "$refused" clientMessageID) =~ ^[0-9a-f]{32}$ ]] ||
			fail "$name's refusal names no message: $refused"
	fi
	expect_renewed "$name" "$nb_id" "$nb_key" "${renewed_start[$name]}"
done
# nb shows no edit of a message it could not read, so what it got is checked in the database.
edited="^\\{\"event\":\"message_edited\",.*\"messageID\":$before_id,"
expect_event na "$edited.*\"editStatus\":\"verified\",.*\"content\":\"$renewed_dm edited\"" \
	"${renewed_start[na]}" "na's edit was never stored" >/dev/null
expect_event nb2 "$edited" "$bstart" \
	"nb never heard of na's edit" >/dev/null
expect_event nb2 "$(encrypted_pattern "$renewed_dm refused")" "$bstart" \
	"nb did not open nc's message" >/dev/null
for name in nb2 nc; do
	room_message "$name" "$renewed_id" "$renewed_room refused" 0 >/dev/null
done
expect_once nb2 "$renewed_dm refused"
for name in na nc nx; do
	[[ $(grep -c '^{"event":"seal_refused",' "$work_dir/$name.out") == 1 ]] ||
		fail "$name was refused more than once"
done
rows=$(run_sql "SELECT (SELECT count(*) FROM direct_messages WHERE recipient_user_id = $nb_id),
	(SELECT count(*) FROM direct_message_edits WHERE message_id = $before_id),
	(SELECT count(*) FROM room_key_envelopes WHERE room_id = $renewed_id),
	(SELECT count(*) FROM chat_messages WHERE room_id = $renewed_id)")
[[ "$rows" == "2|1|1|1" ]] || fail "a refused seal left something behind: $rows"
versions=$(run_sql "SELECT string_agg(DISTINCT get_byte(envelope, 0)::text, ',') FROM (
	SELECT envelope FROM direct_messages WHERE recipient_user_id = $nb_id
	UNION ALL SELECT envelope FROM direct_message_edits WHERE message_id = $before_id
	UNION ALL SELECT envelope FROM room_key_envelopes WHERE room_id = $renewed_id) e")
[[ "$versions" == 3 ]] || fail "expected version 3 envelopes, got $versions"
named=$(run_sql "SELECT (SELECT count(*) FROM direct_message_edit_wraps w
		JOIN direct_message_edits e ON e.id = w.edit_id
		WHERE e.message_id = $before_id AND substring(w.wrap FROM 9 FOR 8) = k.key_id),
	(SELECT count(*) FROM direct_message_wraps w JOIN direct_messages m ON m.id = w.message_id
		WHERE m.recipient_user_id = k.user_id AND substring(w.wrap FROM 9 FOR 8) = k.key_id),
	(SELECT count(*) FROM room_key_envelope_wraps w JOIN room_key_envelopes e
		ON e.id = w.envelope_id WHERE e.room_id = $renewed_id AND w.user_id = k.user_id
		AND w.key_id = k.key_id)
	FROM user_encryption_keys k WHERE k.user_id = $nb_id")
[[ "$named" == "1|1|1" ]] ||
	fail "expected the edit, one message and the room key to name nb's new key, got $named"
run_sql "DROP TABLE e2ee_old_key, e2ee_new_key" >/dev/null

# na starts again, so it needs nb's bundle before it can seal, and the server cannot give it. In
# the pause after the second refusal (at least 5 seconds) an admin kicks na: offline, with a
# message in the queue. nb makes another key meanwhile.
stop_client na
start_client na2 "e2na-$run_tag" na
expect_connected na2
expect_ok na2 wait room_list 5000
digests_line na2 >/dev/null
start=$(lines na2)
run_sql "ALTER TABLE user_encryption_keys RENAME TO user_encryption_keys_away" >/dev/null
expect_ok na2 dm "$nb_id" "$renewed_dm offline"
[[ "$last_result" == *'"queued":true'* ]] || fail "na's dm did not wait: $last_result"
for _ in 1 2; do
	expect_event na2 '^\{"event":"protocol_error",' "$start" \
		"na got no refusal while the bundles were away" >/dev/null
	refusal=$(tail -n "+$((start + 1))" "$work_dir/na2.out" |
		grep -n -m1 '^{"event":"protocol_error",' | cut -d: -f1)
	start=$((start + refusal))
done
run_sql "ALTER TABLE user_encryption_keys_away RENAME TO user_encryption_keys" >/dev/null
expect_ok nx admin-kick "$na_id"
expect_event na2 '^\{"event":"session_ended",.*"kind":"kicked",' "$start" \
	"na was not kicked" >/dev/null
if grep -qF -- "$renewed_dm offline" "$work_dir/nb2.out"; then
	fail "na's message went out before the kick"
fi
stop_client nb2
forget_encryption_key nb
start_client nb3 "e2nb-$run_tag" nb
expect_connected nb3
expect_ok nb3 wait room_list 5000
nb_key=$(config_value nb encryption_public_key)
[[ "$nb_key" != "$forgotten_key" ]] || fail "nb did not make another encryption key"
start=$(lines na2)
reconnect_client na2
expect_renewed na2 "$nb_id" "$nb_key" "$start"
expect_event na2 \
	"^\\{\"event\":\"direct_queue\",.*\"peerUserID\":$nb_id,\"state\":\"sent\",\"count\":1" \
	"$start" "na's queued message never went out" >/dev/null
expect_event nb3 "$(encrypted_pattern "$renewed_dm offline")" 0 "nb did not open it" >/dev/null
expect_once nb3 "$renewed_dm offline"
if tail -n "+$((start + 1))" "$work_dir/na2.out" | grep -q '^{"event":"seal_refused",'; then
	fail "na sealed its queued message to nb's old key first"
fi
for name in na2 nb3 nc nx; do
	stop_client "$name"
done

echo "==> [e2ee] secrets: no client printed its encryption private key or a plaintext log"
for marker in "$marker_one" "$marker_two" "e2ee-room-marker" "e2ee-dm-marker"; do
	if grep -rqF -- "$marker" "$work_dir"/*.err; then
		fail "a client logged the text of an encrypted message"
	fi
done
for profile in a b m c d ra rb rc rf rg ph ka kb kf qa qb qc na nb nc nx; do
	secret=$(config_value "$profile" encryption_private_key)
	[[ ${#secret} -eq 64 ]] || fail "profile $profile has no encryption private key"
	if grep -rqF -- "$secret" "$work_dir"/*.out "$work_dir"/*.err; then
		fail "profile $profile's encryption private key was printed"
	fi
done

stop_client a
echo "==> [e2ee] PASS"
