#!/usr/bin/env python3
"""release の FullSize 試験の log を、列挙した件数と照合する。"""
import argparse
import re
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--log", type=Path, required=True, help="試験の出力")
parser.add_argument("--expected", type=int, required=True, help="swift test list で列挙した FullSize の件数")
arguments = parser.parse_args()

log = arguments.log.read_text()
cases = re.findall(r"^Test Case '-\[GyoshukuKitTests\.(\w+) (\w*FullSize\w*)\]' (?:passed|failed|skipped)\b", log, re.MULTILINE)
if len(cases) != len(set(cases)):
    raise RuntimeError("Duplicate executed FullSize tests")
expected = arguments.expected
if len(cases) != expected:
    raise RuntimeError(f"FullSize count mismatch: executed {len(cases)}, expected {expected}")
print(f"Verified {len(cases)} executed FullSize tests")
