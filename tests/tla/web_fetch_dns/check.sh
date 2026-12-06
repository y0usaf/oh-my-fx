#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
WebFetchDns current CancelIsPrompt
WebFetchDns design-a CancelIsPrompt
WebFetchDns design-a-interruptible -
WebFetchDns design-b -
WebFetchDns mutant-a-no-check CancelIsPrompt
WebFetchDns mutant-b-caller-frees-early NoUseAfterReturn
WebFetchDns mutant-b-non-atomic NoUseAfterReturn
WebFetchDns mutant-b-reads-caller-flag NoUseAfterReturn
WebFetchDns mutant-b-no-deadline DeadlineStillWorks
WebFetchDns simulate-ideal simulate $sim
WebFetchDns simulate-nonideal simulate $sim
EOF
