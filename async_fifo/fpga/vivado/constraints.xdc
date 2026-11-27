# constraints.xdc -- timing constraints for async_fifo / axis_async_fifo
# (Kintex-7, out-of-context). Sourced by run_vivado.tcl, which sets:
#   wclk_port, rclk_port   clock port names (wclk/rclk or wr_clk/rd_clk)
#   wclk_period, rclk_period   target periods in ns
#   cdc_style              "maxdelay" (default) or "groups" (comparison only)
#
# CDC rules
#   The two clocks are asynchronous. The only register-to-register paths
#   between them are the Gray pointers: source pointer register -> first flop
#   of the destination cdc_sync. Those paths must not be cut by a blanket
#   false path: if the bits of a Gray bus arrive more than one SOURCE period
#   apart, two successive one-bit changes can be seen out of order and the
#   destination can sample a code two steps away (measured by the control
#   variant in run_cdc_faults.py). They are bounded by
#     set_max_delay -datapath_only <min(Tw, Tr)>   (route delay, clock skew excluded)
#     set_bus_skew                 <min(Tw, Tr)>   (skew between the bits)
#   This is the same constraint set Xilinx's own xpm_cdc_gray applies.
#
#   Why not set_clock_groups -asynchronous as well: in Vivado a clock-group
#   exception takes precedence over set_max_delay, so adding clock groups
#   silently removes the max-delay bound on the pointer paths (set_bus_skew
#   still applies). cdc_style "groups" builds exactly that combination so
#   run_vivado.tcl can show the difference with report_exceptions; the
#   committed results use "maxdelay". See docs/cdc_analysis.md §7.
#
#   The memory needs no constraint: it is written in wclk and read through the
#   combinational port by rclk-domain logic outside this module (out-of-context
#   the read data goes to an unconstrained output port).

if {![info exists wclk_port]}   { set wclk_port wclk }
if {![info exists rclk_port]}   { set rclk_port rclk }
if {![info exists wclk_period]} { set wclk_period 2.000 }
if {![info exists rclk_period]} { set rclk_period 2.000 }
if {![info exists cdc_style]}   { set cdc_style maxdelay }

create_clock -name wclk -period $wclk_period [get_ports $wclk_port]
create_clock -name rclk -period $rclk_period [get_ports $rclk_port]

set cdc_bound [expr {min($wclk_period, $rclk_period)}]

# First synchronizer stages (the capture side of every pointer crossing), and
# the launch flops found from them. The constraints are anchored on the
# capture flops and the launch cells are DERIVED (all_fanin of their D pins),
# not named: synthesis merges the Gray MSB register into the binary MSB
# register (G[N] = B[N], equivalent flops), so a -from list of
# *wptr_gray_reg* cells silently misses one bit of the bus (found on the first
# runs; docs/bug_postmortem.md, B3).
set w2r_ff0 [get_cells -quiet -hier -filter {NAME =~ *u_sync_w2r/sync_pipeline_reg[0]*}]
set r2w_ff0 [get_cells -quiet -hier -filter {NAME =~ *u_sync_r2w/sync_pipeline_reg[0]*}]
set w_src {}
set r_src {}
# (no synchronizer cells: a design that carries its own CDC constraints, such
# as the xpm_fifo_async comparison wrapper -- clocks only)
if {[llength $w2r_ff0] > 0 && [llength $r2w_ff0] > 0} {
  set w_src [get_cells -of_objects [all_fanin -flat -startpoints_only \
              [get_pins -of_objects $w2r_ff0 -filter {REF_PIN_NAME == D}]]]
  set r_src [get_cells -of_objects [all_fanin -flat -startpoints_only \
              [get_pins -of_objects $r2w_ff0 -filter {REF_PIN_NAME == D}]]]

  if {$cdc_style eq "groups"} {
    set_clock_groups -asynchronous -group [get_clocks wclk] -group [get_clocks rclk]
  }

  set_max_delay -datapath_only -from $w_src -to $w2r_ff0 $cdc_bound
  set_max_delay -datapath_only -from $r_src -to $r2w_ff0 $cdc_bound
  set_bus_skew -from $w_src -to $w2r_ff0 $cdc_bound
  set_bus_skew -from $r_src -to $r2w_ff0 $cdc_bound
}
