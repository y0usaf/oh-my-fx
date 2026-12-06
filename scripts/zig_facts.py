
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path

from scripts import child_process, zig_text
from scripts.zig_imports import string_value

REPOSITORY = Path(__file__).resolve().parent.parent
SOURCE = REPOSITORY / "scripts" / "zig_facts.zig"


class FactsError(Exception):
    pass


@dataclass(frozen=True)
class EqlCall:

    line: int
    in_test: bool
    values: tuple[tuple[str, ...], ...]


@dataclass(frozen=True)
class Call:

    line: int
    function: str
    callee: str
    args: tuple[str, ...]


@dataclass(frozen=True)
class StartCall:

    line: int
    in_test: bool
    function: str | None
    testing: bool
    path: tuple[str, ...]


@dataclass(frozen=True)
class Facts:
    """What Zig reads in one file. `error` is set when Zig cannot parse it or
    rejects an @import path in it, and the other facts are then empty."""

    path: str
    error: str | None
    imports: tuple[tuple[int, str], ...] = ()
    tests: tuple[tuple[int, int, str | None], ...] = ()
    tests_start: int | None = None
    globals: tuple[tuple[int, int], ...] = ()
    eql: tuple[EqlCall, ...] = ()
    decls: tuple[tuple[int, int, bool, bool, str | None], ...] = ()
    uses: tuple[tuple[int, str], ...] = ()
    starts: tuple[StartCall, ...] = ()
    calls: tuple[Call, ...] | None = None
    code: str | None = None


def text(hex_bytes: str) -> str:
    return zig_text.decode(bytes.fromhex(hex_bytes))


_tool: Path | None = None


def zon_string(output: str, name: str) -> str | None:
    match = re.search(rf'^[ ]*\.{name} = "((?:[^"\\\n]|\\.)*)",$', output, re.MULTILINE)
    return None if match is None else string_value(match.group(1))


ZIG_ENV_SECONDS = 60
BUILD_SECONDS = 900
READ_SECONDS = 300

BUILD_OPTIONS = ("-O", "ReleaseSafe", "-mcpu=baseline")


def zig_run(command: list[str], seconds: int, **options: object) -> subprocess.CompletedProcess[bytes]:
    try:
        return child_process.run(command, timeout_s=seconds, **options)
    except subprocess.TimeoutExpired:
        raise FactsError(f"{' '.join(command[:2])} did not finish in {seconds} s") from None
    except OSError as error:
        raise FactsError(f"cannot run {' '.join(command[:2])}: {error.strerror or error}") from None


def reason(stderr: bytes) -> str:
    return stderr.decode("utf-8", "surrogateescape").strip()


def tool() -> Path:
    global _tool
    if _tool is not None:
        return _tool
    zig = shutil.which("zig")
    if zig is None:
        raise FactsError("zig is not on PATH; the check reads Zig files with Zig's own parser")
    env = zig_run([zig, "env"], ZIG_ENV_SECONDS)
    if env.returncode != 0:
        raise FactsError(f"zig env failed with status {env.returncode}: {reason(env.stderr)}")
    output = env.stdout.decode("utf-8", "surrogateescape")
    named, version = zon_string(output, "global_cache_dir"), zon_string(output, "version")
    if named is None or version is None:
        raise FactsError("zig env names no global cache folder or version")
    cache = Path(os.path.abspath(named))
    try:
        options = " ".join(BUILD_OPTIONS).encode("utf-8")
        key = hashlib.sha256(SOURCE.read_bytes() + b"\0" + version.encode("utf-8", "surrogateescape") + b"\0" + options).hexdigest()[:16]
    except OSError as error:
        raise FactsError(f"cannot read {SOURCE}: {error.strerror or error}") from None
    binary = cache / "fx-zig-facts" / key / "zig_facts"
    if not binary.is_file():
        try:
            binary.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(dir=binary.parent) as scratch:
                built = Path(scratch) / "zig_facts"
                command = [
                    zig,
                    "build-exe",
                    *BUILD_OPTIONS,
                    str(SOURCE),
                    f"-femit-bin={built}",
                    "--global-cache-dir",
                    str(cache),
                    "--cache-dir",
                    str(Path(scratch) / "cache"),
                ]
                result = zig_run(command, BUILD_SECONDS, cwd=scratch)
                if result.returncode != 0:
                    raise FactsError(f"zig build-exe {SOURCE.name} failed with status {result.returncode}: {reason(result.stderr)}")
                os.replace(built, binary)
        except OSError as error:
            raise FactsError(f"cannot build {SOURCE.name} into {binary.parent}: {error.strerror or error}") from None
    _tool = binary
    return binary


def read(root: Path, paths: Iterable[str], code: bool = False, calls: bool = False) -> dict[str, Facts]:
    names = list(dict.fromkeys(paths))
    if not names:
        return {}
    program = tool()
    with tempfile.TemporaryDirectory() as scratch:
        listing = Path(scratch) / "paths"
        output = Path(scratch) / "facts"
        listing.write_bytes(b"".join(os.fsencode(name) + b"\0" for name in names))
        command = [str(program), str(root), str(listing), str(output)] + (["--code"] if code else []) + (["--calls"] if calls else [])
        try:
            result = child_process.run(command, timeout_s=READ_SECONDS)
        except subprocess.TimeoutExpired:
            raise FactsError(f"{SOURCE.name} did not finish in {READ_SECONDS} s") from None
        except OSError as error:
            raise FactsError(f"cannot run {SOURCE.name} from {program}: {error.strerror or error}") from None
        if result.returncode != 0:
            raise FactsError(f"{SOURCE.name} failed with status {result.returncode}: {reason(result.stderr)}")
        lines = output.read_bytes().splitlines()
    found = {}
    for line in lines:
        entry = json.loads(line)
        path = text(entry["path"])
        if entry["error"] is not None:
            found[path] = Facts(path, text(entry["error"]))
            continue
        found[path] = Facts(
            path,
            None,
            imports=tuple((number, text(target)) for number, target in entry["imports"]),
            tests=tuple((first, last, None if name is None else text(name)) for first, last, name in entry["tests"]),
            tests_start=entry["tests_start"],
            globals=tuple(map(tuple, entry["globals"])),
            eql=tuple(
                EqlCall(number, bool(in_test), tuple((value[0], *(text(part) for part in value[1:])) for value in values))
                for number, in_test, values in entry["eql"]
            ),
            decls=tuple((first, last, bool(is_test), bool(public), None if name is None else text(name)) for first, last, is_test, public, name in entry["decls"]),
            uses=tuple((number, text(name)) for number, name in entry["uses"]),
            starts=tuple(
                StartCall(number, bool(in_test), None if function is None else text(function), bool(testing), tuple(text(part) for part in parts))
                for number, in_test, function, testing, parts in entry["starts"]
            ),
            calls=tuple(
                Call(number, text(function), text(callee), tuple(text(arg) for arg in args))
                for number, function, callee, args in entry["calls"]
            )
            if "calls" in entry
            else None,
            code=text(entry["code"]) if "code" in entry else None,
        )
    if set(found) != set(names):
        raise FactsError(f"{SOURCE.name} reported {len(found)} of {len(names)} files")
    return found


def read_text(source: str | bytes, code: bool = False, calls: bool = False) -> Facts:
    data = source if isinstance(source, bytes) else source.encode("utf-8", "surrogateescape")
    with tempfile.TemporaryDirectory() as scratch:
        (Path(scratch) / "source.zig").write_bytes(data)
        return read(Path(scratch), ["source.zig"], code, calls)["source.zig"]
