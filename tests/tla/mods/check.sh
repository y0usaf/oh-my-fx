#!/bin/sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
ModStore mods-current LoadsSeeCommitted
ModStore mods-design-a -
ModStore mods-design-b -
ModStore mods-mutant-a-no-lock LoadsSeeCommitted
ModStore mods-mutant-b-no-lock LoadsSeeCommitted
ModStore mods-mutant-b-gc-live LoadsSeeCommitted
ModStore mods-mutant-b-add-replaces OneAddWins
ModStore mods-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
ModStore mods-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
ModUse mods-use-link-files UseFindsFiles
ModUse mods-use-link-coherent UseIsCoherent
ModUse mods-use-pin -
ModUse mods-use-pin-deep -
ModUse mods-use-mutant-cleanup-ignores-pins UseFindsFiles
ModUse mods-use-mutant-no-check UseFindsFiles
ModUse mods-use-mutant-keeps-old-pin temporal
ModUse mods-use-mutant-no-reload temporal
ModServe mods-serve -
ModServe mods-serve-current temporal
ModServe mods-serve-crash-window DyingFindsFiles
ModServe mods-serve-mutant-no-collect-on-remove temporal
ModServe mods-serve-mutant-no-orphan-sweep temporal
ModServe mods-serve-mutant-release-on-reload ServersFindFiles
ModServe mods-serve-mutant-release-on-first-exit ServersFindFiles
ModServe mods-serve-mutant-outlives-reader ServersFindFiles
ModServe mods-serve-mutant-no-restart temporal
VERDICTS
