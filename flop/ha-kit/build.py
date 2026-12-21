#!/usr/bin/env python3
"""Generate install.sh from install.in.sh + collect.py + serve.py (run after editing any of them).
`python3 build.py --check` exits 1 if install.sh is out of date."""
import os, sys

HERE = os.path.dirname(os.path.abspath(__file__))


def build():
    src = open(os.path.join(HERE, "install.in.sh")).read()
    for marker, name, end in (("@@COLLECT_PY@@", "collect.py", "FLOP_HA_COLLECT_PY"),
                              ("@@SERVE_PY@@", "serve.py", "FLOP_HA_SERVE_PY")):
        body = open(os.path.join(HERE, name)).read().rstrip("\n")
        if any(line.strip() == end for line in body.splitlines()):
            sys.exit(f"{name} contains the heredoc terminator {end}")
        src = src.replace(marker, body)
    return src


if __name__ == "__main__":
    out = build()
    path = os.path.join(HERE, "install.sh")
    if "--check" in sys.argv:
        cur = open(path).read() if os.path.exists(path) else ""
        sys.exit(0 if cur == out else "install.sh is out of date: run python3 build.py")
    with open(path, "w") as f:
        f.write(out)
    os.chmod(path, 0o755)
    print("wrote", path)
