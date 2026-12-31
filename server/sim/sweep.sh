#!/usr/bin/env bash
# sweep.sh FILE.wasm FIRST LAST JOBS OUT: seeds FIRST to LAST, JOBS at once, each in a process of its own. Prints a line
# for each seed and what failed. OUT gets a file for each seed with its events and Kozo's output. Exit status 1 if a
# seed failed. No seed starts after UNTIL (seconds since 1970), and one that is still going 8 minutes later is left
# out, as that tells only how fast the machine is. Without UNTIL a seed has 40 minutes.
set -euo pipefail
module=$(realpath "$1") first=$2 last=$3 jobs=$4
mkdir -p "$5"
out=$(realpath "$5")
sim=$(dirname "$(realpath "$0")")
export module out sim

one() {
    [[ -z ${UNTIL:-} ]] || (($(date +%s) < UNTIL)) || return 0
    local s left=2400
    [[ -z ${UNTIL:-} ]] || left=$((UNTIL + 480 - $(date +%s)))
    timeout $((left + 120)) env DEADLINE=$left LOG=1 SHOW=3000000 node "$sim/cluster.mjs" "$module" "$1" > "$out/$1.txt" 2>&1 \
        || { s=$?; echo "seed $1 FAIL $( ((s == 124)) && echo "stuck in one step for 2 minutes of real time" || echo "exit status $s")" >> "$out/$1.txt"; }
    # The verdict and the problems, up to the events.
    grep -m1 -A15 "^seed" "$out/$1.txt" | sed '/^[0-9]/,$d' | cut -c1-600
}
export -f one
seq "$first" "$last" | xargs -P "$jobs" -I{} bash -c 'one {}'
! grep -l "^seed [0-9]* FAIL" "$out"/*.txt > /dev/null
