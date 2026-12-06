"""Split fx's own unit tests into CI shards by test name.

Zig names a unit test after its file's path from src/, such as
`core.agent.runtime.assistant_stream.test.streams text` for a test in
src/core/agent/runtime/assistant_stream.zig. `zig build test-fx` takes
`-Dtest-filter` values and compiles only the tests whose names contain one of
them, so each shard compiles about a third of the tests.

Zig compiles a file's tests only when it reads the file, and in a filtered
build the tests that reached a file may be filtered out. So
src/unit_test_files.zig imports every file with named tests, and src/main.zig
imports it from an unnamed test, which every shard keeps. CI writes that file
with `imports` before each shard builds. `check` fails when the copy in git
leaves out a file with named tests, which a filtered local run would skip,
names a file that is gone, which breaks every test build, or a file without
named tests, or imports anything outside its list, since the module boundary
checks skip this file. Files whose tests run
in another build are listed in OUTSIDE_FX_TESTS. `check` also fails on a byte
in src/ that Python's str.splitlines() takes as a line break and Zig does
not, such as U+2028.

The script groups the test files by folder, gives each group the filter of its
path, and keeps groups whose filters can match each other's test names in the
same shard, because a filter is a substring match and cannot be anchored. It
then deals the groups to the shards, largest first, by their number of tests.
The split comes from the source tree on every run, so a new folder needs no
list entry, and every named test belongs to exactly one shard.

Usage:
  python3 -m scripts.unit_test_shards filters <index> <count>
  python3 -m scripts.unit_test_shards check <count>
  python3 -m scripts.unit_test_shards imports > src/unit_test_files.zig
"""

from __future__ import annotations

import pathlib
import re
import sys
from collections import defaultdict

from scripts import zig_facts, zig_text
from scripts.zig_imports import WHITESPACE, display, string_value

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
SRC = REPO_ROOT / "src"
BUILD_ZIG = REPO_ROOT / "build.zig"
CI_YML = REPO_ROOT / ".github" / "workflows" / "ci.yml"
IMPORTS_FILE = "unit_test_files.zig"

TEST_STEP_BUILDS: dict[str, tuple[str, tuple[str, ...]]] = {
    "zig build test-session-manager": (
        "core/session_manager/api.zig",
        (
            'root_source_file = b.path("src/core/session_manager/api.zig")',
            "const session_manager_tests = b.addTest(.{ .root_module = session_manager });",
            "const run_session_manager_tests = b.addRunArtifact(session_manager_tests);",
            "test_step.dependOn(&run_session_manager_tests.step);",
        ),
    ),
    "zig build test-session-manager (hooks)": (
        "core/session_manager/api.zig",
        (
            'root_source_file = b.path("src/core/session_manager/api.zig")',
            "const session_manager_hook_tests = b.addTest(.{ .root_module = sessionManagerModule(b, target, optimize, null, true, fuzz_corpora), });",
            "const run_session_manager_hook_tests = b.addRunArtifact(session_manager_hook_tests);",
            "test_step.dependOn(&run_session_manager_hook_tests.step);",
        ),
    ),
    "its own module in zig build test": (
        "fuzz_seed.zig",
        (
            'root_source_file = b.path("src/fuzz_seed.zig")',
            "test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fuzz_seed })).step);",
        ),
    ),
    "zig build test-flight-recorder-lab": (
        "core/flight_recorder/lab.zig",
        (
            '.root_source_file = b.path("src/core/flight_recorder/lab.zig")',
            "const flight_recorder_lab_tests = b.addTest(.{ .root_module = flight_recorder_lab.root_module, });",
            "const run_flight_recorder_lab_tests = b.addRunArtifact(flight_recorder_lab_tests);",
            "test_step.dependOn(&run_flight_recorder_lab_tests.step);",
        ),
    ),
}

