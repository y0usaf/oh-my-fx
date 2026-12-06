#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
RexRename rex-rename -
RexRename rex-rename-deep -
RexRename rex-rename-mutation-start-without-await AtMostOneTask
RexRename rex-rename-mutation-end-without-lock NewestApplied
RexRename rex-rename-mutation-end-without-lock-waiting WaitingOnlyWhileRunning
RexRename rex-rename-mutation-apply-after-stop NoApplyAfterStop
VERDICTS
