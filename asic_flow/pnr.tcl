# pnr.tcl -- OpenROAD place and route of one synthesized design on Sky130 HD,
# the second step of the ASIC flow. Run from the workspace root (run.sh does this):
#
#   ASIC_DESIGN=fft openroad -no_init -exit asic_flow/pnr.tcl
#
# Input: asic_flow/runs/<design>/synth/netlist.v (asic_flow/synth.tcl).
# Steps follow OpenROAD's own Sky130 HD regression flow (OpenROAD/test/flow.tcl):
# floorplan, tap cells, power grid, global placement, pin placement, electrical
# repair, detailed placement, clock tree synthesis, setup / hold repair, global
# routing, antenna repair, detailed routing, fillers, parasitic extraction
# (OpenRCX), then timing and power on the extracted parasitics.
#
# Project 9 (dft_flow) hooks, all off unless set: ASIC_NETLIST replaces the input netlist; ASIC_DFT=1 adds
# scan (scan_replace after linking, execute_dft_plan after the first global placement, so the chains follow
# the placement and the new scan ports are placed with the others), with ASIC_DFT_CHAINS chains per clock
# edge (default 1). Without them the flow is unchanged.
#
# Outputs in asic_flow/runs/<design>/pnr/:
#   summary.txt     machine-readable key / value lines (area, utilization,
#                   slack, Fmax, power, DRC count, wall time of every step)
#   timing.txt, power.txt, clock_skew.txt  the full reports (report.tcl)
#   routed.odb, final.def, final.v, final.spef, route_drc.rpt, route_stats.txt, times.txt
#
# The kit files are read in place from ~/eda (read-only): the liberty is the
# one Yosys mapped to (SKY130_LIB), the LEF, tracks, power-grid, RC and
# extraction-rule files are those of OpenROAD's sky130hd regression.
set design $::env(ASIC_DESIGN)
set slang_opts {}
set macro_modules {}
set io_groups {}
source asic_flow/designs/$design.tcl
set kit     $::env(HOME)/eda/OpenROAD/test/sky130hd
set out     [expr {[info exists ::env(ASIC_OUT)] ? $::env(ASIC_OUT) : "asic_flow/runs/$design/pnr"}]
file mkdir $out
set threads [expr {[info exists ::env(ASIC_THREADS)] ? $::env(ASIC_THREADS) : 12}]

set t_start [clock milliseconds]
set t_last  $t_start
set steps {}
proc step_done {name} {
  global t_last steps
  set now [clock milliseconds]
  lappend steps [list $name [expr {($now - $t_last) / 1000.0}]]
  puts "STEP $name [expr {($now - $t_last) / 1000.0}] s"
  set t_last $now
}

# ------------------------------------------------------------------ read
read_lef $kit/sky130hd.tlef
read_lef $kit/sky130hd_std_cell.lef
read_liberty $::env(SKY130_LIB)
set netlist [expr {[info exists ::env(ASIC_NETLIST)] ? $::env(ASIC_NETLIST) : "asic_flow/runs/$design/synth/netlist.v"}]
set dft [expr {[info exists ::env(ASIC_DFT)] && $::env(ASIC_DFT)}]
read_verilog $netlist
link_design $top
set_thread_count $threads
if {$dft} {
  set dft_chains [expr {[info exists ::env(ASIC_DFT_CHAINS)] ? $::env(ASIC_DFT_CHAINS) : 1}]
  # ASIC_DFT_MAXLEN: the longest chain allowed. Without it OpenROAD uses 200 and -max_chains only caps the count that
  # gives (dft_flow findings T7). dft_flow/scripts/run_pnr_scan.sh passes ceil(largest clock domain / N), so that
  # domain gets N chains and smaller ones only as many as they need (-max_length 1 instead leaves an empty chain
  # when a small domain does not divide evenly, and this OpenROAD build crashes stitching it: findings T7)
  if {[info exists ::env(ASIC_DFT_MAXLEN)]} {
    set_dft_config -max_chains $dft_chains -max_length $::env(ASIC_DFT_MAXLEN) -clock_mixing no_mix
  } else {
    set_dft_config -max_chains $dft_chains -clock_mixing no_mix
  }
  report_dft_config
  scan_replace
}

