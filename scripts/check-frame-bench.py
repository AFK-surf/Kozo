#!/usr/bin/env python3
"""Frame budgets of the editor and the drawer at their largest: every `frame:` bench of
`pionc bench --json --iters 1 --samples 1 --filter frame ui/packages/kozo_ui` under its budget
(milliseconds per iteration, set at about 5x what a laptop takes, so a CI runner passes and work
done again for every block or every row of the 10,000 does not).

    python3 scripts/check-frame-bench.py bench.json
"""
import json
import sys

# bench name -> budget (ms per iteration)
BUDGETS = {
    "frame: keystroke, 200-block document": 8.0,
    "frame: Enter then Backspace, 200-block document": 12.0,
    "frame: theme switch, 200-block document": 6.0,
    "frame: font switch, 200-block document": 6.0,
    "frame: open a 200-block document": 10.0,
    # one fold and one unfold, and their two frames
    "frame: fold and unfold a top folder, 10,000-document drawer": 40.0,
}

with open(sys.argv[1]) as f:
    benches = {b["name"]: b for b in json.load(f)["benchmarks"]}
missing = [n for n in BUDGETS if n not in benches]
if missing:
    sys.exit("frame benches that did not run: " + ", ".join(missing))
slow = []
for name, budget in BUDGETS.items():
    ms = benches[name]["median_ns"] / 1e6
    print(f"{name}: {ms:.3f} ms (budget {budget:g} ms)")
    if ms >= budget:
        slow.append(name)
if slow:
    sys.exit("over budget: " + ", ".join(slow))
