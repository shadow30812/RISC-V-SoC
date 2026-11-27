# constraints_jtag.xdc -- the JTAG debug module of rv_fft_soc v2.3 (fpga_top_sdram_dbg, EN_DEBUG = 1;
# rv_debug spec 5.4). Sourced by run_vivado.tcl after constraints.xdc, which defines the MMCM clocks.
#
# TCK. A 30 MHz clock (33.333 ns) on a general-purpose pin: a JTAG probe's TCK is slow and the board may not
# route it to a clock-capable pin, so the pin-to-BUFG route is allowed to use general routing
# (CLOCK_DEDICATED_ROUTE FALSE; the clock insertion delay then counts against the pin timing below, which is
# what the reports check). TCK is asynchronous to clk_cpu and clk_dsp. As in constraints.xdc there is NO
# set_clock_groups: every TCK <-> clk_cpu path is one of the two DMI FIFOs, bounded below exactly like the
# SoC's seven FIFOs (a clock-group exception would override those max-delay bounds).
#
# Pin timing: board assumptions, stated and not measured (no board in this project). The probe changes
# TMS / TDI on the falling edge of its TCK and samples TDO on the rising edge (IEEE 1149.1); the TAP samples
# TMS / TDI on the rising edge and launches TDO on the falling edge (jtag_tap.sv). Assumed: TMS / TDI valid
# 0..5 ns after the probe's falling edge at the FPGA pin (probe output delay plus cable and trace), and the
# probe needs TDO 5 ns before its rising edge (input setup plus the way back), 0 ns hold. Half a TCK period
# (16.7 ns) is available on each path.
#
# Crossings (rv_debug dmi_cdc.sv: two Project 1 async_fifo instances, depth 2, SYNC_STAGES 2):
#   u_req  TCK -> clk_cpu (DMI requests), u_resp clk_cpu -> TCK (responses).
#   Gray pointers: set_max_delay -datapath_only + set_bus_skew of min(T_tck, T_cpu) from the source pointer
#   flops (derived from the capture flops: Project 1 bug B3) to the first synchronizer stage; FIFO memory
#   read: one read-domain period (constraints.xdc header).
# Resets: trst_n and the TCK-domain rst_sync input reach only asynchronous clear pins (assertion
# asynchronous, release synchronized). ndmreset is a clk_cpu flop that holds both SoC reset synchronizers
# (soc_top: sys_arst_n = ext_rst_n & !ndmreset): its paths to their asynchronous clear pins are reset
# assertions, released through the synchronizers, so they are false paths. No other path is excepted.

set tck_period 33.333
create_clock -name tck -period $tck_period [get_ports tck]
set_property CLOCK_DEDICATED_ROUTE FALSE [get_nets -of_objects [get_ports tck]]
set clk_tck [get_clocks tck]

set_input_delay  -clock $clk_tck -clock_fall -max 5.0 [get_ports {tms tdi}]
set_input_delay  -clock $clk_tck -clock_fall -min 0.0 [get_ports {tms tdi}]
set_output_delay -clock $clk_tck -max  5.0 [get_ports tdo]
set_output_delay -clock $clk_tck -min  0.0 [get_ports tdo]
set_false_path -from [get_ports trst_n]

