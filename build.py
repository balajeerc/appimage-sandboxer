#!/usr/bin/env python3
"""Builds appimage-sandbox.sh from the files in src/.

    ./build.py            write appimage-sandbox.sh
    ./build.py --check    exit 1 if appimage-sandbox.sh isn't what src/ builds
    ./build.py --where N  which src/ file and line is line N of appimage-sandbox.sh

src/main/NN-*.sh  the bash script, in parts, joined in file name order
src/py/*.py       Python programs the script runs with "$PYTHON" -c
src/sh/*.sh       sh programs the script runs with /bin/sh -c (mostly inside a sandbox)

A line "#@include py/NAME.py" (or sh/NAME.sh) in a part is replaced by that
file. It must sit inside a quoted string, as the only line between the
string's opening and closing lines:

    SPAWN='                          NAME=$(cat <<'MARK'
    #@include py/spawn.py            #@include py/name.py
    '                                MARK
                                     )

Inside '...' the file may not contain a single quote, apart from splices of a
host variable written exactly as '"$NAME"'. Inside a heredoc it may not contain
the end marker as a line of its own. Every file in src/py and src/sh must be
included exactly once. The result must pass "bash -n".
"""
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(ROOT, "src")
OUT = os.path.join(ROOT, "appimage-sandbox.sh")
PART = re.compile(r"[0-9]{2}-[a-z0-9-]+\.sh")
INCLUDE = re.compile(r"#@include ((py/[a-z0-9_]+\.py)|(sh/[a-z0-9_]+\.sh))")
SPLICE = re.compile(r"'\"\$[A-Za-z_][A-Za-z0-9_]*\"'")
SQ_OPEN = re.compile(r".*='")
HEREDOC_OPEN = re.compile(r".*<<'([A-Za-z_][A-Za-z0-9_]*)'")
BANNER = "# Built from src/ by build.py: edit the files there and run ./build.py, not this file.\n"


class BuildError(Exception):
    pass


def read(path):
    with open(path, encoding="utf-8", newline="") as f:
        text = f.read()
    if "\r" in text:
        raise BuildError(f"{rel(path)}: has carriage returns")
    if text and not text.endswith("\n"):
        raise BuildError(f"{rel(path)}: doesn't end with a newline")
    return text


def rel(path):
    return os.path.relpath(path, ROOT)


def snippet_files():
    found = set()
    for sub, ext in (("py", ".py"), ("sh", ".sh")):
        d = os.path.join(SRC, sub)
        for name in os.listdir(d) if os.path.isdir(d) else ():
            if not name.endswith(ext) or not INCLUDE.fullmatch(f"#@include {sub}/{name}"):
                raise BuildError(f"src/{sub}/{name}: unexpected file name")
            found.add(f"{sub}/{name}")
    return found


def check_snippet(name, text, open_line, where):
    if INCLUDE.search(text):
        raise BuildError(f"src/{name}: includes can't be nested")
    if SQ_OPEN.fullmatch(open_line):
        if "'" in SPLICE.sub("", text):
            raise BuildError(f"src/{name}: has a single quote, but {where} includes it inside '...' "
                             "(only '\"$NAME\"' splices are allowed)")
        return
    m = HEREDOC_OPEN.fullmatch(open_line)
    if m:
        if m.group(1) in text.split("\n"):
            raise BuildError(f"src/{name}: has a line '{m.group(1)}', the end marker of the heredoc at {where}")
        return
    raise BuildError(f"{where}: #@include must follow a line that opens '...' or a <<'MARK' heredoc")


def build():
    """Returns (text, origins): origins[i] = (file, line) of output line i+1."""
    main = os.path.join(SRC, "main")
    names = sorted(os.listdir(main))
    for name in names:
        if not PART.fullmatch(name):
            raise BuildError(f"src/main/{name}: unexpected file name (parts are NN-name.sh)")
    if not names:
        raise BuildError("src/main/ is empty")
    available, used = snippet_files(), set()
    out, origins = [], []
    for name in names:
        path = os.path.join(main, name)
        lines = read(path).splitlines(keepends=True)
        for n, line in enumerate(lines, 1):
            m = INCLUDE.fullmatch(line.rstrip("\n"))
            if not m:
                if line.lstrip().startswith("#@include"):
                    raise BuildError(f"src/main/{name}:{n}: malformed #@include line")
                out.append(line)
                origins.append((f"src/main/{name}", n))
                continue
            snip = m.group(1)
            where = f"src/main/{name}:{n}"
            if snip not in available:
                raise BuildError(f"{where}: no file src/{snip}")
            if snip in used:
                raise BuildError(f"{where}: src/{snip} is already included elsewhere")
            used.add(snip)
            text = read(os.path.join(SRC, snip))
            check_snippet(snip, text, lines[n - 2].rstrip("\n") if n > 1 else "", where)
            for k, sline in enumerate(text.splitlines(keepends=True), 1):
                out.append(sline)
                origins.append((f"src/{snip}", k))
    unused = available - used
    if unused:
        raise BuildError("not included anywhere: " + ", ".join(f"src/{u}" for u in sorted(unused)))
    if not out[0].startswith("#!"):
        raise BuildError(f"{origins[0][0]}: the script must start with #!")
    out.insert(1, BANNER)
    origins.insert(1, ("build.py", 0))
    text = "".join(out)
    r = subprocess.run(["bash", "-n"], input=text, capture_output=True, text=True)
    if r.returncode != 0:
        def locate(m):
            n = int(m.group(1))
            f, line = origins[n - 1] if 1 <= n <= len(origins) else ("?", 0)
            return f"{f}:{line}"
        raise BuildError("the built script doesn't parse (bash -n):\n"
                         + re.sub(r"^bash: line ([0-9]+)", locate, r.stderr.strip(), flags=re.M))
    return text, origins


def main(argv):
    try:
        text, origins = build()
    except BuildError as e:
        print(f"build.py: {e}", file=sys.stderr)
        return 2
    if argv[1:2] == ["--where"] and len(argv) == 3 and argv[2].isdigit():
        n = int(argv[2])
        if not 1 <= n <= len(origins):
            print(f"build.py: appimage-sandbox.sh has {len(origins)} lines", file=sys.stderr)
            return 2
        f, line = origins[n - 1]
        print(f"{f}:{line}" if line else f"{f} (the banner line)")
        return 0
    try:
        with open(OUT, encoding="utf-8", newline="") as f:
            current = f.read()
    except FileNotFoundError:
        current = None
    if argv[1:] == ["--check"]:
        if current != text:
            print("build.py: appimage-sandbox.sh doesn't match src/. Edit the files in src/ (not "
                  "appimage-sandbox.sh), then run ./build.py.", file=sys.stderr)
            return 1
        return 0
    if argv[1:]:
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    if current == text:
        return 0
    fd, tmp = tempfile.mkstemp(dir=ROOT, prefix=".appimage-sandbox.sh.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        os.chmod(tmp, 0o755)
        os.replace(tmp, OUT)
    except BaseException:
        os.unlink(tmp)
        raise
    print("build.py: wrote appimage-sandbox.sh")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
