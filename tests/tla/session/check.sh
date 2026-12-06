#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

if [ "$#" -gt 0 ]; then
    expanded=""
    for arg in "$@"; do
        if [ "$arg" = "readback" ]; then
            expanded="$expanded readback-current-pre-cut readback-current-multi-hop readback-design-a readback-design-b readback-restated readback-mutant-a-no-pre-cut readback-mutant-a-log-number readback-mutant-a-no-pending readback-mutant-b-no-pre-cut readback-current-idle-compact readback-a-idle-compact readback-current-failed-request readback-design-a-replay readback-design-a-by-number readback-current-compact-in-dropped readback-mutant-a-pieces-only readback-mutant-a-number-only readback-witness-failed-request readback-witness-multi-hop-cut readback-witness-pre-cut readback-witness-copy-cut readback-witness-stale readback-witness-retry readback-design-a-rewrite readback-mutant-a-one-turn readback-design-a-summaries readback-design-a-summaries-rewrite readback-mutant-a-hold-unflushed readback-mutant-a-inner-sinks readback-simulate-ideal readback-simulate-nonideal"
        elif [ "$arg" = "accepted" ]; then
            expanded="$expanded accepted-current-survives accepted-design-a accepted-design-a2 accepted-design-b accepted-mutant-a-two-lines accepted-mutant-a-show-before-write accepted-mutant-b-no-dedupe accepted-mutant-a-withdraw-after-drop accepted-mutant-a2-marker-later accepted-mutant-a2-withdraw-before-composer accepted-simulate-ideal accepted-simulate-nonideal"
        else
            expanded="$expanded $arg"
        fi
    done
    # shellcheck disable=SC2086
    set -- $expanded
fi

