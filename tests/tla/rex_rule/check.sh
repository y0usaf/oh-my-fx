#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
RexRule design -
RexRule design-three -
RexRule mutant-line-first NoDanglingRequire
RexRule mutant-rollback-order NoDanglingRequire
RexRule mutant-no-lock OneWriter
RexRule mutant-ignore-removal NoReAddAfterRemoval
RexRule mutant-double-line AtMostOneLine
RexRule mutant-restore-backup UserTextKept
RexRule simulate-ideal simulate $sim
RexRule simulate-nonideal simulate $sim
EOF
