#!/usr/bin/env bash
set -euo pipefail

readonly max_commits=30
out="${1:?usage: sdk-package-size-base.sh <out-file>}"
repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"

base="$("$(dirname -- "$0")/ci-diff-base.sh")"
git fetch --quiet --no-tags --depth="$max_commits" origin "$base"
commits="$(git log --first-parent --max-count="$max_commits" --format=%H "$base")"

for commit in $commits; do
  name="sdk-package-sizes-$commit"
  mine="select((.expired | not) and .workflow_run.head_branch == \"main\" and .workflow_run.head_sha == \"$commit\" and .workflow_run.head_repository_id == .workflow_run.repository_id)"
  id="$(gh api "repos/$repo/actions/artifacts?name=$name&per_page=100" --jq "[.artifacts[] | $mine][0].id // empty")"
  if [ -z "$id" ]; then
    continue
  fi
  dir="$(mktemp -d)"
  gh api "repos/$repo/actions/artifacts/$id/zip" > "$dir/artifact.zip"
  unzip -q "$dir/artifact.zip" -d "$dir"
  exact=false
  if [ "$commit" = "$base" ]; then
    exact=true
  fi
  jq -n --arg commit "$commit" --argjson exact "$exact" --slurpfile sizes "$dir/package-sizes.json" \
    '{commit: $commit, exact: $exact, sizes: $sizes[0]}' > "$out"
  rm -rf "$dir"
  if [ "$exact" = true ]; then
    echo "Base package sizes: $name, the base itself"
  else
    echo "Base package sizes: $name, an older commit than the base $base"
  fi
  exit 0
done

echo "No sdk-package-sizes artifact for the base $base or the first-parent commits before it, $max_commits in all"
