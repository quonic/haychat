#!/usr/bin/env bash
set -euo pipefail

# Looks for pictures that crash the decoders (#142), for as long as you like. check.sh runs
# 100,000 fixed cases of each kind on every pull request; run this one for an hour or more after
# changing the Odin pin (its core:image decodes PNG and JPEG) or a decoder in picture-decoder/.
#
# It changes the test pictures at random (dev/tools/picture-fuzz) and decodes them in a build
# with AddressSanitizer, GIFs also as they are played, six workers at a time. A picture that
# crashes goes into KEEP_DIR (the current folder), with the report. The system's libwebp is not
# built with the sanitizer, so there only a crash shows.
#
# Needs odin and compiler-rt, so run it in the dev image:
#
#     ./dev.sh shell dev/picture-fuzz.sh [SECONDS] [FIRST_CASE] [KEEP_DIR]
#
# (default: 600 seconds from a random case)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
seconds=${1:-600}
first=${2:-$((RANDOM * 32768 * 32768 + RANDOM * 32768 + RANDOM))}
batch=100000
crashes_max=20 # then something is so wrong that more of them tell nothing new
keep_dir=${3:-$PWD}
work_dir=$(mktemp -d -t haychat-picture-fuzz.XXXXXX)
trap 'rm -rf "$work_dir"' EXIT

echo "==> building dev/tools/picture-fuzz"
cd "$repo_dir"
odin build dev/tools/picture-fuzz -o:speed -sanitize:address -out:"$work_dir/picture-fuzz"
export ASAN_OPTIONS=detect_leaks=0 # a decoder leaves its memory to the end of its process

worker() {
	local kind=$1 case=$first batches=0 crashes=0 status number
	while ((SECONDS < end && crashes < crashes_max)); do
		status=0
		timeout $((end - SECONDS + 1)) "$work_dir/picture-fuzz" "$kind" "$case" "$batch" \
			"$work_dir/$kind.number" >"$work_dir/$kind.log" 2>&1 || status=$?
		grep ' cases from ' "$work_dir/$kind.log" || true
		batches=$((batches + 1))
		if ((status != 0 && status != 124)); then
			crashes=$((crashes + 1))
			number=$(cat "$work_dir/$kind.number" || true)
			if [[ -z $number ]]; then
				cat "$work_dir/$kind.log" >&2
				return 1 # it did not get as far as a picture
			fi
			"$work_dir/picture-fuzz" save "$kind" "$number" "$keep_dir/$kind-$number" || true
			cp "$work_dir/$kind.log" "$keep_dir/$kind-$number.log"
			echo "$kind: case $number crashed, see $keep_dir/$kind-$number.log"
			# The rest of the batch has not been tried.
			case=$((number + 1))
		else
			case=$((case + batch))
		fi
	done
	echo "$kind: $batches batches of up to $batch cases, $crashes crashes"
	((crashes == 0))
}

echo "==> $seconds seconds from case $first"
end=$((SECONDS + seconds))
workers=()
for kind in png jpeg gif webp header profile; do
	worker "$kind" &
	workers+=($!)
done
failed=0
for worker in "${workers[@]}"; do
	wait "$worker" || failed=1
done
exit "$failed"
