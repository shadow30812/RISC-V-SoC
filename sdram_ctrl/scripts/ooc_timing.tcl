# Out-of-context implementation of sdram_ctrl_top alone at 125 MHz on the SoC's Kintex-7 part
# (xc7k325tffg900-2): does the controller's own logic meet an 8 ns clock? Run by scripts/ooc_timing.py.
#   vivado -mode batch -source scripts/ooc_timing.tcl -tclargs <root> <out dir> <DQ_WIDTH>
set R   [lindex $argv 0]
set out [lindex $argv 1]
set dq  [lindex $argv 2]
set_param general.maxThreads 4
read_verilog -sv [list "$R/sdram_ctrl/rtl/sdram_pkg.sv"]
read_verilog -sv [list "$R/fft_amba/rtl/axi_lite_slave.sv"]
foreach f {addr_map sdram_timing init_seq refresh_ctrl sdram_phy sdram_backend sdram_front sdram_sched perf_counters sdram_csr sdram_ctrl_top} {
  read_verilog -sv [list "$R/sdram_ctrl/rtl/$f.sv"]
}
synth_design -top sdram_ctrl_top -part xc7k325tffg900-2 -mode out_of_context -flatten_hierarchy rebuilt -generic DQ_WIDTH=$dq
create_clock -name clk -period 8.000 [get_ports clk]
opt_design
place_design
phys_opt_design
route_design
report_timing_summary -max_paths 3 -file $out/timing.txt
report_timing -max_paths 5 -nworst 1 -file $out/paths.txt
report_utilization -hierarchical -hierarchical_depth 2 -file $out/util.txt
set p [get_timing_paths -setup -max_paths 1]
set h [get_timing_paths -hold -max_paths 1]
set fh [open $out/wns.txt w]
puts $fh "wns [get_property SLACK $p]"
puts $fh "whs [get_property SLACK $h]"
puts $fh "levels [get_property LOGIC_LEVELS $p]"
puts $fh "from [get_property STARTPOINT_PIN $p]"
puts $fh "to [get_property ENDPOINT_PIN $p]"
close $fh
