#!/usr/bin/env bash

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"
repo_root="$(pwd -P)"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/core/agents"

zig_imports --untracked -- src ":(exclude)$folder" ":(exclude)src/unit_test_files.zig" > "$zig_imports_dir/outside"
reaching_in=""
while read_import; do
  if [[ "$import_target" =~ (^|/)agents/[^/]+\.zig$ && ! "$import_target" =~ (^|/)agents/agents\.zig$ ]]; then
    reaching_in+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/outside"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/agents.zig may be imported from outside the agents folder:\n%s' "$folder" "$reaching_in" | report
  exit 1
fi

zig_imports --untracked -- "$folder" > "$zig_imports_dir/inside"
screen_imports=""
while read_import; do
  if [[ "$import_target" =~ (^|/)(ui|terminal)/ || "$import_target" =~ (^|/)main\.zig$ ]]; then
    screen_imports+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/inside"
if [[ -n "$screen_imports" ]]; then
  printf 'An agent holds no screen or terminal state, so %s may not import src/ui, the terminal runtime, or main.zig:\n%s' "$folder" "$screen_imports" | report
  exit 1
fi

step_imports=()
targets=()
while read_import; do
  [[ "$import_target" == *.zig ]] || continue
  source_dir="."
  if [[ "$import_file" == */* ]]; then source_dir="${import_file%/*}"; fi
  target_dir="."
  if [[ "$import_target" == */* ]]; then target_dir="${import_target%/*}"; fi
  target_dir="$(cd -- "$source_dir/$target_dir" 2>/dev/null && pwd -P)" || continue
  target="$target_dir/${import_target##*/}"
  [[ -f "$target" ]] || continue
  case "$target" in "$repo_root/$folder/"*) continue ;; esac
  step_imports+=("$import_shown")
  targets+=("${target#"$repo_root"/}")
done < "$zig_imports_dir/inside"
one_step=""
if ((${#targets[@]} > 0)); then
  unique=()
  while IFS= read -r -d '' target; do
    unique+=("$target")
  done < <(printf '%s\0' "${targets[@]}" | sort -zu)
  zig_imports_in "${unique[@]}" > "$zig_imports_dir/targets"
  reaching_files=()
  reaching_imports=()
  while read_import; do
    if [[ "$import_target" =~ (^|/)ui/ || "$import_target" =~ (^|/)main\.zig$ ]]; then
      reaching_files+=("$import_file")
      reaching_imports+=("$import_shown")
    fi
  done < "$zig_imports_dir/targets"
  if ((${#reaching_files[@]} > 0)); then
    for index in "${!targets[@]}"; do
      for found in "${!reaching_files[@]}"; do
        if [[ "${reaching_files[$found]}" == "${targets[$index]}" ]]; then
          one_step+="${step_imports[$index]} leads to ${reaching_imports[$found]}"$'\n'
          break
        fi
      done
    done
  fi
fi
if [[ -n "$one_step" ]]; then
  printf 'An agent reaches no screen through the files it imports:\n%s' "$one_step" | report
  exit 1
fi
