# A simulation netlist from a routed database (findings T15). OpenROAD can leave an internal net named like a
# port bit it no longer connects to (kf: the net "sram0__u_core.wa[1]" is driven by a gate and feeds buffers,
# while the port wa[1] is on the net "sram0__u_core.wa[17]"). In Verilog a port bit and a net of the same name are
# one wire, so write_verilog's netlist then has that wire driven twice. Here each such net is renamed before the
# netlist is written; connectivity is not changed and the database is not saved.
#   DFT_ODB=<routed.odb> DFT_OUT=<final_sim.v> openroad -no_init -exit dft_flow/scripts/sim_netlist.tcl
read_db $::env(DFT_ODB)
set block [ord::get_db_block]
set n 0
set c 0
foreach net [$block getNets] {
  set bt [$block findBTerm [$net getName]]
  if {$bt ne "NULL" && $bt ne ""} {
    set bn [$bt getNet]
    if {$bn eq "NULL" || [$bn getName] ne [$net getName]} {
      if {[llength [$net getITerms]] + [llength [$net getBTerms]] > 0} { incr c }
      $net rename "dft_ren_$n"
      incr n
    }
  }
}
puts "DFT_SIM_NETLIST renamed_nets=$n connected=$c"   ;# the others are empty nets left by scan stitching
write_verilog -remove_cells {sky130_fd_sc_hd__fill_*} $::env(DFT_OUT)   ;# as asic_flow/pnr.tcl writes final.v