OUTSIDE_FX_TESTS = {
    "core/session_manager/api": "zig build test-session-manager",
    "core/session_manager/catalog": "zig build test-session-manager",
    "core/session_manager/fold": "zig build test-session-manager",
    "core/session_manager/lock_wait": "zig build test-session-manager",
    "core/session_manager/log": "zig build test-session-manager",
    "core/session_manager/schema": "zig build test-session-manager",
    "core/session_manager/session": "zig build test-session-manager",
    "core/session_manager/storage": "zig build test-session-manager",
    "core/session_manager/storage_fault": "zig build test-session-manager (hooks)",
    "core/session_manager/testing_allocator": "zig build test-session-manager",
    "core/session_manager/testing_corpus": "zig build test-session-manager",
    "core/session_manager/trace": "zig build test-session-manager (hooks)",
    "fuzz_seed": "its own module in zig build test",
    "core/flight_recorder/lab": "zig build test-flight-recorder-lab",
    "core/flight_recorder/lab_script": "zig build test-flight-recorder-lab",
}

_NAMED_TEST = re.compile(rf'\n[ \t]*test{WHITESPACE}+(?:"((?:[^"\\\n]|\\.)*)"|([A-Za-z_][A-Za-z0-9_]*))')
_TEST_LINE_STARTS = (" ", "\t", "t")


def _named_tests(path: pathlib.Path) -> list[str]:
    return _named_tests_in(zig_text.read(path))


def _named_tests_in(text: str) -> list[str]:
    searched = "\n" + text if text[:1] in _TEST_LINE_STARTS else text
    return [string_value(described) if "\\" in described else described or identifier for described, identifier in _NAMED_TEST.findall(searched)]


_NOT_ZIG_LINE_BREAKS = {
    "\u0085": "a next line character (U+0085)",
    "\u2028": "a line separator (U+2028)",
    "\u2029": "a paragraph separator (U+2029)",
}
_LONE_CARRIAGE_RETURN = re.compile(r"\r(?!\n)")


def _line_breaks(shown: str, text: str) -> list[str]:
    places = []
    if not text.isascii():
        places += [(at, name) for needle, name in _NOT_ZIG_LINE_BREAKS.items() if needle in text for at in _offsets(text, needle)]
    if "\r" in text:
        places += [(match.start(), "a carriage return that no line feed follows") for match in _LONE_CARRIAGE_RETURN.finditer(text)]
    found = []
    line, counted = 1, 0
    for at, name in sorted(places):
        line += text.count("\n", counted, at)
        counted = at
        found.append(
            f"{shown}:{line}: holds {name}, which Python takes as a line break and Zig does not, "
            "so a reader of src/ that used str.splitlines() or read_text() would misnumber the lines after it; remove it"
        )
    return found


def _offsets(text: str, needle: str) -> list[int]:
    places = []
    at = text.find(needle)
    while at != -1:
        places.append(at)
        at = text.find(needle, at + 1)
    return places


def _file_tests(path: pathlib.Path, shown: str, line_breaks: list[str] | None) -> list[str]:
    text = zig_text.read(path)
    if line_breaks is not None:
        line_breaks += _line_breaks(shown, text)
    return _named_tests_in(text)


def test_names(src: pathlib.Path = SRC, line_breaks: list[str] | None = None) -> dict[str, list[str]]:
    names = {}
    for path in sorted(src.rglob("*.zig")):
        namespace = path.relative_to(src).with_suffix("").as_posix()
        shown = f"src/{path.relative_to(src).as_posix()}"
        if namespace in OUTSIDE_FX_TESTS:
            if line_breaks is not None:
                line_breaks += _line_breaks(shown, zig_text.read(path))
            continue
        found = _file_tests(path, shown, line_breaks)
        if found:
            names[namespace] = found
    return names


def test_files(src: pathlib.Path = SRC) -> dict[str, int]:
    return {namespace: len(found) for namespace, found in test_names(src).items()}


