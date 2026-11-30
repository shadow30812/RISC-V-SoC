#!/usr/bin/env bash
# Phase H of Project 4: implement every v2.0 core configuration on Kintex-7
# (system.v top, 16 KB + 16 KB RAM, 150 MHz), one run after another at low
# CPU priority, for the per-extension cost table (scripts/fpga_compare.py).
#
#   fpga/phase_h.sh                  the five configurations, part -3
#   fpga/phase_h.sh zicsr_m_ic8_4 zicsr_mc_ic8_4   the recommended I-cache geometry
#   fpga/phase_h.sh zicsr_m zicsr_mc only these
#   PART=xc7k325tffg900-2 SUFFIX=_ffg fpga/phase_h.sh
#
# About 10-15 minutes per run with 2 Vivado threads. Output: fpga/out/v2.0_<config><SUFFIX>/impl.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
VIVADO="${VIVADO:-$HOME/Vivado/2026.1/Vivado/bin/vivado}"
PART="${PART:-xc7k325tfbv900-3}"
SUFFIX="${SUFFIX:-}"
# A quoted string generic must not be the last word of the list: Vivado's
# synth_design passes its arguments to helper processes, which then lose the
# closing quote ("unmatched open quote in list"); hence EN_M=0 after it.
declare -A GEN=(
  [rv32i]='RAM_ADDR_WIDTH=12'
  [rv32im]='RAM_ADDR_WIDTH=12 EN_M=1'
  [zicsr]='RAM_ADDR_WIDTH=12 TRAP_MODE=\"precise\" EN_M=0'
  [zicsr_m]='RAM_ADDR_WIDTH=12 TRAP_MODE=\"precise\" EN_M=1'
  [zicsr_mc]='RAM_ADDR_WIDTH=12 TRAP_MODE=\"precise\" EN_M=1 EN_C=1'
  # the I-cache study's recommended geometry (docs/icache_study.md): 1 KB, 4-word lines
  [zicsr_m_ic8_4]='RAM_ADDR_WIDTH=12 TRAP_MODE=\"precise\" EN_M=1 ICACHE_ADDR_BITS=8 ICACHE_LINE_WORDS=4'
  [zicsr_mc_ic8_4]='RAM_ADDR_WIDTH=12 TRAP_MODE=\"precise\" EN_M=1 EN_C=1 ICACHE_ADDR_BITS=8 ICACHE_LINE_WORDS=4'
)
cfgs=("$@"); [ ${#cfgs[@]} -gt 0 ] || cfgs=(rv32i rv32im zicsr zicsr_m zicsr_mc)
fail=0
for c in "${cfgs[@]}"; do
  out="fpga/out/v2.0_${c}${SUFFIX}"
  mkdir -p "$out"
  t0=$SECONDS
  nice -n 19 "$VIVADO" -mode batch -nojournal -nolog -source fpga/run_vivado.tcl \
      -tclargs "$out/impl" "$PART" 6.666 src "${GEN[$c]}" > "$out/vivado.log" 2>&1 || fail=$((fail + 1))
  echo "$c: $((SECONDS - t0)) s, $(grep -E '^(wns_ns|fmax_mhz|lut|ff) ' "$out/impl/summary.txt" 2>/dev/null | tr '\n' ' ')"
done
[ $fail -eq 0 ]
