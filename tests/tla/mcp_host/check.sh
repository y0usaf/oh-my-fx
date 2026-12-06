#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
out="$(mktemp -d "${TMPDIR:-/tmp}/fx-tla-mcp_host.XXXXXX")"
exec bun ../drivers/mcp_host/model.ts "$out" "$@"
