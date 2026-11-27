#!/usr/bin/env bash
# Phase 6: kf_top out of context at 125 MHz (clk_cpu of the SoC), one build after another, 2 Vivado
# threads, low priority. Output: fpga/out/<point>/ (summary.txt, reports, vivado.log).
#   fpga/run_sweep.sh [w18_l4 w18_l1 w18_l2 w18_l8 w22_l4]
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
VIVADO="${VIVADO:-$HOME/Vivado/2026.1/Vivado/bin/vivado}"
declare -A GEN=([w18_l4]="W=18 LANES=4 DEPTH=256" [w18_l1]="W=18 LANES=1 DEPTH=1024" [w18_l2]="W=18 LANES=2 DEPTH=512"
                [w18_l8]="W=18 LANES=8 DEPTH=128" [w22_l4]="W=22 LANES=4 DEPTH=256")
points=("$@"); [ ${#points[@]} -gt 0 ] || points=(w18_l4 w18_l1 w18_l2 w18_l8 w22_l4)
fail=0
for p in "${points[@]}"; do
  out="fpga/out/$p"
  mkdir -p "$out"
  t0=$SECONDS
  nice -n 19 taskset -c 0-1 "$VIVADO" -mode batch -nojournal -nolog -source fpga/run_vivado.tcl \
      -tclargs "$out" 8.0 ${GEN[$p]} > "$out/vivado.log" 2>&1 || fail=$((fail + 1))
  echo "$p: $((SECONDS - t0)) s, $(tr '\n' ' ' < "$out/summary.txt" 2>/dev/null)"
done
[ $fail -eq 0 ]
