#!/bin/sh

set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
SteerQueue steer-queue -
SteerQueue steer-queue-deep -
SteerQueue steer-queue-today RefusedOnlyWhenFull
SteerQueue steer-queue-today-close ClosedHoldsNothing
SteerQueue steer-queue-mutation-global-waiting RefusedOnlyWhenFull
SteerQueue steer-queue-mutation-settled-count RefusedOnlyWhenFull
SteerQueue steer-queue-mutation-off-by-one RefusedOnlyWhenFull
SteerQueue steer-queue-mutation-no-limit WaitingBounded
SteerQueue steer-queue-mutation-no-start-prune EntriesFromThisWork
SteerQueue steer-queue-mutation-no-close-forget ClosedHoldsNothing
StopMessage stop-message -
StopMessage stop-message-deep -
StopMessage stop-message-today RefusedOnlyWhenClosing
StopMessage stop-message-today-order StopRunsFirst
StopMessage stop-message-today-loss NoSilentLoss
StopMessage stop-message-today-start JoinsStartingWork
StopMessage stop-message-mutation-refuse-ending RefusedOnlyWhenClosing
StopMessage stop-message-mutation-no-order StopRunsFirst
StopMessage stop-message-mutation-uncounted NoSilentLoss
StopMessage stop-message-mutation-join-user-ending NoSilentLoss
StopMessage stop-message-mutation-read-after-stop CountedNeverRead
StopMessage stop-message-mutation-drop-waiting-at-end NoSilentLoss
StopMessage stop-message-mutation-queue-closing NoSilentLoss
StopMessage stop-message-mutation-unmark-early ClosingHoldsNothing
StopMessage stop-message-mutation-gap-blind GapStopHonest
StopMessage stop-message-mutation-leftover-gap StopHoldsForQueued
StopMessage stop-message-mutation-leftover-uncounted NoSilentLoss
StopMessage stop-message-mutation-close-leaves-kept ClosingHoldsNoKept
StopMessage stop-message-mutation-gap-uncounted NoSilentLoss
StopMessage stop-message-mutation-stale-unstarted UnstartedGone
StopMessage stop-message-mutation-recount CountedOnce
StopMessage stop-message-mutation-start-next-turn JoinsStartingWork
StopMessage stop-message-before-idle IdleNoteHonest
StopMessage stop-message-before-names NamesTheIdle
StopMessage stop-message-mutation-note-after-take IdleNoteHonest
StopMessage stop-message-mutation-names-busy NamesTheIdle
StopMessage stop-message-mutation-no-cap ContinueCapped
MainMail main-mail -
MainMail main-mail-acp -
MainMail main-mail-today JoinsOpenTurn
MainMail main-mail-today-acp WaitHonest
MainMail main-mail-mutation-wait-always-follows WaitHonest
MainMail main-mail-mutation-lost-at-finish NoneLost
MainMail main-mail-mutation-close-with-mail JoinsOpenTurn
MainMail main-mail-commit -
MainMail main-mail-mutation-no-gate CommitBeforeNextTurn
MainMail main-mail-mutation-stuck-gate GateNeverStuck
MainMail main-mail-mutation-drop-unacknowledged GateNeverStuck
MainMail main-mail-handoff -
MainMail main-mail-mutation-nudge-blind NoNudgeWithMail
MainMail main-mail-mutation-unbounded-wait WaitBounded
MainMail main-mail-mutation-wait-behind NoPointlessWait
MainMail main-mail-hangup -
MainMail main-mail-mutation-hangup-next-turn NoTurnAfterHangUp
QuietRelay quiet-relay -
QuietRelay quiet-relay-deep -
QuietRelay quiet-relay-mutation-relay-late-notice OnePerSpell
QuietRelay quiet-relay-mutation-relay-after-close NoRelayAfterClose
QuietRelay quiet-relay-mutation-silent-drop EveryCrossingAccounted
QuietRelay quiet-relay-mutation-no-cap MailboxBounded
QuietRelay quiet-relay-mutation-check-first NoSleepOnMail
WaitNudge wait-nudge -
WaitNudge wait-nudge-today deadlock
WaitNudge wait-nudge-mutation-check-first deadlock
ParentApproval parent-approval -
ParentApproval parent-approval-acp -
ParentApproval parent-approval-today deadlock
ParentApproval parent-approval-mutation-final-answer Authority
ParentApproval parent-approval-mutation-note-first NoLostApprove
ParentApproval parent-approval-mutation-early-stall FallbackOnlyAfterSeen
ParentApproval parent-approval-mutation-no-fallback deadlock
ParentApproval parent-approval-mutation-note-lost deadlock
ParentApproval parent-approval-mutation-no-nudge deadlock
ParentApproval parent-approval-mutation-acp-no-ask temporal
ParentApproval parent-approval-mutation-refuse-first StopSavesCancelled
QuestionRoute question-route -
QuestionRoute question-route-deep -
QuestionRoute question-route-today NoChildAsksUser
QuestionRoute question-route-mutation-route-to-main QuestionsGoUp
QuestionRoute question-route-mutation-wrong-child AnswersReachAsker
QuestionRoute question-route-mutation-silent-drop NoSilentLoss
QuestionRoute question-route-mutation-no-cap MailboxBounded
QuestionRoute question-route-mutation-mail-after-close ClosedHoldsNothing
QuestionRoute question-route-mutation-idle-only temporal
# The TuiParentApproval configs:
# The trial (step 3b) and a must break: the trial breaks NoStaleLent (a lent
# copy outliving its wait), a breaks NoStalePrompt (the call frees its review).
# a2, b and c must pass; c is the code in this change (the prompt owns its
# copy, so NoStalePrompt holds by construction).
# lend_routed, free_anyway, note_typed and screen_worker each break the rule
# named on its row. screen_worker is a screen that cannot open, submitting its
# deny through the screen's own worker instead of the request's owner.
# Two defects have no config because they cannot fail: no_withdraw (one request
# per kid) and b_note_keeps_prompt (b's free guard waits on the prompt).
# The simulate pair runs under ideal and non-ideal conditions.
#
TuiParentApproval tui-approval-current-trial NoStaleLent
TuiParentApproval tui-approval-design-a NoStalePrompt
TuiParentApproval tui-approval-design-a-person NoStalePrompt
TuiParentApproval tui-approval-design-a2 -
TuiParentApproval tui-approval-design-a2-person -
TuiParentApproval tui-approval-design-b -
TuiParentApproval tui-approval-design-c -
TuiParentApproval tui-approval-design-b-person -
TuiParentApproval tui-approval-mutant-lend-routed NoPersonPromptForParentRouted
TuiParentApproval tui-approval-mutant-free-anyway NoStalePrompt
TuiParentApproval tui-approval-mutant-note-typed TypedStaysWithPerson
TuiParentApproval tui-approval-mutant-screen-worker NoAnswerToNonOwner
TuiParentApproval tui-approval-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
TuiParentApproval tui-approval-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
# The ViewWaits configs:
# ViewWaits models what a view shows for the person-only items in its tree
# (lendPrompt, settleLentQuestion and waitingNote in app_agents_runtime.zig;
# attach and stopSet; a child's question prompt and status row). It models
# approvals only as far as the one-item order needs them; their routing and
# their review memory stay in TuiParentApproval.tla.
#   design-a and design-b are the two designs and must pass every rule. A
#   copies the item into the view and settles a pass later; b projects it
#   from the child's live state and stores nothing.
#   current-e, current-b and current-model are today: kind E shows nothing,
#   kind B says "needs you" while its picker is shown, and its "Switch to
#   another model" reaches the screen's agent.
#   Each mutant plants one defect, and the rule named for it must catch it:
#     footer-blind      the footer counts every wait, shown or not
#                                                    FooterQuietForShown
#     route-screen      an action from a view goes to the screen's agent
#                                                    ActionReachesOwner
#     a-no-settle       design A never discards a stale copy  NoStaleShown
#     lend-under-alt    a lend while the alternate screen is owned
#                                                    HeldUnderAltScreen
#     two-shown         a view adds a second item instead of replacing
#                                                    OneAtATime
#     cross-tree        a view shows another tree's item   InstanceScope
#     note-content      the note carries the question text  NoSecretToModel
#     main-answers      main answers the item           MainOnlyTellsOrStops
#     view-only         the child's own screen cannot act  OwnScreenActable
#     row-as-wait       the view shows a status row that outlived its wait
#                                                   ShownOnlyWhileWaiting
#     lend-under-picker a view lends the card under the picker it opened
#                                                    CardYieldsToPicker
#     lend-under-hook   a view lends the card while a hook checks its pick
#                                                    CardYieldsToHeldPick
#     lend-beside-hook  a view lends another card beside a held pick
#                                            NothingLentBesideHeldPick
#     check-outlives-close  a child's hook check runs on after it closed
#                                                    HeldOnlyWhileOpen
#     stale-pick        a continue keeps its pick       OnceForTheWait
#     own-model-keeps-pick  the own-screen model does not beat an older pick
#                                                    LatestChoiceWins
#   The simulate pair runs under ideal and non-ideal conditions.
#
#   view-waits-held-deep is design A three passes deeper with two children,
#   deep enough for a held pick beside another child's wait.
#
#   view-waits-chart is the same design with one child in each tree, small enough
#   to draw every state as a chart.
ViewWaits view-waits-chart -
ViewWaits view-waits-design-a -
ViewWaits view-waits-design-b -
ViewWaits view-waits-held-deep -
ViewWaits view-waits-current-e ShownWhenFree
ViewWaits view-waits-current-b FooterQuietForShown
ViewWaits view-waits-current-model ActionReachesOwner
ViewWaits view-waits-mutant-footer-blind FooterQuietForShown
ViewWaits view-waits-mutant-route-screen ActionReachesOwner
ViewWaits view-waits-mutant-a-no-settle NoStaleShown
ViewWaits view-waits-mutant-lend-under-alt HeldUnderAltScreen
ViewWaits view-waits-mutant-two-shown OneAtATime
ViewWaits view-waits-mutant-cross-tree InstanceScope
ViewWaits view-waits-mutant-note-content NoSecretToModel
ViewWaits view-waits-mutant-main-answers MainOnlyTellsOrStops
ViewWaits view-waits-mutant-view-only OwnScreenActable
ViewWaits view-waits-mutant-row-as-wait ShownOnlyWhileWaiting
ViewWaits view-waits-mutant-lend-under-picker CardYieldsToPicker
ViewWaits view-waits-mutant-lend-under-hook CardYieldsToHeldPick
ViewWaits view-waits-mutant-lend-beside-hook NothingLentBesideHeldPick
ViewWaits view-waits-mutant-check-outlives-close HeldOnlyWhileOpen
ViewWaits view-waits-mutant-stale-pick OnceForTheWait
ViewWaits view-waits-mutant-own-model-keeps-pick LatestChoiceWins
ViewWaits view-waits-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
ViewWaits view-waits-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
VERDICTS
