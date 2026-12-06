#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'EOF'
Recovery recovery -
Recovery recovery-deep -
Recovery recovery-mutation-stall-stop NeverGivesUp
Recovery recovery-mutation-no-wake temporal
Recovery recovery-mutation-stale-socket NoFalseAlarm
Recovery recovery-mutation-yield-retry-status NoFalseAlarm
Recovery recovery-mutation-frozen-status StatusHonest
Recovery recovery-mutation-no-closing ResumesAfterClose
Recovery recovery-mutation-no-guard CrashLoopStops
Recovery recovery-mutation-hot-retry NoHotRetry
Recovery recovery-mutation-send-without-save SaveBeforeSend
Recovery recovery-mutation-poll-reopens StatusHonest
Recovery recovery-mutation-poll-drop-reasks PollKeepsSignIn
Recovery recovery-mutation-filter-unbounded FilterBounded
Recovery recovery-mutation-filter-asks-early FilterBounded
Recovery recovery-mutation-cannot-ask-resends CannotAskEnds
Recovery recovery-mutation-asking-host-resends AskingHostWaits
Recovery recovery-mutation-filter-answer-keeps-count AnswerGivesResends
Recovery recovery-mutation-budget-on-unbudgeted BudgetOnlyForBudgeted
Recovery recovery-mutation-budget-never-ends temporal
Recovery recovery-mutation-updates-return DropsUpdatesOnce
RecoveryTimed recovery-timed -
RecoveryTimed recovery-mutation-unbounded-wait WaitBounded
RecoveryTimed recovery-mutation-frozen-countdown StatusFresh
RecoveryTimed recovery-mutation-handoff RetryStaysUntilAnswer
RecoveryTimed recovery-mutation-poll-hot PollWaits
RecoveryTimed recovery-mutation-never-poll PollBounded
Resume resume -
Resume resume-deep -
Resume resume-today AutoResumes
Resume resume-mutation-no-closing NoFalseCrash
Resume resume-mutation-no-clear NoFalseCrash
Resume resume-mutation-send-before-save CrashLoopStops
Resume resume-mutation-reset-on-resume CrashLoopStops
Resume resume-mutation-resume-answered DoneNeverResent
Resume resume-mutation-resume-cancelled CancelNeverResumes
Resume resume-mutation-no-lock OneWorker -workers 1
Resume resume-mutation-yield-unclean NoFalseCrash
Resume resume-mutation-yield-first YieldContinues
Resume resume-mutation-yield-unsaved NoFalseCrash
Resume resume-mutation-note-turn SameTurn
Resume resume-mutation-cancel-strands HeldOnlyWhileRestartWaits
Resume resume-mutation-cancel-keeps-relaunch CancelledRestartStays
Resume resume-mutation-cancel-unsaved CrashLoopStops
Resume resume-mutation-guard-asks ResumeNeverAsks
Resume resume-mutation-no-guard CrashLoopStops
Resume resume-mutation-guard-late CrashLoopStops
Resume resume-mutation-tool-death-uncounted CrashLoopStops
Resume resume-mutation-rerun-death-uncounted CrashLoopStops
Resume resume-mutation-fail-open NoFalseCrash -workers 1
Resume resume-mutation-tools-run-unsaved ToolsRunSaved
Resume resume-mutation-tools-run-unsaved-later ToolsRunSaved
Resume resume-cancel-today CloseKeepsCancel
Resume resume-mutation-close-ignores-cancel CloseKeepsCancel
RestartWait restart-wait -
RestartWait restart-wait-current NoStopWhileCancellable
RestartWait restart-wait-subagents-not-asked NoTurnPassesBoundaryWhileWaiting
RestartWait restart-wait-mutation-hold-ignores-flag HeldOnlyWhileRestartWaits
RestartWait restart-wait-mutation-cancel-while-releasing NoStopWhileCancellable
RestartWait restart-wait-idle -
RestartWait restart-wait-mutation-submit-keeps-asks IdleWaitHoldsNothing
RestartWait restart-wait-mutation-idle-exit-early ExitOnlyWhenStopped
RestartWait restart-wait-mutation-busy-ctrl-g-asks IdleWaitHoldsNothing
RestartWait restart-wait-mutation-release-early NoUncancellableWait
RestartWait restart-wait-mutation-cancel-skips-subagents HeldOnlyWhileRestartWaits
RestartWait restart-wait-mutation-auto-ignores-draft AutoRestartOnlyWhenIdle
RestartWait restart-wait-mutation-screen-mail-ignored NoMailLostAtExit
RestartWait restart-wait-host-admits -
RestartWait restart-wait-mutation-queue-skips-wait NoMailLostAtExit
RestartWait restart-wait-mutation-ctrlg-no-recheck NoMailLostAtExit
RestartWait restart-wait-mutation-steer-skips-ask NoMailLostAtExit
RestartWait restart-wait-mutation-recheck-skips-unregistered NoMailLostAtExit
RestartWait restart-wait-mutation-copied-ask NoTurnPassesBoundaryWhileWaiting
RestartWait restart-wait-mutation-exit-skips-start NoStartLostAtExit
RestartWait restart-wait-mutation-begun-at-take NoStartLostAtExit
RestartWait restart-wait-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
RestartWait restart-wait-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
ChildResume childresume -
ChildResume childresume-crash -
ChildResume childresume-current YieldedTurnKeptOpen
ChildResume childresume-mutation-no-replaces OneReport
ChildResume childresume-mutation-reports-first NoReplacedReport
ChildResume childresume-mutation-double OneContinuation
ChildResume childresume-mutation-start-in-open BindReachesLoop
ChildResume childresume-simulate simulate -simulate num=20000 -depth 40 -seed 1
HeadlessClose headless-close-ask -
HeadlessClose headless-close-acp -
HeadlessClose headless-close-acp-early-end NoEarlyEnd
HeadlessClose headless-close-ask-current-term CloseResumes
HeadlessClose headless-close-ask-current-hup NoFalseCrash
HeadlessClose headless-close-acp-current-eof CloseResumes
HeadlessClose headless-close-acp-current-kill KillCounts
HeadlessClose headless-close-ask-design-b CloseResumes
HeadlessClose headless-close-acp-design-b KillCounts
HeadlessClose headless-close-mutation-int-closes InterruptCancels
HeadlessClose headless-close-mutation-close-skips-save NoFalseCrash
HeadlessClose headless-close-mutation-eof-cancels CloseResumes
HeadlessClose headless-close-mutation-no-record KillCounts
HeadlessClose headless-close-mutation-no-latch NoStepAfterClose
HeadlessClose headless-close-mutation-no-latch-crash NoFalseCrash
HeadlessClose headless-close-mutation-latch-skips-record-only NoStepAfterClose
HeadlessClose headless-close-mutation-replay-skips-hold NoStepAfterClose
HeadlessClose headless-close-mutation-review-skips-hold NoStepAfterClose
HeadlessClose headless-close-mutation-hook-skips-hold NoStepAfterClose
HeadlessClose headless-close-mutation-tool-send-skips-hold NoStepAfterClose
HeadlessClose headless-close-mutation-late-end-skips-hold CloseResumes
HeadlessClose headless-close-mutation-check-then-lock NoStepAfterClose
HeadlessClose headless-close-mutation-failed-end-skips-check CloseResumes
HeadlessClose headless-close-mutation-exit-checks-latch-only OneEnd
HeadlessClose headless-close-mutation-eof-skips-claim OneEnd
HeadlessClose headless-close-mutation-close-skips-stop ToolsStopped
HeadlessClose headless-close-mutation-stopped-tool-saves StoppedToolUnsaved
HeadlessClose headless-close-mutation-chain-skips-hold NoStepAfterClose
HeadlessClose headless-close-cancel-today CloseKeepsCancel
HeadlessClose headless-close-mutation-close-ignores-cancel CloseKeepsCancel
HeadlessClose headless-close-mutation-ack-before-durable CancelKept
HeadlessClose headless-close-mutation-mark-not-synced CancelKept
HeadlessClose headless-close-mutation-late-cancel-marks LateCancelLoses
HeadlessClose headless-close-mutation-close-kills-launcher StopsByKind
HeadlessClose headless-close-mutation-cancel-stops-process-entry CancelScope
HeadlessClose headless-close-mutation-reserve-then-check NoStepAfterClose
HeadlessClose headless-close-mutation-wait-skips-reserved ChildrenStopped
SessionHold session-hold-close -
SessionHold session-hold-write -
SessionHold session-hold-close-current NoEndAfterMark
SessionHold session-hold-write-current RefusedWritesNothing
SessionHold session-hold-mutation-leave-before-mark HeldIsMarked
SessionHold session-hold-mutation-admit-each-batch RefusedWritesNothing
EOF
