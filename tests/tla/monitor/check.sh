#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
Monitor current -
Monitor mutant-ignore-gap GapKept
Monitor mutant-wake-quiet NoQuietWake
Monitor mutant-no-dedupe NoRepeatWake
Monitor mutant-event-after-end EndIsLast
Monitor mutant-unbounded-held HeldBounded
Monitor mutant-post-when-full OneQueued
Monitor mutant-lose-count DropCounted
VERDICTS
