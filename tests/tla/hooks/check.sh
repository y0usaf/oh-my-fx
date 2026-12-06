#!/bin/sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
HookTurn hook-turn -
HookTurn hook-turn-deep -
HookTurn hook-turn-mutation-no-stop-cap StopCapBound
HookTurn hook-turn-mutation-model-after-cancel NoWorkAfterCancel
HookTurn hook-turn-mutation-run-after-cancel NoWorkAfterCancel
HookTurn hook-turn-mutation-fail-allows ToolRunsWithGrant
HookTurn hook-turn-mutation-no-retry-cap RetryCapBound
FolderTrust folder-trust -
FolderTrust folder-trust-mutation-skip-surface NoRepoHookInUntrustedFolder
FolderTrust folder-trust-mutation-check-at-load NoRepoHookInUntrustedFolder
FolderTrust folder-trust-mutation-approve-now NoHookFromChangedFile
FolderTrust folder-trust-mutation-changed-passes ChangedGuardDenies
VERDICTS
