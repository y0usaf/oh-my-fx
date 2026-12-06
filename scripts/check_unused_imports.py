"""Fail CI when a Zig file under src/ keeps an import that it never uses.

An unused import is dead code. Zig reads a declaration only when something
names it, so the import does nothing, but it still says that the file depends
on another module, and so it hides the real shape of the code.

The check looks at each top-level private import of the form
`const name = @import("...");`, with `zig fmt`'s trailing comma inside the
call when it wraps and any `.field` after the call. The import is unused when
no other token in its file names it as code. It reads each file from start to
end as Zig's tokenizer does, so a name inside a comment, a string, a char
literal, or a multiline string never counts, and `@"name"` counts as the name.

A wrong "unused" blocks good code, while a missed one only leaves dead code,
so every other token with the name counts as a use unless it surely declares
something else: a member or an enum literal (`.name`), a label (`name:` before
a block, a loop, or a switch, and `break :name`), or a container field
(`name:` right after `{`, `,`, `;`, or `}`, with or without `comptime` between).
A name before `:` anywhere else, as in `[1 + name:0]u8`, `arr[0..comptime
name :0]`, or `asm (name : ...)`, is a use. An enum,
union, or error-set tag of the same name also counts as a use, so it can hide
an unused import, but never flag a used one.

Only that one form is checked. A `pub` import is skipped, because another
file may use it. So is an import inside a function, a test, or a struct, an
import with a type (`const name: T = @import(...)`), and an import whose
value goes on past its `.field`s, such as `@import("a").f()` or
`if (c) struct {} else @import("a")`. Zig already refuses an unused local
constant.

Run from the repository root: python3 -m scripts.check_unused_imports
"""

from __future__ import annotations

import argparse
import re
from collections import Counter
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

from scripts import child_process
from scripts.zig_imports import WHITESPACE, display, string_value

ROOT_DIR = "src"
GIT_SECONDS = 60


def _string_pattern(close: str) -> str:
    return rf'"(?:[^"\\\n]|\\.?)*(?:(?P<{close}>")|$)'


TOKEN = re.compile(
    rf"""
    (?P<comment>//[^\n]*)
    | (?P<multiline>\\\\[^\n]*)
    | (?P<quoted>@{_string_pattern("quoted_close")})
    | (?P<string>{_string_pattern("string_close")})
    | (?P<char>'(?:[^'\\\n]|\\.?)*(?:'|$))
    | (?P<builtin>@[A-Za-z_][A-Za-z0-9_]*)
    | (?P<number>[0-9][A-Za-z0-9_]*)
    | (?P<ident>[A-Za-z_][A-Za-z0-9_]*)
    | (?P<space>{WHITESPACE}+)
    | (?P<punct>.)
    """,
    re.VERBOSE | re.MULTILINE,
)


@dataclass(frozen=True)
class Token:
    kind: str
    text: str
    line: int


NAME_KINDS = ("ident", "quoted")


def syntax(toks: list[Token], j: int) -> str | None:
    if j < 0 or j >= len(toks) or toks[j].kind == "quoted":
        return None
    return toks[j].text


@dataclass(frozen=True)
class UnusedImport:
    path: str
    line: int
    name: str


def tokens(source: str) -> list[Token]:
    out: list[Token] = []
    line = 1
    for match in TOKEN.finditer(source):
        kind = match.lastgroup or "punct"
        text = match.group()
        if kind in ("quoted", "string") and match.group(f"{kind}_close") is None:
            kind = "unclosed"
        if kind == "quoted":
            out.append(Token("quoted", string_value(text[2:-1]), line))
        elif kind in ("ident", "builtin", "punct", "string"):
            out.append(Token(kind, text, line))
        line += text.count("\n")
    return out


def import_end(toks: list[Token], const_index: int) -> int | None:
    """The index after the `)` of `const name = @import("path")`, which may
    hold a trailing comma, or None when the tokens at `const_index` are not
    that form."""

    def text(j: int) -> str | None:
        return syntax(toks, j)

    j = const_index + 1
    if j >= len(toks) or toks[j].kind not in NAME_KINDS:
        return None
    if text(j + 1) != "=" or text(j + 3) != "(":
        return None
    # Only the builtin starts an import: a quoted name such as @"@import" or
    if j + 2 >= len(toks) or toks[j + 2].kind != "builtin" or toks[j + 2].text != "@import":
        return None
    j += 4
    if j >= len(toks) or toks[j].kind != "string":
        return None
    j += 1
    if text(j) == ",":
        j += 1
    if text(j) != ")":
        return None
    return j + 1


