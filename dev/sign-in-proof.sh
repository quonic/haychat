#!/usr/bin/env bash
set -euo pipefail

# Live proof of what the network sees of a sign-in (protocols 46 and 56, #290): headless clients
# (docs/testing-harness.md) sign in through dev/tools/udp-tap, which passes their datagrams on to
# a running server and writes down every byte, and the recording is searched:
#
#   1. first:        bob, a new account, signs in to a server that his client has never seen. The
#                    recording shows what the documentation says it shows (the field names of
#                    ClientHello, ServerHello and the sealed ClientAuthRequest, and the server's
#                    key) and nothing of who he is: neither his name nor his key, as bytes, in hex
#                    or in base64, in either direction, nor a field that only the identity has. Of
#                    the server's answer none of the field names of ServerAuthSuccess is there:
#                    an unencrypted answer would carry them (CBOR writes them out), whatever the
#                    values are.
#   2. again:        bob signs in again, to a server that his client knows now: the same.
#   3. device:       a second device of dana's account signs in, with a key of its own next to the
#                    account's. Then the first one removes it, and its next sign-in is refused.
#                    Neither key is in the recording, nor why it was refused.
#   4. banned:       a ban with a reason, made in SQL, ends bob's session, and his next sign-in
#                    is refused. His client shows the reason; the recording has neither the
#                    reason nor the sentence.
#   5. registration: the server is Invite only and carol, a new key, is told to register: her
#                    client shows the mode and the text, the recording has neither. She signs up
#                    with an operator code in the same session; the recording has no code and no
#                    ServerAuthSuccess field.
#
# Each check first finds something it knows to be readable in the same part of the recording, so
# an empty or wrong capture fails instead of passing. The search for a key is tried first on a file
# that has one in every form.
#
# The proof switches the server's registration mode and restores it when it ends. dev/live-proof.sh
# --sign-in (and --all) runs it against its throwaway server. It needs odin, bash, coreutils and
# psql (HAYCHAT_DATABASE_* as for the server). The tap listens on a free port of 127.0.0.1.
#
# Usage: dev/sign-in-proof.sh [IP:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
command_timeout_secs=15
smoke_label=sign-in

work_dir=$(mktemp -d -t haychat-sign-in.XXXXXX)
client_bin="$work_dir/haychat-client"
tap_bin="$work_dir/udp-tap"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}
original_mode=""

declare -A client_pid=()
declare -A client_fd=()
declare -A tap_pid=()
declare -A tap_address=()

# proof_psql ARGS...: psql against the running server's database.
proof_psql() {
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" "$@"
}

