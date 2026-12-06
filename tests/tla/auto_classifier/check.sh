#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
ReviewPacket review-packet -
ReviewPacket review-packet-today-reject ReviewNeverRejected
ReviewPacket review-packet-today-restore NoReasoningToReviewer
ReviewPacket review-packet-placeholder-if-empty-counts -
ReviewPacket review-packet-mutation-placeholder NoReasoningToReviewer
ReviewPacket review-packet-mutation-replay NoReasoningToReviewer
ReviewPacket review-packet-mutation-core-text-only SharedPacketsUnchanged
ReviewWait review-wait -
ReviewWait review-wait-hold-child NoSilentHold
ReviewWait review-wait-today NoSilentHold
ReviewWait review-wait-mutation-retry-permanent NoRetryAfterPermanent
ReviewWait review-wait-mutation-asks-model OnlyPersonOrParentAsked
ReviewWait review-wait-mutation-parent-word RunsOnlyApproved
ReviewWait review-wait-mutation-unbounded RetriesBounded
ReviewWait review-wait-mutation-runs-unavailable RunsOnlyApproved
ReviewWait review-wait-mutation-no-review-again ReviewsAgain
TrustedContext trusted-context-b -
TrustedContext trusted-context-a -
TrustedContext trusted-context-today TrustOnlyUser
TrustedContext trusted-context-today-3382 TrustOnlyUser
TrustedContext trusted-context-a-refresh-blind TrustOnlyUser
TrustedContext trusted-context-b-skip-rule TrustOnlyUser
TrustedContext trusted-context-b-queued-report TrustOnlyUser
TrustedContext trusted-context-b-continued-report TrustOnlyUser
TrustedContext trusted-context-b-trust-none OwnRequestTrusted
TrustedContext trusted-context-b-simulate simulate -simulate num=20000 -depth 30 -seed 1
VERDICTS
