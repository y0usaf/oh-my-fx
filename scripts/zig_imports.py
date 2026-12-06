"""The one reader of Zig imports that every repository script uses.

It finds each @import the way Zig reads the source. It reads each file from
start to end as Zig's tokenizer does, so a comment, a string, a char literal,
or a multiline string is read whole wherever it starts and an @import inside
one never counts, while space or comments may sit between @import, its
bracket, and its path. An import inside a test block or a comptime branch
counts too. A path's string escapes are decoded as Zig decodes them.

The libfx boundary check, the unit test shards, and the unused import check
import it, and scripts/zig-imports.sh runs it for the module boundary checks:

    python3 scripts/zig_imports.py -- FILE...

prints each import of each file as four fields, each ended by a NUL byte:
the file's name as given, the line of its @import, the decoded path, and the
import as one line safe to print, file:line:@import("path"). A NUL byte is
in no file name, and in no path Zig can import, so a caller reads each field
whole and never splits text. A file it cannot read, one that is not UTF-8,
or an import path that holds a NUL byte stops it with exit status 2.
"""

from __future__ import annotations

import re
import sys

WHITESPACE = r"[ \t\r\n]"
GAP = rf"(?:{WHITESPACE}|//[^\n]*(?![^\n]))*"
STRING = r'"(?:[^"\\\n]|\\.)*"'
OPEN_STRING = r'"(?:[^"\\\n]|\\.?)*(?:"|$)'
OPEN_CHAR = r"'(?:[^'\\\n]|\\.?)*(?:'|$)"
SOURCE = re.compile(
    rf"""
    (?P<import>@import(?![A-Za-z0-9_]){GAP}\({GAP}(?P<path>{STRING}){GAP}(?:,{GAP})?\))
    | //[^\n]*
    | \\\\[^\n]*
    | {OPEN_STRING}
    | {OPEN_CHAR}
    | @{OPEN_STRING}
    | @[A-Za-z_][A-Za-z0-9_]*
    | [^"'/\\@]+
    | .
    """,
    re.VERBOSE | re.MULTILINE,
)
ESCAPE = re.compile(r"\\(x[0-9a-fA-F]{2}|u\{[0-9a-fA-F]+\}|.)")
SIMPLE_ESCAPES = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"', "'": "'"}


def string_value(literal: str) -> str:

    def escape_bytes(match: re.Match[str]) -> bytes:
        escape = match.group(1)
        if escape[0] == "x" and len(escape) == 3:
            return bytes([int(escape[1:], 16)])
        if escape[0] == "u" and len(escape) > 1:
            code_point = int(escape[2:-1], 16)
            if code_point <= 0x10FFFF and not 0xD800 <= code_point <= 0xDFFF:
                return chr(code_point).encode("utf-8")
            return match.group(0).encode("utf-8")
        return SIMPLE_ESCAPES.get(escape, match.group(0)).encode("utf-8")

    out = bytearray()
    written = 0
    for match in ESCAPE.finditer(literal):
        out += literal[written : match.start()].encode("utf-8")
        out += escape_bytes(match)
        written = match.end()
    out += literal[written:].encode("utf-8")
    return out.decode("utf-8", errors="surrogateescape")


def import_paths(text: str) -> list[tuple[int, str]]:
    """Each (line, path) of an @import("path") in Zig source `text`, path decoded."""
    found = []
    line = 1
    counted = 0
    for match in SOURCE.finditer(text):
        if match.group("import") is None:
            continue
        line += text.count("\n", counted, match.start())
        counted = match.start()
        found.append((line, string_value(match.group("path")[1:-1])))
    return found


def display(text: str) -> str:
    out = []
    for ch in text:
        o = ord(ch)
        if 0xDC80 <= o <= 0xDCFF:
            out.append(f"\\x{o - 0xDC00:02x}")
        elif o < 0x20 or 0x7F <= o < 0xA0:
            out.append(f"\\x{o:02x}")
        else:
            out.append(ch)
    return "".join(out)


def main(argv: list[str] | None = None) -> int:
    paths = sys.argv[1:] if argv is None else argv
    if paths[:1] == ["--"]:
        paths = paths[1:]
    out = sys.stdout.buffer
    for path in paths:
        try:
            with open(path, encoding="utf-8", newline="") as file:
                text = file.read()
        except UnicodeDecodeError:
            print(f"zig-imports: cannot read {display(path)}: it is not UTF-8", file=sys.stderr)
            return 2
        except OSError as error:
            print(f"zig-imports: cannot read {display(path)}: {display(error.strerror or str(error))}", file=sys.stderr)
            return 2
        for line, target in import_paths(text):
            if "\0" in target:
                print(f"zig-imports: {display(path)}:{line}: an import path holds a NUL byte", file=sys.stderr)
                return 2
            shown = f'{display(path)}:{line}:@import("{display(target)}")'
            for field in (path, str(line), target, shown):
                out.write(field.encode("utf-8", "surrogateescape") + b"\0")
    out.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