on_exit() {
	local status=$? name
	for name in "${!client_pid[@]}"; do
		kill "${client_pid[$name]}" 2>/dev/null || true
	done
	for name in "${!tap_pid[@]}"; do
		kill "${tap_pid[$name]}" 2>/dev/null || true
	done
	# Whatever happened, the next proof finds the server in the mode it started in.
	if [[ -n "$original_mode" ]]; then
		proof_psql -c "UPDATE server_settings SET registration_mode = $original_mode" \
			>/dev/null || echo "could not restore the registration mode" >&2
	fi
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

# start_tap NAME: a tap in front of the server, recording to NAME.to-server and NAME.to-client;
# its address ends up in tap_address[NAME].
start_tap() {
	local name=$1 deadline=$((SECONDS + command_timeout_secs)) line=""
	"$tap_bin" "$server_address" "$work_dir/$name" >"$work_dir/$name.tap" &
	tap_pid[$name]=$!
	while ((SECONDS < deadline)); do
		line=$(grep -m1 '^listening ' "$work_dir/$name.tap" || true)
		[[ -z "$line" ]] || break
		kill -0 "${tap_pid[$name]}" 2>/dev/null || fail "the tap for $name exited"
		sleep 0.1
	done
	[[ -n "$line" ]] || fail "the tap for $name did not start"
	tap_address[$name]=${line#listening }
}

# captured NAME DIRECTION: how many bytes the recording holds, to search only what comes after.
captured() {
	wc -c <"$work_dir/$1.$2"
}

# capture_has NAME DIRECTION START TEXT: whether TEXT is in the recording after START bytes.
# The text is matched in any case and as bytes. grep reads to the end (no -q), so that a match
# does not end tail with SIGPIPE, which pipefail would report as "not found".
capture_has() {
	tail -c "+$(($3 + 1))" "$work_dir/$1.$2" | LC_ALL=C grep -aiF -- "$4" >/dev/null
}

expect_readable() {
	local name=$1 direction=$2 start=$3 text
	shift 3
	for text in "$@"; do
		capture_has "$name" "$direction" "$start" "$text" ||
			fail "the recording of $name $direction does not show '$text', which is readable"
	done
	echo "    readable $direction: $*"
}

expect_hidden() {
	local name=$1 direction=$2 start=$3 text
	shift 3
	for text in "$@"; do
		! capture_has "$name" "$direction" "$start" "$text" ||
			fail "the network can read '$text' $direction of $name"
	done
	echo "    hidden $direction: $*"
}

# to_hex TEXT: its bytes as hex digits.
to_hex() {
	printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'
}

# from_hex HEX: the bytes themselves.
from_hex() {
	# shellcheck disable=SC2059 # the format is what the digits say
	printf "$(sed 's/../\\x&/g' <<<"$1")"
}

# text_forms HEX: the ways to write these bytes as text, one per line: in hex, and in base64 as they
# come out at each of the three places in a group of three bytes, without the characters that also
# hold bits of what stands before or behind them. In both alphabets of base64.
text_forms() {
	local hex=$1 offset text length=$((${#1} / 2)) front=(0 2 3) back=(0 3 2)
	echo "$hex"
	for offset in 0 1 2; do
		text=$({
			printf '%*s' "$offset" ""
			from_hex "$hex"
		} | base64 -w 0)
		text=${text:front[offset]}
		text=${text:0:${#text}-back[(offset + length) % 3]}
		echo "$text"
		tr '+/' '-_' <<<"$text"
	done
}

# finds FILE START HEX: whether these bytes are in the file after START bytes, as they are or
# written in one of the ways of text_forms. Prints which. Of a key of 32 bytes the two halves are
# searched too: ENet may put the end of one datagram into the middle of a key.
finds() {
	local file=$1 start=$2 piece form dump pieces=("$3")
	if ((${#3} == 64)); then
		pieces+=("${3:0:32}" "${3:32}")
	fi
	dump="$work_dir/dump"
	tail -c "+$((start + 1))" "$file" | od -An -v -tx1 | tr -d '\n' >"$dump"
	for piece in "${pieces[@]}"; do
		if grep -F -- "$(sed 's/../ &/g' <<<"$piece")" "$dump" >/dev/null; then
			echo "as bytes"
			return 0
		fi
		while IFS= read -r form; do
			if tail -c "+$((start + 1))" "$file" | LC_ALL=C grep -aiF -- "$form" >/dev/null; then
				echo "as $form"
				return 0
			fi
		done < <(text_forms "$piece")
	done
	return 1
}

# expect_nobody NAME START CLIENT NICKNAME: nothing in either direction of the recording says who
# the client is: not its name, not its account's key, not its device's.
expect_nobody() {
	local name=$1 direction what form
	local -A person=(
		[name]=$(to_hex "$4")
		["account key"]=${account_key[$3]}
		["device key"]=${device_key[$3]}
	)
	for direction in to-server to-client; do
		for what in "${!person[@]}"; do
			! form=$(finds "$work_dir/$name.$direction" "$2" "${person[$what]}") ||
				fail "the network can read the $what of $3 $form, $direction of $name"
		done
		expect_hidden "$name" "$direction" "$2" "${IDENTITY_FIELDS[@]}"
	done
	echo "    hidden in both directions: the name, the account key and the device key of $3"
}

declare -A account_key=()
declare -A device_key=()

# keys_of CLIENT: remembers what must stay hidden, from the client's profile. The device of an
# account with one device has the account's key.
keys_of() {
	local key
	key=$(sed -n 's/.*"public_key": *"\([0-9a-f]*\)".*/\1/p' \
		"$work_dir/profile-$1/haychat/config.json" | head -n 1)
	[[ "$key" =~ ^[0-9a-f]{64}$ ]] || fail "the profile of $1 has no public key"
	account_key[$1]=$key
	device_key[$1]=$key
}

# learn_server_key CLIENT: takes the server's key out of the recorded ServerHello, where it has to be
# readable, and compares it with the one that the client pinned: its key store is named after the
# key's SHA-256.
server_key=""
learn_server_key() {
	local dump marker stores
	dump=$(od -An -v -tx1 "$work_dir/$1.to-client" | tr -d ' \n')
	marker=$(to_hex serverIdentityPublicKey)5820 # CBOR: 32 bytes follow
	[[ "$dump" =~ $marker([0-9a-f]{64}) ]] || fail "the recording of $1 has no server key"
	server_key=${BASH_REMATCH[1]}
	stores=("$work_dir/profile-$1"/haychat/keys/*.json)
	[[ "${stores[0]##*/}" == "$(from_hex "$server_key" | sha256sum | cut -d ' ' -f 1).json" ]] ||
		fail "the key in the recording is not the one that $1 pinned"
}

# expect_server_key NAME START: the server's key, which is meant to be readable, is found by the
# same search. So a key of the client's would be.
expect_server_key() {
	local form
	form=$(finds "$work_dir/$1.to-client" "$2" "$server_key") ||
		fail "the search does not find the server's key in the recording of $1"
	[[ "$form" == "as bytes" ]] || fail "the server's key is in the recording $form"
	echo "    readable to-client: the server's key"
}

# check_search: the search finds a key in every form, wherever it starts, and no other key.
check_search() {
	local key other=$1 file="$work_dir/search" form expected=0 found=0
	key=$(head -c 32 /dev/urandom | od -An -v -tx1 | tr -d ' \n')
	for form in raw hex base64-0 base64-1 base64-2 half; do
		{
			printf 'xyz'
			case "$form" in
			raw) from_hex "$key" ;;
			hex) printf '%s' "${key^^}" ;;
			base64-*) { head -c "${form#base64-}" /dev/zero; from_hex "$key"; echo tail; } | base64 -w 0 ;;
			half) from_hex "${key:0:32}"; printf 'a header'; from_hex "${key:32}" ;;
			esac
			printf 'xyz'
		} >"$file"
		expected=$((expected + 1))
		finds "$file" 0 "$key" >/dev/null || fail "the search does not find a key in the form $form"
		found=$((found + 1))
		! finds "$file" 0 "$other" >/dev/null || fail "the search finds a key that is not there"
	done
	echo "    the search finds a key in $found of $expected forms"
}

# The field names of ServerAuthSuccess that no readable message has.
SUCCESS_FIELDS=(userId isAdmin nicknameLocked permissions registrationMode isRestricted
	attachments videoSession listNames confirmed)
# The field names of the sealed identity (ClientIdentityPayload).
IDENTITY_FIELDS=(nickname clientDeviceKey claims accountKey registering renameAccount)
# What a sign-in shows, on purpose (docs/protocol.md, "What a Sign-in Shows").
CLIENT_READABLE=(clientEphemeralPublicKey clientKemPublicKey sealedIdentity)
SERVER_READABLE=(serverIdentityPublicKey serverKemCiphertext ciphertext)

cd "$repo_dir"
command -v psql >/dev/null 2>&1 || fail "the sign-in proof needs psql on PATH"
original_mode=$(proof_psql -c "SELECT registration_mode FROM server_settings")
[[ "$original_mode" =~ ^[123]$ ]] || fail "unexpected registration mode '$original_mode'"
if [[ "$original_mode" != 1 ]]; then
	proof_psql -c "UPDATE server_settings SET registration_mode = 1" >/dev/null
fi

echo "==> [sign-in] building the clients and the tap"
odin build dev/tools/udp-tap -out:"$tap_bin"
odin build client -out:"$client_bin"

nickname_bob="sign-bob-$run_tag"
nickname_carol="sign-carol-$run_tag"
nickname_dana="sign-dana-$run_tag"
ban_reason="wire proof reason $run_tag"

echo "==> [sign-in] 1. bob signs in for the first time, and nothing says who he is"
start_tap bob
start_client_at bob "$nickname_bob" "${tap_address[bob]}"
expect_connected bob
expect_ok bob status
keys_of bob
check_search "${account_key[bob]}"
expect_readable bob to-server 0 "${CLIENT_READABLE[@]}" ciphertext
expect_readable bob to-client 0 "${SERVER_READABLE[@]}"
learn_server_key bob
expect_server_key bob 0
expect_nobody bob 0 bob "$nickname_bob"
expect_hidden bob to-client 0 "${SUCCESS_FIELDS[@]}"

echo "==> [sign-in] 2. bob signs in again, to a server that his client knows"
start_server=$(captured bob to-server)
start_client=$(captured bob to-client)
reconnect_client bob
expect_readable bob to-server "$start_server" "${CLIENT_READABLE[@]}" ciphertext
expect_readable bob to-client "$start_client" "${SERVER_READABLE[@]}"
expect_server_key bob "$start_client"
expect_nobody bob 0 bob "$nickname_bob"
expect_hidden bob to-client "$start_client" "${SUCCESS_FIELDS[@]}"

echo "==> [sign-in] 3. dana's second device signs in, and neither of its keys is readable"
start_tap dana
start_client_at dana "$nickname_dana" "${tap_address[dana]}"
expect_connected dana
keys_of dana
expect_ok dana device-add "$work_dir/profile-dana2/haychat"
[[ "$last_result" =~ \"key\":\"([0-9a-f]{64})\" ]] || fail "device-add printed no key"
account_key[dana2]=${account_key[dana]}
device_key[dana2]=${BASH_REMATCH[1]}
[[ "${device_key[dana2]}" != "${account_key[dana2]}" ]] || fail "the second device has no key"
start_tap dana2
start_client_at dana2 "$nickname_dana" "${tap_address[dana2]}"
expect_connected dana2
expect_readable dana2 to-server 0 "${CLIENT_READABLE[@]}" ciphertext
expect_readable dana2 to-client 0 "${SERVER_READABLE[@]}"
expect_server_key dana2 0
expect_hidden dana2 to-client 0 "${SUCCESS_FIELDS[@]}"
start=$(lines dana2)
expect_ok dana device-remove "${device_key[dana2]}"
expect_event dana2 '^\{"event":"session_ended",.*removed from the account' "$start" \
	"the removed device's session did not end"
start=$(lines dana2)
start_server=$(captured dana2 to-server)
start_client=$(captured dana2 to-client)
expect_ok dana2 reconnect
expect_event dana2 '^\{"event":"connect_failed",.*removed from the account' "$start" \
	"the removed device was not refused"
expect_readable dana2 to-server "$start_server" "${CLIENT_READABLE[@]}"
expect_readable dana2 to-client "$start_client" "${SERVER_READABLE[@]}"
expect_hidden dana2 to-client 0 "removed from the account" refusal
expect_nobody dana 0 dana2 "$nickname_dana"
expect_nobody dana2 0 dana2 "$nickname_dana"
stop_client dana2
stop_client dana

echo "==> [sign-in] 4. bob is banned, and neither the ban nor its reason is readable"
start=$(lines bob)
proof_psql -v name="$nickname_bob" -v reason="$ban_reason" >/dev/null <<'SQL' ||
UPDATE users SET banned_at = now(), ban_reason = :'reason' WHERE nickname = :'name';
SQL
	fail "could not ban bob"
expect_event bob "^\\{\"event\":\"session_ended\",.*\"reason\":\"$ban_reason\"," "$start" \
	"bob's session did not end with the reason of his ban"
start=$(lines bob)
start_server=$(captured bob to-server)
start_client=$(captured bob to-client)
expect_ok bob reconnect
refused_pattern="^\\{\"event\":\"connect_failed\",.*"
refused_pattern+="\"detail\":\"This account is banned from this server: $ban_reason\","
refused_pattern+="\"failure\":\"Banned\",\"retryable\":false,"
expect_event bob "$refused_pattern" "$start" "bob's client did not say that he is banned, and why"
expect_readable bob to-server "$start_server" "${CLIENT_READABLE[@]}"
expect_readable bob to-client "$start_client" "${SERVER_READABLE[@]}"
expect_nobody bob 0 bob "$nickname_bob"
# From the start of the recording: the ban that ended the session is not readable either.
expect_hidden bob to-client 0 "$ban_reason" "$run_tag" banned "This account" reason
stop_client bob

echo "==> [sign-in] 5. carol is told to register, and neither that nor her code is readable"
proof_psql -v mode=invite -f deploy/sql/set-registration-mode.sql >/dev/null ||
	fail "set-registration-mode.sql failed"
start_tap carol
start_client_at carol "$nickname_carol" "${tap_address[carol]}"
required_text="This server needs an invite code to sign up"
required_pattern="^\\{\"event\":\"registration_required\",.*\"mode\":\"invite\","
required_pattern+=".*\"message\":\"$required_text\""
expect_event carol "$required_pattern" 0 "carol was not told that she needs a code"
expect_readable carol to-server 0 "${CLIENT_READABLE[@]}"
expect_readable carol to-client 0 "${SERVER_READABLE[@]}"
expect_hidden carol to-client 0 "$required_text" invite "sign up"
code=$(proof_psql -v uses=1 -v days=1 -v note='sign-in proof' \
	-f deploy/sql/create-invite.sql | tail -n 1)
[[ "$code" =~ ^[0-9A-Z-]{20,}$ ]] || fail "create-invite.sql printed no code: '$code'"
start=$(lines carol)
expect_ok carol register "$code"
expect_event carol '^\{"event":"connected",.*"registered":true' "$start" \
	"carol did not connect as a new account"
expect_hidden carol to-server 0 "$code" "${code//-/}" inviteCode
expect_hidden carol to-client 0 "$required_text" inviteCode "${SUCCESS_FIELDS[@]}"
keys_of carol
expect_nobody carol 0 carol "$nickname_carol"
stop_client carol

echo "==> [sign-in] all steps passed"
