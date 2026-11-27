#!/usr/bin/env bash
# Liveness window sweep under the run-length fairness (rv_debug/docs/findings.md D14): zicsr at depth scale 0.6
# (trigger at cycle 6) with --fair-runs and a minimum window of W cycles. The published window at this scale is
# 12 cycles; the M configurations already use 44 (RV32I docs/v2_findings.md F8).
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../../RV32I" || exit 2
export RV32I_RESULTS="$(cd ../rv_debug && pwd)/results/rv32i_formal/fairness_window_sweep"
mkdir -p "$RV32I_RESULTS"
for w in ${@:-14 16 18 20 22 24 28 32}; do
  echo "=== zicsr --fair-runs --live-window $w $(date '+%F %T')"
  nice -n 19 taskset -c 0-11 python3 formal/run_formal.py --config zicsr --fair-runs --live-window "$w" \
    --only '^liveness' --depth-scale 0.6 --jobs 1 --timeout 1800 2>&1 | tail -n 2
done
echo "=== done $(date '+%F %T')"
