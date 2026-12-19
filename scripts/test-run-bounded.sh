#!/usr/bin/env bash
# Checks for scripts/run-bounded.sh. Needs no toolchain; runs on macOS and Linux.
set -euo pipefail

bounded="$(cd "$(dirname "$0")" && pwd)/run-bounded.sh"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

fail() {
	echo "FAIL: $1" >&2
	exit 1
}

expect_status() {
	local want=$1 got=0
	shift
	"$bounded" "$@" >"$scratch/out" 2>&1 || got=$?
	[ "$got" -eq "$want" ] || fail "'$*' exited $got, expected $want: $(cat "$scratch/out")"
}

expect_status 0 5 true
expect_status 3 5 bash -c 'exit 3'
expect_status 64 nonsense true

# A stalled grandchild is reported, then killed along with its parent.
expect_status 124 1 bash -c "sleep 60 & echo \$! >'$scratch/pid'; wait"
grep -q "exceeded its 1s budget" "$scratch/out" || fail "no budget message"
grep -q "sleep 60" "$scratch/out" || fail "stalled process not listed"
# An unreaped zombie counts as dead; the kill may take a moment to land.
sleep 1
state=$(ps -o stat= -p "$(cat "$scratch/pid")" 2>/dev/null || true)
if [ -n "$state" ] && [ "${state#Z}" = "$state" ]; then
	fail "grandchild survived the timeout"
fi

echo "run-bounded: ok"
