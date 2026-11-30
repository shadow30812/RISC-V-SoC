#!/usr/bin/env bash
# Liveness with the run-length fairness plus held interrupts (rv_debug/docs/findings.md D14): --fair-runs
# --irq-hold, depth scale 0.6, every configuration without and with --debug. zicsr also with the 13-cycle
# window found by scripts/run_formal_window_sweep.sh. Up to 3 checks in parallel (separate work directories).
n_cpu=$(nproc); [ "$n_cpu" -gt 12 ] && n_cpu=12; CPUS="${DBG_CPUS:-0-$((n_cpu - 1))}"   # at most 12 cores from 0; DBG_CPUS overrides
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../../RV32IMC_Zicsr" || exit 2
export RV32I_RESULTS="$(cd ../rv_debug && pwd)/results/rv32i_formal/fairness_irqhold"
mkdir -p "$RV32I_RESULTS"
run() { local o; o=$(nice -n 19 taskset -c "$CPUS" python3 formal/run_formal.py "$@" --fair-runs --irq-hold --only '^liveness' \
          --depth-scale 0.6 --jobs 1 --timeout 3600 2>&1 | tail -n 2); echo "=== $* $(date '+%F %T')"; echo "$o"; }
echo "=== start $(date '+%F %T')"
run --config zicsr & run --config zicsr_m & run --config zicsr_mc & wait
run --config zicsr --live-window 13
run --config zicsr --debug & run --config zicsr_m --debug & run --config zicsr_mc --debug & wait
run --config zicsr --debug --live-window 13
echo "=== done $(date '+%F %T')"
