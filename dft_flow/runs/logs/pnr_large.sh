#!/usr/bin/env bash
# Phase 4 on the large designs: scan with N = 16 and the no-scan baseline, same script (findings T8), two lanes in
# parallel, after the fifo / dbg sweep (PID $1) has finished
cd "$(dirname "$0")/../../.." || exit 2
while kill -0 "$1" 2>/dev/null; do sleep 30; done
echo "=== start $(date '+%F %T')"
( bash dft_flow/scripts/run_pnr_scan.sh rv32 16; BASELINE=1 bash dft_flow/scripts/run_pnr_scan.sh fft 16 ) &
( BASELINE=1 bash dft_flow/scripts/run_pnr_scan.sh kf 16; BASELINE=1 bash dft_flow/scripts/run_pnr_scan.sh rv32 ) &
wait
echo "=== done $(date '+%F %T')"
