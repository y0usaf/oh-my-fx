#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
GrokIdentity grok-identity -
GrokIdentity grok-identity-today UsableSignInCompletes
GrokIdentity grok-identity-today-refresh RefreshKeepsAccount
GrokIdentity grok-identity-mutation-unvalidated SavedAccountValid
GrokIdentity grok-identity-mutation-fields-always PersonalRefreshOmitsFields
GrokIdentity grok-identity-mutation-user-claim PersonalUsesUserinfo
VERDICTS
