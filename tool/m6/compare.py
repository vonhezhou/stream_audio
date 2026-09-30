#!/usr/bin/env python3
"""Compare JSONL or Gradle M6 output; reject different workloads/results."""
import json
import sys
from pathlib import Path


def read(path):
    rows = {}
    for line in Path(path).read_text().splitlines():
        if "M6 {" in line:
            line = line.split("M6 ", 1)[1]
        elif not line.startswith("{"):
            continue
        row = json.loads(line)
        key = (row["fixture"], row["kind"], row["chunk"])
        if key in rows:
            raise ValueError(f"Duplicate measurement: {key}")
        rows[key] = row
    if len(rows) != 16:
        raise ValueError(f"Expected 16 cases, found {len(rows)} in {path}")
    return rows


before, after = map(read, sys.argv[1:3])
if before.keys() != after.keys():
    raise ValueError("Workload cases differ")
print("| Fixture | Format | Chunk | Before MiB/s | After MiB/s | Speedup |")
print("| --- | --- | ---: | ---: | ---: | ---: |")
for key, a in before.items():
    b = after[key]
    for field in ("rounds", "bytes", "packets", "checksum"):
        if a[field] != b[field]:
            raise ValueError(f"{key}: {field} differs")
    speedup = a["medianSeconds"] / b["medianSeconds"]
    print(f"| {key[0]} | {key[1]} | {key[2]} | {a['mibPerSecond']:.1f} | "
          f"{b['mibPerSecond']:.1f} | {speedup:.2f}× |")
