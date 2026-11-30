#!/usr/bin/env bash
# Second follow-up (Phase 6): liveness_ch0 on zicsr_mc --debug timed out (3,600 s) at depth scale 0.6 in the
# main run; rerun it at the published zicsr_mc depth (scale 0.4). Waits for run_formal_followup.sh (PID $1).
n_cpu=$(nproc); [ "$n_cpu" -gt 12 ] && n_cpu=12; CPUS="${DBG_CPUS:-0-$((n_cpu - 1))}"   # at most 12 cores from 0; DBG_CPUS overrides
set -u
while kill -0 "$1" 2>/dev/null; do sleep 30; done
cd "$(dirname "${BASH_SOURCE[0]}")/../../RV32IMC_Zicsr" || exit 2
export RV32I_RESULTS="$(cd ../rv_debug && pwd)/results/rv32i_formal/followup"
echo "=== --config zicsr_mc --debug --only ^liveness --depth-scale 0.4 $(date '+%F %T')"
nice -n 19 taskset -c "$CPUS" python3 formal/run_formal.py --config zicsr_mc --debug --only '^liveness' --depth-scale 0.4 \
  --jobs 1 --timeout 3600 2>&1 | tail -n 3
echo "=== done $(date '+%F %T')"
