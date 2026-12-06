#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 2 ]; then
  printf 'usage: %s <base-revision> <head-revision>\n' "$0" >&2
  exit 2
fi

base="$1"
head="$2"

libfx=false
mcp=false
transcript_window=false
subagent=false
managed_execution=false
acp=false
libfx_reasons=()
mcp_reasons=()
transcript_window_reasons=()
subagent_reasons=()
managed_execution_reasons=()
acp_reasons=()

require_libfx() {
  libfx=true
  libfx_reasons+=("$1")
}

require_mcp() {
  mcp=true
  mcp_reasons+=("$1")
}

require_transcript_window() {
  transcript_window=true
  transcript_window_reasons+=("$1")
}

require_subagent() {
  subagent=true
  subagent_reasons+=("$1")
}

require_managed_execution() {
  managed_execution=true
  managed_execution_reasons+=("$1")
}

require_acp() {
  acp=true
  acp_reasons+=("$1")
}

require_all() {
  require_libfx "$1"
  require_mcp "$1"
  require_transcript_window "$1"
  require_subagent "$1"
  require_managed_execution "$1"
  require_acp "$1"
}

for revision in "$base" "$head"; do
  if ! git rev-parse --verify --quiet "$revision^{commit}" >/dev/null; then
    printf 'error: cannot read revision %s; CI cannot decide which checks to run\n' "$revision" >&2
    exit 1
  fi
done

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

if ! git -c core.quotePath=false diff --name-only --no-renames -z "$base" "$head" > "$tmp"; then
  printf 'error: git diff %s %s failed; CI cannot decide which checks to run\n' "$base" "$head" >&2
  exit 1
fi

if [ -n "${CI_NEED_REQUESTED:-}" ]; then
  require_all "$CI_NEED_REQUESTED"
fi

