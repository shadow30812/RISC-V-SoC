#!/usr/bin/env bash
# The full riscv-formal suite for the three precise configurations, one after
# another, 2 parallel checks at low priority (each check is one solver process).
#   formal/run_all.sh [configs...]      default: zicsr_mc zicsr zicsr_m
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
JOBS="${JOBS:-2}"
# DEPTH_SCALE: 1.0 = the depths in run_formal.py (insn 20); 0.6 = insn 12 (results in formal_<config>_x0.6.json)
DEPTH_SCALE="${DEPTH_SCALE:-1.0}"
TIMEOUT="${TIMEOUT:-3600}"
cfgs=("$@"); [ ${#cfgs[@]} -gt 0 ] || cfgs=(zicsr_mc zicsr zicsr_m)
for c in "${cfgs[@]}"; do
  echo "=== $c $(date '+%F %T')"
  nice -n 19 python3 formal/run_formal.py --config "$c" --jobs "$JOBS" --depth-scale "$DEPTH_SCALE" --timeout "$TIMEOUT" 2>&1 | tail -n 15
done
echo "=== done $(date '+%F %T')"
