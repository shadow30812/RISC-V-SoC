# layout_images.tcl -- picture of a routed design. No display needed:
#   ASIC_DESIGN=fifo openroad -no_init -exit asic_flow/layout_images.tcl
# Writes asic_flow/img/<design>_layout.png (the whole die, 900 pixels wide) and, for the
# FIFO, a close-up (40 x 40 um) where single cells and wires can be told apart.
set design $::env(ASIC_DESIGN)
read_db asic_flow/runs/$design/pnr/routed.odb
set die [[ord::get_db_block] getDieArea]
set w_um [expr {([$die xMax] - [$die xMin]) / 1000.0}]
save_image -resolution [expr {$w_um / 900.0}] asic_flow/img/${design}_layout.png
if {$design eq "fifo"} {
  save_image -area {100 100 140 140} -resolution 0.05 asic_flow/img/fifo_closeup.png
}
