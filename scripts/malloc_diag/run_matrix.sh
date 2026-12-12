#!/bin/bash
# The malloc-diagnostics matrix (FEAT-261030-03), one run after another on
# the dedicated Simulator: the control (no malloc diagnostics, LLM only),
# then MallocScribble and Guard Malloc, each with LLM only, node hybrid and
# node jitless. Results: build/malloc-diag/<time>-<variant>-<scenario>/summary.txt
# Usage: run_matrix.sh [prompts] [out-root]
PROMPTS=${1:-24}
HERE=$(cd "$(dirname "$0")" && pwd)
OUT_ROOT=${2:-$HERE/../../build/malloc-diag/matrix-$(date +%Y%m%d-%H%M%S)}
mkdir -p "$OUT_ROOT"
RUNS=${RUNS:-"base:llm scribble:llm scribble:node-hybrid scribble:node-jitless gmalloc:llm gmalloc:node-hybrid gmalloc:node-jitless"}
for run in $RUNS; do
    set -- ${run/:/ }
    NODE_SECONDS=${NODE_SECONDS:-5} bash "$HERE/run_malloc_diag.sh" "$1" "$2" "$PROMPTS" "$OUT_ROOT/$1-$2" > "$OUT_ROOT/$1-$2.console" 2>&1
    echo "== $1 $2 (exit $?)"; cat "$OUT_ROOT/$1-$2/summary.txt" 2>/dev/null
done | tee "$OUT_ROOT/matrix.txt"
