# to_gates.tcl (yosys -c) -- tool qualification: Sky130 gate netlist -> simple gates + flip-flops (JSON),
# the input of netlist_to_bench.py
yosys read_liberty -ignore_miss_func -ignore_miss_dir $::env(SKY130_LIB)
yosys read_verilog ../../asic_flow/runs/fifo/synth/netlist.v
yosys hierarchy -top async_fifo
yosys flatten
yosys proc
yosys techmap
yosys opt -purge
yosys abc -g AND,NAND,OR,NOR,XOR,XNOR
yosys opt_clean -purge
yosys stat
yosys write_json $::env(QUAL_OUT)/fifo_gates.json
