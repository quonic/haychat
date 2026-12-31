#!/usr/bin/env bash
set -euo pipefail

# Live proof of the key backup (#84, docs/user-guide.md "Backing up your keys") with headless
# clients (docs/testing-harness.md, "Key Backups") against a running server:
#
#   1. account:  alice (an admin) sets her account's passphrase. She and bob pin and verify each
#                other, exchange encrypted direct messages both ways, and send in an encrypted room
#                alice creates.
#   2. export:   alice writes a backup. A short passphrase, one that is not her account's and a path
#                inside the profile are refused and leave no file; the file is mode 600 and holds
#                none of her keys, her name or the server's address in the clear.
#   3. moved on: after the export alice adds carol to the room, so the member log the backup
#                knows is older than the server's, and it has no pin for carol. Then alice's client
#                quits for good, and carol's for now.
#   4. import:   a new, empty profile (--offline) refuses the backup with a wrong passphrase and
#                stays as it was, then takes it. It signs in as the same account, as a device of its
#                own (#86): with new keys, the file's encryption key only for opening, and the
#                server's key pinned before the first connection. The account's key is there only
#                behind the passphrase.
#   5. first:    (protocol 43, #259) a backup has only the digest of bob's ML-KEM key. It matches
#                at sign-in and bob's bundle is not fetched, until the first thing the restored
#                client seals, a room message, which bob opens.
#   6. trust:    bob is still verified, the room's log verifies at the newer version, and the old
#                direct messages and room messages open.
#   7. contact:  bob's client, which ran the whole time, saw no key change: alice is still
#                verified, with one device more, and messages open both ways. Carol was away: the
#                digest covers alice's devices, so the restore costs carol one fetch, and carol
#                opens the room message. At carol's next sign-in the digest matches, and carol's
#                first direct message reaches alice.
#   8. restart:  the restored profile starts again, every digest matches, and its first direct
#                message goes out.
#   9. old:      the restored profile loses its encryption key and makes a new one, which bob takes
#                without a word (protocol 50): "verified" belongs to the account's key. The backup is
#                refused there, since the computer is one of the account's, and its messages are all
#                there already. A third profile takes the same old file and is one device more: the
#                file knows nothing of the second, and removes nothing. Then it removes the second.
#                That one takes the old file too and is back, as a new device: the file does not undo
#                the removal, and what the profile learned since the backup stays, carol whom it
#                verified (#367) and its messages (#85). Bob and carol have alice verified and with
#                the same three devices in the end, and everybody reads everybody.
#  10. secrets:  no client printed or logged a passphrase or a private key, no plaintext is left
#                next to the profiles, and alice's account key is in none of hers.
#
# dev/live-proof.sh --key-backup (and --all) runs it against its throwaway server. It needs
# bash, coreutils and psql (through the HAYCHAT_DATABASE_* variables, for make_admin).
#
# Usage: dev/key-backup-proof.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=10
smoke_label="key-backup"

work_dir=$(mktemp -d -t haychat-key-backup.XXXXXX)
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

