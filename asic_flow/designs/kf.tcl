# Project 6: kf_accel kf_top, W = 18, 4 lanes, 256-word banks (the FPGA build)
set files     [concat fft_amba/rtl/axi_lite_slave.sv [lmap f {kf_arith kf_core kf_top} {string cat kf_accel/rtl/$f.sv}]]
set top       kf_top
set generics  {-G W=18 -G LANES=4 -G DEPTH=256}
set macro_sel "n:*g_bank*"          ;# the 12 scratchpad banks (4 banks x 3 read copies) Vivado put in RAMB18
set abc_period_ns 15.0
set clocks    {{clk clk 15.0}}
set core_util 40
