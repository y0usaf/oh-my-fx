import bisect
import os
import re
import stat

START = r"(?:(?<=\.\.)|(?<![\w.]))"

SKIP_DIRS = {".zig-cache", "zig-cache", "zig-out", "zig-pkg", ".git", "node_modules"}

MEM_RENAMES = {
    "indexOfScalarPos": "findScalarPos", "indexOfScalar": "findScalar",
    "indexOfAnyPos": "findAnyPos", "indexOfAny": "findAny",
    "indexOfNone": "findNone", "indexOfDiff": "findDiff",
    "indexOfSentinel": "findSentinel", "indexOfMinMax": "findMinMax",
    "indexOfMin": "findMin", "indexOfPos": "findPos", "indexOf": "find",
    "lastIndexOfScalar": "findScalarLast", "lastIndexOfAny": "findLastAny",
    "lastIndexOfNone": "findLastNone", "lastIndexOfLinear": "findLastLinear",
    "lastIndexOf": "findLast",
}
ASCII_RENAMES = {
    "indexOfIgnoreCasePosLinear": "findIgnoreCasePosLinear",
    "indexOfIgnoreCasePos": "findIgnoreCasePos",
    "indexOfIgnoreCase": "findIgnoreCase",
}
STD_RENAMES = {
    "std.ArrayListAlignedUnmanaged": "std.array_list.Aligned",
    "std.ArrayListAligned": "std.array_list.Aligned",
    "std.ArrayListUnmanaged": "std.ArrayList",
    "std.StringArrayHashMapUnmanaged": "std.array_hash_map.String",
    "std.AutoArrayHashMapUnmanaged": "std.array_hash_map.Auto",
    "std.ArrayHashMapUnmanaged": "std.array_hash_map.Custom",
    "std.DynamicBitSetUnmanaged": "std.bit_set.Dynamic",
    "std.StaticBitSet": "std.bit_set.Static",
    "std.bit_set.IntegerBitSet": "std.bit_set.Integer",
    "std.bit_set.ArrayBitSet": "std.bit_set.Array",
    "std.bit_set.StaticBitSet": "std.bit_set.Static",
    "std.bit_set.DynamicBitSetUnmanaged": "std.bit_set.Dynamic",
    "std.builtin.OptimizeMode": "std.lang.Optimize",
    "std.lang.OptimizeMode": "std.lang.Optimize",
    "std.builtin": "std.lang",
    "std.fs.max_path_bytes": "std.Io.Dir.max_path_bytes",
    "std.fs.max_name_bytes": "std.Io.Dir.max_name_bytes",
    "std.fs.path.resolve": "std.Io.Dir.path.resolveAlloc",
    "std.fs.path.relative": "std.Io.Dir.path.relativeAlloc",
    "std.fs.path": "std.Io.Dir.path",
    "std.fmt.bufPrintSentinel": "std.mem.printSentinel",
    "std.fmt.bufPrint": "std.mem.print",
    "std.fmt.BufPrintError": "std.mem.PrintError",
}


def code_mask(text):
    mask = bytearray(b"\x01") * len(text)
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and text.startswith("//", i) or c == "\\" and text.startswith("\\\\", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c and text[j] != "\n":
                j += 2 if text[j] == "\\" and j + 1 < n and text[j + 1] != "\n" else 1
            j = min(j + 1, n)
        else:
            i += 1
            continue
        mask[i:j] = b"\x00" * (j - i)
        i = j
    return mask


def aliases(text, target):
    pat = re.compile(r"^(?:pub\s+)?const\s+([A-Za-z_]\w*)\s*=\s*" + re.escape(target) + r"\s*;", re.M)
    names = set()
    for m in pat.finditer(text):
        name = re.escape(m.group(1))
        declarations = re.findall(rf"\b(?:const|var)\s+{name}\b|(?<![\w.@]){name}\s*:|\|\s*\*?{name}\s*[|,]", text)
        if len(declarations) == 1:
            names.add(m.group(1))
    return names


class Lines:

    def __init__(self, text):
        self.starts = [0] + [m.end() for m in re.finditer("\n", text)]

    def number(self, pos):
        return bisect.bisect_right(self.starts, pos)


def display(path):
    out = []
    for ch in path:
        o = ord(ch)
        if 0xDC80 <= o <= 0xDCFF:
            out.append(f"\\x{o - 0xDC00:02x}")
        elif o < 0x20 or 0x7F <= o < 0xA0:
            out.append(f"\\x{o:02x}")
        else:
            out.append(ch)
    return "".join(out)


def zig_files(paths, errors, warnings):
    for p in paths:
        try:
            st = os.lstat(p)
        except OSError as e:
            errors.append(f"{display(p)}: {e.strerror or e}")
            continue
        if stat.S_ISLNK(st.st_mode):
            if os.path.isdir(p):
                yield from _walk(p, errors, warnings)
            else:
                errors.append(f"{display(p)}: is a symbolic link; pass the file it points to")
        elif stat.S_ISDIR(st.st_mode):
            yield from _walk(p, errors, warnings)
        elif stat.S_ISREG(st.st_mode):
            yield p
        else:
            errors.append(f"{display(p)}: not a regular file or directory")


def _walk(top, errors, warnings):
    def failed(e):
        errors.append(f"{display(e.filename or top)}: {e.strerror or e}")

    for root, dirs, files in os.walk(top, onerror=failed):
        kept = []
        for d in sorted(dirs):
            if d in SKIP_DIRS:
                continue
            if os.path.islink(os.path.join(root, d)):
                warnings.append(f"{display(os.path.join(root, d))}: skipped a symbolic link")
                continue
            kept.append(d)
        dirs[:] = kept
        for name in sorted(files):
            if not name.endswith(".zig"):
                continue
            path = os.path.join(root, name)
            try:
                mode = os.lstat(path).st_mode
            except OSError as e:
                errors.append(f"{display(path)}: {e.strerror or e}")
                continue
            if stat.S_ISLNK(mode):
                warnings.append(f"{display(path)}: skipped a symbolic link")
            elif not stat.S_ISREG(mode):
                warnings.append(f"{display(path)}: skipped, not a regular file")
            else:
                yield path


def read_source(path):
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0))
    with os.fdopen(fd, "rb") as f:
        data = f.read()
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError as e:
        raise ValueError(f"not UTF-8 at byte {e.start}") from None


def write_source(path, text):
    fd = os.open(path, os.O_WRONLY | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0))
    with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
        f.write(text)
