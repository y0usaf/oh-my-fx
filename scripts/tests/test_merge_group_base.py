
from __future__ import annotations

import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = REPO_ROOT / ".github" / "workflows"

DETECTORS = {
    "ci": (
        "ci.yml",
        "      - name: Decide which model checks this change needs\n",
        {"CI_NEED_REQUESTED": ""},
        "mcp=true",
    ),
    "macos": (
        "macos.yml",
        "      - name: Decide whether this change needs macOS\n",
        {"MACOS_REQUESTED": "", "SDK_NATIVE_REQUESTED": "false"},
        "needed=true",
    ),
    "bench": (
        "bench.yml",
        "      - name: Decide whether this change needs the benchmark\n",
        {},
        "run=true",
    ),
}

WATCHED = ("src/mcp/engine.zig", "src/tools/shell/shell.zig", "build.zig")


def run_block(workflow: str, name_line: str) -> str:
    start = workflow.index(name_line) + len(name_line)
    lines = workflow[start:].splitlines()
    for index, line in enumerate(lines):
        if line.startswith("        run: |"):
            body = []
            for text in lines[index + 1 :]:
                if text and not text.startswith(" " * 10):
                    break
                body.append(text[10:])
            return "\n".join(body) + "\n"
        if line.startswith("        run: "):
            return line[len("        run: ") :] + "\n"
        if line.startswith("      - "):
            break
    raise AssertionError(f"no run block after {name_line.strip()}")


def isolated_env(home: pathlib.Path, **extra: str) -> dict[str, str]:
    return {
        "PATH": os.environ["PATH"],
        "HOME": str(home),
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
        **extra,
    }


class MergeGroupBaseTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.origin = self.root / "origin"
        self.origin.mkdir()
        self.git(self.origin, "init", "-q", "-b", "main")
        for path in (*WATCHED, "docs/guide.md"):
            self.write(self.origin, path, "base\n")
        platform_list = "tests/e2e/macos-platform-tests.json"
        self.write(self.origin, platform_list, (REPO_ROOT / platform_list).read_text(encoding="utf-8"))
        self.commit(self.origin, "base")
        self.base_sha = self.rev(self.origin, "HEAD")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def git(self, repo: pathlib.Path, *args: str) -> str:
        return subprocess.run(
            ["git", "-C", str(repo), *args],
            check=True,
            capture_output=True,
            text=True,
            env=isolated_env(self.home),
        ).stdout

    def rev(self, repo: pathlib.Path, name: str) -> str:
        return self.git(repo, "rev-parse", name).strip()

    @staticmethod
    def write(repo: pathlib.Path, path: str, text: str) -> None:
        (repo / path).parent.mkdir(parents=True, exist_ok=True)
        (repo / path).write_text(text, encoding="utf-8")

    def commit(self, repo: pathlib.Path, message: str) -> None:
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "-m", message)

    def branch_with(self, name: str, paths: tuple[str, ...]) -> None:
        self.git(self.origin, "checkout", "-q", "-B", name, "main")
        for path in paths:
            self.write(self.origin, path, f"{name}\n")
        self.commit(self.origin, name)

    def queue_two_pull_requests(self) -> str:
        self.branch_with("first", WATCHED)
        self.branch_with("second", ("docs/guide.md",))
        queue = "gh-readonly-queue/main/pr-2-second"
        self.git(self.origin, "checkout", "-q", "-B", queue, "main")
        self.git(self.origin, "merge", "-q", "--no-ff", "--no-edit", "first")
        self.git(self.origin, "merge", "-q", "--no-ff", "--no-edit", "second")
        return queue

    def queue_rebased_pull_request(self) -> str:
        queue = "gh-readonly-queue/main/pr-3-rebased"
        self.git(self.origin, "checkout", "-q", "-B", queue, "main")
        for path in WATCHED:
            self.write(self.origin, path, "rebased\n")
        self.commit(self.origin, "watched paths")
        self.write(self.origin, "docs/guide.md", "rebased\n")
        self.commit(self.origin, "docs")
        return queue

    def detect(self, detector: str, queue: str, event: dict | None = None) -> subprocess.CompletedProcess:
        workflow_name, name_line, step_env, _ = DETECTORS[detector]
        clone = self.root / f"clone-{detector}-{queue.rsplit('/', 1)[-1]}"
        subprocess.run(
            ["git", "clone", "-q", "--depth", "2", "--branch", queue, self.origin.as_uri(), str(clone)],
            check=True,
            capture_output=True,
            env=isolated_env(self.home),
        )
        (clone / "scripts").symlink_to(REPO_ROOT / "scripts", target_is_directory=True)
        script = self.root / f"{detector}.sh"
        script.write_text(run_block((WORKFLOWS / workflow_name).read_text(encoding="utf-8"), name_line), encoding="utf-8")
        event_path = self.root / "event.json"
        payload = {"merge_group": {"base_sha": self.base_sha, "head_sha": self.rev(self.origin, queue)}} if event is None else event
        event_path.write_text(json.dumps(payload), encoding="utf-8")
        output = self.root / f"{detector}-output"
        output.write_text("", encoding="utf-8")
        runner_temp = self.root / "runner-temp"
        runner_temp.mkdir(exist_ok=True)
        env = isolated_env(
            self.home,
            GITHUB_EVENT_NAME="merge_group",
            GITHUB_EVENT_PATH=str(event_path),
            GITHUB_OUTPUT=str(output),
            GITHUB_STEP_SUMMARY=str(self.root / "summary"),
            RUNNER_TEMP=str(runner_temp),
            **step_env,
        )
        result = subprocess.run(["bash", "-e", str(script)], cwd=clone, env=env, capture_output=True, text=True)
        result.stdout = output.read_text(encoding="utf-8")
        shutil.rmtree(clone)
        return result

    def test_a_stacked_queue_entry_sees_the_pull_requests_queued_before_it(self) -> None:
        queue = self.queue_two_pull_requests()
        for detector, (_, _, _, expected) in DETECTORS.items():
            with self.subTest(detector):
                result = self.detect(detector, queue)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertIn(expected, result.stdout.splitlines())

    def test_a_rebased_pull_request_is_diffed_against_the_queue_base(self) -> None:
        queue = self.queue_rebased_pull_request()
        for detector, (_, _, _, expected) in DETECTORS.items():
            with self.subTest(detector):
                result = self.detect(detector, queue)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertIn(expected, result.stdout.splitlines())

    def test_a_docs_only_queue_entry_starts_nothing(self) -> None:
        self.branch_with("docs", ("docs/guide.md",))
        queue = "gh-readonly-queue/main/pr-4-docs"
        self.git(self.origin, "checkout", "-q", "-B", queue, "main")
        self.git(self.origin, "merge", "-q", "--no-ff", "--no-edit", "docs")
        for detector, (_, _, _, expected) in DETECTORS.items():
            with self.subTest(detector):
                result = self.detect(detector, queue)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertIn(expected.replace("=true", "=false"), result.stdout.splitlines())

    def test_a_queue_event_without_a_base_fails_the_step(self) -> None:
        queue = self.queue_two_pull_requests()
        events = (
            {"merge_group": {}},
            {"merge_group": {"base_sha": "main"}},
            {"merge_group": {"base_sha": None}},
            {"merge_group": {"base_sha": self.base_sha + "\n"}},
            {"merge_group": {"base_sha": " " + self.base_sha}},
        )
        for event in events:
            for detector in DETECTORS:
                with self.subTest(detector=detector, event=event):
                    result = self.detect(detector, queue, event)
                    self.assertNotEqual(0, result.returncode)
                    self.assertNotIn("=true", result.stdout)

    def test_every_detector_takes_its_base_from_the_shared_script(self) -> None:
        for detector, (workflow_name, name_line, _, _) in DETECTORS.items():
            with self.subTest(detector):
                script = run_block((WORKFLOWS / workflow_name).read_text(encoding="utf-8"), name_line)
                self.assertRegex(script, r'(?m)^[ \t]*base="\$\(scripts/ci-diff-base\.sh\)"$')
                self.assertNotRegex(re.sub(r"(?m)^[ \t]*#.*$", "", script), r"HEAD\^1")


if __name__ == "__main__":
    unittest.main()
