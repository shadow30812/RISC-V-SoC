#!/bin/bash
# Rerun after the tb_core driver gained the step-halt check and +dbg_irqsync (mutation follow-up):
# the published lockstep campaign, the irq-synchronized campaign, then the full mutation campaign.
n_cpu=$(nproc); [ "$n_cpu" -gt 12 ] && n_cpu=12; CPUS="${DBG_CPUS:-0-$((n_cpu - 1))}"   # at most 12 cores from 0; DBG_CPUS overrides
cd "$(dirname "$0")/.." || exit 1
for c in zicsr zicsr_m zicsr_mc; do
  taskset -c "$CPUS" nice -19 python3 -u tests/debug_lockstep.py --config $c --count 100 --jobs 2
  taskset -c "$CPUS" nice -19 python3 -u tests/debug_lockstep.py --config $c --count 100 --jobs 2 --irqsync --out debug_lockstep_irqsync
done
taskset -c "$CPUS" nice -19 python3 -u scripts/mutation.py --jobs 1
