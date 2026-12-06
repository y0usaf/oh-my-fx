#!/bin/sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
. ../lib/tlc.sh
tlc_find
tlc_verdicts "$@" <<'CHECKS'
FullDetailOrder FullDetailOrder -
FullDetailOrder PinTop PromptFirst
FullDetailOrder NeverSaved ReplayMatchesSaved
FullDetailOrder SavedAtCommit ReplayMatchesSaved
FullDetailOrder NoFailureSplit ReplayMatchesSaved
FullDetailOrder FailedTextAbove ReplayMatchesSaved
FullDetailOrder RowsAfterCancel ReplayMatchesSaved
FullDetailOrder TailOnly ReplayMatchesSaved
FullDetailOrder NoticeAboveEnd NoticeAfterEnd
FullDetailLog FullDetailLog -
FullDetailLog RecordsAfterSteering AppendOnly
RetryRows RetryRows -
RetryRows RetryShowAtFailure LiveMatchesReplay
RetryRows RetryStaleStamp RetryIsTrue
RetryRows RetryUnstampedCancel LiveMatchesReplay
RetryRows RetryNoSendItem CrashKeepsLive
RetryRows RetryShowBeforeSave CrashKeepsLive
RetryRows RetryPeekAtCompaction LiveMatchesReplay
CHECKS
