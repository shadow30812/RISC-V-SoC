#!/usr/bin/env bash
# run.sh -- the Sky130 ASIC flow for one or more designs, one after another.
#
#   asic_flow/run.sh [synth|pnr|all] design...      (designs: fifo fft rv32 kf dbg)
#   THREADS=4 CPUS=0-3 asic_flow/run.sh all fifo fft
#
# synth: Yosys -> Sky130 HD netlist (asic_flow/synth.tcl)
# pnr:   OpenROAD floorplan, power grid, placement, clock tree, routing,
#        parasitic extraction and signoff-style timing / power reports
#        (asic_flow/pnr.tcl)
# Each stage writes its log and wall time into asic_flow/runs/<design>/.
# Runs at nice 19 pinned to CPUS (default: cores 0 to min(cores, 12) - 1; the
# development laptop kept its last 4 free); THREADS is OpenROAD's thread count
# (default: as many as CPUS has). OPENROAD names the binary (default: OPENROAD_BIN
# from tools_env.sh).
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
. ./tools_env.sh
OPENROAD="${OPENROAD:-$OPENROAD_BIN}"
n_cpu=$(nproc); [ "$n_cpu" -gt 12 ] && n_cpu=12
CPUS="${CPUS:-0-$((n_cpu - 1))}"
export ASIC_THREADS="${THREADS:-$n_cpu}"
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
