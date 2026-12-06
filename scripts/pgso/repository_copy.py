
from __future__ import annotations

import contextlib
import os
import pathlib
import shutil
import subprocess
import tarfile
import tempfile
from collections.abc import Iterator, Mapping, Sequence

from scripts import child_process
from scripts.pgso.model import PgsoError
from scripts.pgso.runner import emit_progress

GIT_TIMEOUT_S = 600


def placed_parts(relative: str) -> tuple[str, ...]:
    parts = tuple(relative.split("/"))
    if not relative or relative.startswith("/") or any(part in ("", ".", "..") for part in parts):
        raise PgsoError(f"a placed file needs a plain relative path inside the snapshot: {relative!r}")
    return parts


def _head(repo_root: pathlib.Path) -> str:
    try:
        result = child_process.run(("git", "rev-parse", "--verify", "HEAD^{commit}"), timeout_s=GIT_TIMEOUT_S, cwd=repo_root)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise PgsoError(f"could not read the repository's HEAD: {error}") from error
    if result.returncode != 0:
        raise PgsoError(f"git rev-parse HEAD failed in {repo_root}: {os.fsdecode(result.stderr).strip()}")
    return result.stdout.decode("ascii").strip()


def require_committed(repo_root: pathlib.Path) -> None:
    try:
        result = child_process.run(
            ("git", "--no-optional-locks", "status", "--porcelain", "-z", "--untracked-files=no"),
            timeout_s=GIT_TIMEOUT_S, cwd=repo_root,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise PgsoError(f"could not read the repository's status: {error}") from error
    if result.returncode != 0:
        raise PgsoError(f"git status failed in {repo_root}: {os.fsdecode(result.stderr).strip()}")
    changed = []
    entries = iter(result.stdout.split(b"\0"))
    for entry in entries:
        if len(entry) > 3:
            changed.append(os.fsdecode(entry[3:]))
            if entry[:1] in (b"R", b"C") or entry[1:2] in (b"R", b"C"):
                old = next(entries, b"")
                if old:
                    changed.append(os.fsdecode(old))
    if changed:
        shown = ", ".join(changed[:10]) + (f", and {len(changed) - 10} more" if len(changed) > 10 else "")
        raise PgsoError(f"tracked files have changes that are not committed: {shown}; commit or stash them; the pipeline runs on HEAD")


def _extract(repo_root: pathlib.Path, commit: str, folder: pathlib.Path) -> None:
    with contextlib.ExitStack() as owned:
        try:
            archive = owned.enter_context(
                child_process.started(("git", "archive", "--format=tar", commit), cwd=repo_root, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            )
        except OSError as error:
            raise PgsoError(f"could not start git archive: {error}") from error
        errors = archive.collect("stderr")
        read_error: OSError | tarfile.TarError | None = None
        try:
            with tarfile.open(fileobj=archive.process.stdout, mode="r|") as tree:
                tree.extractall(folder, filter="tar")
        except (OSError, tarfile.TarError) as error:
            read_error = error
            archive.stop()
        if not archive.wait(GIT_TIMEOUT_S):
            raise PgsoError(f"could not write the snapshot of {commit}: git archive did not end in {GIT_TIMEOUT_S} s")
        archive.finish()
        status = archive.process.returncode
        reason = os.fsdecode(errors()).strip()
        if status != 0 and reason:
            raise PgsoError(f"git archive {commit} failed: {reason}") from read_error
        if read_error is not None:
            raise PgsoError(f"could not write the snapshot of {commit}: {read_error}") from read_error
        if status != 0:
            raise PgsoError(f"git archive {commit} failed with status {status}")


def _snapshot_folder(folder: pathlib.Path, parts: tuple[str, ...], shown: str) -> pathlib.Path:
    here = folder
    for count, part in enumerate(parts, 1):
        here = here / part
        if here.is_symlink() or (os.path.lexists(here) and not here.is_dir()):
            raise PgsoError(f"{shown} goes through {'/'.join(parts[:count])}, which is not a folder of the snapshot")
        try:
            here.mkdir(exist_ok=True)
        except OSError as error:
            raise PgsoError(f"the snapshot cannot hold {shown}: {error}") from error
    return here


def _outermost(names: Sequence[str]) -> list[tuple[str, ...]]:
    kept: list[tuple[str, ...]] = []
    for parts in sorted({placed_parts(name) for name in names}, key=lambda parts: (len(parts), parts)):
        if not any(parts[: len(outer)] == outer for outer in kept):
            kept.append(parts)
    return kept


def _link_outputs(repo_root: pathlib.Path, folder: pathlib.Path, name: str, placed: set[tuple[str, ...]]) -> None:
    for here, folders, files in os.walk(repo_root / name):
        source = pathlib.Path(here)
        relative = source.relative_to(repo_root)
        destination = _snapshot_folder(folder, relative.parts, relative.as_posix())
        walked = []
        for entry in sorted(files + folders):
            parts = (relative / entry).parts
            if parts in placed:
                continue
            target = destination / entry
            holds_placed = any(path[: len(parts)] == parts for path in placed)
            real_folder = entry in folders and not (source / entry).is_symlink()
            if holds_placed and not real_folder:
                raise PgsoError(f"{source / entry} is not a folder, so the snapshot cannot hold a placed file inside it")
            if real_folder and (holds_placed or os.path.lexists(target)):
                walked.append(entry)
            elif not os.path.lexists(target):
                os.symlink(source / entry, target)
        folders[:] = walked


def _place(folder: pathlib.Path, parts: tuple[str, ...], source: pathlib.Path) -> None:
    destination = _snapshot_folder(folder, parts[:-1], "/".join(parts)) / parts[-1]
    if destination.is_symlink() or destination.is_file():
        destination.unlink()
    elif os.path.lexists(destination):
        raise PgsoError(f"{'/'.join(parts)} is a folder in the snapshot")
    shutil.copyfile(source, destination)


@contextlib.contextmanager
def repository_copy(
    repo_root: pathlib.Path, label: str, placed: Mapping[str, pathlib.Path], linked: Sequence[str] = (),
) -> Iterator[pathlib.Path]:
    repo_root = repo_root.resolve()
    wanted = {}
    for relative, source in placed.items():
        wanted[placed_parts(relative)] = source
        if not source.is_file() or source.stat().st_size == 0:
            raise PgsoError(f"the file to place at {relative} is missing or empty: {source}")
    require_committed(repo_root)
    commit = _head(repo_root)
    folder = pathlib.Path(tempfile.mkdtemp(prefix=f"fx-pgso-{label}-"))
    try:
        emit_progress(f"{label}: running from a snapshot of {commit} at {folder}")
        _extract(repo_root, commit, folder)
        for parts in _outermost(linked):
            name = "/".join(parts)
            if (repo_root / name).is_dir() and parts not in wanted:
                _link_outputs(repo_root, folder, name, set(wanted))
        for parts, source in wanted.items():
            _place(folder, parts, source)
        yield folder
    finally:
        try:
            shutil.rmtree(folder)
        except OSError as error:
            emit_progress(f"could not remove the repository snapshot {folder}: {error}")
