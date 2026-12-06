#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
Doctor doctor -
Doctor doctor-cap -
Doctor doctor-mutation-no-flag NoTornReport
Doctor doctor-mutation-join temporal
Doctor doctor-mutation-no-kill temporal
Doctor doctor-mutation-no-group NoChildAfterExit
Doctor doctor-mutation-group-only NoChildAfterExit
Doctor doctor-mutation-no-cancel temporal
Doctor doctor-mutation-no-join NoTaskAfterReport
Doctor doctor-mutation-no-stop-check NoStartAfterSignalSeen
Doctor doctor-mutation-handler-exits NoChildAfterExit
Doctor doctor-mutation-no-cap CapHolds
VERDICTS
