#!/usr/bin/env bash
# rv32 scan (N = 16) and its no-scan baseline, both with every timing-driven placement iteration virtual
# (findings T12), started when the first of the two large-design lanes (PIDs $1, $2) has finished
cd "$(dirname "$0")/../../.." || exit 2
while kill -0 "$1" 2>/dev/null && kill -0 "$2" 2>/dev/null; do sleep 30; done
echo "=== start $(date '+%F %T')"
mkdir -p dft_flow/runs/rv32/crash_default_gpl
mv dft_flow/runs/rv32/pnr_scan_16 dft_flow/runs/rv32/crash_default_gpl/
BASELINE=1 OPENROAD="$PWD/dft_flow/scripts/openroad_gpl_virtual.sh" bash dft_flow/scripts/run_pnr_scan.sh rv32 16
echo "=== done $(date '+%F %T')"
