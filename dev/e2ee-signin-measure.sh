#!/usr/bin/env bash
set -euo pipefail

# What a sign-in costs a client with many pinned contacts (#259): manual, not in CI. For each
# contact count, one headless client signs in twice to the same server, and the script prints
# the bytes of each sign-in for docs/e2ee-measurements.md:
#
#   no pins:    a profile whose key store pins nobody. The server's user list already names
#               every contact, so this is what a sign-in costs whatever the client does about keys
#   with pins:  the same profile once it has pinned every contact's bundle
#
# The difference is what the pins cost. The contacts are accounts written straight into the
# database with real signed bundles (dev/tools/key-seed), never signed in, so the server must be
# a throwaway one. Bytes are the application payloads of the control channel (net-stats), from
# the connection attempt until nothing has arrived for two seconds.
#
# `./dev.sh live --e2ee-measure` runs it after dev/e2ee-measure.sh; HAYCHAT_E2EE_MEASURE_ONLY=
# sign-in runs it alone. HAYCHAT_E2EE_MEASURE_PINS lists the contact counts, in rising order
# (default "100 1000"). It works against any client and server from protocol 50 on, so a later
# change can be compared with an earlier commit by copying it and dev/tools/key-seed there.
#
# Usage: dev/e2ee-signin-measure.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
read -r -a pin_counts <<<"${HAYCHAT_E2EE_MEASURE_PINS:-100 1000}"
keep_dir=${HAYCHAT_E2EE_MEASURE_KEEP:-}
command_timeout_secs=60
smoke_label=e2ee-signin-measure

previous=0
for count in "${pin_counts[@]}"; do
	if [[ ! "$count" =~ ^[1-9][0-9]{0,3}$ ]] || ((count <= previous)); then
		echo "HAYCHAT_E2EE_MEASURE_PINS must be rising counts from 1 to 9999" >&2
		exit 2
	fi
	previous=$count
done

work_dir=$(mktemp -d -t haychat-e2ee-signin.XXXXXX)
client_bin="$work_dir/haychat-client"
seed_bin="$work_dir/key-seed"
run_tag=$(date +%s%N)
run_tag=${run_tag: -9}

declare -A client_pid=()
declare -A client_fd=()

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

on_exit() {
	local status=$? client
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	if [[ $status -ne 0 ]]; then
		# The user list alone is hundreds of kilobytes on one line here.
		print_client_output 2>&1 | cut -c1-400 | tail -n 60 >&2
	fi
	if [[ -n "$keep_dir" ]]; then
		mkdir -p -- "$keep_dir"
		cp -- "$work_dir"/*.out "$keep_dir/" 2>/dev/null || true
	fi
	rm -rf -- "$work_dir"
	exit "$status"
}
trap on_exit EXIT

say() {
	echo "==> [e2ee-signin-measure] $*"
}

# db: runs the SQL on its stdin against the server's database, unaligned.
db() {
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -t -A -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" ||
		fail "SQL failed"
}

# control CLIENT: the control channel's sent packets and bytes and received packets and bytes
# since CLIENT connected.
control() {
	local result pattern
	result=$(client_command "$1" net-stats) || fail "client $1: no net-stats"
	pattern="\"name\":\"control\",\"sentPackets\":([0-9]+),\"sentBytes\":([0-9]+),"
	pattern+="\"receivedPackets\":([0-9]+),\"receivedBytes\":([0-9]+)\\}"
	[[ "$result" =~ $pattern ]] || fail "no control channel in: $result"
	echo "${BASH_REMATCH[@]:1:4}"
}

# signed_in CLIENT: waits for CLIENT's sign-in and then until its control channel has been
# quiet for two seconds, and prints that channel's counts.
signed_in() {
	local before="" now quiet_polls=0
	wait_for_line "$1" '{"event":"connected",' 0 >/dev/null || fail "client $1 never connected"
	for ((poll = 0; poll < 120; poll++)); do
		now=$(control "$1")
		if [[ "$now" == "$before" ]]; then
			((++quiet_polls >= 4)) && break
		else
			quiet_polls=0
		fi
		before=$now
		sleep 0.5
	done
	((quiet_polls >= 4)) || fail "client $1's control channel never went quiet"
	echo "$now"
}

# key_lines CLIENT EVENT: how many lines of EVENT CLIENT printed.
key_lines() {
	grep -c "^{\"event\":\"$2\"," "$work_dir/$1.out" || true
}

report() {
	local label=$1 client=$2
	shift 2
	say "$label: sent $2 bytes in $1 packets, received $4 bytes in $3 packets," \
		"$(key_lines "$client" user_keys) bundles applied"
}

cd "$repo_dir"
say "building the client (-o:speed) and key-seed"
odin build client -o:speed -out:"$client_bin"
odin build dev/tools/key-seed -o:speed -out:"$seed_bin"

# The contacts' bundles are signed for this server, whose key a first client learns.
start_client key "es-key-$run_tag"
signed_in key >/dev/null
stop_client key
server_key=$(grep -oE '"pinned_server_public_key": ?"[0-9a-fA-F]{64}"' \
	"$work_dir/profile-key/haychat/config.json" | grep -oE '[0-9a-fA-F]{64}') ||
	fail "the first client pinned no server key"

contact_prefix="es-$run_tag-"
seeded=0
for count in "${pin_counts[@]}"; do
	# Each batch has a prefix of its own (key-seed numbers from 1); all start with contact_prefix.
	"$seed_bin" $((count - seeded)) "$contact_prefix$count-" "$server_key" >"$work_dir/seed.sql"
	db <"$work_dir/seed.sql"
	seeded=$count
	mapfile -t contacts < <(db <<<"SELECT id FROM users WHERE nickname LIKE '$contact_prefix%'
		ORDER BY id")
	((${#contacts[@]} == count)) || fail "expected $count contacts, got ${#contacts[@]}"

	# The first sign-in makes the account, so it is not one of the two measured.
	nickname="es-c$count-$run_tag"
	start_client "new$count" "$nickname" "p$count"
	signed_in "new$count" >/dev/null
	stop_client "new$count"

	start_client "none$count" "$nickname" "p$count"
	read -r -a none <<<"$(signed_in "none$count")"
	report "$count contacts, no pins" "none$count" "${none[@]}"
	printf 'user-keys %s\n' "${contacts[@]}" >&"${client_fd[none$count]}"
	for ((poll = 0; poll < command_timeout_secs * 2; poll++)); do
		(($(key_lines "none$count" user_keys) >= count)) && break
		sleep 0.5
	done
	(($(key_lines "none$count" user_keys) >= count)) || fail "not every contact was pinned"
	stop_client "none$count"

	start_client "pinned$count" "$nickname" "p$count"
	read -r -a pinned <<<"$(signed_in "pinned$count")"
	report "$count contacts, $count pins" "pinned$count" "${pinned[@]}"
	say "$count pins cost: sent $((pinned[1] - none[1])) bytes in $((pinned[0] - none[0]))" \
		"packets, received $((pinned[3] - none[3])) bytes in $((pinned[2] - none[2])) packets"
	digests=$(grep -m1 '^{"event":"user_key_digests",' "$work_dir/pinned$count.out" || true)
	[[ -z "$digests" ]] || say "first digest answer: ${digests:0:160}..."
	stop_client "pinned$count"
done
say "done"
