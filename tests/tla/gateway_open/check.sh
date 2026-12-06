#!/bin/sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
OpenCancel open-cancel -
OpenCancel open-cancel-today temporal
OpenCancel open-cancel-mutation-no-close temporal
OpenCancel open-cancel-mutation-not-atomic temporal
OpenCancel open-cancel-mutation-no-stop-connect temporal
OpenCancel open-cancel-mutation-free-on-return NoFreeUnderJob
VERDICTS
