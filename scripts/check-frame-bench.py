#!/usr/bin/env python3
"""Frame budgets of the editor and the drawer at their largest: every `frame:` bench of
`pionc bench --json --iters 1 --samples 5 --filter frame ui/packages/kozo_ui` (the least of its
5 samples: noise, such as the tests run beside it, only adds) under its budget: milliseconds
per iteration, 2.2-3.8x what a CI runner takes beside the tests (2026-12-07: 5.1, 10.1, 7.2,
5.0, 6.3, 55.0 ms; alone 4.3, 5.3, 3.2, 2.5, 5.4, 25.7), so a runner passes and work done again for every block or every row of the
10,000 does not.

    python3 scripts/check-frame-bench.py bench.json
"""
import json
import sys

# bench name -> budget (ms per iteration)
BUDGETS = {
    "frame: keystroke, 200-block document": 16.0,
    "frame: Enter then Backspace, 200-block document": 24.0,
    "frame: theme switch, 200-block document": 20.0,
    "frame: font switch, 200-block document": 16.0,
    "frame: open a 200-block document": 24.0,
    # one fold and one unfold, and their two frames
    "frame: fold and unfold a top folder, 10,000-document drawer": 120.0,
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
