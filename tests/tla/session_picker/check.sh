#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF2
SessionOpen design-b -
SessionOpen current UiNeverSlow
SessionOpen design-a NoWorkerReadsAppState
SessionOpen mutant-install-after-cancel NoHalfOpen
SessionOpen mutant-second-enter OneOpen
SessionOpen mutant-esc-frees-worker-result NoUseAfterFree
SessionOpen mutant-drop-keeps-lock LocksOwned
SessionOpen mutant-pending-starts-early NoUseAfterFree
SessionOpen mutant-notice-to-shell OldKeptUntilInstall
SessionOpen mutant-theme-during-finalize NoWorkerReadsAppState
SessionOpen mutant-shell-freed-before-join ShellOutlivesWorker
SessionOpen mutant-failure-on-selection FailureOnItsRow
SessionOpen mutant-hold-until-polled temporal
SessionOpen mutant-switch-keeps-picker temporal
SessionOpen mutant-card-keeps-picker temporal
SessionOpen mutant-footer-keeps-open OpenNeedsPicker
SessionOpen simulate-ideal simulate $sim
SessionOpen simulate-nonideal simulate $sim
EOF2
