
from __future__ import annotations

import codecs
import contextlib
import io
import math
import os
import select
import signal
import subprocess
import threading
import time
from collections.abc import Callable, Iterator, Sequence

STOP_GRACE_SECONDS = 5
THREAD_GRACE_SECONDS = 5
READ_BYTES = 4096

_PASSED_ON = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)

_step_hook: Callable[[str], None] | None = None


def _step(name: str) -> None:
    if _step_hook is not None:
        _step_hook(name)


class Child:

    def __init__(self) -> None:
        self.process: subprocess.Popen | None = None
        self.signals: list[int] = []
        self.exited_at: float | None = None
        self._received = 0
        self._handlers: dict[int, object] = {}
        self._exited = False
        self._reaping = False
        self._reaped = False
        self._finished = False
        self._pipes: list[io.IOBase] = []
        self._threads: list[threading.Thread] = []
        self._watcher: threading.Thread | None = None
        self._wake_read, self._wake_write = os.pipe()
        os.set_blocking(self._wake_read, False)
        os.set_blocking(self._wake_write, False)
        self._wake_lock = threading.Lock()
        self._wake_closed = False
        self._old_wakeup: int | None = None

    @property
    def signal(self) -> int | None:
        return self.signals[0] if self.signals else None

    def read(self, name: str, take: Callable[[str | bytes], None]) -> None:
        pipe = self._take_pipe(name)
        self._run_thread(_read_all, pipe, take)

    def collect(self, name: str) -> Callable[[], str | bytes]:
        empty = "" if isinstance(getattr(self.process, name), io.TextIOBase) else b""
        chunks: list[str | bytes] = []
        self.read(name, chunks.append)
        return lambda: empty.join(chunks)

    def feed(self, data: str | bytes) -> None:
        pipe = self._take_pipe("stdin")
        self._run_thread(_write_all, pipe, data)

    def wait(self, timeout_s: float) -> bool:
        deadline = time.monotonic() + timeout_s
        while not self._exited:
            if self.signals:
                self.stop()
                return True
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return False
            _step("waiting")
            self._sleep(remaining)
        return True

    def stop(self) -> None:
        if self.process is None or self._reaped:
            return
        received = self._received
        self._signal_group(signal.SIGTERM)
        _step("stopping")
        self._wait_until(time.monotonic() + STOP_GRACE_SECONDS, received)
        self._signal_group(signal.SIGKILL)
        self._wait_until(None)
        self._reaping = True
        self.process.wait()
        self._reaped = True
        if self._watcher is not None:
            self._watcher.join()

    def finish(self) -> None:
        if self._finished:
            return
        self._finished = True
        self.stop()
        for pipe in self._pipes:
            with contextlib.suppress(BrokenPipeError):
                pipe.close()
        self._pipes = []
        received = self._received
        _step("joining")
        deadline = time.monotonic() + THREAD_GRACE_SECONDS
        while self._running():
            remaining = deadline - time.monotonic()
            if remaining <= 0 or self._received > received:
                break
            self._sleep(remaining)

    def _running(self) -> bool:
        with self._wake_lock:
            return bool(self._threads)

    def _take_pipe(self, name: str) -> io.IOBase:
        pipe = getattr(self.process, name)
        if pipe is None or pipe not in self._pipes:
            raise ValueError(f"the child has no {name} pipe of its own to give")
        self._pipes.remove(pipe)
        return pipe

    def _run_thread(self, target: Callable[..., None], *args: object) -> None:
        def run() -> None:
            try:
                target(*args)
            finally:
                with self._wake_lock:
                    self._threads.remove(thread)
                    if not self._wake_closed:
                        self._wake()

        thread = threading.Thread(target=run, daemon=True)
        with self._wake_lock:
            self._threads.append(thread)
        try:
            thread.start()
        except BaseException:
            with self._wake_lock:
                self._threads.remove(thread)
            raise

    def _start(self, argv: Sequence[str | os.PathLike[str]], options: dict[str, object]) -> None:
        self.process = subprocess.Popen(argv, start_new_session=True, **options)
        self._pipes = [pipe for pipe in (self.process.stdin, self.process.stdout, self.process.stderr) if pipe is not None]
        watcher = threading.Thread(target=self._watch, daemon=True)
        try:
            watcher.start()
        except BaseException:
            self._exited = True
            raise
        self._watcher = watcher
        if self.signals:
            self._signal_group(signal.SIGTERM)

    def _watch(self) -> None:
        with contextlib.suppress(ChildProcessError):
            os.waitid(os.P_PID, self.process.pid, os.WEXITED | os.WNOWAIT)
        self.exited_at = time.monotonic()
        self._exited = True
        self._wake()

    def _receive(self, signum: int, _frame: object) -> None:
        self._received += 1
        if signum not in self.signals:
            self.signals.append(signum)
        if self.process is not None and not self._reaping:
            self._signal_group(signal.SIGTERM)
        self._wake()

    def _take_signals(self) -> None:
        if threading.current_thread() is not threading.main_thread():
            return
        self._old_wakeup = signal.set_wakeup_fd(self._wake_write, warn_on_full_buffer=False)
        for signum in _PASSED_ON:
            handler = signal.getsignal(signum)
            if handler is signal.SIG_DFL or callable(handler):
                self._handlers[signum] = handler
                signal.signal(signum, self._receive)
                _step("installing")

    def _end(self) -> None:
        try:
            if self.process is not None:
                self.finish()
        finally:
            _step("restoring")
            for signum, handler in self._handlers.items():
                signal.signal(signum, handler)
            if self._old_wakeup is not None:
                signal.set_wakeup_fd(self._old_wakeup)
            if self._watcher is None or not self._watcher.is_alive():
                with self._wake_lock:
                    self._wake_closed = True
                    os.close(self._wake_read)
                    os.close(self._wake_write)
            for signum in self.signals:
                signal.raise_signal(signum)

    def _signal_group(self, signum: int) -> None:
        try:
            os.killpg(self.process.pid, signum)
        except (ProcessLookupError, PermissionError):
            pass

    def _wake(self) -> None:
        with contextlib.suppress(BlockingIOError):
            os.write(self._wake_write, b"\0")

    def _sleep(self, seconds: float | None) -> None:
        ready, _, _ = select.select([self._wake_read], [], [], seconds)
        if ready:
            with contextlib.suppress(BlockingIOError):
                os.read(self._wake_read, 4096)

    def _wait_until(self, deadline: float | None, received: int | None = None) -> None:
        while not self._exited:
            if received is not None and self._received > received:
                return
            if deadline is None:
                self._sleep(None)
                continue
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return
            self._sleep(remaining)


