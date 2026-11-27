#!/bin/bash
# waits for rv32 steps 4,5 in atpg_nopi_fix.log, then runs rv32 steps 6,7,8 if they exited 0
cd "$(dirname "$0")/../.."
until grep -qE "rv32 steps 4,5: exit" runs/logs/atpg_nopi_fix.log; do sleep 30; done
if grep -qE "rv32 steps 4,5: exit 0" runs/logs/atpg_nopi_fix.log; then
  echo "$(date '+%F %T') starting rv32 steps 6,7,8"
  taskset -c 0-11 nice -n 19 python3 -u scripts/run_design.py rv32 --steps 6,7,8 --replay 200 --inject-count 50 --inject-jobs 8 --mission 5000 > runs/logs/rv32_step678.log 2>&1
  echo "$(date '+%F %T') rv32 steps 6,7,8: exit $?"
else
  echo "$(date '+%F %T') rv32 steps 4,5 failed; 6,7,8 not started"
fi
