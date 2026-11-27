# antenna_fix.tcl -- clear antenna violations left on a routed design, without
# routing it again from scratch. Run from the workspace root on the checkpoint
# pnr.tcl saved:
#
#   ASIC_DESIGN=rv32 openroad -no_init -exit asic_flow/antenna_fix.tcl
#
# It loads runs/<design>/pnr/routed.odb (the design and reports as they were are kept
# in pnr/pre_antenna/), adds antenna diodes, lets the detailed router fix only the
# nets that changed, then re-runs report.tcl so summary.txt describes the repaired
# layout. The detailed router keeps the existing routing; it only
# reroutes around the change.
set design $::env(ASIC_DESIGN)
set slang_opts {}; set macro_modules {}; set io_groups {}
source asic_flow/designs/$design.tcl
set kit $::env(HOME)/eda/OpenROAD/test/sky130hd
set out asic_flow/runs/$design/pnr
set_thread_count [expr {[info exists ::env(ASIC_THREADS)] ? $::env(ASIC_THREADS) : 12}]
read_liberty $::env(SKY130_LIB)
read_db $out/routed.odb
read_sdc $out/constraints.sdc
source $kit/sky130hd.rc
set_wire_rc -signal -layer met2
set_wire_rc -clock -layer met5
proc step_done {name} { puts "STEP $name" }

# keep the routed design and its reports as they were before this script; a second
# run must not overwrite that copy with an already-repaired one
set pre $out/pre_antenna
if {![file exists $pre/routed.odb]} {
  file mkdir $pre
  foreach f {routed.odb route_stats.txt summary.txt timing.txt clock_skew.txt power.txt times.txt} {
    if {[file exists $out/$f]} { file copy -force $out/$f $pre/$f }
  }
}
check_antennas
set before [ant::antenna_violation_count]
# the fillers occupy every free site; take them out so diodes can be placed
remove_fillers
# Each round adds diodes, then the detailed router reroutes only the nets that changed.
# The in-flow loop (pnr.tcl) repairs only the nets over the limit, and every reroute
# pushed one or two neighbouring nets just over it (FFT: 55 -> 3 -> 1 -> 2). Here the
# first round also repairs nets within 10 % of the limit (-ratio_margin 10: on the FFT,
# 32 nets and 42 diodes instead of 2 nets and 3 diodes), so a small reroute cannot tip
# them over; later rounds repair only what is still over. Jumpers (a hop to a higher
# metal layer) are not an option here: OpenROAD inserts them only on global routes.
set t0 [clock milliseconds]
set iter 0
while {[check_antennas -report_violating_nets] && $iter < 4} {
  if {$iter == 0} { repair_antennas -ratio_margin 10 } else { repair_antennas }
  # no -no_pin_access here (pnr.tcl uses it): the new diodes have no pin-access data in
  # the saved design, and the router crashes (signal 11) on them without this step
  detailed_route -output_drc $out/route_drc.rpt -verbose 0
  incr iter
  puts "ANTENNA_ROUND $iter drc [detailed_route_num_drvs] seconds [expr {([clock milliseconds] - $t0) / 1000.0}]"
}
filler_placement sky130_fd_sc_hd__fill_*
check_placement
check_antennas
set ant [ant::antenna_violation_count]
set drv [detailed_route_num_drvs]
set secs [expr {([clock milliseconds] - $t0) / 1000.0}]
puts "ANTENNA_FIX before $before after $ant drc $drv rounds $iter seconds $secs"
set fh [open $out/antenna_fix.txt w]
puts $fh "antenna_violations_before $before"
puts $fh "antenna_violations_after $ant"
puts $fh "route_drc_violations_after $drv"
puts $fh "rounds $iter"
puts $fh "time_antenna_fix_s $secs"
close $fh

write_db $out/routed.odb
write_def $out/final.def
write_verilog -remove_cells {sky130_fd_sc_hd__fill_*} $out/final.v
set fh [open $out/route_stats.txt w]
puts $fh "route_drc_violations $drv"
puts $fh "antenna_violations $ant"
close $fh
# the diodes add load: report.tcl re-extracts and re-checks timing, slew, cap and power
if {[catch {source asic_flow/report.tcl} err]} {
  set fh [open $out/report_error.txt w]; puts $fh $::errorInfo; close $fh
  puts "REPORT_ERROR $err (see $out/report_error.txt; rerun with ASIC_REPORT_ONLY=1)"
}
