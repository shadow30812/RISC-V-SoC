#!/usr/bin/env bash
# The large designs' place and route with every timing-driven placement iteration virtual (findings T12): for each
# design in logs/pnr_virtual_jobs.txt, the no-scan baseline and the N = 16 scan run with the same wrapper.
# Usage: pnr_virtual_queue.sh <worker name> [PID to wait for first]
cd "$(dirname "$0")/../../.." || exit 2
J=dft_flow/runs/logs/pnr_virtual_jobs.txt
[ -n "${2:-}" ] && while kill -0 "$2" 2>/dev/null; do sleep 30; done
while true; do
  d=$(flock "$J.lock" bash -c "head -n 1 '$J'; sed -i '1d' '$J'")
  [ -z "$d" ] && break
  echo "=== $1 $d start $(date '+%F %T')"
  BASELINE=1 OPENROAD="$PWD/dft_flow/scripts/openroad_gpl_virtual.sh" bash dft_flow/scripts/run_pnr_scan.sh "$d" 16
  echo "=== $1 $d done $(date '+%F %T')"
done
echo "=== $1 no more jobs $(date '+%F %T')"
