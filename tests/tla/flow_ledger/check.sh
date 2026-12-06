#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 30 -seed 1"
tlc_verdicts "$@" <<CHECKS
FlowLedger design -
FlowLedger design-noshell -
FlowLedger design-tiny -
FlowLedger design-live -
FlowLedger design-tall -
FlowLedger design-tall-live -
FlowLedger current LiveShown
FlowLedger main FrameBudget
FlowLedger mutant-count-written LedgerExact
FlowLedger mutant-start-below-top ScrollbackOrdered
FlowLedger mutant-publish-mutable ScrollbackOrdered
FlowLedger mutant-alt-write LedgerExact
FlowLedger mutant-drop-debt LedgerExact
FlowLedger mutant-spin NoBusyFrames
FlowLedger mutant-recover-holds NoBusyFrames
FlowLedger mutant-recut-drops-behind temporal
FlowLedger mutant-reset-resends NoBusyFrames
FlowLedger mutant-partial-counts-plan LedgerExact
FlowLedger mutant-partial-drops-debt LedgerExact
FlowLedger mutant-partial-moves-view LiveShown
FlowLedger mutant-partial-scrolls-screen ScrollbackOrdered
FlowLedger mutant-no-progress temporal
FlowLedger mutant-stale-prepare LiveShown
FlowLedger mutant-pacing-flag temporal
FlowLedger mutant-prepare-all FramePrepareBound
FlowLedger design-keys -
FlowLedger main-keys KeyWaitsForOneSlice
FlowLedger mutant-slice-ignores-keys KeyWaitsForOneSlice
OwedQueue owed-design -
OwedQueue owed-mutant-replace OwedInOrder
OwedQueue owed-mutant-progress-appends ProgressBounded
OwedQueue owed-mutant-drain-needs-frame temporal
FlowLedger simulate-ideal simulate $sim
FlowLedger simulate-nonideal simulate $sim
CHECKS
