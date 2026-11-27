#!/usr/bin/env bash
# Project 8 non-regression of the SoC: the v2.2 system suites rerun on the v2.3 SoC with EN_DEBUG = 1 and the
# debugger idle (SOC_CORE=v2m_sdram_dbg), then compared run by run with the published v2.2 records
# (results/core_v2m_sdram/system) by rv_fft_soc/scripts/nonreg_compare.py.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../../rv_fft_soc" || exit 2
JOBS="${JOBS:-4}"
for s in soc_dma soc_kf soc_sdram soc_sdram_bench; do
  echo "=== $s $(date +%T)"
  SOC_CORE=v2m_sdram_dbg nice -n 19 taskset -c 0-11 python3 scripts/run_system.py --suite "$s" --jobs "$JOBS" | tail -2
done
python3 scripts/nonreg_compare.py results/core_v2m_sdram/system results/core_v2m_sdram_dbg/system \
    --json ../rv_debug/results/soc_nonreg_v23_vs_v22.json | tail -5
echo "=== done $(date +%T)"
