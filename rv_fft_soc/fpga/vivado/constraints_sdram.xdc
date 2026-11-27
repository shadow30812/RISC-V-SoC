# constraints_sdram.xdc -- the SDRAM pins of fpga_top_sdram (rv_fft_soc v2.2, Project 7 Phase 12). Sourced by
# run_vivado.tcl after constraints.xdc when the SDRAM build is selected.
#
# No board exists for this design, so the pin timing is checked against the MT48LC16M16A2 data sheet under
# a stated board assumption: the device clock and every other SDRAM trace are matched, BOARD_NS = 0.5 ns
# each way (about 7 cm of FR-4). Device numbers (data sheet Table 12 / 13, the same for -6A and -7E at
# CL 3): command, address and data-in setup tAS = tCMS = tDS = 1.5 ns, hold tAH = tCMH = tDH = 0.8 ns;
# read data valid tAC = 5.4 ns after a clock edge, held tOH = 3.0 ns after the next one.
#
# Clocking (fpga_top_sdram.sv): the controller launches from and captures into IOB flops on clk_cpu; the
# device clock is clk_cpu shifted by 202.5 degrees (4.5 ns at 125 MHz, fpga_top_sdram.sv says why), forwarded
# through an ODDR; the tool adds each path's real I/O delays.
#   Outputs: a pin launched at clk_cpu edge E is registered at the next device edge. With matched
#   traces the board adds the same delay to clock and data, so the device requirements apply at the
#   FPGA's pins unchanged: -max = setup, -min = -hold, relative to the forwarded clock.
#   Inputs: read data leaves the device tAC after its clock edge and comes back over the board, so at the
#   FPGA's pins it is valid from BOARD + tAC + BOARD (max) and stays until BOARD + tOH + BOARD (min) after
#   the forwarded clock's edge at the FPGA pin. The controller captures it on the second clk_cpu edge after
#   that launch (the device edge sits 4.5 ns into a clk_cpu cycle; sdram_backend.sv's capture delay
#   CL + 3 + RD_EXTRA was written for exactly this edge): a multicycle path of 2. The hold check stays where
#   -setup 2 puts it (one clk_cpu period before that capture edge): it then compares the NEXT device edge's
#   data with the same capture edge, which is the real hazard, because the capture flop samples every cycle.
#   (A first version added -hold 1, which moved the check a period further back and made it meaningless.)

set BOARD_NS 0.5
set T_SU 1.5
set T_H 0.8
set T_AC 5.4
set T_OH 3.0

create_generated_clock -name sdram_clk_out -source [get_pins u_oddr_clk/C] -multiply_by 1 [get_ports sdram_clk]

set sd_out [get_ports {sdram_cke sdram_cs_n sdram_ras_n sdram_cas_n sdram_we_n sdram_ba[*] sdram_a[*] sdram_dqm[*] sdram_dq[*]}]
set_output_delay -clock sdram_clk_out -max $T_SU $sd_out
set_output_delay -clock sdram_clk_out -min [expr {-$T_H}] $sd_out

set sd_in [get_ports {sdram_dq[*]}]
set_input_delay -clock sdram_clk_out -max [expr {$BOARD_NS + $T_AC + $BOARD_NS}] $sd_in
set_input_delay -clock sdram_clk_out -min [expr {$BOARD_NS + $T_OH + $BOARD_NS}] $sd_in
set_multicycle_path -setup 2 -from [get_clocks sdram_clk_out] -to [get_clocks -of_objects [get_pins u_mmcm/CLKOUT0]]
