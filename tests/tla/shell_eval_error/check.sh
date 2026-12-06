#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<EOT
ShellEvalError fixed -
ShellEvalError head QuotingErrorAccepted
ShellEvalError mutant-any-line CleanLineRejected
EOT
