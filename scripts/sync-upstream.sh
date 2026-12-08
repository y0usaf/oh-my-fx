#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat <<'EOF'
usage: scripts/sync-upstream.sh [--bootstrap] [REVISION]

Strips upstream fx at REVISION with cleanker and commits the result onto the
upstream-stripped branch, one commit per sync with no upstream parents, so
`git merge upstream-stripped` merges stripped code into stripped code and
conflicts only where the fork changed what upstream changed. REVISION defaults
to upstream/main after a fetch. The fork's .cleankerignore applies to the strip,
the fork's scripts/strip_tests.py then removes upstream's tests and CI, and
zig fmt (ZIG, or zig on PATH) formats what the strips leave.

  --bootstrap   start upstream-stripped at REVISION, the upstream commit the
                current branch was last synced to, and record it as merged
                into the current branch without changing its tree

Merge with `git merge upstream-stripped` after a sync.
EOF
}

bootstrap=false
revision=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --bootstrap) bootstrap=true ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*)
      usage >&2
      exit 2
      ;;
    *) revision="$1" ;;
  esac
  shift
done

command -v cleanker >/dev/null || {
  printf 'sync-upstream: cleanker is not on PATH\n' >&2
  exit 1
}
zig="${ZIG:-zig}"
command -v "$zig" >/dev/null || {
  printf 'sync-upstream: zig is not on PATH; set ZIG to the Zig that builds fx\n' >&2
  exit 1
}

repo_root="$(git rev-parse --show-toplevel)"
CDPATH='' cd -- "$repo_root"

branch="upstream-stripped"
ref="refs/heads/$branch"

if [[ -z "$revision" ]]; then
  git fetch -q upstream
  revision="upstream/main"
fi
upstream_sha="$(git rev-parse --verify "$revision^{commit}")"

previous=""
if git show-ref -q --verify "$ref"; then
  [[ "$bootstrap" == true ]] && {
    printf 'sync-upstream: %s already exists; --bootstrap starts it\n' "$branch" >&2
    exit 1
  }
  previous="$(git rev-parse "$ref")"
elif [[ "$bootstrap" != true ]]; then
  printf 'sync-upstream: no %s branch; run with --bootstrap and the upstream commit last synced\n' "$branch" >&2
  exit 1
fi

work="$(mktemp -d)"
cleanup() {
  git worktree remove --force "$work/tree" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

git worktree add -q --detach "$work/tree" "$upstream_sha"
if git cat-file -e HEAD:.cleankerignore 2>/dev/null; then
  git show HEAD:.cleankerignore > "$work/tree/.cleankerignore"
fi
(CDPATH='' cd -- "$work/tree" && cleanker clean . >"$work/clean.log" 2>&1) || {
  cat "$work/clean.log" >&2
  printf 'sync-upstream: cleanker failed on upstream %s\n' "$upstream_sha" >&2
  exit 1
}
git show HEAD:scripts/strip_tests.py > "$work/strip_tests.py"
(CDPATH='' cd -- "$work/tree" && git add -A && python3 "$work/strip_tests.py" >"$work/strip.log" 2>&1) || {
  cat "$work/strip.log" >&2
  printf 'sync-upstream: strip_tests.py failed on upstream %s\n' "$upstream_sha" >&2
  exit 1
}
git -C "$work/tree" ls-files -z '*.zig' | (CDPATH='' cd -- "$work/tree" && xargs -0 "$zig" fmt >/dev/null)
git -C "$work/tree" add -A
tree="$(git -C "$work/tree" write-tree)"

if [[ -n "$previous" && "$(git rev-parse "$previous^{tree}")" == "$tree" ]]; then
  printf 'sync-upstream: %s already holds upstream %s stripped\n' "$branch" "${upstream_sha:0:12}"
  exit 0
fi

message="$(printf 'Strip upstream fx %s\n\nUpstream-Commit: %s\n' "${upstream_sha:0:12}" "$upstream_sha")"
if [[ -n "$previous" ]]; then
  commit="$(git commit-tree "$tree" -p "$previous" -m "$message")"
else
  commit="$(git commit-tree "$tree" -m "$message")"
fi
git update-ref "$ref" "$commit" ${previous:+"$previous"}
printf 'sync-upstream: %s is upstream %s stripped (%s)\n' "$branch" "${upstream_sha:0:12}" "${commit:0:12}"

if [[ "$bootstrap" == true ]]; then
  git merge -q -s ours --allow-unrelated-histories --no-edit \
    -m "Record upstream fx ${upstream_sha:0:12} stripped as merged" "$branch"
  printf 'sync-upstream: recorded %s as merged into %s\n' "$branch" "$(git branch --show-current)"
fi
