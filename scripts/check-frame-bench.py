#!/usr/bin/env python3
"""Frame budgets of the editor and the drawer at their largest: every `frame:` bench of
`pionc bench --json --iters 1 --samples 5 --filter frame ui/packages/kozo_ui` (the least of its
5 samples: noise, such as the tests run beside it, only adds) under its budget: milliseconds
per iteration, about 3x what a CI runner takes (2026-12-07: 4.3, 5.3, 3.2,
2.5, 5.4, 25.7 ms), so a runner passes and work done again for every block or every row of the
10,000 does not.

    python3 scripts/check-frame-bench.py bench.json
"""
import json
import sys

# bench name -> budget (ms per iteration)
BUDGETS = {
    "frame: keystroke, 200-block document": 16.0,
    "frame: Enter then Backspace, 200-block document": 20.0,
    "frame: theme switch, 200-block document": 12.0,
    "frame: font switch, 200-block document": 12.0,
    "frame: open a 200-block document": 20.0,
    # one fold and one unfold, and their two frames
    "frame: fold and unfold a top folder, 10,000-document drawer": 80.0,
}

with open(sys.argv[1]) as f:
    benches = {b["name"]: b for b in json.load(f)["benchmarks"]}
missing = [n for n in BUDGETS if n not in benches]
if missing:
    sys.exit("frame benches that did not run: " + ", ".join(missing))
slow = []
for name, budget in BUDGETS.items():
    ms = benches[name]["min_ns"] / 1e6
    print(f"{name}: {ms:.3f} ms (budget {budget:g} ms)")
    if ms >= budget:
        slow.append(name)
if slow:
    sys.exit("over budget: " + ", ".join(slow))
