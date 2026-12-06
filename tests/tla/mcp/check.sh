#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
python3 run.py check "$@"
python3 run.py mutate "$@"

# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts <<'EOF_FINDINGS'
Request Request.findings SoonAfterRefusal
WireDepth WireDepth.findings NoWriterOverflow
FieldRead FieldRead.findings AgreeOrRefused
FieldRead FieldRead.findings.isError ReportedAsSaid
Elicitation Elicitation.findings FitAccepted
EOF_FINDINGS
