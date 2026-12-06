#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'EOF'
Journal Journal - -deadlock
ToolReplay ToolReplay - -deadlock
ParallelBatch ParallelBatch - -deadlock
Fencing Fencing - -deadlock
Inbox Inbox - -deadlock
Resumption Resumption - -deadlock
Resumption Resumption-each AtMostOneNotice -deadlock
Resumption Resumption-moved SavedOnlyGrows -deadlock
SnapshotTail SnapshotTail - -deadlock
EOF
