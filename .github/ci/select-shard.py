#!/usr/bin/env python3
"""列挙した debug 試験から、この shard で実行する試験を選ぶ。

<report>/enumerated.txt を読み、選んだ試験を <report>/expected.txt に書く。
shard 1 の class に一致する正規表現は、後の step へ SHARD1_REGEX（$GITHUB_ENV）で渡す。
"""
import argparse
import os
import re
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("--report", type=Path, required=True, help="shard の記録を置く directory")
parser.add_argument("--shard", required=True, help="1 または 2")
arguments = parser.parse_args()

report = arguments.report
names = (report / "enumerated.txt").read_text().splitlines()
if not names or any(not re.fullmatch(r"GyoshukuKitTests\.\w+/\w+", name) for name in names):
    raise RuntimeError("Invalid or empty debug test identifiers")
if len(names) != len(set(names)):
    raise RuntimeError("Duplicate debug test identifiers")
classes = [line.strip() for line in Path(__file__).with_name("test-shard-1.txt").read_text().splitlines()
           if line.strip() and not line.strip().startswith("#")]
if not classes or any(not re.fullmatch(r"\w+", name) for name in classes) or len(classes) != len(set(classes)):
    raise RuntimeError("Invalid classes: update .github/ci/test-shard-1.txt")
class_set = set(classes)
available = {name.split(".", 1)[1].split("/", 1)[0] for name in names}
missing = class_set - available
if missing:
    raise RuntimeError(f"Missing classes {sorted(missing)}: update .github/ci/test-shard-1.txt")
regex = r"^GyoshukuKitTests\.(" + "|".join(re.escape(name) for name in classes) + r")/"
shard = arguments.shard
if shard not in ("1", "2"):
    raise RuntimeError(f"Invalid shard: {shard}")
expected = sorted(name for name in names if bool(re.match(regex, name)) == (shard == "1"))
if not expected:
    raise RuntimeError(f"Empty shard {shard}")
(report / "expected.txt").write_text("\n".join(expected) + "\n")
with open(os.environ["GITHUB_ENV"], "a") as output:
    output.write(f"SHARD1_REGEX={regex}\n")
print(f"Shard {shard}: {len(expected)} / {len(names)} debug tests")
