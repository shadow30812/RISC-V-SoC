#!/usr/bin/env bash
# run.sh -- the Sky130 ASIC flow for one or more designs, one after another.
#
#   asic_flow/run.sh [synth|pnr|all] design...      (designs: fifo fft rv32 kf dbg)
#   THREADS=12 CPUS=0-11 asic_flow/run.sh all fifo fft
#
# synth: Yosys -> Sky130 HD netlist (asic_flow/synth.tcl)
# pnr:   OpenROAD floorplan, power grid, placement, clock tree, routing,
#        parasitic extraction and signoff-style timing / power reports
#        (asic_flow/pnr.tcl)
# Each stage writes its log and wall time into asic_flow/runs/<design>/.
# Runs at nice 19 pinned to CPUS (default 0-11); THREADS is OpenROAD's
# thread count (default 12).
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
. ./tools_env.sh
OPENROAD="${OPENROAD:-$HOME/eda/install/OpenROAD/bin/openroad}"
CPUS="${CPUS:-0-11}"
export ASIC_THREADS="${THREADS:-12}"
stage="${1:-all}"; shift
fail=0
for d in "$@"; do
  mkdir -p "asic_flow/runs/$d/synth" "asic_flow/runs/$d/pnr"
  if [ "$stage" = synth ] || [ "$stage" = all ]; then
    t0=$SECONDS
    ASIC_DESIGN=$d taskset -c "$CPUS" nice -n 19 yosys -m slang -c asic_flow/synth.tcl \
        > "asic_flow/runs/$d/synth/yosys.log" 2>&1 || { fail=1; echo "$d: synth FAILED"; continue; }
    echo "synth_s $((SECONDS - t0))" > "asic_flow/runs/$d/synth/time.txt"
    echo "$d: synth $((SECONDS - t0)) s"
  fi
  if [ "$stage" = pnr ] || [ "$stage" = all ]; then
    t0=$SECONDS
    ASIC_DESIGN=$d taskset -c "$CPUS" nice -n 19 "$OPENROAD" -no_init -exit asic_flow/pnr.tcl \
        > "asic_flow/runs/$d/pnr/openroad.log" 2>&1 || { fail=1; echo "$d: pnr FAILED"; continue; }
    echo "pnr_s $((SECONDS - t0))" > "asic_flow/runs/$d/pnr/time.txt"
    echo "$d: pnr $((SECONDS - t0)) s"
  fi
done
exit $fail
