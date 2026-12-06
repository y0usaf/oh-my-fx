#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
TerminalHangup current-gone GoneIsQuiet
TerminalHangup current-nospin NoSpin
TerminalHangup design-a -
TerminalHangup design-b -
TerminalHangup mutant-a-no-init-hangup GoneIsQuiet
TerminalHangup mutant-a-no-pollnval NoSpin
TerminalHangup mutant-a-no-orphan GoneIsQuiet
TerminalHangup mutant-a-blind-eio OpenEioIsReported
TerminalHangup mutant-a-no-still-terminal GoneIsQuiet
TerminalHangup mutant-b-no-pollnval NoSpin
TerminalHangup mutant-b-no-exit-check GoneIsQuiet
TerminalHangup mutant-b-blind-eio OpenEioIsReported
TerminalHangup simulate-ideal simulate $sim
TerminalHangup simulate-nonideal simulate $sim
EOF
