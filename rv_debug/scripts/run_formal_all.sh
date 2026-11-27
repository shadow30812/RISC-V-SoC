#!/usr/bin/env bash
# riscv-formal for RV32I v2.2 (Project 8, Phase 4): the three precise configurations with EN_DEBUG = 0
# (non-regression of the published 173 checks at depth scale 0.6) and with EN_DEBUG = 1 and free debug
# inputs (RV32I/formal/wrapper.sv RV32I_FORMAL_DEBUG). Results in rv_debug/results/rv32i_formal/.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../../RV32I" || exit 2
export RV32I_RESULTS="$(cd ../rv_debug && pwd)/results/rv32i_formal"
mkdir -p "$RV32I_RESULTS"
JOBS="${JOBS:-3}"
for dbg in "" "--debug"; do
  for c in zicsr zicsr_m zicsr_mc; do
    echo "=== $c ${dbg:-nodebug} $(date '+%F %T')"
    nice -n 19 taskset -c 0-11 python3 formal/run_formal.py --config "$c" $dbg --jobs "$JOBS" --depth-scale 0.6 \
        --timeout 3600 2>&1 | tail -n 4
  done
done
echo "=== done $(date '+%F %T')"
