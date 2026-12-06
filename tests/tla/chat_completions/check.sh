#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
ChatStream chat-stream -
ChatStream chat-stream-today BenignNeverFails
ChatStream chat-stream-old-model EmptyModelAccepted
ChatStream chat-stream-old-function-call PlaceholderAccepted
ChatStream chat-stream-old-eof EndAfterFinishCompletes
ChatStream chat-stream-old-reason TrailerReasonOptional
ChatStream chat-stream-mutation-eof-any-phase CutStreamsFail
ChatStream chat-stream-mutation-skip-models IdentityHeld
ChatStream chat-stream-mutation-accept-call LegacyCallRefused
ChatStream chat-stream-mutation-late-content TrailerCarriesNoContent
ChatStream chat-stream-mutation-no-usage TrailerCarriesUsage
ChatStream chat-stream-mutation-skip-tools ToolsMatchReason
VERDICTS
