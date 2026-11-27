# run_vivado.tcl -- out-of-context implementation of kf_top on Kintex-7 xc7k325tffg900-2, the part of
# every project in the portfolio (run from kf_accel/):
#
#   vivado -mode batch -source fpga/run_vivado.tcl -tclargs <outdir> <period_ns> W=18 LANES=4 DEPTH=256
#
# Synthesis, placement with physical optimisation, routing; then utilisation (flat and per module),
# timing, the critical path and a vectorless power estimate. summary.txt holds the numbers that
# scripts/fpga_report.py collects. The engine has one clock; every port is unconstrained I/O of an
# out-of-context block, so only register-to-register paths are timed.
set outdir [lindex $argv 0]
set period [lindex $argv 1]
set generics [lrange $argv 2 end]
set part xc7k325tffg900-2
file mkdir $outdir
set_param general.maxThreads 2

foreach f {../fft_amba/rtl/axi_lite_slave.sv rtl/kf_arith.sv rtl/kf_core.sv rtl/kf_top.sv} { read_verilog -sv $f }
set gopt {}
foreach g $generics { lappend gopt -generic $g }
synth_design -top kf_top -part $part -mode out_of_context {*}$gopt
create_clock -name clk -period $period [get_ports clk]
report_utilization -file $outdir/utilization_synth.txt
opt_design
place_design
phys_opt_design
route_design

report_utilization -file $outdir/utilization.txt
report_utilization -hierarchical -hierarchical_depth 3 -file $outdir/utilization_hier.txt
report_ram_utilization -file $outdir/ram.txt
report_timing_summary -max_paths 5 -file $outdir/timing_summary.txt
report_timing -max_paths 3 -nworst 1 -file $outdir/critical_path.txt
report_timing -max_paths 40 -nworst 1 -unique_pins -file $outdir/paths40.txt
set_switching_activity -default_toggle_rate 12.5 -default_static_probability 0.5
report_power -file $outdir/power.txt

set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -hold]]
set u [report_utilization -return_string]
proc grab {u pat} { if {[regexp -line "^\\|\\s*$pat\\s*\\|\\s*(\[0-9.\]+)" $u -> v]} { return $v } else { return 0 } }
set fh [open $outdir/summary.txt w]
puts $fh "part $part"
puts $fh "period_ns $period"
puts $fh "generics $generics"
puts $fh "wns_ns $wns"
puts $fh "whs_ns $whs"
puts $fh "lut [grab $u {Slice LUTs\*?}]"
puts $fh "lutram [grab $u {LUT as Memory}]"
puts $fh "ff [grab $u {Slice Registers}]"
puts $fh "dsp [grab $u {DSPs}]"
puts $fh "ramb36 [grab $u {RAMB36/FIFO\*?}]"
puts $fh "ramb18 [grab $u {RAMB18}]"
puts $fh "vivado [version -short]"
close $fh
