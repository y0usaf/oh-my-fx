#!/bin/sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/spec"
. ../../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
MCAgentsMenu agents-menu -
MCAgentsMenu agents-menu-three -
MCAgentsMenu agents-menu-drive -
MCAgentsMenu agents-menu-mutation-move-only PreviewOnMove
MCAgentsMenu agents-menu-mutation-search-stays PreviewOnSearch
MCAgentsMenu agents-menu-mutation-up-stays UpOnTopCloses
MCAgentsMenu agents-menu-mutation-close-parent CloseShowsRowAbove
MCAgentsMenu agents-menu-mutation-back-stays BackToOrigin
MCAgentsMenu agents-menu-mutation-paste-back ScreenOnlyOnKeys
MCAgentsMenu agents-menu-mutation-stale-origin OriginListed
MCAgentsMenu agents-menu-mutation-enter-noop EnterShowsSelection
MCAgentsMenu agents-menu-mutation-open-first OpensOnScreen
MCAgentsMenu agents-menu-mutation-row SelectionKept
MCAgentsMenu agents-menu-mutation-stale-sel SelListed
MCAgentsMenu agents-menu-mutation-run-closes RunNeverCloses
MCRowOrder row-order -
MCRowOrder row-order-mutation-worker-flag IdleRowIsApplied
MCRowOrder row-order-mutation-worker-flag-flip PlaceChangesWithLabel
MCRowOrder row-order-mutation-end-sorts PlaceIgnoresEnd
MCRowOrder row-order-mutation-end-sticks EndIsOfAppliedTurn
MCRowOrder row-order-mutation-restart-forgets RestartKeepsLabel
VERDICTS