def group_of(namespace: str) -> str:
    parts = namespace.split("/")
    depth = 3 if parts[0] == "core" and len(parts) > 3 else 2
    return "/".join(parts[:depth])


def filter_of(group: str) -> str:
    return group.replace("/", ".") + "."


def test_name_prefix(namespace: str) -> str:
    return namespace.replace("/", ".") + ".test."


def plan(files: dict[str, int], count: int) -> list[list[str]]:
    if count < 1:
        raise ValueError("the shard count must be at least 1")
    sizes: dict[str, int] = defaultdict(int)
    for namespace, tests in files.items():
        sizes[group_of(namespace)] += tests
    parent = {group: group for group in sizes}

    def root(group: str) -> str:
        while parent[group] != group:
            parent[group] = parent[parent[group]]
            group = parent[group]
        return group

    for namespace in files:
        prefix = test_name_prefix(namespace)
        for group in sizes:
            if filter_of(group) in prefix:
                parent[root(group)] = root(group_of(namespace))
    clusters: dict[str, list[str]] = defaultdict(list)
    for group in sizes:
        clusters[root(group)].append(group)
    ordered = sorted(
        clusters.values(),
        key=lambda members: (-sum(sizes[g] for g in members), sorted(members)),
    )
    shards: list[list[str]] = [[] for _ in range(count)]
    totals = [0] * count
    for members in ordered:
        target = totals.index(min(totals))
        shards[target].extend(members)
        totals[target] += sum(sizes[g] for g in members)
    return [sorted(shard) for shard in shards]


def filters(files: dict[str, int], index: int, count: int) -> list[str]:
    if count < 1:
        raise ValueError("the shard count must be at least 1")
    if not 0 <= index < count:
        raise ValueError(f"the shard index must be from 0 to {count - 1}")
    return [filter_of(group) for group in plan(files, count)[index]]


def problems(files: dict[str, int], count: int, names: dict[str, list[str]] | None = None) -> list[str]:
    shard_filters = [[filter_of(g) for g in shard] for shard in plan(files, count)]
    non_empty = [(i, shard) for i, shard in enumerate(shard_filters) if shard]
    found = []
    for namespace in files:
        prefix = test_name_prefix(namespace)
        for description in (names or {}).get(namespace, [""]):
            name = prefix + description
            selecting = [i for i, shard in non_empty if any(f in name for f in shard)]
            if len(selecting) != 1:
                found.append(f"src/{namespace}.zig: test {name!r} is selected by shards {selecting}")
    for index, shard in enumerate(shard_filters):
        if not shard:
            found.append(f"shard {index} has no tests")
    return found


def imports_text(files: dict[str, int]) -> str:
    lines = [
        "//! Written by `python3 -m scripts.unit_test_shards imports`; do not edit.",
        "//! Imports every file with named unit tests, so a test build that",
        "//! filters by name still compiles each file's tests (scripts/unit_test_shards.py).",
        "",
        "test {",
    ]
    lines += [f'    _ = @import("{namespace}.zig");' for namespace in sorted(files)]
    lines += ["}", ""]
    return "\n".join(lines)


_IMPORT_LINE = re.compile(r'^    _ = @import\("([^"]+)"\);$', re.MULTILINE)


# The @import builtin itself: Zig allows space, a line break, or a line
_ANY_IMPORT = re.compile(r'@import(?![A-Za-z0-9_])')
_ALLOWED_LINE = re.compile(r'^(?://!.*|test \{|\}|    _ = @import\("[^"]+"\);)?$')


