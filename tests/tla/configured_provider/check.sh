#!/bin/sh
set -eu
cd "$(dirname "$0")"
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
ConfiguredRequest configured-request -
ConfiguredRequest configured-request-deep -
ConfiguredRequest configured-request-today ConfiguredEffortSent
ConfiguredRequest configured-request-mutation-owned-key OwnedKeysKeepFxValue
ConfiguredRequest configured-request-mutation-undeclared-effort EffortOnlyWhenDeclared
ConfiguredRequest configured-request-mutation-request-beats-level LevelBeatsRequest
ConfiguredRequest configured-request-mutation-silent-drop IgnoredEffortNoticed
ConfiguredRequest configured-request-mutation-notice-repeats NoticeOncePerSession
ConfiguredRequest configured-request-mutation-notice-always NoticeOnlyWhenIgnored
ConfiguredRequest configured-request-mutation-wrong-limit-field LimitInConfiguredField
ConfiguredRequest configured-request-mutation-no-cap AtMostTwoNotesInARow
ConfiguredRequest configured-request-mutation-resend-again NeverLowTwiceInARow

ConfiguredCatalog configured-catalog -
ConfiguredCatalog configured-catalog-today FetchOnAsks
ConfiguredCatalog configured-catalog-mutation-probe-when-off NoRequestWhenOff
ConfiguredCatalog configured-catalog-mutation-wrong-token TokenStaysWithItsConnection
ConfiguredCatalog configured-catalog-mutation-stale-reply ShownBelongsToSelected
ConfiguredCatalog configured-catalog-mutation-drop-declared DeclaredAlwaysShown
ConfiguredCatalog configured-catalog-mutation-failure-keeps-list FallbackIsDeclared
ConfiguredCatalog configured-catalog-mutation-silent-failure FailureSaysSo
ConfiguredCatalog configured-catalog-mutation-no-deadline temporal

ConfiguredDeadlines configured-deadlines -
ConfiguredDeadlines configured-deadlines-today NeverPastConfigured
ConfiguredDeadlines configured-deadlines-today-slow-server NeverBeforeConfigured
ConfiguredDeadlines configured-deadlines-mutation-early NeverBeforeConfigured
ConfiguredDeadlines configured-deadlines-mutation-stall-counts-whole-response NeverBeforeConfigured
ConfiguredDeadlines configured-deadlines-mutation-no-stall-bound NeverPastConfigured
ConfiguredDeadlines configured-deadlines-mutation-unnamed-failure FailureNamesItsWait

ConfiguredResume configured-resume -
ConfiguredResume configured-resume-today ChangedBindingSaysSo
ConfiguredResume configured-resume-mutation-sends HistoryStaysOnItsBinding
ConfiguredResume configured-resume-mutation-strict UnchangedBindingResumes

ConfiguredAuth configured-auth-design-a -
ConfiguredAuth configured-auth-design-b -
ConfiguredAuth configured-auth-design-b-deep -
ConfiguredAuth configured-auth-today TokenFromHelper
ConfiguredAuth configured-auth-today-revoked RejectedOnlyAfterRefresh
ConfiguredAuth configured-auth-today-waiter NoLostDelivery
ConfiguredAuth configured-auth-today-collect-expired NoExpiredTokenSent
ConfiguredAuth configured-auth-today-shutdown NoRunAfterShutdown
ConfiguredAuth configured-auth-mutation-shutdown-keeps-run NoRunAfterShutdown
ConfiguredAuth configured-auth-design-b-await -
ConfiguredAuth configured-auth-today-await NoRunAfterShutdown
ConfiguredAuth configured-auth-mutation-commit-no-recheck NoRunAfterShutdown
ConfiguredAuth configured-auth-mutation-shutdown-no-wait ShutdownWaits
ConfiguredAuth configured-auth-mutation-no-single-flight OneRunPerConnection
ConfiguredAuth configured-auth-mutation-refresh-loop RefreshCapped
ConfiguredAuth configured-auth-mutation-resend-same ResendHasNewToken
ConfiguredAuth configured-auth-mutation-send-expired NoExpiredTokenSent
ConfiguredAuth configured-auth-mutation-no-deadline temporal
ConfiguredAuth configured-auth-mutation-orphan-helper NoOrphanRun
ConfiguredAuth configured-auth-mutation-shared-cache TokenStaysWithItsConnection
ConfiguredAuth configured-auth-mutation-silent-failure FailureSaysSo
ConfiguredAuth configured-auth-mutation-rejoin-no-run WaitingHasRun
ConfiguredAuth configured-auth-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
ConfiguredAuth configured-auth-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
VERDICTS
