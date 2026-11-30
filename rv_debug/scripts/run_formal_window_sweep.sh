#!/usr/bin/env bash
# Liveness window sweep under the run-length fairness (rv_debug/docs/findings.md D14): zicsr at depth scale 0.6
# (trigger at cycle 6) with --fair-runs and a minimum window of W cycles. The published window at this scale is
# 12 cycles; the M configurations already use 44 (RV32IMC_Zicsr docs/v2_findings.md F8).
n_cpu=$(nproc); [ "$n_cpu" -gt 12 ] && n_cpu=12; CPUS="${DBG_CPUS:-0-$((n_cpu - 1))}"   # at most 12 cores from 0; DBG_CPUS overrides
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../../RV32IMC_Zicsr" || exit 2
export RV32I_RESULTS="$(cd ../rv_debug && pwd)/results/rv32i_formal/fairness_window_sweep"
mkdir -p "$RV32I_RESULTS"
for w in ${@:-14 16 18 20 22 24 28 32}; do
  echo "=== zicsr --fair-runs --live-window $w $(date '+%F %T')"
  nice -n 19 taskset -c "$CPUS" python3 formal/run_formal.py --config zicsr --fair-runs --live-window "$w" \
    --only '^liveness' --depth-scale 0.6 --jobs 1 --timeout 1800 2>&1 | tail -n 2
done
echo "=== done $(date '+%F %T')"
