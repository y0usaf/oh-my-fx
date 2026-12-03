#!/usr/bin/env bash

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/core/mods"
files=("$folder/store.zig" "$folder/pins.zig" "$folder/manifest.zig")

allowed='^(std|builtin|store\.zig|pins\.zig|manifest\.zig|fuzz_seed|fuzz_corpus)$'
reaching_out=""
zig_imports_in "${files[@]}" > "$zig_imports_dir/store"
while read_import; do
  if [[ ! "$import_target" =~ $allowed ]]; then
    reaching_out+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/store"
if [[ -n "$reaching_out" ]]; then
  printf 'The mod store builds standalone for its TLA+ labs, so store.zig, pins.zig, and manifest.zig may import only std, builtin, and each other:\n%s' "$reaching_out" | report
  exit 1
fi
