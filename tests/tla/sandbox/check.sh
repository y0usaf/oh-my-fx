#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
SandboxProvider sandbox-provider -
SandboxProvider sandbox-isolated -
SandboxProvider grace-today NoOrphanAfterStop
SandboxProvider mutation-local-fallback NoLocalFallback
SandboxProvider mutation-grant-any-placement GrantPerPlacement
SandboxProvider mutation-tty-placed TtyNeverPlaced
SandboxProvider mutation-isolated-keys IsolatedNoKeys
SandboxProvider mutation-overwrite-local NoLostLocalEdit
SandboxProvider mutation-trust-missing HonestResult
SandboxProvider mutation-no-timeout OrphanBounded
SandboxProvider mutation-skip-cleanup IsolatedCleanedUp
VERDICTS
