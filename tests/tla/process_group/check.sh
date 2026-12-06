#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
ProcessGroup design -
ProcessGroup current NoGroupAfterEnd
ProcessGroup mutant-handler-ends NoGroupAfterEnd
ProcessGroup mutant-no-list-check PromptStop
ProcessGroup mutant-no-leave-check temporal
ProcessGroup mutant-leave-first NoGroupAfterEnd
ProcessGroup mutant-no-wait NoGroupAfterEnd
ProcessGroup mutant-no-stop-all NoGroupAfterEnd
ProcessGroup mutant-take-ignored IgnoredStaysIgnored
ProcessGroup mutant-restore-any ForeignKept
VERDICTS
