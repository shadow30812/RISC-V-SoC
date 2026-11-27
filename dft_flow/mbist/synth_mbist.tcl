# synth_mbist.tcl (yosys -m slang -c) -- the MBIST controller on Sky130 HD at one memory geometry, with the same
# steps and liberty as asic_flow/synth.tcl, so its area compares with the designs it would test.
#   MBIST_WORDS=256 MBIST_DW=44 MBIST_PERIOD=11.0 MBIST_OUT=<dir> yosys -m slang -c dft_flow/mbist/synth_mbist.tcl
yosys -import
set lib $::env(SKY130_LIB)
set out $::env(MBIST_OUT)
file mkdir $out
read_slang dft_flow/mbist/march_pkg.sv dft_flow/mbist/mbist_ctrl.sv --top mbist_ctrl \
  -G WORDS=$::env(MBIST_WORDS) -G DW=$::env(MBIST_DW)
hierarchy -top mbist_ctrl
synth -top mbist_ctrl -flatten
set du {}
foreach c {*lpflow* *probe* *clkdly* *clkbuf* *clkinv* *dlygate* *dlymetal*} { lappend du -dont_use $c }
dfflibmap -liberty $lib {*}$du
abc -liberty $lib -D [expr {int($::env(MBIST_PERIOD) * 1000)}] {*}$du
opt_clean -purge
tee -o $out/stat.txt stat -liberty $lib
write_verilog -noattr $out/netlist.v
