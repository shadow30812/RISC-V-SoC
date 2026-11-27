# synth.tcl -- Yosys synthesis of fft_top (run from the repository root).
#
#   yosys -m slang -c synth/synth.tcl
#   FFT_GENERICS="-G LOG2_N=10 -G W_INT=22" FFT_OUT=synth/out/x yosys -m slang -c synth/synth.tcl
#
# Two views of the same elaborated design (SystemVerilog frontend: yosys-slang):
#   coarse : after proc/opt/wreduce/memory -nomap -- word-level datapath
#            statistics (multipliers with their widths, memories and their
#            bits, flip-flop bits) independent of any technology
#   xc7    : synth_xilinx -family xc7 -- LUT / FF / DSP48E1 / RAMB estimates
# Yosys has no timing engine for this flow; Fmax comes from Vivado
# (synth/run_vivado.tcl).
yosys -import
set generics [expr {[info exists ::env(FFT_GENERICS)] ? $::env(FFT_GENERICS) : ""}]
set out      [expr {[info exists ::env(FFT_OUT)] ? $::env(FFT_OUT) : "synth/out/default"}]
file mkdir $out
set fp [open synth/files.f r]; set files [split [string trim [read $fp]] "\n"]; close $fp

eval read_slang $files --top fft_top $generics
hierarchy -top fft_top
design -save elab

yosys proc; flatten; opt -full; wreduce; memory -nomap; opt -full
tee -q -o $out/yosys_coarse_stat.txt stat -width

design -load elab
synth_xilinx -top fft_top -family xc7 -flatten
tee -q -o $out/yosys_xc7_stat.txt stat -width
