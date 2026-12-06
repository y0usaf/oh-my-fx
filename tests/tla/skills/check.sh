#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
SkillWalk skill-walk -
SkillWalk skill-walk-today NoSkillAboveBoundary
SkillWalk skill-walk-mutation-no-workspace-stop NoSkillAboveBoundary
SkillWalk skill-walk-mutation-farthest-repository NoSkillAboveBoundary
SkillWalk skill-walk-mutation-stop-inside-home InsideHomeUnchanged
SkillWalk skill-walk-mutation-skip-repository-root RepositoryLoaded
SkillWalk skill-walk-mutation-string-prefix NoSkillAboveBoundary
VERDICTS
