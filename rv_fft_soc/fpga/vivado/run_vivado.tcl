# run_vivado.tcl -- non-project implementation of rv_fft_soc (fpga_top) on
# Kintex-7: synth -> constraints -> opt -> place -> phys_opt -> route, then the
# reports read by scripts/utilization_breakdown.py and cdc_report_parse.py.
#
#   cd rv_fft_soc && vivado -mode batch -nojournal -nolog -source fpga/vivado/run_vivado.tcl \
#       -tclargs <outdir> <M> <D_CPU> <D_DSP> <fw_hex> <fw_data_hex> [part] [precise en_m en_c]
#                [en_dma coh en_kf] [en_sdram sdram_dq grade_7e] [en_debug]
#
# precise / en_m / en_c (0 or 1, default 0 0 0: the v1.0 SoC) select the core
# (Project 4: SOC_CORE v2 = 1 0 0, v2m = 1 1 0, v2mc = 1 1 1); the firmware
# must be built for the same core (sw/build/core_<name>/). Vivado runs with
# 2 threads unless VIVADO_THREADS says otherwise (the result does not depend on it).
# en_sdram = 1 (Project 7, rv_fft_soc v2.2) implements fpga_top_sdram instead: the v2.1 SoC (PRECISE, EN_M,
# EN_DMA, EN_KF fixed at 1) with sdram_ctrl, the crossbar and the CPU window, its SDRAM pins constrained by
# constraints_sdram.xdc; sdram_dq is 16 or 32, grade_7e 0 (-6A) or 1 (-7E). D_CPU must then be an integer
# (the SDRAM clock output divides by it too). Outputs as below, plus timing_sdram_pins.txt.
# en_debug = 1 (Project 8, rv_fft_soc v2.3; needs en_sdram = 1) implements fpga_top_sdram_dbg: the same SoC
# with EN_DEBUG = 1 (rv_debug: JTAG TAP, DTM, debug module, system bus access) and five JTAG pins, plus
# constraints_jtag.xdc (TCK 30 MHz, the two DMI FIFO crossings). Extra outputs: critical_path_tck.txt,
# timing_jtag_pins.txt, utilization_hier5.txt, and wns_tck_ns / whs_tck_ns in summary.txt.
#
# Clocks: 100 MHz in, VCO = 100 * M MHz, clk_cpu = VCO / D_CPU, clk_dsp = VCO / D_DSP.
# fw_hex / fw_data_hex: firmware images (relative paths, read by ram.v's
# $readmemh at synthesis), copied into <outdir>.
# Outputs in <outdir>: utilization.txt, utilization_hier.txt, timing_summary.txt,
# critical_path_cpu.txt, critical_path_dsp.txt, cdc.txt, cdc_details.txt,
# clock_interaction.txt, exceptions.txt, exceptions_ignored.txt, bus_skew.txt,
# power.txt, methodology.txt, cdc_constraint_cells.txt, summary.txt.

set outdir [lindex $argv 0]
set M      [lindex $argv 1]
set D_CPU  [lindex $argv 2]
set D_DSP  [lindex $argv 3]
set fw     [lindex $argv 4]
set fwd    [lindex $argv 5]
set part   [expr {[llength $argv] > 6 ? [lindex $argv 6] : "xc7k325tffg900-2"}]
set precise [expr {[llength $argv] > 7 ? [lindex $argv 7] : 0}]
set en_m    [expr {[llength $argv] > 8 ? [lindex $argv 8] : 0}]
set en_c    [expr {[llength $argv] > 9 ? [lindex $argv 9] : 0}]
set en_dma  [expr {[llength $argv] > 10 ? [lindex $argv 10] : 0}]
set coh     [expr {[llength $argv] > 11 ? [lindex $argv 11] : 0}]
set en_kf   [expr {[llength $argv] > 12 ? [lindex $argv 12] : 0}]
set en_sdram [expr {[llength $argv] > 13 ? [lindex $argv 13] : 0}]
set sdram_dq [expr {[llength $argv] > 14 ? [lindex $argv 14] : 16}]
set grade_7e [expr {[llength $argv] > 15 ? [lindex $argv 15] : 0}]
set en_debug [expr {[llength $argv] > 16 ? [lindex $argv 16] : 0}]
if {$en_debug && !$en_sdram} { error "run_vivado.tcl: en_debug needs en_sdram (fpga_top_sdram_dbg)" }
set_param general.maxThreads [expr {[info exists ::env(VIVADO_THREADS)] ? $::env(VIVADO_THREADS) : 2}]
file mkdir $outdir
file copy -force $fw  $outdir/fw.hex
file copy -force $fwd $outdir/fw.data.hex

