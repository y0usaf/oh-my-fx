#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 30 -seed 1"
tlc_verdicts "$@" <<EOT
TeamPick design-a -
TeamPick design-a-presser -
TeamPick design-b -
TeamPick design-a-n3 -
TeamPick design-b-n3 -
TeamPick design-b-presser -
TeamPick design-b-knowable KnowableDefaultNotRefused
TeamPick current-default NeverDefaultKnownRefused
TeamPick current-passing PassingNeverRefused
TeamPick current-record RefusalRecorded
TeamPick current-presser DefaultPresserSwitches
TeamPick current-knowable KnowableDefaultNotRefused
TeamPick current-sso SsoPickStartsSignIn
TeamPick mutant-default-saved NeverDefaultKnownRefused
TeamPick mutant-busy-refuses PassingNeverRefused
TeamPick mutant-no-cap RetriesBounded
TeamPick mutant-no-record RefusalRecorded
TeamPick mutant-yank-cursor UserCursorRespected
TeamPick mutant-commit-refused RefusedNeverCommitted
TeamPick mutant-late-commit NoCommitAfterCancel
TeamPick mutant-sso-link-only SsoPickStartsSignIn
TeamPick mutant-sso-replace-on-fail OldLoginKeptOnFailedSso
TeamPick mutant-sso-no-recheck RefusedNeverCommitted
TeamPick mutant-sso-no-select SsoSuccessSelectsTeam
TeamPick mutant-any401-login TeamLevel401NotLogin
TeamPick mutant-silent-swap SwapLossTold
TeamPick simulate-a simulate $sim
TeamPick simulate-b simulate $sim
EOT
