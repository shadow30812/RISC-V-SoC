# Out-of-context timing constraint for fft_top (single clock).
# The period is replaced by run_vivado.tcl's -period argument when given.
create_clock -name clk -period 2.500 [get_ports clk]