# ------------------------------------------------------------------ constraints
# Every clock at its target period. Inputs and outputs get 20 % of the clock
# period as the outside world's share (an assumption, the same for every
# design); that includes the ports to the SRAM macros cut out by synth.tcl.
# The clock leaving the block towards a cut-out macro (*__clk) is not data.
foreach c $clocks {
  lassign $c name port period
  create_clock -name $name -period $period [get_ports $port]
}
if {[llength $clocks] > 1} {
  set_clock_groups -asynchronous {*}[concat {*}[lmap c $clocks {list -group [lindex $c 0]}]]
}
set clk_ports [lmap c $clocks {lindex $c 1}]
if {[llength $io_groups] == 0} {
  set io_groups [list [list [lindex $clocks 0 0] *]]
}
foreach g $io_groups {
  lassign $g clk pats
  set per [lindex [lsearch -index 0 -inline $clocks $clk] 2]
  set d [expr {0.2 * $per}]
  foreach p $pats {
    foreach port [get_ports -quiet $p] {
      set pn [get_full_name $port]
      if {[lsearch -exact $clk_ports $pn] >= 0 || [string match *__clk $pn]} continue
      if {[get_property $port direction] eq "input"} {
        set_input_delay $d -clock $clk $port
      } else {
        set_output_delay $d -clock $clk $port
      }
    }
  }
}
set_load 0.01 [all_outputs]
# data inputs come from a modest gate; the clock comes from a pad / PLL, so it gets no driving cell
set data_ins {}
foreach port [all_inputs] { if {[lsearch -exact $clk_ports [get_full_name $port]] < 0} { lappend data_ins $port } }
set_driving_cell -lib_cell sky130_fd_sc_hd__buf_2 -pin X $data_ins
write_sdc $out/constraints.sdc
source $kit/sky130hd.rc
set_wire_rc -signal -layer met2
set_wire_rc -clock -layer met5
set_dont_use {sky130_fd_sc_hd__probe_p_* sky130_fd_sc_hd__probec_p_* *lpflow*}
step_done read

# ------------------------------------------------------------------ floorplan
initialize_floorplan -site unithd -utilization $core_util -aspect_ratio 1 -core_space 10
source $kit/sky130hd.tracks
remove_buffers
tapcell -distance 14 -tapcell_master sky130_fd_sc_hd__tapvpwrvgnd_1
source $kit/sky130hd.pdn.tcl
pdngen
step_done floorplan

# ------------------------------------------------------------------ placement
foreach l {met1 met2 met3 met4 met5} { set_global_routing_layer_adjustment $l 0.3 }
set_routing_layers -signal met1-met5 -clock met3-met5
set density [expr {min(0.9, $core_util / 100.0 + 0.15)}]
global_placement -density $density -pad_left 2 -pad_right 2 -skip_io
if {$dft} {
  # stitch the chains on the placed scan cells (the new ports get their constraints after the timing-driven
  # placement below: set before it, this OpenROAD build crashes in that placement, dft_flow findings)
  report_dft_plan -verbose
  execute_dft_plan
}
place_pins -hor_layers met3 -ver_layers met2 -min_distance 2 -min_distance_in_tracks
global_placement -routability_driven -timing_driven -density $density -pad_left 2 -pad_right 2
if {$dft} {
  # the new ports (scan_enable_0, scan_in_*, scan_out_*) and the test_mode port of a fixed netlist get the same
  # 20 % I/O budget as every port, against every clock
  foreach port [get_ports -quiet {scan_* test_mode}] {
    foreach c $clocks {
      lassign $c name cport period
      if {[get_property $port direction] eq "input"} {
        set_input_delay [expr {0.2 * $period}] -clock $name -add_delay $port
      } else {
        set_output_delay [expr {0.2 * $period}] -clock $name -add_delay $port
      }
    }
    if {[get_property $port direction] eq "input"} {
      set_driving_cell -lib_cell sky130_fd_sc_hd__buf_2 -pin X $port
    } else {
      set_load 0.01 $port
    }
  }
  write_sdc $out/constraints_dft.sdc
}
step_done global_place
estimate_parasitics -placement
repair_design -slew_margin 20 -cap_margin 20
repair_tie_fanout -separation 5 sky130_fd_sc_hd__conb_1/LO
repair_tie_fanout -separation 5 sky130_fd_sc_hd__conb_1/HI
set_placement_padding -global -left 1 -right 1
detailed_placement
step_done repair_design

