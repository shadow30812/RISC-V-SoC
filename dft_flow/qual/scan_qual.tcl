# scan_qual.tcl -- tool qualification (Project 9 Phase 0): does this OpenROAD insert scan chains into a
# Sky130 netlist? Input: Project 1's synthesized async_fifo (asic_flow/runs/fifo/synth/netlist.v).
set kit $::env(HOME)/eda/OpenROAD/test/sky130hd
set out $::env(QUAL_OUT)
read_lef $kit/sky130hd.tlef
read_lef $kit/sky130hd_std_cell.lef
read_liberty $::env(SKY130_LIB)
read_verilog ../../asic_flow/runs/fifo/synth/netlist.v
link_design async_fifo
create_clock -name wclk -period 4.0 [get_ports wclk]
create_clock -name rclk -period 4.0 [get_ports rclk]
set_clock_groups -asynchronous -group wclk -group rclk
set_dft_config -max_length 64 -clock_mixing no_mix
report_dft_config
scan_replace
report_dft_plan -verbose
execute_dft_plan
write_verilog $out/fifo_scan.v
puts "scan flops: [llength [get_cells -hier -filter {ref_name =~ *sdf* || ref_name =~ *sedf*}]]"
puts "all flops:  [llength [get_cells -hier -filter {ref_name =~ *df*}]]"
