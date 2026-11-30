#!/usr/bin/env bash
# Third follow-up (Phase 6): regenerate the zicsr_m --debug pc_fwd counterexample at depth scale 0.6 (its trace
# was overwritten by the follow-up's run in the same work directory) and keep a copy of the trace, so it can be
# checked against RV32IMC_Zicsr F9. Waits for run_formal_followup2.sh (PID $1).
n_cpu=$(nproc); [ "$n_cpu" -gt 12 ] && n_cpu=12; CPUS="${DBG_CPUS:-0-$((n_cpu - 1))}"   # at most 12 cores from 0; DBG_CPUS overrides
set -u
while kill -0 "$1" 2>/dev/null; do sleep 30; done
cd "$(dirname "${BASH_SOURCE[0]}")/../../RV32IMC_Zicsr" || exit 2
export RV32I_RESULTS="$(cd ../rv_debug && pwd)/results/rv32i_formal/followup"
echo "=== --config zicsr_m --debug --only ^pc_fwd --depth-scale 0.6 $(date '+%F %T')"
nice -n 19 taskset -c "$CPUS" python3 formal/run_formal.py --config zicsr_m --debug --only '^pc_fwd' --depth-scale 0.6 \
  --jobs 1 --timeout 7200 2>&1 | tail -n 3
D=../rv_debug/results/rv32i_formal/pc_fwd_replay/zicsr_m_dbg_x0.6
mkdir -p "$D"
cp formal/work/zicsr_m_dbg/cores/rv32i/checks/pc_fwd_ch0/logfile.txt "$D/" 2>/dev/null
cp formal/work/zicsr_m_dbg/cores/rv32i/checks/pc_fwd_ch0/engine_0/trace*.vcd "$D/" 2>/dev/null
echo "=== done $(date '+%F %T')"