while IFS= read -r -d '' path; do
  [ -n "$path" ] || continue
  case "$path" in
    .github/workflows/ci.yml | scripts/detect-ci-need.sh | scripts/ci-diff-base.sh)
      require_all "$path: the checks changed" ;;
    build.zig | build.zig.zon)
      require_all "$path: build configuration changed" ;;
    sdk/*)
      require_libfx "$path: libfx SDK changed" ;;
    tests/tla/sdk/* | scripts/sdk-model-check.sh)
      require_libfx "$path: libfx model or its check changed" ;;
    tests/tla/drivers/mcp/* | tests/tla/drivers/mcp_host/*)
      require_mcp "$path: MCP driver changed" ;;
    tests/tla/drivers/acp/*)
      require_acp "$path: ACP driver changed" ;;
    tests/tla/drivers/sdk/*)
      require_libfx "$path: libfx driver changed" ;;
    tests/tla/drivers/lib/*)
      require_libfx "$path: shared driver code changed"
      require_mcp "$path: shared driver code changed"
      require_transcript_window "$path: shared driver code changed"
      require_subagent "$path: shared driver code changed"
      require_managed_execution "$path: shared driver code changed"
      require_acp "$path: shared driver code changed" ;;
    tests/tla/drivers/subagent/* | tests/tla/drivers/session/write.test.ts | tests/tla/drivers/session/live.test.ts | tests/tla/drivers/session/accepted-input.test.ts)
      require_subagent "$path: subagent, session-write, live sessions, or accepted-input driver changed" ;;
    tests/tla/drivers/managed_execution/*)
      require_managed_execution "$path: shell quiet notice driver changed" ;;
    tests/tla/drivers/transcript_window/*)
      require_transcript_window "$path: transcript window driver changed" ;;
    tests/tla/drivers/graph.mjs)
      require_libfx "$path: shared driver code changed"
      require_transcript_window "$path: shared driver code changed"
      require_managed_execution "$path: shared driver code changed" ;;
    tests/tla/drivers/*.mjs)
      if [[ "${path#tests/tla/drivers/}" != */* ]]; then
        require_libfx "$path: libfx driver changed"
      fi ;;
    src/napi_*.zig | src/wasm_core_main.zig)
      require_libfx "$path: libfx entry point changed" ;;
    src/acp/*)
      require_libfx "$path: code libfx owns changed"
      require_acp "$path: ACP code changed" ;;
    src/core/hosts/native_keychain.zig)
      require_libfx "$path: code libfx owns changed"
      require_mcp "$path: the keychain timeout StoreLockBudget.tla checks changed" ;;
    src/core/hosts/* | src/core/session_manager/*)
      require_libfx "$path: code libfx owns changed" ;;
    src/mcp/* | src/core/mcp_host/* | src/core/mcp/* | src/core/shared/net_connect.zig)
      require_mcp "$path: MCP code changed" ;;
    src/core/app/app_mcp_runtime.zig)
      require_mcp "$path: the host's leases, swaps and sign-in sink changed" ;;
    src/builtins/mcp.zig)
      require_mcp "$path: the host's loading and config reading changed" ;;
    tests/tla/mcp/* | tests/tla/mcp_host/*)
      require_mcp "$path: MCP model changed" ;;
    src/ui/transcript/transcript_window*)
      require_transcript_window "$path: transcript window code changed" ;;
    tests/tla/transcript_window/*)
      require_transcript_window "$path: transcript window model changed" ;;
    src/core/execution/quiet_notice.zig | src/core/execution/managed_execution.zig | src/tools/shell/*)
      require_managed_execution "$path: shell quiet notice code changed" ;;
    tests/tla/managed_execution/*)
      require_managed_execution "$path: shell quiet notice model changed" ;;
    src/core/subagent/* | src/core/session/* | src/core/agent/worker_runtime.zig | src/core/agent/runtime/parallel_execution.zig | src/core/app/app_session_runtime.zig)
      require_subagent "$path: subagent, session, or accepted-input code changed" ;;
    tests/tla/subagent/* | tests/tla/session/SessionWrite* | tests/tla/session/session-write* | tests/tla/session/LiveSessions* | tests/tla/session/live-* | tests/tla/session/AcceptedInput* | tests/tla/session/accepted-*)
      require_subagent "$path: subagent, session-write, live sessions, or accepted-input model changed" ;;
    tests/tla/acp/*)
      require_acp "$path: ACP model changed" ;;
    tests/tla/lib/*)
      require_libfx "$path: shared model-check code changed"
      require_mcp "$path: shared model-check code changed"
      require_subagent "$path: shared model-check code changed"
      require_managed_execution "$path: shared model-check code changed"
      require_acp "$path: shared TLC script changed" ;;
    tests/e2e/mcp-rules-paths.ts | tests/e2e/conditional-guidance-oracle.ts)
      require_mcp "$path: a file the MCP drivers load changed" ;;
    tests/e2e/fixtures/mcp-modern-http.ts)
      require_mcp "$path: a file the MCP drivers load changed"
      require_subagent "$path: a file the accepted-input driver loads changed" ;;
    tests/e2e/tmux-helpers.ts | tests/e2e/fixtures/held-replies.ts | tests/evals/eval-helpers.ts)
      require_mcp "$path: a file the MCP drivers load changed"
      require_subagent "$path: a file the subagent and session drivers load changed"
      require_managed_execution "$path: a file the shell quiet notice driver loads changed"
      require_acp "$path: a file the ACP drivers load changed" ;;
    tests/e2e/saved-sessions.ts)
      require_subagent "$path: a file the accepted-input driver loads changed"
      require_acp "$path: a file the ACP drivers load changed" ;;
    tests/e2e/fixtures/mcp-* | tests/e2e/render-lab/tape.ts)
      require_mcp "$path: a file the MCP drivers load changed" ;;
  esac
  case "$path" in
    tests/e2e/tmux-helpers.ts | tests/e2e/fixtures/held-replies.ts | tests/e2e/saved-sessions.ts | tests/evals/eval-helpers.ts)
      require_transcript_window "$path: a file the transcript window drivers load changed" ;;
  esac
done < "$tmp"

report() {
  local name="$1" needed="$2"
  shift 2
  if [ "$needed" = true ]; then
    printf '%s check needed:\n' "$name"
    printf '  %s\n' "$@"
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      {
        printf '### %s check runs\n\n' "$name"
        printf -- '- %s\n' "$@"
        printf '\n'
      } >>"$GITHUB_STEP_SUMMARY"
    fi
  else
    printf 'No %s change; the %s check runs on main.\n' "$name" "$name"
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      printf 'No %s change; the %s check runs on main.\n\n' "$name" "$name" >>"$GITHUB_STEP_SUMMARY"
    fi
  fi
}

report libfx "$libfx" ${libfx_reasons[@]+"${libfx_reasons[@]}"}
report MCP "$mcp" ${mcp_reasons[@]+"${mcp_reasons[@]}"}
report "transcript window" "$transcript_window" ${transcript_window_reasons[@]+"${transcript_window_reasons[@]}"}
report "subagent and session-write" "$subagent" ${subagent_reasons[@]+"${subagent_reasons[@]}"}
report "shell quiet notice" "$managed_execution" ${managed_execution_reasons[@]+"${managed_execution_reasons[@]}"}
report ACP "$acp" ${acp_reasons[@]+"${acp_reasons[@]}"}

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    printf 'libfx=%s\n' "$libfx"
    printf 'mcp=%s\n' "$mcp"
    printf 'transcript_window=%s\n' "$transcript_window"
    printf 'subagent=%s\n' "$subagent"
    printf 'managed_execution=%s\n' "$managed_execution"
    printf 'acp=%s\n' "$acp"
  } >>"$GITHUB_OUTPUT"
fi
