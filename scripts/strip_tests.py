#!/usr/bin/env python3
import fnmatch, os, re, shutil, subprocess, sys

DELETE = [
    ".github/workflows", ".github/actions",
    "tests", "sdk/tests", "scripts/tests", "scripts/pgso/tests",
    "scripts/test_sleep_baseline.json", "scripts/check_test_sleeps.py",
    "scripts/unit_test_shards.py", "scripts/fuzz_nightly.py", "scripts/pgso/unit_tests.py",
    "scripts/detect-ci-need.sh", "scripts/detect-macos-need.sh", "scripts/ci-diff-base.sh",
    "scripts/sdk-model-check.sh",
    "src/unit_test_files.zig", "src/fuzz_targets.zig", "src/fuzz_seed.zig",
    "src/core/agent/runtime/tests",
]
DELETE_GLOBS = [
    "*.test.ts", "*.test.mjs", "*.test.js", "*_test.py", "test_*.py",
    "sdk/node/test-*.mjs",
]
TEST_NAMED = re.compile(r"(_tests?|_fuzz|_testing|test_support|^lab|^lab_script)\.zig$")
ROOTS = [
    "src/main.zig", "src/wasm_core_main.zig", "src/wasm_term_main.zig", "src/napi_core_main.zig",
    "src/core/session_manager/api.zig", "src/benchmark_exports.zig", "src/tsan_mremap.zig",
    "benchmarks/activity_progress.zig", "benchmarks/approval_review.zig",
    "benchmarks/file_index_bench.zig", "benchmarks/grep_bench.zig",
]
SKIP = ("vendor/", "zig-pkg/", ".zig-cache/", "zig-out/", "node_modules/")

IDENT_START = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_")
IDENT = IDENT_START | set("0123456789")


def tracked():
    out = subprocess.run(["git", "ls-files", "-z"], capture_output=True, check=True).stdout
    return [p for p in out.decode().split("\0") if p and os.path.lexists(p) and not p.startswith(SKIP)]


def remove(path):
    if os.path.isdir(path) and not os.path.islink(path):
        shutil.rmtree(path)
    elif os.path.lexists(path):
        os.remove(path)


def skip_line(s, i):
    j = s.find("\n", i)
    return len(s) if j < 0 else j


def skip_string(s, i, quote):
    i += 1
    while i < len(s) and s[i] != quote and s[i] != "\n":
        i += 2 if s[i] == "\\" else 1
    return i + 1


def skip_ws_comments(s, i):
    while i < len(s):
        if s[i] in " \t\r\n":
            i += 1
        elif s.startswith("//", i):
            i = skip_line(s, i)
        else:
            break
    return i


def match_brace(s, i):
    depth = 0
    while i < len(s):
        c = s[i]
        if s.startswith("//", i) or s.startswith("\\\\", i):
            i = skip_line(s, i)
            continue
        if c in "\"'":
            i = skip_string(s, i, c)
            continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    raise ValueError("unbalanced braces")


def test_spans(s):
    spans, i, n = [], 0, len(s)
    while i < n:
        c = s[i]
        if s.startswith("//", i) or s.startswith("\\\\", i):
            i = skip_line(s, i)
            continue
        if c in "\"'":
            i = skip_string(s, i, c)
            continue
        if c in IDENT_START:
            j = i
            while j < n and s[j] in IDENT:
                j += 1
            if s[i:j] == "test" and (i == 0 or s[i - 1] not in "@."):
                k = skip_ws_comments(s, j)
                if k < n and s[k] == '"':
                    k = skip_ws_comments(s, skip_string(s, k, '"'))
                elif k < n and s[k] in IDENT_START:
                    while k < n and s[k] in IDENT:
                        k += 1
                    k = skip_ws_comments(s, k)
                if k < n and s[k] == "{":
                    end = match_brace(s, k)
                    spans.append((i, end))
                    i = end
                    continue
            i = j
            continue
        i += 1
    return spans


