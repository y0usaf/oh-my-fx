#!/bin/sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
ProviderCompaction provider-compaction - -deadlock
ProviderCompaction provider-compaction-deep - -deadlock
ProviderCompaction provider-compaction-today NoDroppedReasoning -deadlock
ProviderCompaction provider-compaction-mutation-fallback-keeps NoDroppedReasoning -deadlock
ProviderCompaction provider-compaction-mutation-switch-sends-block Readable -deadlock
ProviderCompaction provider-compaction-mutation-whole-forgets-task TaskKept -deadlock
ProviderCompaction provider-compaction-mutation-keeps-foreign-reasoning NoDroppedReasoning -deadlock
ProviderCompaction provider-compaction-effort - -deadlock
ProviderCompaction provider-compaction-effort-switch - -deadlock
ProviderCompaction provider-compaction-mutation-kept-redecide FinishedUpdatesStay -deadlock
ProviderCompaction provider-compaction-mutation-ignores-block RunsAsAsked -deadlock
ProviderCompaction provider-compaction-unbound - -deadlock
ProviderCompaction provider-compaction-mutation-summary-keeps-bound NoDroppedReasoning -deadlock
ProviderCompaction provider-compaction-mutation-resend-drops-more NoDroppedReasoning -deadlock
ProviderCompaction provider-compaction-refold - -deadlock
ProviderCompaction provider-compaction-mutation-refold-keeps-bound SentAfterRead -deadlock
ProviderCompaction provider-compaction-mutation-refold-misses-open-turn SentAfterRead -deadlock
ProviderCompaction provider-compaction-mutation-blocked-refold-sends SentAfterRead -deadlock
ProviderCompaction provider-compaction-refold-effort - -deadlock
CompactionCancel compaction-cancel - -deadlock
CompactionCancel compaction-cancel-today FinishedKept -deadlock
CompactionCancel compaction-cancel-mutation-saves-at-request PromptKept -deadlock
CompactionCancel compaction-cancel-mutation-drops-finished FinishedKept -deadlock
CompactionCancel compaction-cancel-mutation-build-checks-only NothingSentAfterCancel -deadlock
CompactionCancel compaction-cancel-save-fault - -deadlock
CompactionCancel compaction-cancel-save-fault-today FaultSaysReopen -deadlock
CompactionCancel compaction-cancel-mutation-fault-writes NoWriteAfterFault -deadlock
CompactionCancel compaction-cancel-mutation-fault-retry FaultSaysReopen -deadlock
CompactionCancel compaction-cancel-mutation-fault-again-retry FaultSaysReopen -deadlock
VERDICTS
