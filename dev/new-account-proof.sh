#!/usr/bin/env bash
set -euo pipefail

# Live proof of a new account on a computer that has one (#468) with headless clients
# (docs/testing-harness.md, "New Account"):
#
#   1. left:     alice is an admin and has two computers, and bob writes to her. The first one gets a
#                new account. On the same server it is somebody new, with another name and no admin,
#                and the server takes it off the old account's list. Nothing of the old account is in
#                its profile. Alice's other computer goes on as alice, reads what bob writes to her,
#                and the new account does not have it.
#   2. stays out: a copy of the first computer's old profile cannot sign in any more, and the new
#                account is there again after a restart.
#   3. backup:   carol has one computer. She makes a key backup and then a new account, which bob
#                sees as somebody new. The backup is restored on another computer: that is carol
#                again, and reads what bob wrote to her before. The two talk with each other.
#   4. invited:  the server becomes Invite only. erin's new account has to have a code. Until then
#                it is not in, and nobody sees it. With one it is.
#
# dev/live-proof.sh --new-account (and --all) runs it. Its server is its own, on a fresh database
# that it creates and drops: it needs a role that may create databases and a free UDP port
# (HAYCHAT_NEW_ACCOUNT_PROOF_PORT, default 12355), bash, coreutils and psql (HAYCHAT_DATABASE_* as
# for the server). HAYCHAT_SERVER_BIN names a server that is built already.
#
# Usage: dev/new-account-proof.sh

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
proof_port=${HAYCHAT_NEW_ACCOUNT_PROOF_PORT:-12355}
server_address="127.0.0.1:$proof_port"
command_timeout_secs=15
smoke_label=new-account
ready_timeout_secs=${HAYCHAT_SERVER_READY_TIMEOUT_SECS:-60}

work_dir=$(mktemp -d -t haychat-new-account.XXXXXX)
client_bin="$work_dir/haychat-client"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}
main_db=${HAYCHAT_DATABASE_NAME:-haychat}
proof_db="haychat_newproof_$run_tag"
proof_db_created=false
server_pid=""

declare -A client_pid=()
declare -A client_fd=()

# proof_psql DATABASE ARGS...: psql against the HAYCHAT_DATABASE_* server, on DATABASE.
proof_psql() {
	local database=$1
	shift
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "$database" "$@"
}

run_sql() {
	proof_psql "$proof_db" -c "$1" || fail "SQL failed: $1"
}

stop_server() {
	[[ -n "$server_pid" ]] || return 0
	kill -INT "$server_pid" 2>/dev/null || true
	for _ in $(seq 1 50); do
		kill -0 "$server_pid" 2>/dev/null || break
		sleep 0.1
	done
	kill -KILL "$server_pid" 2>/dev/null || true
	wait "$server_pid" 2>/dev/null || true
	server_pid=""
}

