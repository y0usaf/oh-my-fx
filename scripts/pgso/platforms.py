from __future__ import annotations

from types import ModuleType

from scripts.pgso import linux, macos
from scripts.pgso.model import PgsoError

_PLATFORMS: dict[str, ModuleType | linux.Platform] = {
    module.TARGET: module for module in (macos, linux.ARM64, linux.X86_64)
}


def for_target(target: str) -> ModuleType | linux.Platform:
    try:
        return _PLATFORMS[target]
    except KeyError:
        raise PgsoError(f"unsupported target: {target}") from None
