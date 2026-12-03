#!/usr/bin/env bash

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/core/compactor"

zig_imports -- src ":(exclude)$folder" ":(exclude)src/unit_test_files.zig" > "$zig_imports_dir/outside"
reaching_in=""
while read_import; do
  if [[ "$import_target" =~ compactor/[^/]+\.zig$ && ! "$import_target" =~ compactor/compactor\.zig$ ]]; then
    reaching_in+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/outside"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/compactor.zig may be imported from outside the compactor:\n%s' "$folder" "$reaching_in" | report
  exit 1
fi

allowed='^\.\./(shared/(types|debug_trace|token_estimate|text_utils|io|history_range|testing_allocator|json_decode|sort_utils)|config/(model_capabilities|model_provider))\.zig$'
reaching_out=""
zig_imports -- "$folder" > "$zig_imports_dir/inside"
while read_import; do
  if [[ "$import_target" == ../* && ! "$import_target" =~ $allowed ]]; then
    reaching_out+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/inside"
if [[ -n "$reaching_out" ]]; then
  printf 'The compactor may import only shared basics; hand anything else in through its API:\n%s' "$reaching_out" | report
  exit 1
fi
