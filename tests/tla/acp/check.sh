#!/bin/sh
set -eu

ci=false
if [ "${1:-}" = "--ci" ]; then
    ci=true
    shift
fi

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

status=0
tlc_verdicts "$@" <<'EOF' || status=1
MCAcpPermissionModes MCAcpPermissionModes -
# AcpNotices: what a client with and without ACP v1 Session Notices gets for
# each kind of text fx emits about a turn, and for the text of each cause that
# ends a turn. MCAcpNotices must pass; Before is fx before the rule, the two
# Head configs are fx before the turn-failure notice (the provider error exit
# or the response-language exit still sends a system notice), and the other
# seven are planted bugs, each caught by the invariant named.
# ../drivers/acp/notices/driver.ts runs the real fx acp.
AcpNotices MCAcpNotices -
AcpNotices MCAcpNoticesBefore OperationalAsNotice
AcpNotices MCAcpNoticesHeadProviderError NoTurnEndingNotice
AcpNotices MCAcpNoticesHeadLanguage NoTurnEndingNotice
AcpNotices MCAcpNoticesFailureNotice FailureReportIsMessage
AcpNotices MCAcpNoticesSavedReplyNotice ConversationStaysMessages
AcpNotices MCAcpNoticesFragmentNotice OneNoticePerMessage
AcpNotices MCAcpNoticesPlainNotice NoticeNeedsCapability
AcpNotices MCAcpNoticesNoRotate AssistantSplit
AcpNotices MCAcpNoticesLibfxContextText LibfxShowsNoContext
AcpNotices MCAcpNoticesLibfxHidesSession LibfxOtherwisePlain
MCAcpSpeed MCAcpSpeed -
AcpStopReasons MCAcpStopReasons -
AcpStopReasons MCAcpStopReasonsUnmapped AcpStopReasonValid
AcpStopReasons MCAcpStopReasonsLibfxMapped LibfxKeepsNames
AcpStopReasons MCAcpStopReasonsStepLimitRefused RefusalLeavesTurnOut
AcpStopReasons MCAcpStopReasonsStepLimitDropped TurnLimitKeepsTurn
AcpStopReasons MCAcpStopReasonsKeptRefused RefusalLeavesTurnOut
AcpStopReasons MCAcpStopReasonsDroppedEnded DroppedTurnRefuses
AcpConfigCategories MCAcpConfigCategories -
AcpConfigCategories MCAcpConfigCategoriesShared ModelPickerFirst
AcpCommandOutput MCAcpCommandOutput -
AcpCommandOutput MCAcpCommandOutputRaw ProgressValidUtf8
AcpCommandOutput MCAcpCommandOutputSharedTail NothingLost
AcpCommandOutput MCAcpCommandOutputNoFlush NothingLost
MCAcpPromptDelivery MCAcpPromptDelivery -
MCAcpPromptDelivery MCAcpPromptDeliveryRefusals -
MCAcpPromptDelivery AcpPromptDeliveryToday-interrupt NoSteerWaitsOnReply
MCAcpPromptDelivery AcpPromptDeliveryToday-lost NothingLost
MCAcpPromptDelivery AcpPromptDeliveryToday-dropped DeliveryValues
MCAcpPromptDelivery AcpPromptDeliveryToday-late LateRunTogether
MCAcpPromptDelivery AcpPromptDeliveryToday-withdraw PendingRefused
MCAcpFollow MCAcpFollow -
MCAcpFollow AcpFollowToday-busy JoinWorks
MCAcpFollow AcpFollowToday-ids StableIds
MCAcpFollow AcpFollowToday-position PositionCurrent
MCAcpFollow AcpFollowToday-replay ReplaySaid
MCAcpSessionState MCAcpSessionState -
MCAcpSessionState MCAcpSessionStateLists -
MCAcpSessionState AcpSessionStateToday-state StateCurrent
MCAcpSessionState AcpSessionStateToday-order UpdatesWhileRunning
MCAcpSessionState AcpSessionStateToday-list ListFresh
MCAcpSessionState AcpSessionStateToday-busy ListAnswered
MCAcpSessionState AcpSessionStateToday-status StatusTruthful
MCAcpSharedSession MCAcpSharedSession -
MCAcpSharedSession MCAcpSharedSessionThree -
MCAcpSharedSession AcpSharedSessionToday-request RequestReachesAll
MCAcpSharedSession AcpSharedSessionToday-prompts EchoComplete
MCAcpSharedSession AcpSharedSessionToday-clients RosterCurrent
MCAcpSharedSession AcpSharedSessionToday-cancel CancelStops
MCAcpSharedSession AcpSharedSessionToday-stop StopEffect
MCAcpSubagents MCAcpSubagents -
MCAcpSubagents AcpSubagentsToday-ids WorkReachesClient
MCAcpSubagents AcpSubagentsToday-replay ReplayComplete
MCAcpSubagents AcpSubagentsToday-stop ParentStopStopsChildren
MCAcpSubagents AcpSubagentsToday-request RequestShown
MCAcpSubagents AcpSubagentsToday-cancel ChildCancelWorks
MCAcpSubagents AcpSubagentsToday-prompt ChildPromptsWork
EOF

if [ "$ci" = true ]; then
    for driver in ../drivers/acp/*/driver.ts; do
        echo "driver ${driver#../drivers/acp/}"
        if ! bun "$driver"; then
            echo "FAIL  ${driver#../drivers/acp/}"
            status=1
        fi
    done
fi
exit "$status"
