# shellcheck shell=bash
# scripts/zig_imports.py, which reads the source as Zig does: an @import
# between @import and its bracket, and a path's escapes are decoded. Both

export LC_ALL=C

zig_imports_dir="$(mktemp -d)"
trap 'rm -rf "$zig_imports_dir"' EXIT

zig_imports_in() {
  python3 "$(dirname "${BASH_SOURCE[0]}")/zig_imports.py" -- "$@"
}

zig_imports() {
  local -a files=()
  local file list errors status=0
  list="$(mktemp)"
  errors="$(mktemp)"
  git grep -l -z -e '@import' "$@" > "$list" 2> "$errors" || status=$?
  if ((status > 1)) || [[ -s "$errors" ]]; then
    report < "$errors"
    rm -f "$list" "$errors"
    echo "zig-imports: git grep failed with status $status" >&2
    return 2
  fi
  while IFS= read -r -d '' file; do
    files+=("$file")
  done < "$list"
  rm -f "$list" "$errors"
  if ((${#files[@]} > 0)); then
    zig_imports_in "${files[@]}"
  fi
}

# import_line, the line of its @import; import_target, the decoded path; and
# shellcheck disable=SC2034
read_import() {
  IFS= read -r -d '' import_file &&
    IFS= read -r -d '' import_line &&
    IFS= read -r -d '' import_target &&
    IFS= read -r -d '' import_shown
}

show_found() {
  python3 -B -c '
import sys
sys.path.insert(0, sys.argv[1])
from zig_imports import display
name = display(sys.argv[2])
text = sys.stdin.buffer.read().decode("utf-8", "surrogateescape")
sys.stdout.buffer.write("".join(f"{name}:{display(line)}\n" for line in text.split("\n")).encode("utf-8"))
' "$(dirname "${BASH_SOURCE[0]}")" "$1"
}

report() {
  python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
from zig_imports import display
text = sys.stdin.buffer.read().decode("utf-8", "surrogateescape")
sys.stderr.buffer.write("\n".join(display(line) for line in text.split("\n")).encode("utf-8"))
' "$(dirname "${BASH_SOURCE[0]}")"
}
