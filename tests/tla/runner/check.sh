#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
RunnerSetup runner-setup-one-call -
RunnerSetup runner-setup -
RunnerSetup runner-setup-sub -
RunnerSetup runner-setup-mutation-request-beats-floor IsolatedFloor
RunnerSetup runner-setup-mutation-request-beats-rule RuleWins
RunnerSetup runner-setup-mutation-fallback-local NoLocalFallback
RunnerSetup runner-setup-mutation-launch-without-consent NoCopyWithoutConsent
RunnerSetup runner-setup-mutation-create-before-yes NoVercelWriteBeforeYes
RunnerSetup runner-setup-mutation-consent-on-decline ConsentOnlyByPerson
RunnerSetup runner-setup-mutation-headless-prompt NoPromptWithoutChannel
RunnerSetup runner-setup-mutation-headless-waits NoWaitWithoutChannel
RunnerSetup runner-setup-mutation-sub-agent-prompt NoPromptWithoutChannel
RunnerSetup runner-setup-mutation-double-prompt SinglePrompt
RunnerSetup runner-setup-mutation-reprompt-after-decline NoPromptAfterDecline
RunnerSetup runner-setup-mutation-decline-no-mark NoPromptAfterDecline
RunnerSetup runner-setup-mutation-cancel-after-accept-writes NoWriteAfterEarlyCancel
RunnerSetup runner-setup-mutation-cancel-discover-ignored NoPromptAfterCancel
RunnerSetup runner-setup-mutation-other-user-ok RemoteNeedsReady
RunnerSetup runner-setup-mutation-stale-wake RemoteNeedsReady
RunnerSetup runner-setup-mutation-no-pin RemoteNeedsReady
RunnerSetup runner-setup-mutation-lost-wakeup temporal
RunnerSetup runner-setup-witness-run NoRemoteRun
RunnerSetup runner-setup-witness-reuse NoConsentReuse
RunnerSetup runner-setup-witness-new-turn NoQuestionAfterEarlierDecline
RunnerSetup runner-setup-witness-hangup NoHangUpOutcome
RunnerSetup runner-setup-mutation-hangup-prompts-again NoPromptAfterHangUp
RunnerSetup runner-setup-mutation-unbounded-get-retry SetupGetCapped
RunnerSetup runner-setup-mutation-resend-rejected NoResendAfterSignInFailure
RunnerSetup runner-setup-mutation-resend-create NoSetupPostResent
RunnerSetup runner-setup-witness-get-resend NoRunAfterGetResend
RemoteRun remote-run -
RemoteRun remote-run-mutation-resend-unknown NoDoubleSend
RemoteRun remote-run-mutation-unknown-as-125 ExitTruth
RemoteRun remote-run-mutation-resend-after-close NoDoubleSend
RemoteRun remote-run-mutation-overwrite-mac MacEditsWin
RemoteRun remote-run-mutation-ignore-brought FreshBringBack
RemoteRun remote-run-mutation-exit-before-kill NoOrphanAfterStop
RemoteRun remote-run-mutation-stop-before-id NoOrphanAfterStop
RemoteRun remote-run-mutation-early-bring-back ExitTruth
RemoteRun remote-run-mutation-stop-ignored temporal -deadlock
RemoteRun remote-run-mutation-failed-kill-reports-killed KilledReportIsTrue
RemoteRun remote-run-mutation-stop-before-send-143u ExitTruth
RemoteRun remote-run-mutation-resend-twice NoDoublePost
RemoteRun remote-run-mutation-skip-first-resume ResumeFirstWhenMarked
RemoteRun remote-run-mutation-no-mark MarkedAfterGone
RemoteRun remote-run-mutation-unbounded-resume ResumeOnce
RemoteRun remote-run-mutation-keep-gone-record temporal
VERDICTS
