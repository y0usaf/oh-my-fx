"""The one rule for the file a Zig @import path names, which every
repository script uses.

The imports themselves come from Zig's own parser (scripts/zig_facts.py).
This module holds the rule for the file an import path names (`import_path`,
`real_path`), so every check reads a path as its exact bytes and applies its
rule to the same file Zig reads, and `display`, which every check uses to
print outside text safely.

The module boundary checks (scripts/check_boundaries.py), the libfx boundary
check, the unit test shards, and the unused import check import it.
"""

from __future__ import annotations

import posixpath
import re
from pathlib import Path

WHITESPACE = r"[ \t\r\n]"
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
                return chr(code_point).encode("utf-8", "surrogateescape")
            return match.group(0).encode("utf-8", "surrogateescape")
        return SIMPLE_ESCAPES.get(escape, match.group(0)).encode("utf-8", "surrogateescape")

    out = bytearray()
    written = 0
    for match in ESCAPE.finditer(literal):
        out += literal[written : match.start()].encode("utf-8", "surrogateescape")
        out += escape_bytes(match)
        written = match.end()
    out += literal[written:].encode("utf-8", "surrogateescape")
    return out.decode("utf-8", errors="surrogateescape")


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


class ImportPathError(ValueError):
    pass

def import_path(source: str, target: str) -> str | None:
    if "\0" in target:
        raise ImportPathError("an import path holds a NUL byte")
    if not target.endswith(".zig"):
        return None
    return posixpath.normpath(posixpath.join(posixpath.dirname(source), target))


def real_path(root: Path, path: str) -> str | None:
    target = root / path
    try:
        try:
            real = target.resolve(strict=True)
        except (FileNotFoundError, NotADirectoryError):
            real = target.resolve()
    except RuntimeError:
        raise ImportPathError(f"{path} leads into a link loop") from None
    except OSError as error:
        raise ImportPathError(f"{path} cannot be resolved: {error.strerror or error}") from None
    return real.relative_to(root).as_posix() if real.is_relative_to(root) else None