sim="-simulate num=${SIM_RUNS:-20000} -depth 40 -seed 1"
sim_accepted="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
ShellSession holds -
ShellSession witness-saved-empty-status NoSavedEmptyStatus
ShellSession witness-unsaved-status NoUnsavedStatus
ShellSession witness-storeless-status NoStorelessStatus
ShellSession witness-empty-exit-line NoEmptyExitLine
ShellSession witness-resume-after-crash NoResumeAfterCrash
ShellSession mutant-saved-by-turns StatusUnsavedIsAbsent
ShellSession mutant-saved-on-open StatusSavedIsOnDisk
ShellSession mutant-exit-by-turns ExitAgreesWithStatus
ShellSession mutant-status-launch-id StatusNamesOpenSession
ShellSession mutant-keep-pristine DiscardedNeverSaved
ShellSession mutant-reuse-id NewIdsAreFresh
ShellSession mutant-fork-held ForkOnDisk
ShellSession mutant-drop-on-switch SavedStaysSaved
ShellSession simulate simulate $sim
TurnStream stream-holds -
TurnStream stream-before-safe -
TurnStream stream-before-reparses NoReparseOfStamped
TurnStream stream-mutant-lose-on-recover StampIsBirth
TurnStream stream-mutant-share-stamp StampIsOwn
TurnStream stream-mutant-bytes-only SupersedeExplained
TurnStream stream-mutant-loose-compare CommitIsFinal
TurnStream stream-mutant-mix CommitIsFinal
TurnStream stream-mutant-prefix-only CommitIsFinal
TurnStream stream-mutant-cut-view LogKeepsCutResults
TurnStream stream-mutant-copy-whole CopyHoldsView
TurnStream stream-mutant-continue-stale StaleTurnNeverContinues
TurnStream stream-witness-supersede NeverSuperseded
TurnStream stream-witness-commit NeverCommittedWhole
TurnStream stream-witness-compaction NeverCommittedAfterCut
TurnStream stream-witness-recovery NeverCommittedAfterRecovery
TurnStream stream-witness-missed-path MissedPathsNeverParse
TurnStream stream-witness-failed-commit NeverCommittedAfterFailure
TurnStream stream-witness-cut-copy NeverCopiedAfterCut
TurnStream stream-simulate simulate $sim
TurnStream stream-simulate-before simulate $sim
TurnStream stream-continue -
TurnStream stream-continue-mutant-copies ReadsEachPieceOnce
TurnStream stream-continue-mutant-reader-drops ReadsNoneLost
TurnStream stream-continue-mutant-reader-drops-crashed ReadsNoneLost
TurnStream stream-continue-witness-extends NeverExtends
TurnStream stream-continue-witness-copy NeverCopiedAfterYield
TurnStream stream-continue-witness-give-up NeverGivenUp
TurnStream stream-continue-mutant-keeps-given-up StoppedReadsBack
TurnStream stream-continue-simulate simulate $sim
SessionWrite session-write -
SessionWrite session-write-today NoStaleRemoval
SessionWrite session-write-today-loss ClearedWereListed
SessionWrite session-write-today-twice ListedOnce
SessionWrite session-write-mutant-unlock-after-take NoStaleRemoval
SessionWrite session-write-mutant-clear-all ClearedWereListed
SessionWrite session-write-mutant-clear-on-failure ClearedWereListed
SessionWrite session-write-witness-added-during-write NeverAddedDuringWrite
SessionWrite session-write-witness-waits NeverWaitsBehindDue
SessionWrite session-write-witness-relisted NeverRelistedAfterFailure
LiveSessions live-holds -
LiveSessions live-witness-stale NoStaleListing
LiveSessions live-witness-idle-parent NoWorkingChildOfIdle
LiveSessions live-witness-open-fails-on-scan NoOpenFailsOnScan
LiveSessions live-mutant-inverted-probe ProbeSound
LiveSessions live-mutant-probe-keeps-lock ScanHoldsOneTry
LiveSessions live-mutant-closed-child AgentsAsLogged
LiveSessions live-mutant-parent-state AgentsAsLogged
LiveSessions live-mutant-recent-is-live ProbeSound
LiveSessions live-mutant-counts-sleeps WaitEndsAtBudget
LiveSessions live-simulate simulate -simulate num=${SIM_RUNS:-20000} -depth 60 -seed 1
AcceptedInput accepted-current-survives AcceptedSurvives
AcceptedInput accepted-design-a -
AcceptedInput accepted-design-a2 -
AcceptedInput accepted-design-b -
AcceptedInput accepted-mutant-a-two-lines NeverDeliveredTwice
AcceptedInput accepted-mutant-a-show-before-write AcceptedSurvives
AcceptedInput accepted-mutant-b-no-dedupe NeverDeliveredTwice
AcceptedInput accepted-mutant-a-withdraw-after-drop WithdrawnStaysGone
AcceptedInput accepted-mutant-a2-marker-later DeliveredNeverRestored
AcceptedInput accepted-mutant-a2-withdraw-before-composer AcceptedSurvives
AcceptedInput accepted-simulate-ideal simulate $sim_accepted
AcceptedInput accepted-simulate-nonideal simulate $sim_accepted
HistoryReadBack readback-current-pre-cut LiveIsReload
HistoryReadBack readback-current-multi-hop LiveIsReload
HistoryReadBack readback-design-a -
HistoryReadBack readback-design-b -
HistoryReadBack readback-restated LiveIsReload
HistoryReadBack readback-mutant-a-no-pre-cut LiveIsReload
HistoryReadBack readback-mutant-a-log-number LiveIsReload
HistoryReadBack readback-mutant-a-no-pending LiveIsReload
HistoryReadBack readback-mutant-b-no-pre-cut GiveUpKeepsStopped
HistoryReadBack readback-current-idle-compact LiveIsReload
HistoryReadBack readback-a-idle-compact -
HistoryReadBack readback-current-failed-request LiveIsReload
HistoryReadBack readback-design-a-replay -
HistoryReadBack readback-design-a-by-number -
HistoryReadBack readback-current-compact-in-dropped LiveIsReload
HistoryReadBack readback-mutant-a-pieces-only LiveIsReload
HistoryReadBack readback-mutant-a-number-only LiveIsReload
HistoryReadBack readback-design-a-rewrite -
HistoryReadBack readback-mutant-a-one-turn LiveIsReload
HistoryReadBack readback-design-a-summaries -
HistoryReadBack readback-design-a-summaries-rewrite -
HistoryReadBack readback-mutant-a-hold-unflushed DetailInLogOrder
HistoryReadBack readback-mutant-a-inner-sinks DetailInLogOrder
HistoryReadBack readback-witness-failed-request NeverContinuedAfterDrop
HistoryReadBack readback-witness-multi-hop-cut NeverGiveUpMultiHopCut
HistoryReadBack readback-witness-pre-cut NeverGiveUpPreCut
HistoryReadBack readback-witness-copy-cut NeverGiveUpCopyCut
HistoryReadBack readback-witness-stale NeverStale
HistoryReadBack readback-witness-retry NeverRetriedAfterGiveUp
HistoryReadBack readback-simulate-ideal simulate $sim
HistoryReadBack readback-simulate-nonideal simulate $sim
EOF
