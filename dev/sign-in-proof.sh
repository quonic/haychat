#!/usr/bin/env bash
set -euo pipefail

# Live proof of what the network sees of a sign-in (protocol 46, #290): headless clients
# (docs/testing-harness.md) sign in through dev/tools/udp-tap, which passes their datagrams on to
# a running server and writes down every byte, and the recording is searched:
#
#   1. signed in:    bob, a new account, signs in. The recording shows what the documentation says
#                    it shows (his name, the field names of ClientHello, ClientAuthRequest and
#                    ServerHello) and nothing of the server's answer: none of the field names of
#                    ServerAuthSuccess. The names are what an unencrypted answer would carry
#                    (CBOR writes them out), whatever the values are.
#   2. banned:       a ban with a reason, made in SQL, ends bob's session, and his next sign-in
#                    is refused. His client shows the reason; the recording has neither the
#                    reason nor the sentence.
#   3. registration: the server is Invite only and carol, a new key, is told to register: her
#                    client shows the mode and the text, the recording has neither. She signs up
#                    with an operator code in the same session; the recording has no code and no
#                    ServerAuthSuccess field.
#
# Each check first finds something it knows to be readable in the same part of the recording, so
# an empty or wrong capture fails instead of passing.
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

# The field names of ServerAuthSuccess that no readable message has.
SUCCESS_FIELDS=(userId isAdmin nicknameLocked permissions registrationMode isRestricted
	attachments videoSession listNames confirmed)
# What a sign-in shows, on purpose (docs/protocol.md, "What a Sign-in Shows").
CLIENT_READABLE=(clientDeviceKey clientKemPublicKey registering accountKey renameAccount ciphertext)
SERVER_READABLE=(serverIdentityPublicKey serverKemCiphertext ciphertext)

cd "$repo_dir"
command -v psql >/dev/null 2>&1 || fail "the sign-in proof needs psql on PATH"
original_mode=$(proof_psql -c "SELECT registration_mode FROM server_settings")
[[ "$original_mode" =~ ^[123]$ ]] || fail "unexpected registration mode '$original_mode'"
if [[ "$original_mode" != 1 ]]; then
	proof_psql -c "UPDATE server_settings SET registration_mode = 1" >/dev/null
fi

echo "==> [sign-in] building the client and the tap"
odin build dev/tools/udp-tap -out:"$tap_bin"
odin build client -out:"$client_bin"

nickname_bob="sign-bob-$run_tag"
nickname_carol="sign-carol-$run_tag"
ban_reason="wire proof reason $run_tag"

echo "==> [sign-in] 1. bob signs in, and the answer is not readable"
start_tap bob
start_client_at bob "$nickname_bob" "${tap_address[bob]}"
expect_connected bob
expect_ok bob status
expect_readable bob to-server 0 "$nickname_bob" "${CLIENT_READABLE[@]}"
expect_readable bob to-client 0 "${SERVER_READABLE[@]}"
expect_hidden bob to-client 0 "$nickname_bob" "${SUCCESS_FIELDS[@]}"

echo "==> [sign-in] 2. bob is banned, and neither the ban nor its reason is readable"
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
expect_readable bob to-server "$start_server" "$nickname_bob" registering
expect_readable bob to-client "$start_client" "${SERVER_READABLE[@]}"
# From the start of the recording: the ban that ended the session is not readable either.
expect_hidden bob to-client 0 "$ban_reason" "$run_tag" banned "This account" reason
stop_client bob

echo "==> [sign-in] 3. carol is told to register, and neither that nor her code is readable"
proof_psql -v mode=invite -f deploy/sql/set-registration-mode.sql >/dev/null ||
	fail "set-registration-mode.sql failed"
start_tap carol
start_client_at carol "$nickname_carol" "${tap_address[carol]}"
required_text="This server needs an invite code to sign up"
required_pattern="^\\{\"event\":\"registration_required\",.*\"mode\":\"invite\","
required_pattern+=".*\"message\":\"$required_text\""
expect_event carol "$required_pattern" 0 "carol was not told that she needs a code"
expect_readable carol to-server 0 "$nickname_carol" "${CLIENT_READABLE[@]:0:5}"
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
expect_hidden carol to-client 0 "$nickname_carol" "$required_text" inviteCode \
	"${SUCCESS_FIELDS[@]}"
stop_client carol

echo "==> [sign-in] all steps passed"
