#!/usr/bin/env python3
"""debug 試験の log を、select-shard.py が選んだ試験と照合する。

<report>/expected.txt の全試験がちょうど 1 回ずつ実行されていれば、<report>/executed.txt に書く。
shard-coverage job は両 shard の executed.txt を合わせて網羅を検査する。
"""
import argparse
import re
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("--report", type=Path, required=True, help="shard の記録を置く directory")
parser.add_argument("--log", type=Path, required=True, help="試験の出力")
arguments = parser.parse_args()

report = arguments.report
expected = set((report / "expected.txt").read_text().splitlines())
log = arguments.log.read_text()
cases = re.findall(r"^Test Case '-\[GyoshukuKitTests\.(\w+) (\w+)\]' (?:passed|failed|skipped)\b", log, re.MULTILINE)
executed = [f"GyoshukuKitTests.{cls}/{method}" for cls, method in cases]
if len(executed) != len(set(executed)):
    raise RuntimeError("Duplicate executed debug tests")
actual = set(executed)
if actual != expected:
    raise RuntimeError(f"Debug coverage mismatch: missing={sorted(expected - actual)}, extra={sorted(actual - expected)}")
summaries = re.findall(r"Executed (\d+) tests?, with (?:\d+ tests? skipped and )?\d+ failures?", log)
if not summaries or int(summaries[-1]) != len(expected):
    raise RuntimeError(f"Debug summary mismatch: expected {len(expected)}, summaries={summaries}")
(report / "executed.txt").write_text("\n".join(sorted(actual)) + "\n")
print(f"Verified {len(actual)} executed debug tests")
