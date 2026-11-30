#!/usr/bin/env bash
# Fairness encoding check (rv_debug/docs/findings.md D14): liveness at the published suite depth (scale 0.6:
# triggered at cycle 6; at 0.4 the trigger falls inside reset and every variant is vacuous, kept in
# results/rv32i_formal/fairness_x0.4_vacuous/), with the
# assumptions as published (any wait / halt forbidden after the first cycles) and as a run-length bound (no run
# of more than 3 cycles in which a port, WFI or a halt stalls the core, --fair-runs), without and with the free
# debug inputs. The first --fair-runs encoding, one counter per kind of wait, was defeated by interleaving the
# kinds; its results are in results/rv32i_formal/fairness_perkind_defeated/.
# Usage: run_formal_fairness.sh [nodebug|debug|all]  (default all)
n_cpu=$(nproc); [ "$n_cpu" -gt 12 ] && n_cpu=12; CPUS="${DBG_CPUS:-0-$((n_cpu - 1))}"   # at most 12 cores from 0; DBG_CPUS overrides
set -u
mode="${1:-all}"
cd "$(dirname "${BASH_SOURCE[0]}")/../../RV32IMC_Zicsr" || exit 2
export RV32I_RESULTS="$(cd ../rv_debug && pwd)/results/rv32i_formal/fairness"
mkdir -p "$RV32I_RESULTS"
run() { echo "=== $* $(date '+%F %T')"; nice -n 19 taskset -c "$CPUS" python3 formal/run_formal.py "$@" --timeout 3600 2>&1 | tail -n 2; }
for c in "zicsr 0.6" "zicsr_m 0.6" "zicsr_mc 0.6"; do
  set -- $c
  case "$mode" in nodebug) dbgs="x";; debug) dbgs="--debug";; *) dbgs="x --debug";; esac
  for dbg in $dbgs; do
    [ "$dbg" = x ] && dbg=""
    run --config $1 $dbg --fair-runs --only '^liveness' --depth-scale $2 --jobs 1
    [ -n "$dbg" ] || run --config $1 --only '^liveness' --depth-scale $2 --jobs 1
  done
done
echo "=== done $(date '+%F %T')"
