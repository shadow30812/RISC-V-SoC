# synth.tcl -- Yosys synthesis of one design to the SkyWater Sky130 HD standard
# cells (typical corner, tt_025C_1v80), the first step of the ASIC flow.
# Run from the workspace root (run.sh does this):
#
#   ASIC_DESIGN=fft yosys -m slang -c asic_flow/synth.tcl
#
# Environment: ASIC_DESIGN (a name in asic_flow/designs/), SKY130_LIB (tools_env.sh).
# Outputs in asic_flow/runs/<design>/synth/:
#   macros.txt      every memory cut out as an SRAM macro (name, words, bits, ports)
#   flop_mems.txt   every memory left in the netlist, built from flip-flops
#   sky130_stat.txt cell counts and area (um^2) from the liberty file
#   netlist.v       the mapped netlist for OpenROAD (asic_flow/pnr.tcl)
#
# Memories. The Sky130 kit installed here has no SRAM macro, so a memory is
# either built from flip-flops and multiplexers or cut out of the block. The
# rule: a memory that Vivado put in block RAM on the FPGA (selected by the
# design's macro_sel) is cut out, as an SRAM macro would be in a real chip.
# Its read data become inputs of the block and its address, data and enables
# become outputs; macros.txt counts its bits, and no area is claimed for it.
# Every other memory (register files, caches, predictor tables, small FIFOs)
# stays in the block as flip-flops.
yosys -import
set design $::env(ASIC_DESIGN)
set slang_opts {}
set macro_modules {}
source asic_flow/designs/$design.tcl
set lib $::env(SKY130_LIB)
set out asic_flow/runs/$design/synth
file mkdir $out

eval read_slang $files --top $top $generics $slang_opts
hierarchy -top $top
# coarse synthesis: word-level cells, memories still whole ($mem_v2)
synth -top $top -flatten -run begin:fine

# Cut out the macro memories, one by one
set fh [open $out/macros.txt w]
puts $fh "# memory cut out as an SRAM macro: name cell size(words) width(bits) bits read_ports write_ports"
# whole memory modules read as black boxes (designs/<d>.tcl macro_modules)
foreach mm $macro_modules {
  lassign $mm mod n words width bits
  puts $fh "$mod module:$mod x$n $words $width $bits - -"
  expose -evert -sep __ $top/t:$mod
}
# memories inside the design, picked by macro_sel
set macros {}
if {$macro_sel ne ""} {
  set sel [lmap s $macro_sel {expr {[string match %* $s] ? $s : "$top/$s"}}]
  tee -q -o $out/sel.txt select -list $top/t:\$mem_v2 {*}$sel %i
  set macros [split [string trim [read [set f [open $out/sel.txt r]]]] "\n"]; close $f
  file delete $out/sel.txt
}
set i 0
foreach m $macros {
  set cname [lindex [split $m /] end]
  set m [string map {[ ? ] ?} $m]   ;# [ ] are glob sets in a Yosys pattern
  tee -q -o $out/mem_$i.dump dump $m
  set d [read [set f [open $out/mem_$i.dump r]]]; close $f
  regexp {parameter \\SIZE (\d+)} $d -> size
  regexp {parameter \\WIDTH (\d+)} $d -> width
  regexp {parameter \\RD_PORTS (\d+)} $d -> rp
  regexp {parameter \\WR_PORTS (\d+)} $d -> wp
  puts $fh "sram$i $cname $size $width [expr {$size * $width}] $rp $wp"
  file delete $out/mem_$i.dump
  submod -name sram$i $m
  expose -evert -sep __ $top/t:sram$i
  delete sram$i
  incr i
}
close $fh
tee -q -o $out/flop_mems.txt select -list $top/t:\$mem_v2

# fine synthesis and mapping (as async_fifo/asic/yosys/synth_sky130.tcl)
synth -top $top -flatten -run fine:
# cells not for general logic mapping (OpenLane defaults)
set du {}
foreach c {*lpflow* *probe* *clkdly* *clkbuf* *clkinv* *dlygate* *dlymetal*} { lappend du -dont_use $c }
dfflibmap -liberty $lib {*}$du
abc -liberty $lib -D [expr {int($abc_period_ns * 1000)}] {*}$du
opt_clean -purge
setundef -zero
hilomap -singleton -hicell sky130_fd_sc_hd__conb_1 HI -locell sky130_fd_sc_hd__conb_1 LO
insbuf -buf sky130_fd_sc_hd__buf_2 A X
opt_clean -purge
check
tee -q -o $out/sky130_stat.txt stat -liberty $lib
write_verilog -noattr -noexpr -nohex -nodec $out/netlist.v
