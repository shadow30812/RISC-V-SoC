# Project 8: rv_debug_top (JTAG TAP + DTM, DMI crossing, debug module, system bus router), defaults:
# IDCODE 0x1000_8001, DTM_IDLE 2, RAM_ADDR_WIDTH 12 (16 KB instruction RAM view), SYNC_STAGES 2.
# The two DMI FIFOs (Project 1 async_fifo, depth 2) stay as flip-flops, as on the FPGA (LUTRAM there).
set files     [lmap f {gray_pkg cdc_sync fifo_mem wptr_full rptr_empty async_fifo rst_sync} {string cat async_fifo/rtl/$f.sv}]
lappend files {*}[lmap f {jtag_tap dtm dmi_cdc dm_top sba_router rv_debug_top} {string cat rv_debug/rtl/$f.sv}]
set top       rv_debug_top
set generics  {}
set macro_sel ""
# clk: the core's Sky130 clock (designs/rv32.tcl: 15 ns); tck: 30 MHz, the FPGA constraint (constraints_jtag.xdc)
set abc_period_ns 15.0
set clocks    {{clk clk 15.0} {tck tck 33.333}}
set core_util 40
set io_groups {{tck {tms tdi trst_n tdo}} {clk {ext_rst_n rst_n halt_req resume_req hart_* reg_* ndmreset imem_* m_axi_* m_axil_*}}}
