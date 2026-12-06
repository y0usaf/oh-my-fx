#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'CHECKS'
ClipboardRead ClipboardRead - -deadlock
ClipboardRead ClipboardRead-no_resync NoReplyInComposer -deadlock
ClipboardRead ClipboardRead-accept_idle_packets OneOutcomePerRequest -deadlock
ClipboardRead ClipboardRead-no_size_check ImageBounded -deadlock
ClipboardRead ClipboardRead-ask_while_pending OneOutcomePerRequest -deadlock
ClipboardRead ClipboardRead-no_mode_deadline temporal -deadlock
ClipboardRead ClipboardRead-resync_timeout NoReplyInComposer -deadlock
ClipboardRead ClipboardRead-type_stalled_start NoReplyInComposer -deadlock
ClipboardRead ClipboardRead-no_start_resync NoReplyInComposer -deadlock
PasteEvents PasteEvents - -deadlock
PasteEvents PasteEvents-paste_uses_current_owner PasteTextToRecordedOwner -deadlock
PasteEvents PasteEvents-no_exit_mode_reset ModeOffAfterExit -deadlock
PasteEvents PasteEvents-paste_attach_in_modal NoImageOutsideComposer -deadlock
PasteEvents PasteEvents-listing_while_busy_accepted OneRequestAtATime -deadlock
PasteEvents PasteEvents-no_reply_deadline temporal -deadlock
PasteEvents PasteEvents-rearm_after_denial DeniedStaysOff -deadlock
PasteEvents PasteEvents-ctrl_v_always_asks NoUnprovenCtrlVRead -deadlock
PasteEvents PasteEvents-dup_ok_busy OneSettlementPerPasteEvent -deadlock
PasteEvents PasteEvents-overlap_fails_listing temporal -deadlock
PasteEvents PasteEvents-passwordless_overlap_fails temporal -deadlock
PasteEvents PasteEvents-stray_fails_listing temporal -deadlock
PasteEvents PasteEvents-explicit_before_stray StrayNeverDiscardsListing -deadlock
PasteEvents PasteEvents-current-today temporal -deadlock
CHECKS
