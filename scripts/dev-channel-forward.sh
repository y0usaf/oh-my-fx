#!/usr/bin/env bash

set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: dev-channel-forward.sh <channel-commit> <build-commit> <main-commit>" >&2
  exit 2
fi

channel_sha=$1
build_sha=$2
main_sha=$3

decide() {
  echo "$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "move=$1" >> "$GITHUB_OUTPUT"
  fi
  exit 0
}

channel_known=false
if [ -n "$channel_sha" ] && git cat-file -e "${channel_sha}^{commit}" 2>/dev/null; then
  channel_known=true
fi

if [ "$channel_known" = true ] && [ "$channel_sha" != "$build_sha" ] &&
  git merge-base --is-ancestor "$build_sha" "$channel_sha"; then
  decide false "the channel names ${channel_sha}, which already includes ${build_sha}; leaving it unchanged"
fi
if [ "$channel_known" = true ] && git merge-base --is-ancestor "$channel_sha" "$build_sha"; then
  decide true "the channel names ${channel_sha}; moving it to ${build_sha}"
fi
if [ -z "$main_sha" ]; then
  echo "::error::main's newest commit is needed to decide, and it could not be read"
  exit 1
fi
if [ "$main_sha" = "$build_sha" ]; then
  decide true "the channel names no commit in the history of ${build_sha}, which is main's newest commit; moving it"
fi
if [ -z "$channel_sha" ]; then
  decide false "::warning::the channel could not be read, and main advanced to ${main_sha}; leaving it unchanged"
fi
decide false "::warning::the channel's commit ${channel_sha} is not in the history of ${build_sha}, and main advanced to ${main_sha}; leaving it unchanged"
