#!/usr/bin/env bash
# Place and route with scan (Project 9 Phase 4): asic_flow/pnr.tcl with the DFT hooks.
#   dft_flow/scripts/run_pnr_scan.sh <design> <chains...>      e.g.  fifo 1 4 8 16
#   N = chains on the largest clock-edge domain (smaller domains get as many as keep every chain <= its length)
#   NETLIST=<netlist.v> overrides the input (dbg: the test-mode-fixed netlist)
#   BASELINE=1 also reruns the design without scan into runs/<design>/pnr_noscan_check (asic_flow unchanged)
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 2
. ./tools_env.sh
OPENROAD="${OPENROAD:-$OPENROAD_BIN}"   # tools_env.sh sets OPENROAD_BIN; OPENROAD= picks a wrapper (findings T12)
# at most 12 cores, numbered from 0 (the development laptop kept its last 4 free)
n_cpu=$(nproc); [ "$n_cpu" -gt 12 ] && n_cpu=12; CPUS="0-$((n_cpu - 1))"
d="$1"; shift
if [ "${BASELINE:-0}" = 1 ]; then
  o="dft_flow/runs/$d/pnr_noscan_check"; mkdir -p "$o"; t0=$SECONDS
  ASIC_DESIGN=$d ASIC_OUT=$o taskset -c "$CPUS" nice -n 19 "$OPENROAD" -no_init -exit asic_flow/pnr.tcl > "$o/openroad.log" 2>&1
  echo "$d baseline: $((SECONDS - t0)) s, exit $?"
fi
# N chains on the largest clock-edge domain: the longest chain allowed is ceil(its flip-flops / N) (findings T7)
big=$(python3 -c "import json; print(max(json.load(open('dft_flow/runs/$d/fix/drc_synth.json'))['clock_edges'].values()))") || exit 2
for n in "$@"; do
  o="dft_flow/runs/$d/pnr_scan_$n"; mkdir -p "$o"; t0=$SECONDS
  maxlen=$(( (big + n - 1) / n ))
  echo "maxlen $maxlen (largest domain $big flip-flops, N = $n)" > "$o/dft_config.txt"
  env ASIC_DESIGN=$d ASIC_OUT=$o ASIC_DFT=1 ASIC_DFT_CHAINS=$n ASIC_DFT_MAXLEN=$maxlen ${NETLIST:+ASIC_NETLIST=$NETLIST} \
    taskset -c "$CPUS" nice -n 19 "$OPENROAD" -no_init -exit asic_flow/pnr.tcl > "$o/openroad.log" 2>&1
  rc=$?
  echo "pnr_s $((SECONDS - t0))" > "$o/time.txt"
  echo "$d scan $n chains: $((SECONDS - t0)) s, exit $rc"
done