set bound_tck [expr {min($tck_period, $t_cpu)}]
set dbg_fifos [list \
  u_soc/*u_debug/u_cdc/u_req   $clk_cpu $t_cpu \
  u_soc/*u_debug/u_cdc/u_resp  $clk_tck $tck_period ]
foreach {fifo rclk t_read} $dbg_fifos {
  foreach sync {u_sync_w2r u_sync_r2w} {
    set cap [get_cells -quiet -hier -filter "NAME =~ ${fifo}/${sync}/sync_pipeline_reg\[0\]*"]
    if {[llength $cap] == 0} { error "constraints_jtag.xdc: no capture flops for ${fifo}/${sync}" }
    set src [get_cells -of_objects [all_fanin -flat -startpoints_only \
               [get_pins -of_objects $cap -filter {REF_PIN_NAME == D}]]]
    set_max_delay -datapath_only -from $src -to $cap $bound_tck
    set_bus_skew                 -from $src -to $cap $bound_tck
    lappend cdc_cells_report "${fifo}/${sync}: [llength $src] launch, [llength $cap] capture"
  }
  set mem [get_cells -quiet -hier -filter "NAME =~ ${fifo}/u_fifo_mem/mem_reg*"]
  if {[llength $mem] > 0} {
    set_max_delay -datapath_only -from $mem -to $rclk $t_read
  }
  lappend cdc_cells_report "${fifo}/u_fifo_mem: [llength $mem] memory cells"
}

set ndm [get_cells -quiet -hier -filter {NAME =~ u_soc/*u_debug/u_dm/ndmreset_reg* && PRIMITIVE_GROUP == FLOP_LATCH}]
if {[llength $ndm] != 1} { error "constraints_jtag.xdc: expected one ndmreset flop, found [llength $ndm]" }
set soc_rst_clr [get_pins -of_objects [get_cells -hier -filter {NAME =~ u_soc/u_rst_cpu/sync_chain_reg* || NAME =~ u_soc/u_rst_dsp/sync_chain_reg*}] \
                   -filter {REF_PIN_NAME == CLR || REF_PIN_NAME == PRE}]
set_false_path -from $ndm -to $soc_rst_clr
lappend cdc_cells_report "ndmreset: 1 flop -> [llength $soc_rst_clr] reset synchronizer clear pins (false path)"

# Waivers. The first build (fpga/out/d_125_200_v2m_sdram_dbg, 2026-11-15) reported 48 critical CDC
# endpoints of three kinds. Each is the intended structure, so each is waived narrowly and listed by
# report_cdc -details (Waived):
#  CDC-13 (32 endpoints) u_req memory -> u_resp memory. The debug module answers a DMI request in the
#    cycle it reads it (dm_top: req_rinc = resp_winc = dmi_valid), so the response word is a mux addressed
#    by bits of the request word. That word comes from the request FIFO's memory, written in the TCK
#    domain, and is read only after its write pointer has crossed SYNC_STAGES clk_cpu flops (the CDC-1
#    argument above, and the path has the same one-period datapath-only bound). Vivado calls it CDC-13
#    only because the endpoint is the response FIFO's LUTRAM write port, not a flop.
#  CDC-10 (1 endpoint) ndmreset -> u_rst_dsp. The clk_dsp reset synchronizer's asynchronous input is
#    ext_rst_n & !ndmreset (soc_top), one LUT. A glitch on it can only assert a reset, and only while one
#    of the two inputs is changing toward or away from reset; release is synchronized inside rst_sync.
#    The same gate feeds u_rst_cpu, but there it is in the same clock domain.
#  CDC-7 (15 endpoints) trst_n -> the TAP's flops. IEEE 1149.1 makes TRST* asynchronous, and a probe
#    releases it with TCK stopped, so the release needs no synchronizer. tck_rst_n, the other TAP reset,
#    is synchronized (rv_debug_top u_rst_tck).
create_waiver -type CDC -id {CDC-13} \
  -from [get_pins -hier -filter {NAME =~ u_soc/*u_debug/u_cdc/u_req/u_fifo_mem/mem_reg*/CLK}] \
  -to   [get_pins -hier -filter {NAME =~ u_soc/*u_debug/u_cdc/u_resp/u_fifo_mem/mem_reg*/* && DIRECTION == IN}] \
  -user rv_debug -description "DMI request answered in the cycle it is read; the request word is pointer-protected FIFO memory (constraints_jtag.xdc)"
create_waiver -type CDC -id {CDC-10} \
  -from [get_pins -of_objects $ndm -filter {REF_PIN_NAME == C}] \
  -to   [get_pins -hier -filter {NAME =~ u_soc/u_rst_dsp/sync_chain_reg*/CLR}] \
  -user rv_debug -description "ext_rst_n & !ndmreset: reset assertion gate before rst_sync, release synchronized (constraints_jtag.xdc)"
create_waiver -type CDC -id {CDC-7} \
  -from [get_ports trst_n] \
  -to   [get_pins -hier -filter {NAME =~ u_soc/*u_debug/u_dtm/u_tap/* && (REF_PIN_NAME == CLR || REF_PIN_NAME == PRE)}] \
  -user rv_debug -description "JTAG TRST* is asynchronous (IEEE 1149.1), released with TCK stopped (constraints_jtag.xdc)"
