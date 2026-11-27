# run_sta.tcl -- OpenSTA timing of the Sky130 netlist produced by
# asic/yosys/synth_sky130.tcl (typical corner). Run from the repository root:
#
#   sta -no_init -exit asic/opensta/run_sta.tcl   (environment: SKY130_LIB,
#        AFIFO_OUT = netlist directory, AFIFO_WCLK_NS, AFIFO_RCLK_NS)
#
# Writes $AFIFO_OUT/sta.txt (worst paths per clock) and $AFIFO_OUT/sta_summary.txt
# (wns per clock, Fmax = 1 / (T - WNS), critical-path cell count).
set lib $::env(SKY130_LIB)
set out $::env(AFIFO_OUT)
set wclk_period [expr {[info exists ::env(AFIFO_WCLK_NS)] ? $::env(AFIFO_WCLK_NS) : 2.0}]
set rclk_period [expr {[info exists ::env(AFIFO_RCLK_NS)] ? $::env(AFIFO_RCLK_NS) : 2.0}]
read_liberty $lib
read_verilog $out/netlist.v
link_design async_fifo
source asic/opensta/constraints.sdc

set fh [open $out/sta_summary.txt w]
puts $fh "wclk_period_ns $wclk_period"
puts $fh "rclk_period_ns $rclk_period"
foreach clk {wclk rclk} per [list $wclk_period $rclk_period] {
  set paths [find_timing_paths -path_delay max -group_path_count 1000 -endpoint_path_count 1 -sort_by_slack -to [get_clocks $clk]]
  set p [lindex $paths 0]
  set slack [get_property $p slack]
  set sp [get_full_name [get_property $p startpoint]]
  set ep [get_full_name [get_property $p endpoint]]
  set npts [llength [get_property $p points]]
  puts $fh "${clk}_wns_ns $slack"
  puts $fh "${clk}_fmax_mhz [expr {1000.0 / ($per - $slack)}]"
  puts $fh "${clk}_startpoint $sp"
  puts $fh "${clk}_endpoint $ep"
  puts $fh "${clk}_path_points $npts"
}
close $fh
report_checks -path_delay max -group_path_count 2 -fields {fanout cap slew} -digits 3 > $out/sta.txt
report_checks -path_delay min -group_path_count 1 -digits 3 >> $out/sta.txt
