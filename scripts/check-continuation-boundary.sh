#!/usr/bin/env bash

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/core/continuation"

zig_imports --untracked -- src ":(exclude)$folder" > "$zig_imports_dir/outside"
reaching_in=""
while read_import; do
  if [[ "$import_target" =~ continuation/[^/]+\.zig$ && ! "$import_target" =~ continuation/continuation\.zig$ ]]; then
    reaching_in+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/outside"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/continuation.zig may be imported from outside the continuation module:\n%s' "$folder" "$reaching_in" | report
  exit 1
fi

allowed='^(std|[^/]+\.zig)$'
reaching_out=""
zig_imports --untracked -- "$folder" > "$zig_imports_dir/inside"
while read_import; do
  if [[ ! "$import_target" =~ $allowed ]]; then
    reaching_out+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/inside"
if [[ -n "$reaching_out" ]]; then
  printf 'The continuation module may import only std and its own files:\n%s' "$reaching_out" | report
  exit 1
fi

acting=""
while IFS= read -r -d '' file; do
  found="$(awk '
    /^test "/ { exit }
    /^[[:space:]]*\/\// { next }
    /std\.(Io|fs|posix|os|process|Thread|time|heap|crypto\.random)([^A-Za-z_]|$)|std\.debug\.print|Allocator|^(pub )?var / {
      print FNR ": " $0
    }
  ' "$file")"
  if [[ -n "$found" ]]; then
    acting+="$(printf '%s' "$found" | show_found "$file")"$'\n'
  fi
done < <(git ls-files -z --cached --others --exclude-standard -- "$folder/*.zig")
if [[ -n "$acting" ]]; then
  printf 'The continuation module decides and never acts: no I/O, clocks, threads, allocation, or mutable globals above its tests:\n%s' "$acting" | report
  exit 1
fi
