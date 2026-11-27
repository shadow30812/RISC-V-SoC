#!/usr/bin/env bash
# Project 5 non-regression: the v1.0 SoC (SOC_CORE=v1, EN_DMA = 0) must give the published
# results unchanged, then the full unit regression (all benches, with the Project 5 ones).
set -u
cd "$(dirname "$0")/.."
JOBS="${JOBS:-2}"
for s in cpu_bus soc soc_sizes soc_reset soc_neg faults; do
  echo "=== v1 $s $(date +%T)"
  SOC_CORE=v1 nice -n 19 python3 scripts/run_system.py --suite "$s" --jobs "$JOBS" | tail -1
done
echo "=== unit $(date +%T)"
nice -n 19 python3 scripts/run_unit.py --jobs "$JOBS" | tail -1
echo "=== done $(date +%T)"
