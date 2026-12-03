#!/bin/sh
set -eu

cd "$(dirname "$0")"
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
QuietWait quiet-wait -
QuietWait quiet-wait-deep -
QuietWait quiet-wait-mutation-notice-any-quiet NoticeRule
QuietWait quiet-wait-mutation-notice-when-done NoticeRule
QuietWait quiet-wait-mutation-end-at-crossing NoEarlyEnd
QuietWait quiet-wait-mutation-cross-unarmed CrossingNeedsUnder
QuietWait quiet-wait-mutation-never-cross CrossingReported
QuietWait quiet-wait-mutation-steer-never-cross CrossingReported
QuietWait quiet-wait-mutation-no-rearm CrossingReported
QuietWait quiet-wait-mutation-ceiling-late WaitBounded
QuietWait quiet-wait-mutation-hold-ignored HeldWaitStaysOpen
VERDICTS
