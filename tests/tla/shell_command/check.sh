#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'EOF'
GitAdmission git-admission - -deadlock
GitAdmission git-admission-mutation HoldSafety -deadlock
GitAdmission git-admission-capture-mutation CaptureNeverFires -deadlock
GitAdmission git-admission-capture-index-mutation CaptureLeavesUserIndex -deadlock
ShellContract proposed -
ShellContract current-holds -
ShellContract current-completeness Completeness
ShellContract current-history HistoryFidelity
ShellContract current-zsh ZshForgiving
ShellContract mutant-admission-raw AdmissionConsistency
ShellContract mutant-guess Exactness
FailureStreak failure-streak - -deadlock
FailureStreak failure-streak-current EditedRetryContinues -deadlock
FailureStreak failure-streak-mutant-any-write BlindLoopBounded -deadlock
FailureStreak failure-streak-mutant-late BlindLoopBounded -deadlock
FailureStreak failure-streak-mutant-early StopsOnlyAfterLimit -deadlock
EOF
