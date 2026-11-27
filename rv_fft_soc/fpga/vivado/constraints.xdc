# constraints.xdc -- rv_fft_soc on Kintex-7 (fpga_top). Sourced by
# run_vivado.tcl AFTER synth_design: the CDC constraints name synthesized
# cells.
#
# Clocks: sys_clk 100 MHz in; clk_cpu and clk_dsp are the MMCM outputs, whose
# generated clocks Vivado derives. They come from one MMCM, but the design
# must not depend on their relationship (architecture.md 9), so every path
# between them is a FIFO crossing bounded below, and there is NO
# set_clock_groups on them: in Vivado a clock-group exception overrides
# set_max_delay (deps/async_fifo/docs/interface.md section 5, upstream_notes N1).
#
# Per FIFO instance (Project 1 interface section 5, applied to all seven):
#   Gray pointers  set_max_delay -datapath_only + set_bus_skew of
#                  min(T_cpu, T_dsp) from the source pointer flops (derived
#                  from the capture flops, not named: Project 1 bug B3) to the
#                  first synchronizer stage, per direction
#   memory read    set_max_delay -datapath_only of one READ-domain period from
#                  the LUTRAM cells to read-domain flops (a location is read
#                  only after its pointer has crossed SYNC_STAGES flops)
# Reset: the button and the MMCM lock reach only rst_sync's asynchronous
# clear pins; their assertion is asynchronous by design, their release is
# synchronized inside rst_sync.

create_clock -name sys_clk -period 10.000 [get_ports sys_clk]

set clk_cpu [get_clocks -of_objects [get_pins u_mmcm/CLKOUT0]]
set clk_dsp [get_clocks -of_objects [get_pins u_mmcm/CLKOUT1]]
set t_cpu   [get_property PERIOD $clk_cpu]
set t_dsp   [get_property PERIOD $clk_dsp]
set bound   [expr {min($t_cpu, $t_dsp)}]

# fifo instance path -> read-domain clock
set fifos [list \
  u_soc/u_tx_fifo/u_fifo   $clk_dsp $t_dsp \
  u_soc/u_rx_fifo/u_fifo   $clk_cpu $t_cpu \
  u_soc/u_cdc/u_aw/u_fifo  $clk_dsp $t_dsp \
  u_soc/u_cdc/u_w/u_fifo   $clk_dsp $t_dsp \
  u_soc/u_cdc/u_ar/u_fifo  $clk_dsp $t_dsp \
  u_soc/u_cdc/u_b/u_fifo   $clk_cpu $t_cpu \
  u_soc/u_cdc/u_r/u_fifo   $clk_cpu $t_cpu ]

set cdc_cells_report {}
foreach {fifo rclk t_read} $fifos {
  foreach sync {u_sync_w2r u_sync_r2w} {
    set cap [get_cells -quiet -hier -filter "NAME =~ ${fifo}/${sync}/sync_pipeline_reg\[0\]*"]
    if {[llength $cap] == 0} { error "constraints.xdc: no capture flops for ${fifo}/${sync}" }
    set src [get_cells -of_objects [all_fanin -flat -startpoints_only \
               [get_pins -of_objects $cap -filter {REF_PIN_NAME == D}]]]
    set_max_delay -datapath_only -from $src -to $cap $bound
    set_bus_skew                 -from $src -to $cap $bound
    lappend cdc_cells_report "${fifo}/${sync}: [llength $src] launch, [llength $cap] capture"
  }
  set mem [get_cells -quiet -hier -filter "NAME =~ ${fifo}/u_fifo_mem/mem_reg*"]
  if {[llength $mem] > 0} {
    set_max_delay -datapath_only -from $mem -to $rclk $t_read
  }
}

set_false_path -from [get_ports btn_rst_n]
set_false_path -through [get_pins u_mmcm/LOCKED]

# CDC-1 ("1-bit unknown CDC circuitry") waiver, FIFO memories only. A FIFO's
# LUTRAM is written in one domain and read combinationally by the other; the
# location read was written at least SYNC_STAGES read-clock edges earlier
# (its write pointer had to cross the synchronizer first), so the data is
# stable when sampled (Project 1 interface section 5). report_cdc classifies
# most such endpoints as clock-enable controlled (CDC-15); bits whose enable
# synthesis merged into other logic show up as CDC-1. The path is still bounded
# by the max-delay exception above. The waiver is limited to rule CDC-1 with a
# FIFO memory as the source; report_cdc -details lists every waived endpoint.
create_waiver -type CDC -id {CDC-1} -from [get_pins -hier -filter {NAME =~ */u_fifo_mem/mem_reg*/CLK}] \
  -user rv_fft_soc -description "pointer-protected async FIFO memory read (async_fifo interface.md 5)"
