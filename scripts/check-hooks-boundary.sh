#!/usr/bin/env bash

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/hooks"

normalize() {
  local path="$1"
  local -a parts=()
  local -a kept=()
  local count=0
  local part
  IFS='/' read -r -d '' -a parts < <(printf '%s' "$path") || true
  for part in "${parts[@]}"; do
    case "$part" in
      '' | '.') ;;
      '..')
        if ((count > 0)); then
          count=$((count - 1))
        fi
        ;;
      *)
        kept[count]="$part"
        count=$((count + 1))
        ;;
    esac
  done
  local joined=""
  local index=0
  while ((index < count)); do
    if [[ -z "$joined" ]]; then
      joined="${kept[$index]}"
    else
      joined="$joined/${kept[$index]}"
    fi
    index=$((index + 1))
  done
  printf '%s\n' "$joined"
}

reaching_in=""
zig_imports --untracked -- src ":(exclude)$folder" ":(exclude)src/unit_test_files.zig" > "$zig_imports_dir/outside"
while read_import; do
  [[ "$import_target" == *.zig ]] || continue
  case "${import_file%/*}/$import_target" in
    *hooks*) ;;
    *) continue ;;
  esac
  resolved="$(normalize "${import_file%/*}/$import_target")"
  case "$resolved" in
    "$folder/hooks.zig") ;;
    "$folder"/*) reaching_in+="$import_shown"$'\n' ;;
  esac
done < "$zig_imports_dir/outside"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/hooks.zig may be imported from outside the hooks engine:\n%s' "$folder" "$reaching_in" | report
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
  printf 'The hooks engine may import only std and its own files:\n%s' "$reaching_out" | report
  exit 1
fi

acting=""
while IFS= read -r -d '' file; do
  found="$(awk '
    /^test "/ { exit }
    /^[[:space:]]*\/\// { next }
    {
      bad = ($0 ~ /^(pub )?var /)
      rest = $0
      while (!bad && (pos = index(rest, "std.Io")) > 0) {
        rest = substr(rest, pos + 6)
        if (substr(rest, 1, 7) != ".Writer") bad = 1
      }
      if (!bad && $0 ~ /std\.(fs|posix|os|process|Thread|time|net)([^A-Za-z0-9_]|$)/) bad = 1
      if (!bad && $0 ~ /std\.crypto\.random([^A-Za-z0-9_]|$)/) bad = 1
      if (!bad && $0 ~ /std\.debug\.print/) bad = 1
      if (!bad && $0 ~ /std\.heap\.(page_allocator|c_allocator|raw_c_allocator|smp_allocator|wasm_allocator|DebugAllocator|GeneralPurposeAllocator)([^A-Za-z0-9_]|$)/) bad = 1
      if (bad) print FNR ": " $0
    }
  ' "$file")"
  if [[ -n "$found" ]]; then
    acting+="$(printf '%s' "$found" | show_found "$file")"$'\n'
  fi
done < <(git ls-files -z --cached --others --exclude-standard -- "$folder/*.zig")
if [[ -n "$acting" ]]; then
  printf 'The hooks engine does no I/O of its own: no files, processes, threads, clocks, random numbers, printing, or mutable globals above its tests:\n%s' "$acting" | report
  exit 1
fi
