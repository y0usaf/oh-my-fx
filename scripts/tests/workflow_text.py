
from __future__ import annotations

import pathlib
import re

WORKFLOWS = pathlib.Path(__file__).resolve().parents[2] / ".github" / "workflows"
WORKFLOW_SUFFIXES = (".yml", ".yaml")

STEP_END = re.compile(
    r"^(?:      -(?: |$)|  [A-Za-z0-9_-]+:(?: |$)|[A-Za-z0-9_-]+:(?: |$))", re.MULTILINE
)
TOP_LEVEL_KEY = re.compile(r"^[A-Za-z0-9_-]+:(?: |$)", re.MULTILINE)
JOB_END = re.compile(r"^(?:  [A-Za-z0-9_-]+:(?: |$)|[A-Za-z0-9_-]+:(?: |$))", re.MULTILINE)
JOB_HEADER = re.compile(r"^  ([A-Za-z0-9_-]+):[ \t]*(?:#.*)?\n", re.MULTILINE)


def workflow_files(folder: pathlib.Path = WORKFLOWS) -> list[pathlib.Path]:
    return sorted(
        path
        for suffix in WORKFLOW_SUFFIXES
        for path in folder.glob(f"*{suffix}")
        if path.is_file() and not path.is_symlink()
    )


def workflow_jobs(workflow: str) -> dict[str, str]:
    block = header_line("", "jobs").search(workflow)
    if block is None:
        raise AssertionError("the workflow has no jobs: block")
    later_key = TOP_LEVEL_KEY.search(workflow, block.end())
    body = workflow[block.end() : len(workflow) if later_key is None else later_key.start()]
    parts = JOB_HEADER.split(body)
    found = dict(zip(parts[1::2], parts[2::2]))
    if not found:
        raise AssertionError("the workflow's jobs: block has no job at two-space indent")
    return found


def step_end(workflow: str, body_start: int) -> int:
    end = STEP_END.search(workflow, body_start)
    return len(workflow) if end is None else end.start()


def workflow_step(workflow: str, name_line: str) -> str:
    body_start = workflow.index(name_line) + len(name_line)
    return workflow[body_start : step_end(workflow, body_start)]


def header_line(indent: str, key: str) -> re.Pattern[str]:
    return re.compile(rf"^{indent}{re.escape(key)}:(?: .*)?$\n?", re.MULTILINE)


def top_level_span(workflow: str, key: str) -> tuple[int, int]:
    header = header_line("", key).search(workflow)
    if header is None:
        raise AssertionError(f"the workflow has no top-level '{key}'")
    later_key = TOP_LEVEL_KEY.search(workflow, header.end())
    return header.end(), len(workflow) if later_key is None else later_key.start()


def top_level_block(workflow: str, key: str) -> str:
    start, end = top_level_span(workflow, key)
    return workflow[start:end]


def workflow_job_span(workflow: str, name: str) -> tuple[int, int]:
    jobs_start, jobs_end = top_level_span(workflow, "jobs")
    header = header_line("  ", name).search(workflow, jobs_start, jobs_end)
    if header is None:
        raise AssertionError(f"the workflow has no {name} job")
    end = JOB_END.search(workflow, header.end(), jobs_end)
    return header.end(), jobs_end if end is None else end.start()


def workflow_job(workflow: str, name: str) -> str:
    start, end = workflow_job_span(workflow, name)
    return workflow[start:end]


def has_line(text: str, line: str, indent: str | None = None) -> bool:
    start = "[ \t]*" if indent is None else re.escape(indent)
    return re.search(rf"(?m)^{start}{re.escape(line)}(?:[ \t]+(?:#.*)?)?$", text) is not None


def comment_out(text: str, line: str) -> str:
    found = re.search(rf"(?m)^([ \t]*){re.escape(line)}((?:[ \t]+(?:#.*)?)?)$", text)
    if found is None:
        raise AssertionError(f"no whole line {line!r} to comment out")
    return f"{text[: found.start()]}{found.group(1)}# {line}{found.group(2)}{text[found.end() :]}"
