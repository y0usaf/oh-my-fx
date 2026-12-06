#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
EmptyReply empty-reply -
EmptyReply empty-reply-deep -
EmptyReply empty-reply-today EverySeparateEmptyNudged
EmptyReply empty-reply-mutation-no-reset EverySeparateEmptyNudged
EmptyReply empty-reply-mutation-double-nudge NoDoubleNudge
EmptyReply empty-reply-mutation-ignore-limit StepsBounded
EmptyReply empty-reply-mutation-placeholder NoPlaceholder
EmptyReply empty-reply-mutation-nudge-text NudgeOnlyAfterEmptyOther
EmptyReply empty-reply-mutation-summarize-first EverySeparateEmptyNudged
MalformedToolCall malformed-tool-call -
MalformedToolCall malformed-tool-call-deep -
MalformedToolCall malformed-tool-call-today EveryStallGetsFeedback
MalformedToolCall malformed-tool-call-mutation-no-cap EndsAfterThird
MalformedToolCall malformed-tool-call-mutation-backoff FeedbackRightAway
MalformedToolCall malformed-tool-call-mutation-tools-off FeedbackKeepsTools
MalformedToolCall malformed-tool-call-mutation-no-reset EveryStallGetsFeedback
MalformedToolCall malformed-tool-call-mutation-run-call MalformedNeverRuns
MalformedToolCall malformed-tool-call-mutation-reconcile-loop ReconcileMalformedStops
MalformedToolCall malformed-tool-call-mutation-search-reconcile SearchKeepsTools
OutputLimit output-limit -
OutputLimit output-limit-deep -
OutputLimit output-limit-today NoNeedlessFailure
OutputLimit output-limit-today-text NoFalseSuccess
OutputLimit output-limit-mutation-no-cap EndsAfterThird
OutputLimit output-limit-mutation-no-reset EveryCutGetsNote
OutputLimit output-limit-mutation-run-cut CutCallNeverRuns
OutputLimit output-limit-mutation-ignore-limit StepsBounded
OutputLimit output-limit-mutation-no-raise RaisedAfterCut
OutputLimit output-limit-mutation-drop-parts AnswerHasEveryPart
ResponseLanguage response-language -
ResponseLanguage response-language-today RequestedLanguageAccepted
ResponseLanguage response-language-limit RequestedLanguageAccepted
ResponseLanguage response-language-mutation-ascii-ignored RequestedLanguageAccepted
ResponseLanguage response-language-mutation-marks-ignored RequestedLanguageAccepted
ResponseLanguage response-language-mutation-named-ignored RequestedLanguageAccepted
ResponseLanguage response-language-mutation-prefix-words RequestedLanguageAccepted
ResponseLanguage response-language-mutation-english-reply-ignored EnglishReplyKept
ResponseLanguage response-language-mutation-abstain-all EnglishGuardKept
ResponseLanguage response-language-mutation-retry-twice OneCorrection
ResponseLanguage response-language-mutation-tools-reject CallsKept

VERDICTS
