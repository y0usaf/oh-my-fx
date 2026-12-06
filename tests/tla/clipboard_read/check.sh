#!/bin/sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
ClipboardRead clipboard-read -
ClipboardRead clipboard-read-blocking LoopNeverWaits
ClipboardRead clipboard-read-blocking-keys temporal
ClipboardRead clipboard-read-mutation-no-guard OneChild
ClipboardRead clipboard-read-mutation-no-timeout temporal
ClipboardRead clipboard-read-mutation-no-cancel ShutdownNeverWaitsForDeadline
ClipboardRead clipboard-read-mutation-screen-agent ImageToRequester
ClipboardRead clipboard-read-mutation-drop-hidden DropOnlyWhenClosed
ClipboardRead clipboard-read-mutation-no-forget ImageToRequester
ClipboardRead clipboard-read-mutation-no-forget-first NothingIntoClosed
ClipboardRead clipboard-read-mutation-no-borrow-check PickerComposerUntouched
ClipboardRead clipboard-read-mutation-no-handoff-check NoSwapDuringHandoff
ClipboardRead clipboard-read-mutation-silent-drop EveryReadSettles
ClipboardRead clipboard-read-mutation-text-to-screen ImageToRequester
ClipboardRead clipboard-read-mutation-paste-reads-text PasteStaysImageOnly
TraceClipboardRead trace-image -
TraceClipboardRead trace-timeout -
TraceClipboardRead trace-quit -
TraceClipboardRead trace-no-image -
TraceClipboardRead trace-paste-text deadlock
TraceClipboardRead trace-silent-paste deadlock
TraceClipboardRead trace-stalled deadlock
VERDICTS
