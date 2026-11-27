#!/usr/bin/env bash
# Project 5 system matrix on the DMA SoC (SOC_CORE=v2m_dma), then the coherency builds.
#   JOBS=2 scripts/run_dma_matrix.sh [suite ...]
# Each suite writes results/core_<core>/system_<suite>_summary.json (scripts/run_system.py).
set -u
cd "$(dirname "$0")/.."
JOBS="${JOBS:-2}"
suites=("$@")
[ ${#suites[@]} -gt 0 ] || suites=(soc_dma_pair soc_dma_coh soc_dma_stream soc_dma soc_dma_sizes)
for s in "${suites[@]}"; do
  echo "=== v2m_dma $s $(date +%T)"
  SOC_CORE=v2m_dma nice -n 19 python3 scripts/run_system.py --suite "$s" --jobs "$JOBS" | tail -1
done
for c in v2m_dma_sw v2m_dma_nocoh; do
  echo "=== $c soc_dma_coh $(date +%T)"
  SOC_CORE=$c nice -n 19 python3 scripts/run_system.py --suite soc_dma_coh --jobs "$JOBS" | tail -1
done
echo "=== done $(date +%T)"
