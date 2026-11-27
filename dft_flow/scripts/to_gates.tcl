# to_gates.tcl (yosys -c) -- a Sky130 HD gate netlist -> simple gates + flip-flops (JSON) for netlist_to_bench.py.
# Each liberty cell is replaced by its function (read_liberty), so the fault list is that of this gate
# decomposition, not of the cells' pins (docs/spec.md, "Fault lists").
#   DFT_NETLIST=<netlist.v> DFT_TOP=<module> DFT_JSON=<out.json> [DFT_TIE="port=0 ..."] yosys -c to_gates.tcl
yosys read_liberty -ignore_miss_func -ignore_miss_dir $::env(SKY130_LIB)
yosys read_verilog $::env(DFT_NETLIST)
yosys hierarchy -top $::env(DFT_TOP)
yosys flatten
yosys proc
yosys techmap
# Every flip-flop is a scan cell: the tester loads it and reads what it captures through the chain, so none may be
# optimized away, even when nothing reads its Q in the tied model or its D is constant (findings T3). Hence keep
# on every flip-flop right after techmap, and no opt_dff (it removes constant-D flip-flops even when kept).
# read_liberty builds two identical flip-flops per cell (Q and Q_N); netlist_to_bench.py merges them.
yosys setattr -set keep 1 {t:$_*DFF*}
yosys opt_expr
yosys opt_merge
yosys opt_clean -purge
yosys abc -g AND,NAND,OR,NOR,XOR,XNOR
yosys opt_clean -purge
yosys stat
yosys write_json $::env(DFT_JSON)
