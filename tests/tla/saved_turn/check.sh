#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
SavedTurn saved-turn -
SavedTurn saved-turn-today NotesFirst
SavedTurn saved-turn-hook-context-today NextExtendsLast
SavedTurn saved-turn-double-trail RequestsExtend
SavedTurn saved-turn-mutation-notice-inline ResultsTogether
SavedTurn saved-turn-mutation-notice-plain NothingDropped
SavedTurn saved-turn-mutation-review-plain NothingDropped
SavedTurn saved-turn-mutation-hook-plain NothingDropped
SavedTurn saved-turn-mutation-steering-first RoundTrip
SavedTurn saved-turn-mutation-prefix-dropped NothingDropped
VERDICTS
