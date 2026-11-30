#!/usr/bin/env bash
# Follow-up formal runs (Phase 6), after scripts/run_formal_all.sh:
#  1. pc_fwd at the published v2.1 depths (zicsr 0.4 -> depth 12, zicsr_m 0.45 -> 14, zicsr_mc 0.4 -> 12),
#     without and with --debug: the bounded proof v2.1 claims, repeated on v2.2.
#  2. the two zicsr --debug branch checks whose solver was killed by a stray SIGTERM in the main run
#     (insn_beq_ch0, insn_bgeu_ch0: ERROR after 12-18 s, "CAUGHT SIGNAL 15"), rerun alone.
# Each run writes formal_<config>[_dbg]_x<scale>_only.json next to the main results.
n_cpu=$(nproc); [ "$n_cpu" -gt 12 ] && n_cpu=12; CPUS="${DBG_CPUS:-0-$((n_cpu - 1))}"   # at most 12 cores from 0; DBG_CPUS overrides
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../../RV32IMC_Zicsr" || exit 2
export RV32I_RESULTS="$(cd ../rv_debug && pwd)/results/rv32i_formal/followup"
mkdir -p "$RV32I_RESULTS"
run() { echo "=== $* $(date '+%F %T')"; nice -n 19 taskset -c "$CPUS" python3 formal/run_formal.py "$@" --timeout 3600 2>&1 | tail -n 3; }
for dbg in "" "--debug"; do
  run --config zicsr    $dbg --only '^pc_fwd' --depth-scale 0.4  --jobs 1
  run --config zicsr_m  $dbg --only '^pc_fwd' --depth-scale 0.45 --jobs 1
  run --config zicsr_mc $dbg --only '^pc_fwd' --depth-scale 0.4  --jobs 1
done
run --config zicsr --debug --only '^insn_(beq|bgeu)_' --depth-scale 0.6 --jobs 2
echo "=== done $(date '+%F %T')"