def imports_problems(src: pathlib.Path = SRC, files: dict[str, int] | None = None) -> list[str]:
    path = src / IMPORTS_FILE
    if not path.is_file():
        return [f"src/{IMPORTS_FILE} is missing"]
    text = zig_text.read(path)
    fix = f"run python3 -m scripts.unit_test_shards imports > src/{IMPORTS_FILE}"
    listed = _IMPORT_LINE.findall(text)
    found = []
    bad_lines = [number for number, line in enumerate(zig_text.lines(text), 1) if not _ALLOWED_LINE.match(line)]
    if bad_lines or len(_ANY_IMPORT.findall(text)) != len(listed):
        where = f" (line {bad_lines[0]})" if bad_lines else ""
        found.append(f"src/{IMPORTS_FILE} has an import or a line outside its list{where}: {fix}")
    test_paths = {f"{namespace}.zig" for namespace in (test_files(src) if files is None else files)}
    for name in listed:
        if not (src / name).is_file():
            found.append(f"src/{IMPORTS_FILE} imports src/{name}, which is gone: {fix}")
        elif name not in test_paths:
            found.append(f"src/{IMPORTS_FILE} imports src/{name}, which has no named tests: {fix}")
    left_out = sorted(test_paths - set(listed))
    if left_out:
        found.append(f"src/{IMPORTS_FILE} leaves out {len(left_out)} file(s) with named tests, such as src/{left_out[0]}: {fix}")
    return found


_DOUBLE_QUOTED = r'"(?:[^"\\\n]|\\.?)*(?:"|$)'
_ZIG_CHAR_LITERAL = r"'(?:[^'\\\n]|\\.?)*(?:'|$)"
_YAML_SINGLE_QUOTED = r"'(?:[^'\n]|'')*'"
_ZIG_COMMENT = re.compile(rf"({_ZIG_CHAR_LITERAL}|{_DOUBLE_QUOTED})|//[^\n]*", re.M)
_YAML_COMMENT = re.compile(rf"({_YAML_SINGLE_QUOTED}|{_DOUBLE_QUOTED})|(?<!\S)#[^\n]*", re.M)


def _without_comments(text: str, comment: re.Pattern[str]) -> str:
    return comment.sub(lambda match: match.group(1) or "", text)


def _has_snippet(text: str, snippet: str) -> bool:
    pattern = r"(?<![A-Za-z0-9_])" + re.escape(" ".join(snippet.split()))
    return re.search(pattern, text) is not None


def _reachable_zig_files(src: pathlib.Path, root_rel: str) -> set[str]:
    root_path = (src / root_rel).resolve()
    if not root_path.is_file():
        return set()
    src_resolved = src.resolve()
    seen: set[pathlib.Path] = {root_path}
    level = [root_path]
    reachable: set[str] = set()
    while level:
        facts = zig_facts.read(src_resolved, [str(path) for path in level])
        following = []
        for current in level:
            try:
                reachable.add(current.relative_to(src_resolved).as_posix())
            except ValueError:
                continue
            for _, rel in facts[str(current)].imports:
                if not rel.endswith(".zig"):
                    continue
                try:
                    target = (current.parent / rel).resolve()
                    found = target not in seen and target.is_file()
                except (OSError, RuntimeError, ValueError):
                    continue
                if found:
                    seen.add(target)
                    following.append(target)
        level = following
    return reachable


