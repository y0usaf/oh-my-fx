#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
Toolbox toolbox -
Toolbox toolbox-mutation-append-tool ToolsFixed
Toolbox toolbox-mutation-live-menu MenuFixed
Toolbox toolbox-mutation-menu-from-live MenuFixed
Toolbox toolbox-mutation-compact-resets-menu MenuFixed
Toolbox toolbox-mutation-compact-forgets-notes Informed
Toolbox toolbox-mutation-skip-admission RunNeedsAdmission
Toolbox toolbox-mutation-rerun-after-crash AtMostOnce
Toolbox toolbox-mutation-run-needs-open RunWorksWhenAllowed
Toolbox toolbox-mutation-hook-overrides-deny ConfiguredDenyWins
VERDICTS
