#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
AcpEof current NoWaitAfterEof
AcpEof design-a -
AcpEof design-b -
AcpEof design-a-libfx -
AcpEof mutant-eof-cancels EofLeavesRunningTurnOpen
AcpEof mutant-eof-closes-cancelled CancelledNeverLeftOpen
AcpEof mutant-no-check NoWaitAfterEof
AcpEof mutant-unlocked NoWaitAfterEof
AcpEof mutant-cancel-latch ClientStillServed
AcpEof mutant-b-no-loop NoWaitAfterEof
AcpEof mutant-drop-answered AnsweredNeverEndsCancelled
AcpEof simulate-ideal simulate $sim
AcpEof simulate-nonideal simulate $sim
CatalogWait catalog-wait-current temporal
CatalogWait catalog-wait-design -
CatalogWait catalog-wait-mutant-eof-ignored temporal
CatalogWait catalog-wait-mutant-skip-buffered temporal
CatalogWait catalog-wait-mutant-no-join OneReader
CatalogWait catalog-wait-mutant-drop-buffered InOrder
CatalogWait catalog-wait-mutant-any-cancel OnlyItsCancel
CatalogWait catalog-wait-mutant-reread-after-end deadlock
EOF
