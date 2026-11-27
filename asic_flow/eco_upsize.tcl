# eco_upsize.tcl -- a small post-route fix (an "ECO", engineering change order) for the
# slew / capacitance violations that antenna diodes can cause. Run from the workspace
# root on a routed design:
#
#   ASIC_DESIGN=rv32 openroad -no_init -exit asic_flow/eco_upsize.tcl
#   (ASIC_ECO_DRY=1: list the violations and try the swaps, then stop without writing)
#
# Every diode adds a little capacitance to its net. antenna_fix.tcl put two diodes on one
# net of the RISC-V core whose driver, a weak o22ai_1, then missed the 1.50 ns slew limit by
# 0.06 ns and its capacitance limit by 0.004 pF. The usual repair (repair_design) only runs
# before routing. Here, on the routed design:
#   1. read the wires' extracted R and C (final.spef), and list the pins over the slew / cap limits;
#   2. give each violating net's driver the next stronger cell of the same function
#      (o22ai_1 -> o22ai_2) over its old position: the wider cell must fit in the free
#      space (filler cells) on its left, right or both, so no other cell moves;
#   3. delete the routes of that cell's nets and let the detailed router route them again;
#   4. check antennas again, put the fillers back, save, and re-run report.tcl.
# The design and reports from before are kept in pnr/pre_eco/.
set design $::env(ASIC_DESIGN)
set slang_opts {}; set macro_modules {}; set io_groups {}
source asic_flow/designs/$design.tcl
set kit $::env(HOME)/eda/OpenROAD/test/sky130hd
set out asic_flow/runs/$design/pnr
set_thread_count [expr {[info exists ::env(ASIC_THREADS)] ? $::env(ASIC_THREADS) : 12}]
read_liberty $::env(SKY130_LIB)
read_db $out/routed.odb
read_sdc $out/constraints.sdc
set_propagated_clock [all_clocks]    ;# the real clock tree (see report.tcl)
source $kit/sky130hd.rc
proc step_done {name} { puts "STEP $name" }

set pre $out/pre_eco
if {![file exists $pre/routed.odb]} {
  file mkdir $pre
  foreach f {routed.odb route_stats.txt summary.txt timing.txt clock_skew.txt power.txt} {
    if {[file exists $out/$f]} { file copy -force $out/$f $pre/$f }
  }
}
set t0 [clock milliseconds]
# the parasitics report.tcl extracted from this very layout (final.spef is written after
# routed.odb); OpenSTA uses extracted values only once they are read back as SPEF
if {![file exists $out/final.spef] || [file mtime $out/final.spef] < [file mtime $out/routed.odb]} {
  error "final.spef is older than routed.odb: run report.tcl first (ASIC_REPORT_ONLY=1)"
}
read_spef $out/final.spef
set slew_before [sta::max_slew_violation_count]
set cap_before [sta::max_capacitance_violation_count]
report_check_types -max_slew -max_capacitance -violators -digits 3 > $out/eco_violators.txt

# the drivers of every net with a violating pin
set blk [ord::get_db_block]
set drivers {}
set fh [open $out/eco_violators.txt]
foreach line [split [read $fh] \n] {
  if {![regexp {^(\S+/\S+)\s+\S+\s+\S+\s+-\S+\s+\(VIOLATED\)} $line -> pin]} continue
  set it [$blk findITerm $pin]
  if {$it eq "NULL" || [$it getNet] eq "NULL"} continue
  foreach d [[$it getNet] getITerms] {
    if {[$d isOutputSignal]} { dict set drivers [[$d getInst] getName] 1 }
  }
}
close $fh
puts "ECO drivers [dict keys $drivers]"