def outside_problems(
    outside: dict[str, str] = OUTSIDE_FX_TESTS,
    *,
    src: pathlib.Path = SRC,
    build_zig_text: str | None = None,
    ci_yml_text: str | None = None,
) -> list[str]:
    build_text = zig_text.read(BUILD_ZIG) if build_zig_text is None else build_zig_text
    ci_text = CI_YML.read_text(encoding="utf-8") if ci_yml_text is None else ci_yml_text
    normalized_build = " ".join(_without_comments(build_text, _ZIG_COMMENT).split())
    ci_text = _without_comments(ci_text, _YAML_COMMENT)
    found: list[str] = []

    if (
        not _has_snippet(ci_text, 'if [ "$UNIT_SHARD" = 0 ]; then')
        or not _has_snippet(ci_text, 'step="test"')
        or not _has_snippet(ci_text, 'zig build "$step"')
    ):
        found.append(".github/workflows/ci.yml does not run `zig build test` on shard 0")
        return found

    build_reachable: dict[str, set[str]] = {}
    build_errors: dict[str, str] = {}
    for build_name, (root_rel, snippets) in TEST_STEP_BUILDS.items():
        missing = [" ".join(snippet.split()) for snippet in snippets if not _has_snippet(normalized_build, snippet)]
        if missing:
            build_errors[build_name] = f"build.zig does not wire {build_name!r} into test_step (missing {missing[0]!r})"
        else:
            build_reachable[build_name] = _reachable_zig_files(src, root_rel)

    for namespace, build_name in outside.items():
        path = src / f"{namespace}.zig"
        if not path.is_file():
            found.append(f"OUTSIDE_FX_TESTS names src/{namespace}.zig, which is missing")
            continue
        if not _named_tests(path):
            found.append(f"OUTSIDE_FX_TESTS names src/{namespace}.zig, which has no named tests")
            continue
        if build_name not in TEST_STEP_BUILDS:
            found.append(
                f"OUTSIDE_FX_TESTS[src/{namespace}.zig] names {build_name!r}, which is not a CI shard-0 test_step build"
            )
            continue
        if build_name in build_errors:
            found.append(f"OUTSIDE_FX_TESTS[src/{namespace}.zig]: {build_errors[build_name]}")
            continue
        if f"{namespace}.zig" not in build_reachable[build_name]:
            found.append(
                f"OUTSIDE_FX_TESTS[src/{namespace}.zig] is not reachable from {TEST_STEP_BUILDS[build_name][0]} in {build_name!r}"
            )
    return found


MAX_SHARD_DIGITS = 4
MAX_SHARD_ERROR_PREVIEW = 40


def error_preview(text: str) -> str:
    if len(text) <= MAX_SHARD_ERROR_PREVIEW:
        return text
    return f"{text[:MAX_SHARD_ERROR_PREVIEW - 3]}..."


def usage_error(argv: list[str]) -> str | None:
    numbers = argv[2:]
    if not all(re.fullmatch(r"-?[0-9]+", value) for value in numbers):
        return f"the shard index and count must be whole numbers, not {error_preview(' '.join(numbers))}"
    if any(len(value.removeprefix("-")) > MAX_SHARD_DIGITS for value in numbers):
        return (
            f"the shard index and count must be at most {MAX_SHARD_DIGITS} digits, "
            f"not {error_preview(' '.join(numbers))}"
        )
    count = int(numbers[-1])
    if count < 1:
        return "the shard count must be at least 1"
    if len(numbers) == 2 and not 0 <= int(numbers[0]) < count:
        return f"the shard index must be from 0 to {count - 1}"
    return None


def main(argv: list[str]) -> int:
    if (len(argv) == 4 and argv[1] == "filters") or (len(argv) == 3 and argv[1] == "check"):
        problem = usage_error(argv)
        if problem is not None:
            print(f"error: {display(problem)}", file=sys.stderr)
            print(__doc__, file=sys.stderr)
            return 2
    return run(argv)


def run(argv: list[str]) -> int:
    if len(argv) == 4 and argv[1] == "filters":
        for value in filters(test_files(), int(argv[2]), int(argv[3])):
            print(f"-Dtest-filter={value}")
        return 0
    if len(argv) == 3 and argv[1] == "check":
        line_breaks: list[str] = []
        names = test_names(SRC, line_breaks)
        files = {namespace: len(found) for namespace, found in names.items()}
        try:
            outside = outside_problems()
        except zig_facts.FactsError as error:
            print(f"error: {display(str(error))}", file=sys.stderr)
            return 2
        found = line_breaks + imports_problems(SRC, files) + outside + problems(files, int(argv[2]), names)
        for line in found:
            print(display(line), file=sys.stderr)
        return 1 if found else 0
    if len(argv) == 2 and argv[1] == "imports":
        sys.stdout.write(imports_text(test_files()))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