# --- sources (the same lists as scripts/soclib.py; upstream files unchanged)
proc lines {f} { set fh [open $f r]; set l [split [string trim [read $fh]] "\n"]; close $fh; return $l }
set afifo {gray_pkg.sv cdc_sync.sv fifo_mem.sv wptr_full.sv rptr_empty.sv async_fifo.sv axis_async_fifo.sv rst_sync.sv}
foreach f $afifo { read_verilog -sv deps/async_fifo/rtl/$f }
foreach f [lsort [glob deps/rv32imc_zicsr/src/*.v]] {
  if {[file tail $f] ne "system.v"} { read_verilog $f }
}
foreach f {core.v fifo.v top.v} { read_verilog deps/rv32imc_zicsr/RV32I.srcs/sources_1/imports/src/$f }
foreach f [lines deps/fft_amba/synth/files.f] { read_verilog -sv deps/fft_amba/$f }
foreach f {kf_arith kf_core kf_top} { read_verilog -sv deps/kf_accel/rtl/$f.sv }
foreach f {mmio2axil axil_interconnect axil_spi axil_timer axil_clint axil2axis_tx axis2axil_rx axil_cdc
           axil_intc axis_route axi4_dma kf_subsys} {
  read_verilog -sv rtl/$f.sv
}
if {$en_sdram} {
  foreach f {sdram_pkg addr_map sdram_timing init_seq refresh_ctrl sdram_phy sdram_backend sdram_front
             sdram_sched perf_counters sdram_csr sdram_ctrl_top} {
    read_verilog -sv deps/sdram_ctrl/rtl/$f.sv
  }
  foreach f {axi4_xbar axil2axi4} { read_verilog -sv rtl/$f.sv }
}
if {$en_debug} {
  foreach f {jtag_tap dtm dmi_cdc dm_top sba_router rv_debug_top} { read_verilog -sv deps/rv_debug/rtl/$f.sv }
  foreach f {axil_arb2 axi4_arb2} { read_verilog -sv rtl/$f.sv }
}
read_verilog -sv rtl/soc_top.sv

if {$en_sdram} {
  set top [expr {$en_debug ? "fpga_top_sdram_dbg" : "fpga_top_sdram"}]
  read_verilog -sv fpga/vivado/$top.sv
  synth_design -top $top -part $part -flatten_hierarchy rebuilt \
    -generic "INIT_HEX=\"$outdir/fw.hex\"" -generic "DINIT_HEX=\"$outdir/fw.data.hex\"" \
    -generic M=$M -generic D_CPU=[expr {int($D_CPU)}] -generic D_DSP=$D_DSP \
    -generic SDRAM_DQ=$sdram_dq -generic GRADE_7E=$grade_7e
} else {
  read_verilog -sv fpga/vivado/fpga_top.sv
  synth_design -top fpga_top -part $part -flatten_hierarchy rebuilt \
    -generic "INIT_HEX=\"$outdir/fw.hex\"" -generic "DINIT_HEX=\"$outdir/fw.data.hex\"" \
    -generic M=$M -generic D_CPU=$D_CPU -generic D_DSP=$D_DSP \
    -generic PRECISE=$precise -generic EN_M=$en_m -generic EN_C=$en_c -generic EN_DMA=$en_dma -generic COH=$coh \
    -generic EN_KF=$en_kf
}

source fpga/vivado/constraints.xdc
if {$en_sdram} { source fpga/vivado/constraints_sdram.xdc }
if {$en_debug} { source fpga/vivado/constraints_jtag.xdc }
set fh [open $outdir/cdc_constraint_cells.txt w]
foreach l $cdc_cells_report { puts $fh $l }
close $fh

opt_design
place_design
phys_opt_design
route_design

report_utilization -file $outdir/utilization.txt
report_utilization -hierarchical -hierarchical_depth 3 -file $outdir/utilization_hier.txt
report_timing_summary -max_paths 5 -file $outdir/timing_summary.txt
report_timing -group [get_clocks -of_objects [get_pins u_mmcm/CLKOUT0]] -max_paths 1 -file $outdir/critical_path_cpu.txt
report_timing -group [get_clocks -of_objects [get_pins u_mmcm/CLKOUT1]] -max_paths 1 -file $outdir/critical_path_dsp.txt
report_cdc -file $outdir/cdc.txt
report_cdc -details -file $outdir/cdc_details.txt
report_clock_interaction -file $outdir/clock_interaction.txt
report_exceptions -file $outdir/exceptions.txt
report_exceptions -ignored -file $outdir/exceptions_ignored.txt
report_bus_skew -file $outdir/bus_skew.txt
report_power -file $outdir/power.txt
report_methodology -file $outdir/methodology.txt
if {$en_sdram} {
  # every SDRAM output except the forwarded clock itself (no output delay on it: it is the reference)
  set sd_outs [get_ports -filter {DIRECTION != IN && NAME != sdram_clk} sdram_*]
  set fh [open $outdir/timing_sdram_pins.txt w]; close $fh
  foreach {what opt} {"outputs, setup" max "outputs, hold" min} {
    report_timing -to $sd_outs -delay_type $opt \
      -max_paths 3 -sort_by slack -name "sdram $what" -file $outdir/timing_sdram_pins.txt -append
  }
  foreach {what opt} {"DQ in, setup" "max" "DQ in, hold" "min"} {
    report_timing -from [get_ports {sdram_dq[*]}] -delay_type $opt -max_paths 3 -sort_by slack \
      -name "sdram $what" -file $outdir/timing_sdram_pins.txt -append
  }
  report_io -file $outdir/io.txt
  # the controller's blocks sit one level deeper than depth 3 shows (the PHY is inside the back end)
  report_utilization -hierarchical -hierarchical_depth 5 -file $outdir/utilization_hier5.txt
}
if {$en_debug} {
  report_timing -group [get_clocks tck] -max_paths 3 -file $outdir/critical_path_tck.txt
  set fh [open $outdir/timing_jtag_pins.txt w]; close $fh
  foreach {what opt} {setup max hold min} {
    report_timing -from [get_ports {tms tdi}] -delay_type $opt -max_paths 2 -sort_by slack \
      -name "jtag in, $what" -file $outdir/timing_jtag_pins.txt -append
    report_timing -to [get_ports tdo] -delay_type $opt -max_paths 2 -sort_by slack \
      -name "jtag out, $what" -file $outdir/timing_jtag_pins.txt -append
  }
}

# --- machine-readable summary
proc wns_of {clk} {
  set p [get_timing_paths -setup -max_paths 1 -group $clk]
  if {[llength $p] == 0} { return "none" }
  return [get_property SLACK $p]
}
proc whs_of {clk} {
  set p [get_timing_paths -hold -max_paths 1 -group $clk]
  if {[llength $p] == 0} { return "none" }
  return [get_property SLACK $p]
}
set ccpu [get_clocks -of_objects [get_pins u_mmcm/CLKOUT0]]
set cdsp [get_clocks -of_objects [get_pins u_mmcm/CLKOUT1]]
set fh [open $outdir/summary.txt w]
puts $fh "vivado [version -short]"
puts $fh "part $part"
puts $fh "mmcm M=$M D_CPU=$D_CPU D_DSP=$D_DSP"
if {$en_sdram} {
  puts $fh "core PRECISE=1 EN_M=1 EN_C=0 EN_DMA=1 COH=0 EN_KF=1 EN_SDRAM=1 SDRAM_DQ=$sdram_dq GRADE_7E=$grade_7e[expr {$en_debug ? " EN_DEBUG=1" : ""}]"
} else {
  puts $fh "core PRECISE=$precise EN_M=$en_m EN_C=$en_c EN_DMA=$en_dma COH=$coh EN_KF=$en_kf"
}
puts $fh "clk_cpu_period_ns [get_property PERIOD $ccpu]"
puts $fh "clk_dsp_period_ns [get_property PERIOD $cdsp]"
puts $fh "wns_cpu_ns [wns_of $ccpu]"
puts $fh "wns_dsp_ns [wns_of $cdsp]"
puts $fh "whs_cpu_ns [whs_of $ccpu]"
puts $fh "whs_dsp_ns [whs_of $cdsp]"
puts $fh "wns_all_ns [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
puts $fh "whs_all_ns [get_property SLACK [get_timing_paths -hold -max_paths 1]]"
puts $fh "lut [llength [get_cells -hier -filter {PRIMITIVE_GROUP == LUT}]]"
puts $fh "ff [llength [get_cells -hier -filter {PRIMITIVE_GROUP == FLOP_LATCH}]]"
puts $fh "ramb36 [llength [get_cells -hier -filter {REF_NAME == RAMB36E1}]]"
puts $fh "ramb18 [llength [get_cells -hier -filter {REF_NAME == RAMB18E1}]]"
puts $fh "dsp48 [llength [get_cells -hier -filter {REF_NAME =~ DSP48*}]]"
if {$en_debug} {
  set ctck [get_clocks tck]
  puts $fh "clk_tck_period_ns [get_property PERIOD $ctck]"
  puts $fh "wns_tck_ns [wns_of $ctck]"
  puts $fh "whs_tck_ns [whs_of $ctck]"
  set dbg [get_cells -hier -filter {NAME =~ u_soc/*u_debug && IS_PRIMITIVE == 0}]
  puts $fh "debug_cells [llength $dbg]"
}
close $fh
if {$en_sdram} {
  set fh [open $outdir/summary.txt a]
  foreach {key ports dt} [list out_setup $sd_outs max \
                               out_hold  $sd_outs min] {
    set p [get_timing_paths -to $ports -delay_type $dt -max_paths 1]
    puts $fh "sdram_${key}_slack_ns [expr {[llength $p] ? [get_property SLACK $p] : "none"}]"
  }
  foreach {key dt} {in_setup max in_hold min} {
    set p [get_timing_paths -from [get_ports {sdram_dq[*]}] -delay_type $dt -max_paths 1]
    puts $fh "sdram_${key}_slack_ns [expr {[llength $p] ? [get_property SLACK $p] : "none"}]"
  }
  # flops actually placed in I/O tiles (OLOGIC / ILOGIC sites), against the PHY's IOB = "TRUE" requests
  puts $fh "sdram_iob_ff_packed [llength [get_cells -hier -filter {PRIMITIVE_GROUP == FLOP_LATCH && (LOC =~ OLOGIC* || LOC =~ ILOGIC*)}]]"
  puts $fh "sdram_iob_ff_requested [llength [get_cells -hier -filter {IOB == TRUE && PRIMITIVE_GROUP == FLOP_LATCH}]]"
  close $fh
}
