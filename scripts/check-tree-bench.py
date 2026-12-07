#!/usr/bin/env python3
"""The drawer's folder tree at 10,000 documents must stay interactive: every `tree:` bench of
`pionc bench --json --iters 1 --samples 1 --filter tree ui/packages/kozo_core` under the budget
(milliseconds per iteration; the work measured takes well under 2 ms on a laptop).

    python3 scripts/check-tree-bench.py bench.json [budget_ms=20]
"""
import json
import sys

path = sys.argv[1]
budget_ms = float(sys.argv[2]) if len(sys.argv) > 2 else 20.0
with open(path) as f:
    benches = json.load(f)["benchmarks"]
tree = [b for b in benches if b["name"].startswith("tree:")]
if not tree:
    sys.exit("no tree: benches ran")
slow = []
for b in tree:
    ms = b["median_ns"] / 1e6
    print(f"{b['name']}: {ms:.3f} ms (budget {budget_ms:g} ms)")
    if ms >= budget_ms:
        slow.append(b["name"])
if slow:
    sys.exit("over budget: " + ", ".join(slow))
