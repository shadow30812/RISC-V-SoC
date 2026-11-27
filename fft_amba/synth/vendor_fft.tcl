# vendor_fft.tcl -- Xilinx FFT LogiCORE (xfft v9.1) at settings matching
# fft_top, implemented out-of-context with the same flow as run_vivado.tcl.
#
#   vivado -mode batch -source synth/vendor_fft.tcl -tclargs <outdir> <period_ns> <N> <scaling>
#
# Settings: pipelined streaming I/O, 16-bit input, 16-bit phase factors,
# convergent rounding, natural-order output, multipliers/butterflies in
# DSP48 slices, scaling = unscaled (full growth, 25-bit output at N=256) or
# scaled.  Part xc7k325tffg900-2.
set outdir  [lindex $argv 0]
set period  [lindex $argv 1]
set n       [lindex $argv 2]
set scaling [lindex $argv 3]
set part xc7k325tffg900-2
file mkdir $outdir
file mkdir $outdir/ip
create_project -in_memory -part $part
create_ip -name xfft -vendor xilinx.com -library ip -version 9.1 -module_name xfft_cmp -dir $outdir/ip
set_property -dict [list \
  CONFIG.transform_length $n \
  CONFIG.implementation_options {pipelined_streaming_io} \
  CONFIG.data_format {fixed_point} \
  CONFIG.input_width {16} \
  CONFIG.phase_factor_width {16} \
  CONFIG.scaling_options $scaling \
  CONFIG.rounding_modes {convergent_rounding} \
  CONFIG.output_ordering {natural_order} \
  CONFIG.complex_mult_type {use_mults_performance} \
  CONFIG.butterfly_type {use_xtremedsp_slices} \
  CONFIG.target_clock_frequency [expr {int(1000.0 / $period)}] \
  ] [get_ips xfft_cmp]
generate_target all [get_ips xfft_cmp]
set fh [open $outdir/ip_config.txt w]
foreach p [lsort [list_property [get_ips xfft_cmp] CONFIG.*]] {
  puts $fh "$p [get_property $p [get_ips xfft_cmp]]"
}
close $fh
synth_design -top xfft_cmp -part $part -mode out_of_context
create_clock -name clk -period $period [get_ports aclk]
opt_design
place_design
phys_opt_design
route_design
report_utilization -file $outdir/utilization.txt
report_utilization -hierarchical -hierarchical_depth 2 -file $outdir/utilization_hier.txt
report_timing_summary -max_paths 5 -file $outdir/timing_summary.txt
report_timing -max_paths 1 -nworst 1 -file $outdir/critical_path.txt
set_switching_activity -default_toggle_rate 12.5 -default_static_probability 0.5
report_power -file $outdir/power.txt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
set fh [open $outdir/summary.txt w]
puts $fh "part $part"
puts $fh "period_ns $period"
puts $fh "wns_ns $wns"
puts $fh "generics N=$n scaling=$scaling"
puts $fh "vivado [version -short]"
close $fh