on_exit() {
	local status=$? client
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	stop_server
	if [[ "$proof_db_created" == true ]]; then
		proof_psql "$main_db" -c "DROP DATABASE IF EXISTS $proof_db WITH (FORCE)" >/dev/null ||
			echo "could not drop the database $proof_db" >&2
	fi
	if [[ $status -ne 0 ]]; then
		print_client_output
		if [[ -f "$work_dir/server.log" ]]; then
			echo "---- the proof's server log ----" >&2
			cat "$work_dir/server.log" >&2 || true
			echo "---- end server log ----" >&2
		fi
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

# expect_event CLIENT PATTERN START WHY: waits for the line and leaves it in last_event.
expect_event() {
	last_event=$(wait_for_match "$1" "$2" "$3") || fail "$4"
	echo "    $1< $last_event"
}

# expect_silent CLIENT TEXT WHY: no line of the client has TEXT.
expect_silent() {
	! grep -Fq -- "$2" "$work_dir/$1.out" || fail "$3"
}

field() {
	local line=$1 name=$2
	[[ "$line" =~ \"$name\":(\"[^\"]*\"|[a-z0-9]+) ]] || fail "no $name in $line"
	local value=${BASH_REMATCH[1]}
	value=${value#\"}
	printf '%s\n' "${value%\"}"
}

# connected_as CLIENT START: who it is signed in as, in user_id.
connected_as() {
	expect_event "$1" '^\{"event":"connected",' "$2" "client $1 did not sign in"
	user_id=$(field "$last_event" userID)
}

# key_command CLIENT COMMAND PATH: a command with the passphrase, which is not printed.
key_command() {
	last_result=$(client_command "$1" "$2" "$3" "$passphrase") || fail "client $1: no result"
	echo "    $1> $2 $3 (and the passphrase)"
	echo "    $1< $last_result"
	[[ "$last_result" == '{"ok":true,'* ]] || fail "client $1: $2 failed"
}

# secrets PROFILE: what only its account has, one on each line.
secrets() {
	grep -oE '"(private_key|public_key|device_private_key|encryption_private_key|encryption_kem_seed|encryption_public_key)": ?"[0-9a-f]{64,}"' \
		"$work_dir/profile-$1/haychat/config.json" | grep -oE '[0-9a-f]{64,}' || true
}

# make_new_account CLIENT NAME [PROFILE]: its profile gets a new account. Its ID is in user_id. What its old
# account had is nowhere in the profile after that.
make_new_account() {
	local client=$1 name=$2 profile=${3:-$1} start old
	secrets "$profile" >"$work_dir/secrets-$client"
	(($(wc -l <"$work_dir/secrets-$client") >= 4)) || fail "found no keys in profile $profile"
	old=$(field "$(tr -d ' \n' <"$work_dir/profile-$profile/haychat/config.json")" public_key)
	start=$(lines "$client")
	expect_ok "$client" new-account "$name"
	expect_event "$client" '^\{"event":"new_account",' "$start" "client $client has no new account"
	[[ $(field "$last_event" error) == "" ]] || fail "no new account: $last_event"
	[[ $(field "$last_event" identityPublicKey) != "$old" ]] || fail "client $client has the old key"
	is_still_listed=$(field "$last_event" isStillListed)
	if grep -rlFf "$work_dir/secrets-$client" "$work_dir/profile-$profile"; then
		fail "the old account of $client is still in its profile"
	fi
	new_account_start=$start
}

# says FROM TO TEXT READER...: a direct message to an account, which every reader opens.
says() {
	local from=$1 to=$2 text=$3 client before=()
	shift 3
	for client in "$@"; do
		before+=("$(lines "$client")")
	done
	expect_ok "$from" dm "$to" "$text"
	for client in "$@"; do
		expect_event "$client" \
			"^\\{\"event\":\"direct_(message|opened)\",.*\"protection\":\"encrypted\",\"content\":\"$text\"\\}$" \
			"${before[0]}" "$client does not read \"$text\" from $from"
		before=("${before[@]:1}")
	done
}

cd "$repo_dir"
echo "==> [new-account] building the client"
odin build client -out:"$client_bin"
server_bin=${HAYCHAT_SERVER_BIN:-}
if [[ -z "$server_bin" ]]; then
	echo "==> [new-account] building the server (HAYCHAT_SERVER_BIN is not set)"
	server_bin="$work_dir/haychat-server"
	odin build server -out:"$server_bin"
fi
proof_psql "$main_db" -c "CREATE DATABASE $proof_db" >/dev/null ||
	fail "could not create the database $proof_db (the role needs CREATEDB)"
proof_db_created=true
mkdir -p "$work_dir/server/storage" "$work_dir/server/logs"
env HAYCHAT_DATABASE_NAME="$proof_db" HAYCHAT_LISTEN_PORT="$proof_port" \
	HAYCHAT_LOG_DIR="$work_dir/server/logs" \
	HAYCHAT_FILE_STORAGE_PATH="$work_dir/server/storage" \
	HAYCHAT_ATTACHMENT_DIR="$work_dir/server/attachments" \
	HAYCHAT_SERVER_IDENTITY_FILE="$work_dir/server/storage/server_identity.json" \
	"$server_bin" >"$work_dir/server.log" 2>&1 &
server_pid=$!
deadline=$((SECONDS + ready_timeout_secs))
until grep -Fq "=== Server Running ===" "$work_dir/server.log"; do
	kill -0 "$server_pid" 2>/dev/null || fail "the proof's server exited before it was ready"
	((SECONDS < deadline)) || fail "the proof's server was not ready in time"
	sleep 0.1
done

alice="naa-$run_tag"
bob="nab-$run_tag"
carol="nac-$run_tag"
erin="nae-$run_tag"
passphrase="correct horse battery $run_tag"

echo "==> [new-account] 1. one of alice's two computers gets a new account"
start_client a1 "$alice"
connected_as a1 0
alice_id=$user_id
start_client b1 "$bob"
connected_as b1 0
bob_id=$user_id
HAYCHAT_DATABASE_NAME=$proof_db make_admin "$alice"
expect_event a1 '^\{"event":"account_updated",' 0 "alice is no admin"
expect_ok a1 device-add "$work_dir/profile-a2/haychat"
start_client a2 "$alice"
connected_as a2 0
[[ "$user_id" == "$alice_id" ]] || fail "a2 is not signed in as alice"
says b1 "$alice_id" "before $run_tag" a1 a2
stop_client a1
copy_profile a1 a1-old
start_client a1b "$alice" a1
expect_connected a1b

start=$(lines a2)
make_new_account a1b "$alice 2" a1
[[ "$is_still_listed" == false ]] || fail "the server did not take a1 off alice's list"
connected_as a1b "$new_account_start"
new_alice_id=$user_id
[[ "$new_alice_id" != "$alice_id" ]] || fail "the new account is still alice"
[[ "$last_event" == *"\"nickname\":\"$alice 2\""* && "$last_event" == *'"isAdmin":false'* ]] ||
	fail "the new account has another name, or is an admin: $last_event"
expect_event a2 "^\\{\"event\":\"(user_updated|user_list)\",.*\"nickname\":\"$alice 2\"" "$start" \
	"alice's other computer does not see the new account"
listed=$(run_sql "SELECT count(*) FILTER (WHERE removed_at = 0) || ' of ' || count(*)
	FROM user_devices WHERE user_id = $alice_id")
[[ "$listed" == "1 of 2" ]] || fail "alice has $listed computers on the server, expected 1 of 2"
says b1 "$alice_id" "to the old one $run_tag" a2
says b1 "$new_alice_id" "to the new one $run_tag" a1b
says a1b "$bob_id" "from the new one $run_tag" b1
[[ $(field "$last_event" senderID) == "$new_alice_id" ]] || fail "bob reads another sender"
expect_ok a1b dm-history "$bob_id"
expect_silent a1b "to the old one $run_tag" "the new account got a message to the old one"
expect_silent a2 "to the new one $run_tag" "the old account got a message to the new one"

echo "==> [new-account] 2. the old one stays out, and the new one stays"
start_client a1-old "$alice"
expect_event a1-old \
	'^\{"event":"(connect_failed|session_ended)",.*This device was removed from the account' 0 \
	"the old profile could sign in"
wait "${client_pid[a1-old]}" || true # It gives up by itself.
unset "client_pid[a1-old]"
stop_client a1b
start_client a1c "$alice 2" a1
connected_as a1c 0
[[ "$user_id" == "$new_alice_id" ]] || fail "after a restart it is another account"

echo "==> [new-account] 3. the old account comes back from its backup on another computer"
start_client c1 "$carol"
connected_as c1 0
carol_id=$user_id
says b1 "$carol_id" "old words $run_tag" c1
key_command c1 key-export "$work_dir/carol.hckeys"
make_new_account c1 "$carol 2"
connected_as c1 "$new_account_start"
new_carol_id=$user_id
[[ "$new_carol_id" != "$carol_id" ]] || fail "the new account is still carol"
start_offline_client c2 c2
key_command c2 key-import-gone "$work_dir/carol.hckeys"
connected_as c2 0
[[ "$user_id" == "$carol_id" ]] || fail "the backup did not bring back carol"
expect_ok c2 wait room_list 8000
start=$(lines c2)
expect_ok c2 dm-history "$bob_id"
expect_event c2 "^\\{\"event\":\"direct_history\",.*\"content\":\"old words $run_tag\"" "$start" \
	"the restored account does not read its old messages"
says b1 "$carol_id" "welcome back $run_tag" c2
says c1 "$carol_id" "from one to the other $run_tag" c2
expect_silent c1 "welcome back $run_tag" "the new account got a message to the old one"

echo "==> [new-account] 4. a server with invites asks for a code"
start_client e1 "$erin"
connected_as e1 0
erin_id=$user_id
start=$(lines a2)
expect_ok a2 registration-mode invite
expect_event a2 '^\{"event":"registration_mode",' "$start" "the mode was not set"
make_new_account e1 "$erin 2"
expect_event e1 '^\{"event":"registration_required",.*"mode":"invite"' "$new_account_start" \
	"erin's new account was not asked for a code"
expect_ok e1 status
[[ "$last_result" == *'"connected":false'* ]] || fail "erin's new account is in: $last_result"
accounts=$(run_sql "SELECT count(*) FROM users WHERE nickname = '$erin 2'")
[[ "$accounts" == 0 ]] || fail "there is an account without a code"
code=$(proof_psql "$proof_db" -v uses=1 -v days=1 -v note='new account proof' \
	-f deploy/sql/create-invite.sql | tail -n 1)
start=$(lines e1)
expect_ok e1 register "$code"
connected_as e1 "$start"
[[ "$user_id" != "$erin_id" ]] || fail "the new account is still erin"
says e1 "$bob_id" "let in $run_tag" b1

for client in "${!client_pid[@]}"; do
	stop_client "$client"
done
echo "==> [new-account] passed"
