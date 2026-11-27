#!/usr/bin/env bash
# rerun of the chain sweep with the chain-length rule of run_pnr_scan.sh (findings T7): fifo and dbg at N = 1, 4, 8, 16, then their replays
cd "$(dirname "$0")/../../.." || exit 2
bash dft_flow/scripts/run_pnr_scan.sh fifo 1 4 8 16
NETLIST=dft_flow/runs/dbg/fix/netlist_tm.v bash dft_flow/scripts/run_pnr_scan.sh dbg 1 4 8 16
cd dft_flow
taskset -c 0-11 nice -n 19 python3 -u scripts/run_design.py fifo --steps 6,7,8
taskset -c 0-11 nice -n 19 python3 -u scripts/run_design.py dbg --steps 6,7,8
echo "=== done $(date '+%F %T')"