def top_level_imports(toks: list[Token]) -> list[int]:
    """The index of the name of each private top-level
    `const name = @import("...")` that ends at its `;`."""
    found: list[int] = []
    depth = 0
    for i, tok in enumerate(toks):
        if tok.kind == "punct" and tok.text in "{(":
            depth += 1
            continue
        if tok.kind == "punct" and tok.text in "})":
            depth -= 1
            continue
        if depth != 0 or tok.kind != "ident" or tok.text != "const":
            continue
        if i > 0 and toks[i - 1].kind == "ident" and toks[i - 1].text == "pub":
            continue
        end = import_end(toks, i)
        if end is None:
            continue
        while end + 1 < len(toks) and syntax(toks, end) == "." and toks[end + 1].kind in NAME_KINDS:
            end += 2
        if syntax(toks, end) == ";":
            found.append(i + 1)
    return found


LABELED = ("{", "while", "for", "inline", "switch")
BEFORE_FIELD = ("{", ",", ";", "}")


def is_use(toks: list[Token], i: int) -> bool:
    before = syntax(toks, i - 1)
    if before == ".":
        return syntax(toks, i - 2) == "."
    if before == ":" and syntax(toks, i - 2) in ("break", "continue"):
        return False
    if syntax(toks, i + 1) == ":":
        after = syntax(toks, i + 2)
        if after in LABELED:
            return False
        if before == "comptime":
            before = syntax(toks, i - 2)
        if before in BEFORE_FIELD:
            return False
    return True


def unused_in(path: str, source: str) -> list[UnusedImport]:
    toks = tokens(source)
    decls = top_level_imports(toks)
    names = {toks[decl].text for decl in decls}
    declared = set(decls)
    uses = Counter(
        tok.text
        for j, tok in enumerate(toks)
        if tok.kind in NAME_KINDS and tok.text in names and j not in declared and is_use(toks, j)
    )
    return [UnusedImport(path, toks[decl].line, toks[decl].text) for decl in decls if uses[toks[decl].text] == 0]


def tracked_zig_files(root: Path) -> list[str]:
    try:
        listed = child_process.run(
            ["git", "ls-files", "-z", "--", f"{ROOT_DIR}/*.zig"],
            timeout_s=GIT_SECONDS,
            cwd=root,
            check=True,
        ).stdout.decode("utf-8", errors="surrogateescape")
    except subprocess.TimeoutExpired:
        raise SystemExit(f"git ls-files did not finish in {GIT_SECONDS} s") from None
    return sorted(path for path in listed.split("\0") if path)


@dataclass(frozen=True)
class Unreadable:
    path: str
    reason: str


def unused_imports(root: Path, files: list[str]) -> tuple[list[UnusedImport], list[Unreadable]]:
    found: list[UnusedImport] = []
    unreadable: list[Unreadable] = []
    for path in files:
        try:
            source = (root / path).read_bytes().decode("utf-8")
        except UnicodeDecodeError:
            unreadable.append(Unreadable(path, "not UTF-8"))
            continue
        except OSError as error:
            unreadable.append(Unreadable(path, f"cannot read ({error.strerror or error})"))
            continue
        found.extend(unused_in(path, source))
    return found, unreadable


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.parse_args(argv)
    root = Path.cwd()
    found, unreadable = unused_imports(root, tracked_zig_files(root))
    if not found and not unreadable:
        return 0
    if unreadable:
        print("Files the check cannot read:", file=sys.stderr)
        for item in unreadable:
            print(f"  {display(item.path)}: {display(item.reason)}", file=sys.stderr)
    if found:
        print("Unused imports; delete each line:", file=sys.stderr)
        for item in found:
            print(f"  {display(item.path)}:{item.line}: {display(item.name)}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
