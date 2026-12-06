#!/bin/sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

echo "== UiStreamOrder"
tlc_verdicts "$@" <<'VERDICTS'
UiStreamOrder UiStreamOrder -
UiStreamOrder UiStreamOrder-InOrderLanding -
UiStreamOrder UiStreamOrder-IdOrderReader -
UiStreamOrder UiStreamOrder-ParallelMulti DeliveredInOrder
UiStreamOrder UiStreamOrder-ParallelMultiGap LandedIsPrefix
UiStreamOrder UiStreamOrder-Reach NotAllDelivered
VERDICTS