# ------------------------------------------------------------------ clock tree
repair_clock_inverters
clock_tree_synthesis -root_buf sky130_fd_sc_hd__clkbuf_16 \
  -buf_list {sky130_fd_sc_hd__clkbuf_4 sky130_fd_sc_hd__clkbuf_8} \
  -sink_clustering_enable -sink_clustering_max_diameter 100
repair_clock_nets
set_propagated_clock [all_clocks]
detailed_placement
step_done cts
estimate_parasitics -placement
repair_timing -setup -skip_gate_cloning -repair_tns 0   ;# the worst path first: it sets Fmax
repair_timing -hold -hold_margin 0.05
detailed_placement
check_placement
step_done repair_timing

# ------------------------------------------------------------------ routing
pin_access
global_route -congestion_iterations 100
step_done global_route
# repair again on global-route parasitics (OpenROAD-flow-scripts' post-GRT step): the
# placement-based estimate misses long detours, which showed up as slew / cap
# violations and a -0.40 ns WNS on the first FFT run without this step
global_route -start_incremental
estimate_parasitics -global_routing
repair_design -slew_margin 20 -cap_margin 20
repair_timing -setup -skip_gate_cloning -repair_tns 0
repair_timing -hold -hold_margin 0.05
detailed_placement
global_route -end_incremental -congestion_iterations 100
repair_antennas -iterations 5
# the antenna diodes load their nets after the repair above (on kf_accel: 13 diodes on
# one net, 1.82 ns slew against 1.50); buffer those nets, then check antennas again
global_route -start_incremental
estimate_parasitics -global_routing
repair_design -slew_margin 20 -cap_margin 20
repair_timing -setup -skip_gate_cloning -repair_tns 0
detailed_placement
global_route -end_incremental -guide_file $out/route.guide -congestion_iterations 100
repair_antennas -iterations 5
check_placement
step_done post_grt_repair
# ASIC_STOP_AT_DR=1: stop here and report slew / cap on global-route parasitics (a quick check)
if {[info exists ::env(ASIC_STOP_AT_DR)]} {
  estimate_parasitics -global_routing
  puts "PRE_DR max_slew_violations [sta::max_slew_violation_count] max_cap_violations [sta::max_capacitance_violation_count] wns [sta::worst_slack -max] antennas [ant::antenna_violation_count]"
  exit
}
detailed_route -output_drc $out/route_drc.rpt -no_pin_access -verbose 0
set drv [detailed_route_num_drvs]
set ant_iter 0
while {[check_antennas] && $ant_iter < 3} {
  repair_antennas
  detailed_route -output_drc $out/route_drc.rpt -no_pin_access -verbose 0
  set drv [detailed_route_num_drvs]
  incr ant_iter
}
check_antennas
set ant [ant::antenna_violation_count]
step_done detailed_route
filler_placement sky130_fd_sc_hd__fill_*
check_placement

# ------------------------------------------------------------------ checkpoint, then reports
# The routed design is saved before anything else, and the reports run from
# asic_flow/report.tcl inside a catch: a failing report can be re-run on the saved
# design (ASIC_REPORT_ONLY=1, a few minutes) instead of costing a new route.
write_db $out/routed.odb
write_def $out/final.def
write_verilog -remove_cells {sky130_fd_sc_hd__fill_*} $out/final.v
set fh [open $out/route_stats.txt w]
puts $fh "route_drc_violations $drv"
puts $fh "antenna_violations $ant"
close $fh
step_done save
set fh [open $out/times.txt w]
foreach s $steps { puts $fh "time_[lindex $s 0]_s [lindex $s 1]" }
close $fh
if {[catch {source asic_flow/report.tcl} err]} {
  set fh [open $out/report_error.txt w]; puts $fh $::errorInfo; close $fh
  puts "REPORT_ERROR $err (see $out/report_error.txt; rerun with ASIC_REPORT_ONLY=1)"
}
step_done reports
set fh [open $out/times.txt w]
foreach s $steps { puts $fh "time_[lindex $s 0]_s [lindex $s 1]" }
puts $fh "time_total_s [expr {([clock milliseconds] - $t_start) / 1000.0}]"
close $fh
