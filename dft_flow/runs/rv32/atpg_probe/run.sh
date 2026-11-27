#!/bin/bash
# Phase 1 probe: can Atalanta handle the largest design (rv32, pre-scan netlist = the capture model)?
cd "$(dirname "$0")" || exit 1
. "../../../../tools_env.sh"
T=../../../..
/usr/bin/time -v env DFT_NETLIST=$T/asic_flow/runs/rv32/synth/netlist.v DFT_TOP=rv32i_core DFT_JSON=gates.json \
  taskset -c 0-11 nice -n 19 yosys -q -c ../../../scripts/to_gates.tcl > to_gates.log 2> to_gates.time
/usr/bin/time -v python3 ../../../qual/netlist_to_bench.py gates.json rv32i_core rv32.bench > bench.log 2> bench.time
/usr/bin/time -v taskset -c 0-11 nice -n 19 $T/third_party/atalanta/bin/atalanta -s 7 -t rv32.pat rv32.bench 2> atalanta.time | grep -v "^iLastUndetectedFault" > atalanta.log
echo done
