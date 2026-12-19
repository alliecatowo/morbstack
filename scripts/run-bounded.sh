#!/usr/bin/env bash
# Run a command with a wall-clock budget. If the budget runs out, print the
# process tree (and, on macOS, a stack sample of any xctest process) before
# killing it, then exit 124. Only processes descended from the command are
# signalled.
#
# TestHangWatchdog covers the fixtures that opt in; this covers everything else,
# including a runner that hangs between tests (issue #51).
#
# usage: scripts/run-bounded.sh <seconds> <command> [args...]
set -euo pipefail

if [ "$#" -lt 2 ] || ! [[ "$1" =~ ^[1-9][0-9]*$ ]]; then
	echo "usage: $0 <seconds> <command> [args...]" >&2
	exit 64
fi
budget=$1
shift

# Prints the PID given and all of its descendants, children first.
tree() {
	local pid
	for pid in $(ps -A -o pid=,ppid= | awk -v parent="$1" '$2 == parent { print $1 }'); do
		tree "$pid"
	done
	echo "$1"
}

# Freezes each process before listing its children, so nothing can be spawned
# behind the walk and no PID can be reused before the kill. A process group is
# not enough: SwiftPM starts the test runner in its own.
freeze() {
	local pid
	kill -STOP "$1" 2>/dev/null || return 0
	for pid in $(ps -A -o pid=,ppid= | awk -v parent="$1" '$2 == parent { print $1 }'); do
		freeze "$pid"
	done
	echo "$1"
}

stop() {
	local pids
	pids=$(freeze "$child")
	# shellcheck disable=SC2086 # one argument per PID is intended
	kill -KILL $pids 2>/dev/null || true
}

diagnose() {
	local pid
	echo "error: '$*' exceeded its ${budget}s budget; process tree follows" >&2
	for pid in $(tree "$child"); do
		ps -o pid=,ppid=,etime=,stat=,command= -p "$pid" >&2 || true
	done
	command -v sample >/dev/null 2>&1 || return 0
	for pid in $(tree "$child"); do
		case "$(ps -o command= -p "$pid" 2>/dev/null || true)" in
		*xctest*) sample "$pid" 3 -mayDie >&2 || true ;;
		esac
	done
}

"$@" &
child=$!
trap 'stop; exit 130' INT
trap 'stop; exit 143' TERM

deadline=$((SECONDS + budget))
while kill -0 "$child" 2>/dev/null; do
	if [ "$SECONDS" -ge "$deadline" ]; then
		diagnose "$@"
		stop
		exit 124
	fi
	sleep 1
done
wait "$child"
