#!/bin/bash
# Rerun after the tb_core driver gained the step-halt check and +dbg_irqsync (mutation follow-up):
# the published lockstep campaign, the irq-synchronized campaign, then the full mutation campaign.
cd "$(dirname "$0")/.." || exit 1
for c in zicsr zicsr_m zicsr_mc; do
  taskset -c 0-11 nice -19 python3 -u tests/debug_lockstep.py --config $c --count 100 --jobs 2
  taskset -c 0-11 nice -19 python3 -u tests/debug_lockstep.py --config $c --count 100 --jobs 2 --irqsync --out debug_lockstep_irqsync
done
taskset -c 0-11 nice -19 python3 -u scripts/mutation.py --jobs 1
