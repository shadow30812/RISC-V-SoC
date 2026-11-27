# synth_sky130.tcl -- Yosys synthesis of async_fifo to the SkyWater Sky130 HD
# standard-cell library (typical corner, tt_025C_1v80). Run from the repository
# root with the yosys-slang frontend:
#
#   AFIFO_GENERICS="-G DATA_WIDTH=32 -G ADDR_WIDTH=4" AFIFO_OUT=asic/out/d32_a4 \
#     yosys -m slang -c asic/yosys/synth_sky130.tcl
#
# Environment: SKY130_LIB (tools_env.sh), AFIFO_TOP (default async_fifo),
# AFIFO_GENERICS, AFIFO_OUT, AFIFO_PERIOD_PS (ABC delay target, default 2000).
#
# Outputs in AFIFO_OUT:
#   pre_map_stat.txt   word-level statistics before technology mapping
#                      (memories, flip-flop bits, inferred latches)
#   sky130_stat.txt    cell counts and area (um^2) from the liberty file
#   netlist.v          mapped netlist for OpenSTA (asic/opensta/run_sta.tcl)
#
# Memory implementation: Sky130 has no compiled RAM macro in this flow, so the
# 2^ADDR_WIDTH x DATA_WIDTH array is mapped to flip-flops plus read muxes
# (memory_map). That is the honest small-FIFO ASIC baseline; a register-file
# macro would be the alternative for deep FIFOs.
yosys -import
set lib      $::env(SKY130_LIB)
set top      [expr {[info exists ::env(AFIFO_TOP)] ? $::env(AFIFO_TOP) : "async_fifo"}]
set generics [expr {[info exists ::env(AFIFO_GENERICS)] ? $::env(AFIFO_GENERICS) : ""}]
set out      [expr {[info exists ::env(AFIFO_OUT)] ? $::env(AFIFO_OUT) : "asic/out/default"}]
set period   [expr {[info exists ::env(AFIFO_PERIOD_PS)] ? $::env(AFIFO_PERIOD_PS) : 2000}]
file mkdir $out

set fp [open sim/files_rtl.f r]; set files [split [string trim [read $fp]] "\n"]; close $fp
set files [string map {"../" ""} $files]

eval read_slang $files --top $top $generics
hierarchy -top $top
synth -top $top -flatten -run begin:fine
tee -q -o $out/pre_map_stat.txt stat -width
tee -q -a $out/pre_map_stat.txt select -count t:\$dlatch* t:\$adlatch* t:\$sr t:\$dlatchsr
synth -top $top -flatten -run fine:
# Cells that are not for general logic mapping (low-power isolation / keepers,
# probe pads, clock-only cells), as excluded by the OpenLane defaults
set dont_use {*lpflow* *probe* *clkdly* *clkbuf* *clkinv* *dlygate* *dlymetal*}
set du {}
foreach c $dont_use { lappend du -dont_use $c }
dfflibmap -liberty $lib {*}$du
abc -liberty $lib -D $period {*}$du
opt_clean -purge
setundef -zero
hilomap -hicell sky130_fd_sc_hd__conb_1 HI -locell sky130_fd_sc_hd__conb_1 LO
tee -q -o $out/sky130_stat.txt stat -liberty $lib
write_verilog -noattr -noexpr $out/netlist.v
