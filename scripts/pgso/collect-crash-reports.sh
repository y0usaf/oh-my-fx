#!/bin/sh
set -eu

dest=${1:?usage: collect-crash-reports.sh <folder>}
reports="$HOME/Library/Logs/DiagnosticReports"
found=0
if [ -d "$reports" ]; then
  for report in "$reports"/fx-*.ips "$reports"/fx-*.crash; do
    [ -f "$report" ] || continue
    mkdir -p -- "$dest"
    cp -p -- "$report" "$dest/"
    found=$((found + 1))
  done
fi
echo "fx crash reports: $found"
