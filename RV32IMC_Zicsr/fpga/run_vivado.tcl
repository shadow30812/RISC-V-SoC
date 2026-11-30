# Non-project Vivado implementation of the RV32I legacy top (system.v):
# synth -> opt -> place -> phys_opt -> route, then the reports that the
# v1.0 / v1.1 comparison (scripts/fpga_compare.py) reads.
#
#   cd RV32IMC_Zicsr && vivado -mode batch -nojournal -nolog -source fpga/run_vivado.tcl \
#       -tclargs <outdir> [part] [period_ns] [rtl_dir] [generics]
#
# Run from the repository root: ram.v's $readmemh("imem.hex") resolves there.
# generics: top-level parameter overrides, e.g. "RAM_ADDR_WIDTH=12" (space-
# separated for several; default none). A string value is written with
# Verilog quotes, e.g. TRAP_MODE=\"precise\" (fpga/phase_h.sh does this). rtl_dir defaults to src/; the SPI master is read from the copies Vivado
# imported into RV32I.srcs (core.v, fifo.v, top.v).
#
# Outputs in <outdir>: utilization.txt, utilization_hier.txt, timing_summary.txt,
# critical_path.txt, power.txt, summary.txt (machine-readable key/value lines).

# Vivado threads: 2 by default (the laptop this runs on overheats with more);
# VIVADO_THREADS overrides it. The thread count does not change the result.
set_param general.maxThreads [expr {[info exists ::env(VIVADO_THREADS)] ? $::env(VIVADO_THREADS) : 2}]

set outdir [lindex $argv 0]
set part   [expr {[llength $argv] > 1 ? [lindex $argv 1] : "xc7k325tfbv900-3"}]
set period [expr {[llength $argv] > 2 ? [lindex $argv 2] : 6.666}]
set rtl    [expr {[llength $argv] > 3 ? [lindex $argv 3] : "src"}]
set generics [expr {[llength $argv] > 4 ? [lindex $argv 4] : ""}]
file mkdir $outdir

set spi RV32I.srcs/sources_1/imports/src
read_verilog [glob $rtl/*.v]
read_verilog [list $spi/core.v $spi/fifo.v $spi/top.v]

# Same clock and output loads as RV32I.srcs/constrs_1/new/clk.xdc, with the
# period as an argument
set xdc $outdir/clk.xdc
set fh [open $xdc w]
puts $fh "create_clock -period $period \[get_ports clk\]"
puts $fh "set_load 5.000 \[all_outputs\]"
close $fh
read_xdc $xdc

set gen_args {}
foreach g $generics { lappend gen_args -generic $g }
synth_design -top system -part $part {*}$gen_args
opt_design
place_design
phys_opt_design
route_design

report_utilization -file $outdir/utilization.txt
report_utilization -hierarchical -hierarchical_depth 3 -file $outdir/utilization_hier.txt
report_timing_summary -max_paths 10 -file $outdir/timing_summary.txt
report_timing -max_paths 10 -nworst 1 -unique_pins -file $outdir/critical_path.txt
report_power -file $outdir/power.txt

set p [lindex [get_timing_paths -max_paths 1 -setup] 0]
set slack [get_property SLACK $p]
set fh [open $outdir/summary.txt w]
puts $fh "vivado [version -short]"
puts $fh "part $part"
puts $fh "rtl_dir $rtl"
puts $fh "generics [expr {$generics eq "" ? "none" : [join $generics ,]}]"
puts $fh "period_ns $period"
puts $fh "wns_ns $slack"
puts $fh "fmax_mhz [expr {1000.0 / ($period - $slack)}]"
puts $fh "whs_ns [get_property SLACK [lindex [get_timing_paths -max_paths 1 -hold] 0]]"
puts $fh "startpoint [get_property STARTPOINT_PIN $p]"
puts $fh "endpoint [get_property ENDPOINT_PIN $p]"
puts $fh "logic_levels [get_property LOGIC_LEVELS $p]"
puts $fh "datapath_delay_ns [get_property DATAPATH_DELAY $p]"
puts $fh "lut [llength [get_cells -hier -filter {PRIMITIVE_GROUP == LUT}]]"
puts $fh "ff [llength [get_cells -hier -filter {PRIMITIVE_GROUP == FLOP_LATCH}]]"
puts $fh "lutram_cells [llength [get_cells -hier -filter {PRIMITIVE_GROUP == DMEM}]]"
puts $fh "ramb36 [llength [get_cells -hier -filter {REF_NAME == RAMB36E1}]]"
puts $fh "ramb18 [llength [get_cells -hier -filter {REF_NAME == RAMB18E1}]]"
puts $fh "carry4 [llength [get_cells -hier -filter {REF_NAME == CARRY4}]]"
close $fh
