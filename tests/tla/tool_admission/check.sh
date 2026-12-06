#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
CommandEnvironment command-environment -
CommandEnvironment command-environment-today ReviewerSeesInterpreter
CommandEnvironment command-environment-mutation-unwired ReviewerSeesInterpreter
CommandEnvironment command-environment-mutation-no-startup StartupDisclosed
CommandEnvironment command-environment-mutation-unnamed-complete UnnamedShellNeverRuns
CommandEnvironment command-environment-mutation-review-set ReviewSetUnchanged
VERDICTS
