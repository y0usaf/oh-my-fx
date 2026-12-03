
from __future__ import annotations

import pathlib
import re
import sys
from collections import defaultdict

from scripts.zig_imports import display, import_paths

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

_NAMED_TEST = re.compile(r'^[ \t]*test\s+(?:"((?:[^"\\\n]|\\.)*)"|([A-Za-z_][A-Za-z0-9_]*))', re.MULTILINE)


def _named_tests(path: pathlib.Path) -> list[str]:
    text = path.read_text(encoding="utf-8", errors="replace")
    return [described or identifier for described, identifier in _NAMED_TEST.findall(text)]


def test_names(src: pathlib.Path = SRC) -> dict[str, list[str]]:
    names = {}
    for path in sorted(src.rglob("*.zig")):
        namespace = path.relative_to(src).with_suffix("").as_posix()
        if namespace in OUTSIDE_FX_TESTS:
            continue
        found = _named_tests(path)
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
    found = []
    for namespace in files:
        prefix = test_name_prefix(namespace)
        for description in (names or {}).get(namespace, [""]):
            name = prefix + description
            selecting = [i for i, shard in enumerate(shard_filters) if any(f in name for f in shard)]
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
    text = path.read_text(encoding="utf-8", errors="surrogateescape")
    fix = f"run python3 -m scripts.unit_test_shards imports > src/{IMPORTS_FILE}"
    listed = _IMPORT_LINE.findall(text)
    found = []
    bad_lines = [number for number, line in enumerate(text.splitlines(), 1) if not _ALLOWED_LINE.match(line)]
    if bad_lines or len(_ANY_IMPORT.findall(text)) != len(listed):
        where = f" (line {bad_lines[0]})" if bad_lines else ""
        found.append(f"src/{IMPORTS_FILE} has an import or a line outside its list{where}: {fix}")
    test_paths = {f"{namespace}.zig" for namespace in (test_files(src) if files is None else files)}
    for name in listed:
        if not (src / name).is_file():
            found.append(f"src/{IMPORTS_FILE} imports src/{name}, which is gone: {fix}")
        elif name not in test_paths:
            found.append(f"src/{IMPORTS_FILE} imports src/{name}, which has no named tests: {fix}")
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
    seen: set[pathlib.Path] = set()
    queue = [root_path]
    reachable: set[str] = set()
    while queue:
        current = queue.pop()
        if current in seen or not current.is_file():
            continue
        seen.add(current)
        try:
            reachable.add(current.relative_to(src_resolved).as_posix())
        except ValueError:
            continue
        for _, rel in import_paths(current.read_text(encoding="utf-8", errors="replace")):
            if not rel.endswith(".zig"):
                continue
            try:
                target = (current.parent / rel).resolve()
                found = target not in seen and target.is_file()
            except (OSError, ValueError):
                continue
            if found:
                queue.append(target)
    return reachable


def outside_problems(
    outside: dict[str, str] = OUTSIDE_FX_TESTS,
    *,
    src: pathlib.Path = SRC,
    build_zig_text: str | None = None,
    ci_yml_text: str | None = None,
) -> list[str]:
    build_text = BUILD_ZIG.read_text(encoding="utf-8") if build_zig_text is None else build_zig_text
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


def usage_error(argv: list[str]) -> str | None:
    numbers = argv[2:]
    if not all(re.fullmatch(r"-?[0-9]+", value) for value in numbers):
        return f"the shard index and count must be whole numbers, not {' '.join(numbers)}"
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
        names = test_names()
        files = {namespace: len(found) for namespace, found in names.items()}
        found = imports_problems(SRC, files) + outside_problems() + problems(files, int(argv[2]), names)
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
