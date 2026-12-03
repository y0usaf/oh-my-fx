
import functools
import os
import pwd
import subprocess
import sys
from pathlib import Path

_TLC_SH = Path(__file__).resolve().with_name("tlc.sh")


@functools.cache
def toolchain():
    env = {**os.environ, "HOME": pwd.getpwuid(os.getuid()).pw_dir}
    found = subprocess.run(
        ["sh", "-c", '. "$1" && tlc_find && printf "%s\\n%s\\n" "$tlc_java" "$tlc_jar"', "sh", str(_TLC_SH)],
        env=env, capture_output=True, text=True,
    )
    if found.returncode != 0:
        sys.stderr.write(found.stderr)
        raise SystemExit(2)
    java, jar = found.stdout.splitlines()
    return java, jar
