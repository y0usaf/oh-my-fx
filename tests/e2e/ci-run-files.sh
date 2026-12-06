#!/usr/bin/env bash
set -uo pipefail

if [ "$#" -eq 0 ]; then
  printf 'usage: %s <test-file>[#<part>/<parts>]...\n' "$0" >&2
  exit 2
fi

readonly max_safe_integer=9007199254740991
split_unit='^[^#]+#([1-9][0-9]{0,15})/([1-9][0-9]{0,15})$'
for unit in "$@"; do
  [[ "$unit" == *"#"* ]] || continue
  if [[ ! "$unit" =~ $split_unit ]] ||
    ((BASH_REMATCH[1] > BASH_REMATCH[2] || BASH_REMATCH[2] > max_safe_integer)); then
    printf '%s: each argument must be <test-file> or <test-file>#<part>/<parts>, such as 1/2: %s\n' "$0" "$unit" >&2
    exit 2
  fi
done

CDPATH='' cd -- "$(dirname -- "$0")/." || exit 1

unset TMUX TMUX_PANE

readonly MAX_TARGETED_RETRIES=20
readonly RETRY_HELPER="./ci-retry-filter.ts"

run_unit() {
  if [ -n "$part" ]; then
    FX_E2E_PART="$part" TMUX_TMPDIR="$tmux_dir" bun test --max-concurrency 1 "$@" "./$test_file"
  else
    env -u FX_E2E_PART TMUX_TMPDIR="$tmux_dir" bun test --max-concurrency 1 "$@" "./$test_file"
  fi
}

warn_retry() {
  printf '::warning title=E2E passed only on retry::%s failed and then passed on retry. Investigate it as a possible race.\n' "$unit"
}

retry_whole_unit() {
  TMUX_TMPDIR="$tmux_dir" tmux kill-server 2>/dev/null || true
  if run_unit; then
    warn_retry
  else
    status=1
  fi
}

tmux_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fx-e2e-tmux"
status=0
index=0

for unit in "$@"; do
  test_file="${unit%%#*}"
  part=""
  if [ "$test_file" != "$unit" ]; then
    part="${unit#*#}"
  fi
  tmux_dir="$tmux_root-$index"
  log_file="$tmux_dir/attempt1.log"
  retry_log="$tmux_dir/retry.log"
  mkdir -p "$tmux_dir"
  rm -f "$log_file" "$retry_log"

  run_unit 2>&1 | tee "$log_file"
  run_status=$?

  if [ "$run_status" -ne 0 ]; then
    retry_spec=$(bun "$RETRY_HELPER" filter "$log_file" "$MAX_TARGETED_RETRIES" 2>/dev/null || true)
    failed_count=""
    retry_filter=""
    if [ -n "$retry_spec" ]; then
      failed_count="${retry_spec%%$'\n'*}"
      retry_filter="${retry_spec#*$'\n'}"
    fi

    TMUX_TMPDIR="$tmux_dir" tmux kill-server 2>/dev/null || true

    if [ -n "$retry_filter" ] && [ "$retry_filter" != "$retry_spec" ]; then
      printf 'Retrying %s failed E2E test(s) after resetting tmux: %s\n' "$failed_count" "$unit"
      run_unit -t "$retry_filter" 2>&1 | tee "$retry_log"
      retry_status=$?
      if [ "$retry_status" -eq 0 ]; then
        if bun "$RETRY_HELPER" matched-all "$log_file" "$retry_log"; then
          warn_retry
        else
          printf 'Targeted E2E retry did not run all %s failed test(s); falling back to whole-file retry: %s\n' "$failed_count" "$unit"
          retry_whole_unit
        fi
      elif bun "$RETRY_HELPER" matched-zero "$retry_log"; then
        printf 'Targeted E2E retry matched 0 tests; falling back to whole-file retry: %s\n' "$unit"
        retry_whole_unit
      else
        status=1
      fi
    else
      printf 'Retrying failed E2E file after resetting tmux: %s\n' "$unit"
      retry_whole_unit
    fi
  fi

  rm -f "$log_file" "$retry_log"
  TMUX_TMPDIR="$tmux_dir" tmux kill-server 2>/dev/null || true
  index=$((index + 1))
done

exit "$status"
