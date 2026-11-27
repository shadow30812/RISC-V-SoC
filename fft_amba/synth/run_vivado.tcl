# run_vivado.tcl -- Vivado non-project out-of-context implementation of fft_top
# on Kintex-7 xc7k325tffg900-2 (run from the repository root):
#
#   vivado -mode batch -source synth/run_vivado.tcl -tclargs <outdir> <period_ns> [GENERIC=VAL ...]
#
# Produces utilization (flat + hierarchical), timing summary, critical path
# and a vectorless power estimate in <outdir>.
set outdir [lindex $argv 0]
set period [lindex $argv 1]
set generics [lrange $argv 2 end]
set part xc7k325tffg900-2
file mkdir $outdir

set fp [open synth/files.f r]; set files [split [string trim [read $fp]] "\n"]; close $fp
foreach f $files { read_verilog -sv $f }

set gopt {}
foreach g $generics { lappend gopt -generic $g }
synth_design -top fft_top -part $part -mode out_of_context {*}$gopt
create_clock -name clk -period $period [get_ports clk]
opt_design
place_design
phys_opt_design
route_design

report_utilization -file $outdir/utilization.txt
report_utilization -hierarchical -hierarchical_depth 4 -file $outdir/utilization_hier.txt
report_timing_summary -max_paths 5 -file $outdir/timing_summary.txt
report_timing -max_paths 1 -nworst 1 -file $outdir/critical_path.txt
set_switching_activity -default_toggle_rate 12.5 -default_static_probability 0.5
report_power -file $outdir/power.txt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
set fh [open $outdir/summary.txt w]
puts $fh "part $part"
puts $fh "period_ns $period"
puts $fh "wns_ns $wns"
puts $fh "generics $generics"
puts $fh "vivado [version -short]"
close $fh
