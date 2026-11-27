# constraints.sdc -- OpenSTA constraints for the Sky130 netlist of async_fifo.
# Variables set by run_sta.tcl: wclk_period, rclk_period (ns).
#
# Each clock domain is timed on its own. The cross-domain paths (Gray pointer
# register -> first synchronizer flop) carry a max delay of min(Tw, Tr), the
# ASIC counterpart of the FPGA set_max_delay -datapath_only; they are reported
# separately by run_sta.tcl and are excluded from the per-domain Fmax.
create_clock -name wclk -period $wclk_period [get_ports wclk]
create_clock -name rclk -period $rclk_period [get_ports rclk]
set_clock_groups -asynchronous -group {wclk} -group {rclk}
set_input_delay 0 -clock wclk [get_ports {winc wdata[*] wrst_n}]
set_input_delay 0 -clock rclk [get_ports {rinc rrst_n}]
set_load 0.01 [all_outputs]
