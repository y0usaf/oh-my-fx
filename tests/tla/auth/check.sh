#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
SharedLoginRefresh SharedLoginRefresh -
SharedLoginRefresh SharedLoginRefresh.stress -
SharedLoginRefresh SharedLoginRefresh-mutant-always-rotate NoRedundantRotation
SharedLoginRefresh SharedLoginRefresh-mutant-decide-outside-lock NoRedundantRotation
SharedLoginRefresh SharedLoginRefresh-mutant-adopt-expired AdoptOnlyLive
SharedLoginRefresh SharedLoginRefresh-witness-shared-rotation NoSharedRotation
SharedLoginRefresh SharedLoginRefresh-witness-adoption NoAdoption
SubscriptionRefresh refresh -
SubscriptionRefresh refresh-today-late-clear NoDoubleFree
SubscriptionRefresh refresh-today-checked-deadline NoAbort
SubscriptionRefresh refresh-today-plain-skew NoAbort
SubscriptionRefresh refresh-mutation-keep-login BadReplySignsOut
SubscriptionRefresh refresh-mutation-old-token RotatedTokenSaved
SubscriptionRefresh refresh-mutation-wrap-skew SendReadsExpiry
VERDICTS
