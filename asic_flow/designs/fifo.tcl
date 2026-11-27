# Project 1: async_fifo, 32-bit data x 16 words (the Phase 1 Sky130 configuration, d32_a4)
set files     [lmap f {gray_pkg cdc_sync fifo_mem wptr_full rptr_empty async_fifo} {string cat async_fifo/rtl/$f.sv}]
set top       async_fifo
set generics  {-G DATA_WIDTH=32 -G ADDR_WIDTH=4}
set macro_sel ""                    ;# the 512-bit array stays as flip-flops (it did on the FPGA too: LUTRAM)
set abc_period_ns 4.0
# clocks: name port period_ns; the two domains are asynchronous
set clocks    {{wclk wclk 4.0} {rclk rclk 4.0}}
set core_util 40
# which clock times which ports
set io_groups {{wclk {wrst_n winc wdata* wfull wr_level*}} {rclk {rrst_n rinc rdata* rempty rd_level*}}}
