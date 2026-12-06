#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
TuiClose current-tty TtyRestored
TuiClose current-int-save CloseSavesRequest
TuiClose design-a -
TuiClose design-b -
TuiClose mutant-a-no-tty TtyRestored
TuiClose mutant-a-early-uninstall TtyRestored
TuiClose mutant-a-minimal-handler CloseSavesRequest
TuiClose mutant-a-int-uninstall ShutdownNotCut
TuiClose mutant-a-no-once OneCloser
TuiClose mutant-b-cancel CloseSavesRequest
TuiClose mutant-b-no-guard ShutdownNotCut
TuiClose mutant-b-no-tty TtyRestored
TuiClose simulate-ideal simulate $sim
TuiClose simulate-nonideal simulate $sim
TuiClose simulate-ideal-b simulate $sim
TuiClose simulate-nonideal-b simulate $sim
HangupClose hangup-current RunningResumes
HangupClose hangup-design-a -
HangupClose hangup-design-b IdleCloseIsGraceful
HangupClose hangup-mutant-close-skips-children RunningResumes
HangupClose hangup-limit-finished FinishedCommitted
HangupClose hangup-simulate simulate $sim
EOF
