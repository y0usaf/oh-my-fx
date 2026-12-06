#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
CompactionProgress compaction-progress -
CompactionProgress compaction-progress-deep -
CompactionProgress compaction-progress-today WaitingMoves
CompactionProgress compaction-progress-mutation-ask-resets CountNeverFalls
CompactionProgress compaction-progress-mutation-no-rebase AskKeepsTheCount
CompactionProgress compaction-progress-mutation-thaw OnlyNotesMoveAfterNotes
CompactionProgress compaction-progress-mutation-unbounded WaitIsBounded
CompactionProgress compaction-progress-mutation-no-cap FullOnlyWhenSaving
CompactionProgress compaction-progress-mutation-keeps-old StartsClean
CompactionProgress compaction-progress-mutation-clock-back CountNeverFalls
CompactionProgress compaction-progress-mutation-jump-counts JumpEarnsNothing
VERDICTS
