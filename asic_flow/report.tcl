# report.tcl -- extraction and the sign-off reports of a routed design, the last
# step of the ASIC flow. pnr.tcl sources it after saving routed.odb; it can also run
# alone on the saved design:
#
#   ASIC_DESIGN=kf ASIC_REPORT_ONLY=1 openroad -no_init -exit asic_flow/report.tcl
#
# Every report command runs inside try_report: one that fails is logged to
# report_errors.txt and the others still run.
if {[info exists ::env(ASIC_REPORT_ONLY)]} {
  set design $::env(ASIC_DESIGN)
  set slang_opts {}; set macro_modules {}; set io_groups {}
  source asic_flow/designs/$design.tcl
  set kit $::env(HOME)/eda/OpenROAD/test/sky130hd
  set out [expr {[info exists ::env(ASIC_OUT)] ? $::env(ASIC_OUT) : "asic_flow/runs/$design/pnr"}]
  read_liberty $::env(SKY130_LIB)
  read_db $out/routed.odb
  read_sdc $out/constraints.sdc
  set_thread_count [expr {[info exists ::env(ASIC_THREADS)] ? $::env(ASIC_THREADS) : 12}]
  if {[llength [info procs step_done]] == 0} { proc step_done {name} { puts "STEP $name" } }
}
proc try_report {script} {
  global out
  if {[catch {uplevel 1 $script} err]} {
    set fh [open $out/report_errors.txt a]; puts $fh "$script\n  -> $err"; close $fh
    puts "REPORT_FAILED $script: $err"
  }
}
file delete $out/report_errors.txt
# time with the real clock tree. pnr.tcl sets this after clock tree synthesis, but a
# session that starts from routed.odb (ASIC_REPORT_ONLY, antenna_fix.tcl, eco_upsize.tcl)
# reads the SDC again, whose clocks are ideal: without this line those runs reported ideal
# clocks (no clock-tree delay, no skew): kf_top showed +0.865 ns of setup slack, its
# output-port paths 1.4 ns early
set_propagated_clock [all_clocks]
define_process_corner -ext_model_index 0 X
extract_parasitics -ext_model_file $kit/sky130hd.rcx_rules
write_spef $out/final.spef
read_spef $out/final.spef
step_done extract

try_report {report_checks -path_delay max -group_path_count 3 -fields {fanout cap slew} -digits 3 > $out/timing.txt}
try_report {report_checks -path_delay min -group_path_count 1 -digits 3 >> $out/timing.txt}
try_report {report_check_types -max_slew -max_capacitance -max_fanout -violators -digits 3 >> $out/timing.txt}
try_report {report_clock_skew -digits 3 > $out/clock_skew.txt}
# vectorless power: every input toggles in 10 % of the cycles (no simulation activity)
set_power_activity -input -activity 0.1
try_report {report_power -digits 4 > $out/power.txt}
# report_design_area cannot be redirected to a file: it prints to the log ("Design area
# ... um^2", tap cells and decaps included). summary.txt's std_cell_area_um2 below leaves them out.
try_report {report_design_area}

set fh [open $out/summary.txt w]
puts $fh "design $design"
puts $fh "top $top"
puts $fh "openroad [ord::openroad_version]"
puts $fh "liberty [file tail $::env(SKY130_LIB)]"
puts $fh "core_util_target_pct $core_util"
set die  [ord::get_die_area]
set core [ord::get_core_area]
puts $fh "die_um [format %.2f [expr {[lindex $die 2] - [lindex $die 0]}]] x [format %.2f [expr {[lindex $die 3] - [lindex $die 1]}]]"
puts $fh "die_area_um2 [format %.1f [expr {([lindex $die 2] - [lindex $die 0]) * ([lindex $die 3] - [lindex $die 1])}]]"
puts $fh "core_area_um2 [format %.1f [expr {([lindex $core 2] - [lindex $core 0]) * ([lindex $core 3] - [lindex $core 1])}]]"
# design area without fillers / taps is reported by rsz before filler placement;
# here: every placed standard cell except fillers, taps and decaps
set a 0.0; set n 0; set nff 0
foreach inst [[ord::get_db_block] getInsts] {
  set m [$inst getMaster]
  set mn [$m getName]
  if {[string match *fill* $mn] || [string match *tapvpwr* $mn] || [string match *decap* $mn]} continue
  set a [expr {$a + [ord::dbu_to_microns [$m getWidth]] * [ord::dbu_to_microns [$m getHeight]]}]
  incr n
  if {[string match *df* $mn] || [string match *dl* $mn] && ![string match *dlygate* $mn] && ![string match *dlymetal* $mn]} { incr nff }
}
puts $fh "std_cell_area_um2 [format %.1f $a]"
puts $fh "std_cells $n"
puts $fh "sequential_cells $nff"
puts $fh "utilization_pct [format %.1f [expr {100.0 * $a / (([lindex $core 2] - [lindex $core 0]) * ([lindex $core 3] - [lindex $core 1]))}]]"
foreach c $clocks {
  lassign $c name port period
  puts $fh "${name}_period_ns $period"
  set paths [find_timing_paths -path_delay max -group_path_count 1 -sort_by_slack -to [get_clocks $name]]
  if {[llength $paths]} {
    set s [get_property [lindex $paths 0] slack]
    puts $fh "${name}_wns_ns [format %.3f $s]"
  }
  # register to register: the block's own speed, free of the 20 % I/O budget
  set rr [find_timing_paths -path_delay max -group_path_count 1 -sort_by_slack \
            -from [all_registers -clock $name -clock_pins] -to [all_registers -clock $name -data_pins]]
  if {[llength $rr]} {
    set p [lindex $rr 0]
    set s [get_property $p slack]
    puts $fh "${name}_reg2reg_wns_ns [format %.3f $s]"
    puts $fh "${name}_reg2reg_fmax_mhz [format %.1f [expr {1000.0 / ($period - $s)}]]"
    puts $fh "${name}_reg2reg_startpoint [get_full_name [get_property $p startpoint]]"
    puts $fh "${name}_reg2reg_endpoint [get_full_name [get_property $p endpoint]]"
  }
}
puts $fh "wns_ns [format %.3f [sta::worst_slack -max]]"
puts $fh "tns_ns [format %.3f [sta::total_negative_slack -max]]"
puts $fh "hold_wns_ns [format %.3f [sta::worst_slack -min]]"
puts $fh "clock_skew_ns [format %.3f [expr {abs([sta::worst_clock_skew -setup])}]]"
puts $fh "max_slew_violations [sta::max_slew_violation_count]"
puts $fh "max_cap_violations [sta::max_capacitance_violation_count]"
foreach line [split [string trim [read [set f [open $out/route_stats.txt r]]]] "\n"] { puts $fh $line }; close $f
close $fh