def cut(s, start, end):
    ls = s.rfind("\n", 0, start) + 1
    if s[ls:start].strip() == "":
        start = ls
        while start > 0:
            pls = s.rfind("\n", 0, start - 1) + 1
            line = s[pls:start - 1].strip()
            if line.startswith("//") and not line.startswith("//!"):
                start = pls
            else:
                break
    if end < len(s) and s[end] == "\n":
        end += 1
    return start, end


def strip_tests(s):
    out, pos = [], 0
    spans = test_spans(s)
    for start, end in spans:
        start, end = cut(s, start, end)
        start = max(start, pos)
        out.append(s[pos:start])
        pos = end
    out.append(s[pos:])
    return "".join(out), len(spans)


def ident_counts(s):
    counts, i, n = {}, 0, len(s)
    while i < n:
        c = s[i]
        if s.startswith("//", i) or s.startswith("\\\\", i):
            i = skip_line(s, i)
            continue
        if c in "\"'":
            i = skip_string(s, i, c)
            continue
        if c == "@" and i + 1 < n and s[i + 1] == '"':
            j = skip_string(s, i + 1, '"')
            name = s[i + 2:j - 1]
            counts[name] = counts.get(name, 0) + 1
            i = j
            continue
        if c in IDENT_START:
            j = i
            while j < n and s[j] in IDENT:
                j += 1
            counts[s[i:j]] = counts.get(s[i:j], 0) + 1
            i = j
            continue
        i += 1
    return counts


def decl_end(s, i, is_fn):
    depth, n = 0, len(s)
    while i < n:
        c = s[i]
        if s.startswith("//", i) or s.startswith("\\\\", i):
            i = skip_line(s, i)
            continue
        if c in "\"'":
            i = skip_string(s, i, c)
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == ";" and depth == 0 and not is_fn:
            return i + 1
        elif c == "\n" and is_fn and depth == 0:
            ls = s.rfind("\n", 0, i) + 1
            if "{" in s[ls:i] or "}" in s[ls:i]:
                return i
        i += 1
    if is_fn and depth == 0:
        return n
    raise ValueError("no declaration end")


DECL = re.compile(r"^(?:(?:inline|noinline) )?(fn|const|var|threadlocal var) ([A-Za-z_][A-Za-z0-9_]*)\b", re.M)


def prune_dead(s):
    removed = 0
    while True:
        counts = ident_counts(s)
        for m in DECL.finditer(s):
            if counts.get(m.group(2), 0) == 1:
                end = decl_end(s, m.start(), m.group(1) == "fn")
                start, end = cut(s, m.start(), end)
                s = s[:start] + s[end:]
                removed += 1
                break
        else:
            return s, removed


def reachable():
    imp = re.compile(r'@import\("([^"]+\.zig)"\)')
    seen, stack = set(), [os.path.normpath(r) for r in ROOTS]
    while stack:
        f = stack.pop()
        if f in seen or not os.path.exists(f):
            continue
        seen.add(f)
        for m in imp.finditer(open(f, encoding="utf-8").read()):
            stack.append(os.path.normpath(os.path.join(os.path.dirname(f), m.group(1))))
    return seen


def main():
    for path in DELETE:
        remove(path)
    for path in tracked():
        if any(fnmatch.fnmatch(path, g) or fnmatch.fnmatch(os.path.basename(path), g) for g in DELETE_GLOBS):
            remove(path)

    zig = [p for p in tracked() if p.endswith(".zig") and p not in ("build.zig", "build_cold_blobs.zig")]
    tests = dead = 0
    for path in zig:
        s = open(path, encoding="utf-8").read()
        new, n = strip_tests(s)
        tests += n
        new, d = prune_dead(new)
        dead += d
        if new != s:
            while "\n\n\n" in new:
                new = new.replace("\n\n\n", "\n\n")
            open(path, "w", encoding="utf-8").write(new)

    seen = reachable()
    orphans = [p for p in tracked() if p.startswith("src/") and p.endswith(".zig")
               and TEST_NAMED.search(os.path.basename(p)) and os.path.normpath(p) not in seen]
    for path in orphans:
        remove(path)
    print(f"strip_tests: removed {tests} test blocks, {dead} dead declarations, {len(orphans)} test-only files")


if __name__ == "__main__":
    sys.exit(main())
