#!/usr/bin/env bash
set -euo pipefail

# Looks for pictures that crash the decoders (#142), for as long as you like. check.sh runs
# 100,000 fixed cases of each kind on every pull request; run this one for an hour or more after
# changing the Odin pin (its core:image decodes PNG and JPEG) or a decoder in picture-decoder/.
#
# It changes the test pictures at random (dev/tools/picture-fuzz) and decodes them in a build
# with AddressSanitizer, five workers at a time. A picture that crashes is kept, with the
# report. The system's libwebp is not built with the sanitizer, so there only a crash shows.
#
# Needs odin and compiler-rt, so run it in the dev image:
#
#     ./dev.sh shell dev/picture-fuzz.sh [SECONDS] [FIRST_CASE]   (default 600 and a random one)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
seconds=${1:-600}
first=${2:-$((RANDOM * 32768 * 32768 + RANDOM * 32768 + RANDOM))}
batch=100000
work_dir=$(mktemp -d -t haychat-picture-fuzz.XXXXXX)
end=$((SECONDS + seconds))

echo "==> building dev/tools/picture-fuzz"
cd "$repo_dir"
odin build dev/tools/picture-fuzz -o:speed -sanitize:address -out:"$work_dir/picture-fuzz"
export ASAN_OPTIONS=detect_leaks=0 # a decoder leaves its memory to the end of its process

worker() {
	local kind=$1 case=$first batches=0 crashes=0 status
	while ((SECONDS < end)); do
		status=0
		timeout $((end - SECONDS + 1)) "$work_dir/picture-fuzz" "$kind" "$case" "$batch" \
			"$work_dir/$kind.case" >"$work_dir/$kind.log" 2>&1 || status=$?
		grep ' took ' "$work_dir/$kind.log" || true
		if ((status != 0 && status != 124)); then
			crashes=$((crashes + 1))
			cp "$work_dir/$kind.case" "$work_dir/crash-$kind-$crashes"
			cp "$work_dir/$kind.log" "$work_dir/crash-$kind-$crashes.log"
			echo "$kind: crash $crashes, see $work_dir/crash-$kind-$crashes.log"
		fi
		case=$((case + batch))
		batches=$((batches + 1))
	done
	echo "$kind: $batches batches of up to $batch cases, $crashes crashes"
	((crashes == 0))
}

echo "==> $seconds seconds from case $first"
workers=()
for kind in png jpeg gif webp header; do
	worker "$kind" &
	workers+=($!)
done
failed=0
for worker in "${workers[@]}"; do
	wait "$worker" || failed=1
done
if ((failed == 0)); then
	rm -rf -- "$work_dir"
fi
exit "$failed"
