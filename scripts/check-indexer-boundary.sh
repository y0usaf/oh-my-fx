#!/usr/bin/env bash

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/core/indexer"

zig_imports --untracked -- src ":(exclude)$folder" ":(exclude)src/unit_test_files.zig" > "$zig_imports_dir/outside"
reaching_in=""
while read_import; do
  if [[ "$import_target" =~ indexer/[^/]+\.zig$ && ! "$import_target" =~ indexer/indexer\.zig$ ]]; then
    reaching_in+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/outside"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/indexer.zig may be imported from outside the indexer:\n%s' "$folder" "$reaching_in" | report
  exit 1
fi

allowed='^(std|builtin|[^/]+\.zig|\.\./shared/(io|debug_trace)\.zig)$'
reaching_out=""
zig_imports --untracked -- "$folder" > "$zig_imports_dir/inside"
while read_import; do
  if [[ ! "$import_target" =~ $allowed ]]; then
    reaching_out+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/inside"
if [[ -n "$reaching_out" ]]; then
  printf 'The indexer may import only std, its own files, io.zig and debug_trace.zig:\n%s' "$reaching_out" | report
  exit 1
fi

spawning="$(git grep --untracked -n -E 'std\.process|posix_spawn|execv[pe]*\(|fork\(|popen\(' -- "$folder" || true)"
if [[ -n "$spawning" ]]; then
  printf 'The indexer must never start a process:\n%s\n' "$spawning" | report
  exit 1
fi

listing_features=(
  src/core/workspace/file_index.zig
  src/core/workspace/tool_files.zig
  src/core/workspace/grep_search.zig
  src/tools/filesystem/glob_files.zig
  src/tools/filesystem/grep_files.zig
)
feature_spawning=""
for file in "${listing_features[@]}"; do
  found="$(awk '/^test "/ { exit } /std\.process\.(run|spawn|Child)|safe_git/ { print FILENAME ":" FNR ": " $0 }' "$file")"
  if [[ -n "$found" ]]; then
    feature_spawning+="$found"$'\n'
  fi
done
if [[ -n "$feature_spawning" ]]; then
  printf '@-completion, glob_files and grep_files must list files through the indexer and never start a process:\n%s' "$feature_spawning" | report
  exit 1
fi
