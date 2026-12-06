#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
GeminiDpopRefresh design-a -
GeminiDpopRefresh design-a-no-rotate -
GeminiDpopRefresh design-b-no-rotate SignOutSticks
GeminiDpopRefresh design-b-rotate SignOutSticks
GeminiDpopRefresh mutant-unbounded-nonce-retry NonceRetryAtMostOnce
GeminiDpopRefresh mutant-clear-on-offline ClearOnlyWithCause
GeminiDpopRefresh mutant-decide-outside-lock NoSpentRefresh
GeminiDpopRefresh mutant-signout-unlocked SignOutSticks
GeminiDpopRefresh simulate-ideal simulate $sim
GeminiDpopRefresh simulate-nonideal simulate $sim
EOF
