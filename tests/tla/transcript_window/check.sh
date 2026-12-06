#!/usr/bin/env bash
set -euo pipefail
CDPATH='' cd -- "$(dirname -- "$0")/."
exec bun run verify "$@"
