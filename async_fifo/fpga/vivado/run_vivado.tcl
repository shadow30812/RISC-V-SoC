# run_vivado.tcl -- Vivado non-project out-of-context synthesis and
# implementation of async_fifo (or axis_async_fifo) on Kintex-7
# xc7k325tffg900-2, the part used for every result in the portfolio.
#
# Run from the repository root:
#   vivado -mode batch -nojournal -nolog -source fpga/vivado/run_vivado.tcl \
#     -tclargs <outdir> <top> <wclk_ns> <rclk_ns> <cdc_style> [GENERIC=VAL ...]
#
# Reports written to <outdir>:
#   utilization.txt, utilization_hier.txt, timing_summary.txt,
#   critical_path_wclk.txt, critical_path_rclk.txt, cdc.txt, cdc_details.txt,
#   clock_interaction.txt, exceptions.txt, bus_skew.txt, power.txt, summary.txt
# summary.txt holds the machine-readable numbers (WNS per clock, Fmax
# estimate = 1 / (T - WNS), cell counts) that run_parameter_sweep.py parses.
set outdir    [lindex $argv 0]
set top       [lindex $argv 1]
set wclk_period [lindex $argv 2]
set rclk_period [lindex $argv 3]
set cdc_style [lindex $argv 4]
set generics  [lrange $argv 5 end]
set part xc7k325tffg900-2
file mkdir $outdir

set fp [open sim/files_rtl.f r]; set files [split [string trim [read $fp]] "\n"]; close $fp
foreach f $files { read_verilog -sv [string map {"../" ""} $f] }
if {$top eq "xpm_fifo_wrap"} { read_verilog -sv fpga/vivado/xpm_fifo_wrap.sv }

set gopt {}
foreach g $generics { lappend gopt -generic $g }
synth_design -top $top -part $part -mode out_of_context -flatten_hierarchy rebuilt {*}$gopt

if {$top eq "axis_async_fifo"} {
  set wclk_port wr_clk
  set rclk_port rd_clk
} else {
  set wclk_port wclk
  set rclk_port rclk
}
source fpga/vivado/constraints.xdc
# Record what the CDC constraints actually cover (B3: a launch flop can be
# renamed or merged by synthesis)
set fhc [open $outdir/cdc_constraint_cells.txt w]
puts $fhc "w2r_capture [llength $w2r_ff0] [lsort $w2r_ff0]"
puts $fhc "w2r_launch [llength $w_src] [lsort $w_src]"
puts $fhc "r2w_capture [llength $r2w_ff0] [lsort $r2w_ff0]"
puts $fhc "r2w_launch [llength $r_src] [lsort $r_src]"
close $fhc

opt_design
place_design
phys_opt_design
route_design

report_utilization -file $outdir/utilization.txt
report_utilization -hierarchical -hierarchical_depth 4 -file $outdir/utilization_hier.txt
report_timing_summary -max_paths 5 -file $outdir/timing_summary.txt
report_timing -group wclk -max_paths 1 -nworst 1 -file $outdir/critical_path_wclk.txt
report_timing -group rclk -max_paths 1 -nworst 1 -file $outdir/critical_path_rclk.txt
report_cdc -file $outdir/cdc.txt
report_cdc -details -file $outdir/cdc_details.txt
report_clock_interaction -file $outdir/clock_interaction.txt
report_exceptions -file $outdir/exceptions.txt
report_exceptions -ignored -file $outdir/exceptions_ignored.txt
report_bus_skew -file $outdir/bus_skew.txt
set_switching_activity -default_toggle_rate 12.5 -default_static_probability 0.5
report_power -file $outdir/power.txt

proc path_info {grp} {
  set p [get_timing_paths -group $grp -max_paths 1 -setup]
  if {[llength $p] == 0} { return [list NA NA NA NA] }
  return [list [get_property SLACK $p] [get_property STARTPOINT_PIN $p] \
               [get_property ENDPOINT_PIN $p] [get_property LOGIC_LEVELS $p]]
}

set fh [open $outdir/summary.txt w]
puts $fh "part $part"
puts $fh "top $top"
puts $fh "generics $generics"
puts $fh "cdc_style $cdc_style"
puts $fh "wclk_period_ns $wclk_period"
puts $fh "rclk_period_ns $rclk_period"
foreach grp {wclk rclk} per [list $wclk_period $rclk_period] {
  lassign [path_info $grp] slack sp ep lvl
  puts $fh "${grp}_wns_ns $slack"
  if {$slack ne "NA"} { puts $fh "${grp}_fmax_mhz [expr {1000.0 / ($per - $slack)}]" }
  puts $fh "${grp}_startpoint $sp"
  puts $fh "${grp}_endpoint $ep"
  puts $fh "${grp}_logic_levels $lvl"
}
puts $fh "lut [llength [get_cells -hier -filter {PRIMITIVE_GROUP == LUT}]]"
puts $fh "ff [llength [get_cells -hier -filter {PRIMITIVE_GROUP == FLOP_LATCH}]]"
# Flops added by synthesis fanout replication (named *_rep, *_rep__N); not in
# the RTL, so resource_model.py reports them separately
puts $fh "ff_replicated [llength [get_cells -quiet -hier -filter {PRIMITIVE_GROUP == FLOP_LATCH && NAME =~ *_rep*}]]"
puts $fh "lutram [llength [get_cells -hier -filter {PRIMITIVE_GROUP == DMEM}]]"
puts $fh "bram [llength [get_cells -hier -filter {PRIMITIVE_GROUP == BLOCKRAM}]]"
puts $fh "dsp [llength [get_cells -hier -filter {PRIMITIVE_GROUP == ARITHMETIC}]]"
# Synchronizer stage-to-stage paths (resolution-time budget for mtbf_calc.py):
# overhead = period - slack = clock-to-out + route + setup of each hop
foreach sync {u_sync_w2r u_sync_r2w} {
  for {set k 0} {$k < 4} {incr k} {
    set from [get_cells -quiet -hier -filter "NAME =~ *${sync}/sync_pipeline_reg\[$k\]*"]
    set to   [get_cells -quiet -hier -filter "NAME =~ *${sync}/sync_pipeline_reg\[[expr {$k + 1}]\]*"]
    if {[llength $from] == 0 || [llength $to] == 0} { break }
    set p [get_timing_paths -from $from -to $to -max_paths 1 -setup]
    puts $fh "${sync}_hop${k}_slack_ns [get_property SLACK $p]"
    puts $fh "${sync}_hop${k}_datapath_ns [get_property DATAPATH_DELAY $p]"
  }
}
puts $fh "vivado [version -short]"
close $fh
