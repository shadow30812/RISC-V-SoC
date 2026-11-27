#!/bin/bash
# rv32 steps 6,7,8 (PID 259387): stop it once its step 6 replay is saved, because step 7 already runs in parallel
# (rv32_inject_parallel.log, PID 265042). Kills only children of 259387, never 265042.
cd "$(dirname "$0")/../.."
until python3 -c "import json,sys; sys.exit(0 if 'pnr_scan_16' in json.load(open('runs/rv32/results.json')).get('replay', {}) else 1)" 2>/dev/null; do
  ps -p 259387 >/dev/null || { echo "$(date '+%F %T') 259387 ended before replay was saved"; exit 1; }
  sleep 2
done
kids=$(ps -o pid= --ppid 259387)
kill 259387 $kids 2>/dev/null
for k in $kids; do kill $(ps -o pid= --ppid $k) 2>/dev/null; done
echo "$(date '+%F %T') replay saved; stopped 259387 and children: $kids"