# the cells occupying a row between x0 and x1 (fillers excluded: they are removed below)
proc row_blocked {blk inst x0 x1} {
  set bb [$inst getBBox]
  foreach o [$blk getInsts] {
    if {$o eq $inst || [string match FILLER_* [$o getName]]} continue
    set b [$o getBBox]
    if {[$b yMin] != [$bb yMin]} continue
    if {[$b xMax] > $x0 && [$b xMin] < $x1} { return 1 }
  }
  return 0
}
remove_fillers
set core [$blk getCoreArea]
set changed {}
foreach name [dict keys $drivers] {
  set inst [$blk findInst $name]
  set m [$inst getMaster]
  if {![regexp {^(.*)_(\d+)$} [$m getName] -> base size]} { puts "ECO skip $name: [$m getName]"; continue }
  set best ""
  foreach lib [[ord::get_db] getLibs] {
    foreach mm [$lib getMasters] {
      if {[regexp "^${base}_(\\d+)\$" [$mm getName] -> s] && $s > $size && ($best eq "" || $s < [lindex $best 0])} {
        set best [list $s $mm]
      }
    }
  }
  if {$best eq ""} { puts "ECO skip $name: no stronger [$m getName]"; continue }
  set nm [lindex $best 1]
  set bb [$inst getBBox]
  set w [$nm getWidth]
  # every site-aligned position where the wider cell still covers the old one, nearest
  # to the old centre first: it may take free space on the left, the right, or both
  set site [[$m getSite] getWidth]
  set xs {}
  for {set x [$bb xMin]} {$x >= [$bb xMax] - $w} {incr x -$site} {
    lappend xs [list [expr {abs(2 * $x + $w - [$bb xMin] - [$bb xMax])}] $x]
  }
  set placed 0
  foreach c [lsort -integer -index 0 $xs] {
    set x [lindex $c 1]
    if {$x < [$core xMin] || $x + $w > [$core xMax]} continue
    if {![row_blocked $blk $inst $x [expr {$x + $w}]]} {
      $inst setLocation $x [$bb yMin]
      $inst swapMaster $nm
      set placed 1
      break
    }
  }
  if {!$placed} { puts "ECO skip $name: no room for [$nm getName]"; continue }
  puts "ECO $name [$m getName] -> [$nm getName]"
  lappend changed "$name [$m getName] [$nm getName]"
  # its pins moved: route its nets again
  foreach it [$inst getITerms] {
    set n [$it getNet]
    if {$n eq "NULL" || [$n getSigType] ne "SIGNAL"} continue
    set wire [$n getWire]
    if {$wire ne "NULL"} { odb::dbWire_destroy $wire }
  }
}
check_placement
# ASIC_ECO_DRY=1: stop here (nothing is written)
if {[info exists ::env(ASIC_ECO_DRY)]} { puts "ECO_DRY changed [llength $changed]"; exit }
# no -no_pin_access: the swapped cells need fresh pin-access data (see antenna_fix.tcl)
detailed_route -output_drc $out/route_drc.rpt -verbose 0
set iter 0
while {[check_antennas] && $iter < 2} {
  repair_antennas
  detailed_route -output_drc $out/route_drc.rpt -verbose 0
  incr iter
}
filler_placement sky130_fd_sc_hd__fill_*
check_placement
check_antennas
set ant [ant::antenna_violation_count]
set drv [detailed_route_num_drvs]
set secs [expr {([clock milliseconds] - $t0) / 1000.0}]
puts "ECO_DONE cells [llength $changed] antenna $ant drc $drv seconds $secs"
set fh [open $out/eco.txt w]
puts $fh "max_slew_violations_before $slew_before"
puts $fh "max_cap_violations_before $cap_before"
puts $fh "cells_upsized [llength $changed]"
foreach c $changed { puts $fh "upsized [join $c { }]" }
puts $fh "antenna_rounds $iter"
puts $fh "time_eco_s $secs"
close $fh

write_db $out/routed.odb
write_def $out/final.def
write_verilog -remove_cells {sky130_fd_sc_hd__fill_*} $out/final.v
set fh [open $out/route_stats.txt w]
puts $fh "route_drc_violations $drv"
puts $fh "antenna_violations $ant"
close $fh
if {[catch {source asic_flow/report.tcl} err]} {
  set fh [open $out/report_error.txt w]; puts $fh $::errorInfo; close $fh
  puts "REPORT_ERROR $err (see $out/report_error.txt; rerun with ASIC_REPORT_ONLY=1)"
}
