#!/usr/bin/env bash
# Compile + elaborate one xsim snapshot: build_xsim.sh <outdir> <top> <files...>
# (helper used while bringing benches up; scripts/run_uvm.py is the regression driver)
set -u
out="$1"; top="$2"; shift 2
V=${VIVADO_BIN:-~/Vivado/2026.1/Vivado/bin}
D="$(cd "$(dirname "$0")/.." && pwd)/dv"
mkdir -p "$out" && cd "$out" || exit 2
sv=(); v=()
for f in "$@"; do case "$f" in *.v) v+=("$f");; *) sv+=("$f");; esac; done
if [ ${#v[@]} -gt 0 ]; then nice -n 19 "$V/xvlog" "${v[@]}" > v.out 2>&1 || { grep ERROR v.out | head; exit 1; }; fi
nice -n 19 "$V/xvlog" -sv -L uvm -i "$D/common" -i "$D/agents/axi4_agent" -i "$D/agents/axil_agent" \
  -i "$D/agents/sdram_agent" -i "$D/ral" -i "$D/env" "${sv[@]}" > sv.out 2>&1 || { grep ERROR sv.out | head -30; exit 1; }
nice -n 19 "$V/xelab" -L uvm -timescale 1ns/1ps -debug typical "$top" -s "$top" > elab.out 2>&1 || { grep -E "ERROR" elab.out | head -30; exit 1; }
echo "built $top in $out"
