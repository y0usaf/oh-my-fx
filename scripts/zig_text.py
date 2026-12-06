
from __future__ import annotations

from pathlib import Path


def decode(data: bytes) -> str:
    return data.decode("utf-8", "surrogateescape")


def read(path: Path) -> str:
    return decode(path.read_bytes())


def lines(text: str) -> list[str]:
    return text.split("\n")
