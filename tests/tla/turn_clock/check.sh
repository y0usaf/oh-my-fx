#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
TurnClock turn-clock -
TurnClock turn-clock-deep -
TurnClock turn-clock-today CompactionTimeExcluded
TurnClock compaction-clock-today CompactionCountsFromZero
TurnClock turn-clock-mutation-no-shift TurnClockCountsWork
TurnClock turn-clock-mutation-visible-holds RunsWhenNothingWaits
TurnClock turn-clock-mutation-stage-restart CompactionCountsFromZero
TurnClock turn-clock-mutation-falls CountNeverFalls
TurnClock turn-clock-mutation-no-cap FullOnlyWhenSaving
TurnClock turn-clock-mutation-stale-applies CountIsThisCompactions
TurnClock turn-clock-mutation-keeps-old CountIsThisCompactions
VERDICTS
