#!/usr/bin/env python3
"""Reject binaries requiring a newer glibc than the package supports."""

import argparse
from pathlib import Path
import re
import subprocess


def check_binary(path, maximum="2.39"):
    limit = tuple(map(int, maximum.split("."))) + (0,)
    output = subprocess.check_output(["readelf", "--wide", "--version-info", path], text=True)
    versions = re.findall(r"\bName: GLIBC_(\S+)", output)
    required = []
    for version in versions:
        match = re.fullmatch(r"(\d+)\.(\d+)(?:\.(\d+))?", version)
        if not match:
            print(f"FAIL {path}: unsupported glibc version {version}")
            return False
        required.append(tuple(int(part or 0) for part in match.groups()))
    newest = max(required, default=(0, 0, 0))
    if newest > limit:
        print(f"FAIL {path}: needs glibc {'.'.join(map(str, newest))}, expected {maximum} or earlier")
        return False
    print(f"PASS glibc floor: {path}")
    return True


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--max", choices=("2.35", "2.39"), default="2.39")
    parser.add_argument("binaries", nargs="+", type=Path)
    args = parser.parse_args()
    results = [check_binary(path, args.max) for path in args.binaries]
    raise SystemExit(0 if all(results) else 1)
