#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
FetchAdmission fetch-admission -
FetchAdmission fetch-admission-today PublicHostAdmitted
FetchAdmission fetch-admission-mutation-no-embedded-check NoUnsafeDial
FetchAdmission fetch-admission-mutation-loose-prefix NoUnsafeDial
FetchAdmission fetch-admission-mutation-compat AdmittedForms
FetchAdmission fetch-admission-mutation-any-answer EveryAnswerSafe
VERDICTS