def _read_all(pipe: io.IOBase, take: Callable[[str | bytes], None]) -> None:
    try:
        if isinstance(pipe, io.TextIOWrapper):
            raw = pipe.buffer
            decoder = io.IncrementalNewlineDecoder(codecs.getincrementaldecoder(pipe.encoding)(errors=pipe.errors), translate=True)
        else:
            raw, decoder = pipe, None
        read = getattr(raw, "read1", raw.read)
        while chunk := read(READ_BYTES):
            if decoder is None:
                take(chunk)
            elif text := decoder.decode(chunk):
                take(text)
        if decoder is not None and (text := decoder.decode(b"", final=True)):
            take(text)
    finally:
        pipe.close()


def _write_all(pipe: io.IOBase, data: str | bytes) -> None:
    with contextlib.suppress(BrokenPipeError):
        try:
            pipe.write(data)
        finally:
            pipe.close()


@contextlib.contextmanager
def started(argv: Sequence[str | os.PathLike[str]], **options: object) -> Iterator[Child]:
    child = Child()
    try:
        child._take_signals()
        _step("starting")
        child._start(argv, options)
        _step("started")
        yield child
    finally:
        child._end()


def run(
    argv: Sequence[str | os.PathLike[str]],
    *,
    timeout_s: float,
    input: bytes | str | None = None,
    check: bool = False,
    **options: object,
) -> subprocess.CompletedProcess:
    if timeout_s is None or not math.isfinite(timeout_s) or timeout_s <= 0:
        raise ValueError(f"a child needs a time limit of some seconds, not {timeout_s!r}")
    options.setdefault("stdout", subprocess.PIPE)
    options.setdefault("stderr", subprocess.PIPE)
    if input is not None:
        options["stdin"] = subprocess.PIPE
    with started(argv, **options) as child:
        stdout = child.collect("stdout") if child.process.stdout is not None else None
        stderr = child.collect("stderr") if child.process.stderr is not None else None
        if input is not None:
            child.feed(input)
        ended = child.wait(timeout_s)
        child.finish()
        output = stdout() if stdout is not None else None
        errors = stderr() if stderr is not None else None
        if not ended:
            raise subprocess.TimeoutExpired(child.process.args, timeout_s, output=output, stderr=errors)
    completed = subprocess.CompletedProcess(child.process.args, child.process.returncode, output, errors)
    if check:
        completed.check_returncode()
    return completed
