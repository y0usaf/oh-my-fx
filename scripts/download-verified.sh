#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: $0 <url> <sha256> <output>" >&2
  exit 2
fi
url=$1
digest=$2
output=$3
attempts=${DOWNLOAD_ATTEMPTS:-5}
delay_seconds=${DOWNLOAD_RETRY_DELAY_SECONDS:-2}

digest_of() {
  sha256sum < "$1" | cut -d ' ' -f 1
}

if [ -f "$output" ] && [ "$(digest_of "$output")" = "$digest" ]; then
  echo "$output: already present with the pinned digest"
  exit 0
fi

partial="$output.partial"
attempt=1
while :; do
  rm -f -- "$partial"
  if curl -fsSL --connect-timeout 20 --max-time 300 -o "$partial" "$url"; then
    got=$(digest_of "$partial")
    if [ "$got" = "$digest" ]; then
      mv -f -- "$partial" "$output"
      echo "$output: downloaded on attempt $attempt"
      exit 0
    fi
    echo "::warning::$url: attempt $attempt got SHA-256 $got, expected $digest"
  else
    echo "::warning::$url: attempt $attempt failed"
  fi
  if [ "$attempt" -ge "$attempts" ]; then
    rm -f -- "$partial"
    echo "::error::$url: no verified download after $attempts attempts"
    exit 1
  fi
  sleep "$delay_seconds"
  delay_seconds=$((delay_seconds * 2))
  attempt=$((attempt + 1))
done
