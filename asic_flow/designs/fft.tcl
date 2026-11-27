# Project 2: fft_amba fft_top, N = 256, W_INT = 22 (the default build)
set fp [open fft_amba/synth/files.f r]; set files [lmap f [split [string trim [read $fp]] "\n"] {string cat fft_amba/$f}]; close $fp
set top       fft_top
set generics  {}
set macro_sel "n:*g_block* n:*u_reorder* %u"   ;# what Vivado put in block RAM: the
# stage-0 delay line (128 words, the g_block branch of sdp_ram) and the reorder buffer
set abc_period_ns 10.0   ;# the netlist in runs/fft/synth was mapped with this
set clocks    {{clk clk 11.0}}   ;# 10 ns: -0.40 ns WNS post-route (runs/fft/pnr_v1), -0.57 ns before detailed routing
set core_util 40
