#!/usr/bin/env bash
set -euo pipefail

# The project's rules that neither the compiler nor a test sees (dev/tools/repo-lint), in about a
# second after the first build. Needs only odin: on PATH, or the pinned one of ./build.sh in odin/.
#
# Usage: dev/lint.sh            check
#        dev/lint.sh --update   write dev/shapes.lock again after a version was raised

cd -- "$(dirname -- "$0")/.." >/dev/null
odin=$(command -v odin || true)
[[ -n "$odin" ]] || odin=odin/odin
binary=$(mktemp -t haychat-repo-lint.XXXXXX)
trap 'rm -f "$binary"' EXIT
"$odin" build dev/tools/repo-lint -vet -strict-style -out:"$binary"
"$binary" "$@"