# config_value PROFILE KEY: a string or number from a profile's config.json.
config_value() {
	local file="$work_dir/profile-$1/haychat/config.json"
	[[ -f "$file" ]] || fail "no config.json for profile $1"
	tr -d '\n' <"$file" | grep -oE "\"$2\":(\"[^\"]*\"|[0-9]+)" | head -n1 |
		sed -E 's/^[^:]+://; s/"//g'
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

encrypted_pattern() {
	printf '%s' "^\\{\"event\":\"direct_message\",.*\"encrypted\":true,\"signed\":true,"
	printf '%s' "\"decryptError\":\"\",\"protection\":\"encrypted\",\"content\":\"$1\"\\}$"
}

# send_direct FROM TO TO_USER_ID TEXT: an encrypted direct message the other client opens.
send_direct() {
	local from=$1 to=$2 peerID=$3 text=$4 start
	start=$(lines "$to")
	expect_ok "$from" dm "$peerID" "$text"
	[[ "$last_result" == *'"queued":true'* || "$last_result" == *'"encrypted":true'* ]] ||
		fail "$from's message was neither encrypted nor queued: $last_result"
	expect_event "$to" "$(encrypted_pattern "$text")" "$start" \
		"$to did not open $from's message $text" >/dev/null
}

# keys_heard CLIENT USER_ID START: the user_keys lines about that account after START.
keys_heard() {
	tail -n "+$(($3 + 1))" "$work_dir/$1.out" |
		grep -E "^\\{\"event\":\"user_keys\",.*\"userID\":$2," || true
}

# key_loaded_since CLIENT USER_ID START [DEVICES]: the bundles of that account's devices (default 1)
# were fetched once after START, with a line for each, and their ML-KEM keys are in memory now.
key_loaded_since() {
	local heard
	heard=$(keys_heard "$1" "$2" "$3")
	[[ $(grep -c . <<<"$heard") == "${4:-1}" &&
		$(field "$(tail -n 1 <<<"$heard")" kemKeyLoaded) == true ]] ||
		fail "client $1 did not load user $2's ML-KEM key once: ${heard:-no user_keys}"
}

# first_direct FROM TO TO_USER_ID TEXT SINCE [DEVICES]: the first message FROM seals to that account
# and its devices since its line SINCE (a start, or a restore). The key store holds only the digest of the account's
# ML-KEM key, so the message is queued, the bundle is fetched, and TO opens the message.
first_direct() {
	local from=$1 to=$2 peerID=$3 text=$4 since=$5 heard start
	heard=$(keys_heard "$from" "$peerID" "$since")
	[[ -z "$heard" ]] || fail "$from fetched user $peerID's bundle before it had to: $heard"
	start=$(lines "$from")
	send_direct "$from" "$to" "$peerID" "$text"
	[[ "$last_result" == *'"queued":true'* ]] ||
		fail "$from had user $peerID's ML-KEM key in memory: $last_result"
	key_loaded_since "$from" "$peerID" "$start" "${6:-1}"
}

# room_message CLIENT TEXT START: waits for an opened message of the encrypted room.
room_message() {
	local pattern="^\\{\"event\":\"room_(chat|opened)\",\"serverID\":[0-9]+,\"roomID\":$room_id,.*"
	pattern+="\"encrypted\":true,\"decryptError\":\"\",\"epoch\":[0-9]+,\"protection\":\"encrypted\","
	pattern+="\"content\":\"$2\"\\}$"
	expect_event "$1" "$pattern" "$3" "client $1 did not open the room message $2" >/dev/null
}

# room_log CLIENT VERSION START: waits for the room's log verified at VERSION.
room_log() {
	local pattern="^\\{\"event\":\"room_log\",\"serverID\":[0-9]+,\"roomID\":$room_id,"
	pattern+="\"status\":\"verified\",\"logVersion\":$2,"
	expect_event "$1" "$pattern" "$3" "client $1 never verified the room's log at version $2"
}

# opened_history CLIENT COMMAND ID room|direct TEXT...: fetches a history page and waits until
# every TEXT was shown encrypted, in the page or once its key came.
opened_history() {
	local client=$1 command=$2 id=$3 kind=$4 start text pattern
	shift 4
	start=$(lines "$client")
	expect_ok "$client" "$command" "$id"
	for text in "$@"; do
		pattern="^\\{\"event\":\"${kind}_(history|opened)\",.*\"protection\":\"encrypted\","
		pattern+="\"content\":\"$text\""
		expect_event "$client" "$pattern" "$start" "$client's $command does not open $text" \
			>/dev/null
	done
}

# is_device CLIENT STANDING IS_ACCOUNT_KEY OLDER_KEYS: what its device-status says.
is_device() {
	expect_ok "$1" device-status
	[[ $(field "$last_result" standing) == "$2" && $(field "$last_result" isAccountKey) == "$3" &&
		$(field "$last_result" olderKeys) == "$4" && $(field "$last_result" copyQuestion) == false ]] ||
		fail "client $1 is not such a device ($2, account key $3, $4 older keys): $last_result"
}

device_key() {
	expect_ok "$1" device-status >&2
	field "$last_result" key
}

# devices_of CLIENT USER_ID ACTIVE REMOVED: waits until CLIENT knows that many devices of an account.
devices_of() {
	local active removed
	for _ in $(seq 1 50); do
		expect_ok "$1" device-list "$2" >/dev/null
		removed=$({ grep -oE '"removedAt":[1-9]' <<<"$last_result" || true; } | wc -l)
		active=$({ grep -oE '"removedAt":0' <<<"$last_result" || true; } | wc -l)
		[[ $active -ne $3 || $removed -ne $4 ]] || return 0
		sleep 0.2
	done
	fail "client $1 knows $active active and $removed removed devices of $2, not $3 and $4: $last_result"
}

# only_verified CLIENT START: nothing it heard of alice's keys after START was anything but verified.
only_verified() {
	if tail -n "+$(($2 + 1))" "$work_dir/$1.out" | grep -F '{"event":"user_keys",' |
		grep -F "\"userID\":$alice_id," | grep -vF '"keyState":"verified",'; then
		fail "client $1 reported a key change of alice's"
	fi
}

# nothing_new CLIENT START: the backup's messages were compared with the profile's, which has them.
nothing_new() {
	local added
	added=$(expect_event "$1" '^\{"event":"key_messages",' "$2" \
		"nothing was said about the backup's messages")
	[[ $(field "$added" error) == "" && $(field "$added" messages) == 0 &&
		$(field "$added" present) -gt 0 && $(field "$added" refused) == 0 ]] ||
		fail "the backup's messages were not compared with the profile's: $added"
}

cd "$repo_dir"
echo "==> [key-backup] building the client"
odin build client -out:"$client_bin"

alice="kba-$run_tag"
bob="kbb-$run_tag"
carol="kbc-$run_tag"
passphrase="correct horse battery $run_tag"
backup="$work_dir/alice.hckeys"

echo "==> [key-backup] account: alice and bob verify each other and exchange messages"
start_client a "$alice"
start_client b "$bob"
start_client c "$carol"
expect_connected a
make_admin "$alice"
reconnect_client a
for client in b c; do
	expect_connected "$client"
	expect_ok "$client" wait room_list 5000
done
account_key=$(config_value a private_key)
[[ ${#account_key} -eq 64 ]] || fail "alice's profile has no account key"
protect_account a "$passphrase"
alice_id=$(user_id b "$alice")
bob_id=$(user_id a "$bob")
carol_id=$(user_id a "$carol")
fetch_keys a "$bob_id" >/dev/null
fetch_keys b "$alice_id" >/dev/null
expect_ok a verify "$bob_id"
expect_ok b verify "$alice_id"
verified_at=$(lines b)
safety_number=$(field "$(fetch_keys a "$bob_id")" safetyNumber)
send_direct a b "$bob_id" "backup-dm-one-$run_tag"
send_direct b a "$alice_id" "backup-dm-two-$run_tag"

start=$(lines a)
expect_ok a room-create "text,admin-invite,encrypted,managers=none" "backup-$run_tag"
created=$(expect_event a "^\\{\"event\":\"room_created\",.*\"name\":\"backup-$run_tag\"" \
	"$start" "alice never got room_created for the encrypted room")
room_id=$(field "$created" roomID)
room_log a 1 "$start" >/dev/null
bstart=$(lines b)
expect_ok a room-add "$room_id" "$bob_id"
room_log a 2 "$start" >/dev/null
room_log b 2 "$bstart" >/dev/null
expect_ok a send "$room_id" "backup-room-one-$run_tag"
room_message b "backup-room-one-$run_tag" "$bstart"
expect_ok b send "$room_id" "backup-room-two-$run_tag"
room_message a "backup-room-two-$run_tag" "$start"

echo "==> [key-backup] export: refused passphrase and path, then the file"
key_command a key-export "$backup" "only eleven"
expect_key_error "an 11 character passphrase was accepted" "at least 12 characters"
key_command a key-export "$backup" "not the passphrase"
expect_key_error "a passphrase that is not the account's was accepted" "account's passphrase"
key_command a key-export "$work_dir/profile-a/haychat/mine.hckeys" "$passphrase"
expect_key_error "a backup inside the profile was accepted" "folder"
[[ ! -e "$backup" && ! -e "$work_dir/profile-a/haychat/mine.hckeys" ]] ||
	fail "a refused export left a file"
key_command a key-export "$backup" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "alice's export failed"
[[ $(field "$last_result" servers) == 1 && $(field "$last_result" stores) == 1 ]] ||
	fail "the backup does not hold one server and its key store"
[[ $(field "$last_result" identityPublicKey) == "$(config_value a public_key)" ]] ||
	fail "the backup names another account"
mode=$(stat -c %a "$backup")
[[ "$mode" == 600 ]] || fail "the backup is mode $mode, not 600"
[[ $(head -c 8 "$backup") == HCKEYBAK ]] || fail "the backup does not start with its magic"
for key in account public_key encryption_private_key encryption_kem_seed display_name; do
	value=$account_key
	[[ "$key" == account ]] || value=$(config_value a "$key")
	[[ -n "$value" ]] || fail "alice's profile has no $key"
	if grep -qaF -- "$value" "$backup"; then
		fail "the backup shows $key in the clear"
	fi
	if [[ "$value" =~ ^[0-9a-f]+$ ]] &&
		od -An -v -tx1 "$backup" | tr -d ' \n' | grep -qF -- "$value"; then
		fail "the backup holds the bytes of $key in the clear"
	fi
done

echo "==> [key-backup] moved on: alice adds carol after the export, then her client quits"
start=$(lines a)
cstart=$(lines c)
expect_ok a room-add "$room_id" "$carol_id"
room_log a 3 "$start" >/dev/null
room_log c 3 "$cstart" >/dev/null
expect_ok a send "$room_id" "backup-room-three-$run_tag"
room_message b "backup-room-three-$run_tag" "$bstart"
room_message c "backup-room-three-$run_tag" "$cstart"
stop_client a
stop_client c
echo "    alice's own profile is not used again"

echo "==> [key-backup] import: a wrong passphrase changes nothing, the right one restores"
start_offline_client n new
for _ in $(seq 1 100); do
	[[ -f "$work_dir/profile-new/haychat/config.json" ]] && break
	sleep 0.1
done
new_identity=$(config_value new public_key)
before=$(sha256sum <"$work_dir/profile-new/haychat/config.json")
key_command n key-import "$backup" "not the passphrase"
expect_key_error "a wrong passphrase opened the backup" "wrong"
[[ $(sha256sum <"$work_dir/profile-new/haychat/config.json") == "$before" ]] ||
	fail "a refused import changed config.json"
key_command n key-import "$backup" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "the import failed"
expect_ok n wait connected 10000
expect_ok n wait room_list 5000
for key in public_key display_name; do
	[[ $(config_value new "$key") == "$(config_value a "$key")" ]] ||
		fail "the restored profile has another $key"
done
for key in encryption_public_key encryption_kem_seed; do
	[[ $(config_value new "$key") != "$(config_value a "$key")" ]] ||
		fail "the restored profile shares its $key with the one that wrote the backup"
done
is_device n active false 1
[[ $(config_value new public_key) != "$new_identity" ]] || fail "the profile kept its own key"
# The harness keeps a pin in memory only, so alice's is known from her key store's file name. An
# import writes it: the server is known before the first connection.
stores=("$work_dir"/profile-a/haychat/keys/*.json)
fingerprint=$(config_value new pinned_server_fingerprint)
[[ -n "$fingerprint" && "${stores[0]##*/}" == "$fingerprint.json" &&
	$(config_value new pinned_server_public_key) =~ ^[0-9a-f]{64}$ ]] ||
	fail "the restored profile does not pin the server ('$fingerprint')"
expect_ok b users
accounts=$(grep -oE "\{\"id\":[0-9]+,\"nickname\":\"$alice\"," <<<"$last_result")
[[ "$accounts" == "{\"id\":$alice_id,\"nickname\":\"$alice\"," ]] ||
	fail "alice's account changed: $accounts"
if compgen -G "$work_dir/profile-new/haychat/*.import-*" >/dev/null ||
	compgen -G "$work_dir/profile-new/haychat/keys.*" >/dev/null; then
	fail "the import left a staging directory behind"
fi

echo "==> [key-backup] first: the restored client loads bob's key for its first message"
digests=$(expect_event n '^\{"event":"user_key_digests",' 0 \
	"the restored client did not ask for its pins' digests")
digest_has "$digests" matched "$bob_id" || fail "bob's digest does not match the pin: $digests"
if digest_has "$digests" matched "$carol_id"; then
	fail "the backup has a pin for carol, whom alice met after it: $digests"
fi
# The server wrote the new computer into the log.
room_log n 4 0 >/dev/null
heard=$(keys_heard n "$bob_id" 0)
[[ -z "$heard" ]] || fail "the restored client fetched bob's bundle before it had to: $heard"
bstart=$(lines b)
start=$(lines n)
expect_ok n send "$room_id" "backup-room-four-$run_tag"
[[ "$last_result" == *'"encrypted":true,"queued":true'* ]] ||
	fail "the first room message did not wait for its chain: $last_result"
room_message b "backup-room-four-$run_tag" "$bstart"
key_loaded_since n "$bob_id" "$start"

echo "==> [key-backup] trust: pins, verified flags and the room's log are the old ones"
n_sees_b=$(fetch_keys n "$bob_id")
[[ $(field "$n_sees_b" keyState) == verified ]] ||
	fail "bob is not verified after the restore: $n_sees_b"
[[ $(field "$n_sees_b" safetyNumber) == "$safety_number" ]] ||
	fail "bob's safety number changed: $n_sees_b"
start=$(lines n)
expect_ok n room-log "$room_id"
log=$(room_log n 4 "$start")
# The log lists members by ID, and the three signed up in any order.
members=$(printf '%s\n' "$alice_id" "$bob_id" "$carol_id" | sort -n | paste -sd,)
[[ "$log" == *"\"members\":[$members],"* ]] ||
	fail "the restored client's room log has other members: $log"
opened_history n dm-history "$bob_id" direct "backup-dm-one-$run_tag" "backup-dm-two-$run_tag"
opened_history n history "$room_id" room "backup-room-one-$run_tag" \
	"backup-room-two-$run_tag" "backup-room-three-$run_tag"

echo "==> [key-backup] contact: bob saw nothing change, and messages open both ways"
b_sees_a=$(fetch_keys b "$alice_id")
[[ $(field "$b_sees_a" keyState) == verified ]] ||
	fail "alice is not verified for bob after the restore: $b_sees_a"
only_verified b "$verified_at"
# The account key that alice's first computer had before the passphrase is on the list as removed.
devices_of b "$alice_id" 2 1
send_direct n b "$bob_id" "backup-dm-three-$run_tag"
send_direct b n "$alice_id" "backup-dm-four-$run_tag"
start=$(lines n)
expect_ok b send "$room_id" "backup-room-five-$run_tag"
room_message n "backup-room-five-$run_tag" "$start"
# Carol's pin has one device of alice's, and the digest is of two.
start_client c2 "$carol" c
expect_connected c2
digests=$(expect_event c2 '^\{"event":"user_key_digests",' 0 "carol's client asked for no digests")
digest_has "$digests" fetching "$alice_id" ||
	fail "carol's client did not fetch alice's new device: $digests"
room_log c2 4 0 >/dev/null
opened_history c2 history "$room_id" room "backup-room-four-$run_tag"
key_loaded_since c2 "$alice_id" 0 2
devices_of c2 "$alice_id" 2 1
stop_client c2
# That was all it cost: the next digest is the pinned one.
start_client c2again "$carol" c
expect_connected c2again
digests=$(expect_event c2again '^\{"event":"user_key_digests",' 0 \
	"carol's client asked for no digests")
digest_has "$digests" matched "$alice_id" ||
	fail "alice's bundle does not match carol's pin after one fetch: $digests"
first_direct c2again n "$alice_id" "backup-dm-carol-$run_tag" 0 2
stop_client c2again
stop_client n

echo "==> [key-backup] restart: the restored profile's first direct message in a new run"
start_client r "$alice" new
expect_connected r
digests=$(expect_event r '^\{"event":"user_key_digests",' 0 "the profile asked for no digests")
digest_has "$digests" matched "$bob_id" "$carol_id" ||
	fail "the restored profile's pins do not match after a restart: $digests"
first_direct r b "$bob_id" "backup-dm-restart-$run_tag" 0
stop_client r

echo "==> [key-backup] old: a file from before the account's other computers"
# createdAt counts in seconds, and only a newer bundle replaces a pin.
sleep 1.1
old_encryption_key=$(config_value new encryption_public_key)
sed -i -E 's/"(encryption_[a-z_]+)":( ?)"[^"]*"/"\1":\2""/g' \
	"$work_dir/profile-new/haychat/config.json"
start_client m "$alice" new
expect_connected m
expect_ok m wait room_list 5000
moved_encryption_key=$(config_value new encryption_public_key)
[[ ${#moved_encryption_key} -eq 64 && "$moved_encryption_key" != "$old_encryption_key" ]] ||
	fail "the profile did not make a new encryption key"
send_direct m b "$bob_id" "backup-dm-moved-$run_tag"
send_direct b m "$alice_id" "backup-dm-moved-back-$run_tag"
# The profile learns something of its own: carol, whom the backup does not know, is verified.
m_sees_c=$(fetch_keys m "$carol_id")
[[ $(field "$m_sees_c" keyState) == unverified ]] ||
	fail "carol is not pinned and unverified before the restore: $m_sees_c"
expect_ok m verify "$carol_id"
second_key=$(device_key m)
before=$(sha256sum <"$work_dir/profile-new/haychat/config.json")
key_command m key-import "$backup" "$passphrase"
expect_key_error "a computer of the account took the backup" "uses this account already"
[[ $(sha256sum <"$work_dir/profile-new/haychat/config.json") == "$before" ]] ||
	fail "a refused import changed config.json"
start=$(lines m)
key_command m key-add-messages "$backup" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "the backup's messages were refused"
nothing_new m "$start"

start_offline_client t third
key_command t key-import "$backup" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "the import into the third profile failed"
expect_ok t wait connected 10000
expect_ok t wait room_list 5000
is_device t active false 1
devices_of b "$alice_id" 3 1
devices_of t "$alice_id" 3 1
start=$(lines m)
send_direct b t "$alice_id" "backup-dm-five-$run_tag"
expect_event m "$(encrypted_pattern "backup-dm-five-$run_tag")" "$start" \
	"the second computer did not open bob's message" >/dev/null

last_result=$(client_command t device-remove "$second_key") || fail "no answer to device-remove"
expect_key_error "a computer was removed without the passphrase" "passphrase"
secret_command t device-passphrase "$passphrase"
expect_ok t device-remove "$second_key"
expect_event m '^\{"event":"session_ended",.*removed from the account' "$start" \
	"the removed computer's session goes on" >/dev/null
stop_client m
devices_of b "$alice_id" 2 2
start_offline_client r2 new
is_device r2 removed false 1
start=$(lines r2)
key_command r2 key-import "$backup" "$passphrase"
[[ "$last_result" == '{"ok":true,'* ]] || fail "the import over a removed computer's profile failed"
expect_ok r2 wait connected 10000
expect_ok r2 wait room_list 5000
is_device r2 active false 2
[[ $(device_key r2) != "$second_key" ]] || fail "the removed computer has its old key again"
digests=$(expect_event r2 '^\{"event":"user_key_digests",' "$start" \
	"the restored client did not ask for its pins' digests")
digest_has "$digests" matched "$bob_id" "$carol_id" ||
	fail "the restore over the same account forgot a contact: $digests"
r_sees_c=$(fetch_keys r2 "$carol_id")
[[ $(field "$r_sees_c" keyState) == verified ]] ||
	fail "carol, verified since the backup, is not verified after the restore: $r_sees_c"
# Over the same account the profile keeps its messages, and takes only what it lacks of the
# backup's (#85): nothing, here.
nothing_new r2 "$start"
only_verified b "$verified_at"
for client in b t r2; do
	devices_of "$client" "$alice_id" 3 2
done
start=$(lines t)
send_direct b r2 "$alice_id" "backup-dm-six-$run_tag"
expect_event t "$(encrypted_pattern "backup-dm-six-$run_tag")" "$start" \
	"the third computer did not open bob's message" >/dev/null
send_direct r2 b "$bob_id" "backup-dm-seven-$run_tag"
# The backup knows an older sign-in number than the server confirmed since (#86).
for client in r2 t; do
	if grep -qF -- "A copy of this profile" "$work_dir/$client.out" "$work_dir/$client.err"; then
		fail "profile $client takes itself for a copy after a restore"
	fi
done
start_client c4 "$carol" c
expect_connected c4
send_direct c4 r2 "$alice_id" "backup-dm-eight-$run_tag"
devices_of c4 "$alice_id" 3 2

echo "==> [key-backup] secrets: no passphrase or private key was printed or left behind"
secrets=("$passphrase" "only eleven" "not the passphrase" "$account_key")
for profile in a b c new third; do
	keys=(encryption_private_key encryption_kem_seed)
	if [[ $profile == b || $profile == c ]]; then
		keys+=(private_key)
	else
		keys+=(device_private_key)
		[[ -s "$work_dir/profile-$profile/haychat/account.dat" ]] ||
			fail "profile $profile has no locked account key"
	fi
	for key in "${keys[@]}"; do
		value=$(config_value "$profile" "$key")
		[[ ${#value} -ge 64 ]] || fail "profile $profile has no $key"
		secrets+=("$value")
	done
done
for value in "${secrets[@]}"; do
	if grep -rqF -- "$value" "$work_dir"/*.out "$work_dir"/*.err; then
		fail "a client printed a passphrase or a private key"
	fi
done
if grep -rqF -- "$passphrase" "$work_dir"/profile-*; then
	fail "a profile holds the passphrase"
fi
if grep -rqiF -- "$account_key" "$work_dir"/profile-{a,new,third}; then
	fail "a profile of alice's holds her account's key"
fi
extra=$(find "$work_dir"/profile-{new,third}/haychat \( -name '*.tmp*' -o -name 'keys.*' \
	-o -name '*.import-*' -o -name 'cache.*' \) | head -n 3)
[[ -z "$extra" ]] || fail "an import left files behind: $extra"

stop_client r2
stop_client t
stop_client b
stop_client c4
echo "==> [key-backup] PASS"
