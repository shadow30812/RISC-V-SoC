#!/usr/bin/env bash
# Project 4 Phase H: implement the SoC with each v2.0 core at the published
# d_125_200 point (clk_cpu 125 MHz, clk_dsp 200 MHz, xc7k325tffg900-2), with
# that core's build of the fft_tone_n256 firmware. One run after another,
# 2 Vivado threads, low priority. Output: fpga/out/d_125_200_<core>/.
#   fpga/run_cores.sh [v2 v2m v2mc v2m_dma v2m_dma_sw]
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
VIVADO="${VIVADO:-$HOME/Vivado/2026.1/Vivado/bin/vivado}"
# PRECISE EN_M EN_C [EN_DMA COH]  (Project 5: v2m_dma = snoop coherency, v2m_dma_sw = software fences)
# PRECISE EN_M EN_C EN_DMA COH EN_KF  (Project 6: v2m_kf = v2m_dma + kf_accel, rv_fft_soc v2.1)
# ... EN_SDRAM SDRAM_DQ GRADE_7E  (Project 7: v2m_sdram = v2m_kf + sdram_ctrl, rv_fft_soc v2.2; fpga_top_sdram)
# ... EN_DEBUG  (Project 8: v2m_sdram_dbg = v2m_sdram + rv_debug JTAG debug, rv_fft_soc v2.3; fpga_top_sdram_dbg)
declare -A CFG=([v2]="1 0 0" [v2m]="1 1 0" [v2mc]="1 1 1" [v2m_dma]="1 1 0 1 0" [v2m_dma_sw]="1 1 0 1 1"
                [v2m_kf]="1 1 0 1 0 1" [v2m_sdram]="1 1 0 1 0 1 1 16 0" [v2m_sdram32]="1 1 0 1 0 1 1 32 1"
                [v2m_sdram_dbg]="1 1 0 1 0 1 1 16 0 1")
# firmware in the instruction / data RAM images (the DMA builds get a DMA test)
declare -A FW=([v2]="tests/gen/fft_tone_n256" [v2m]="tests/gen/fft_tone_n256" [v2mc]="tests/gen/fft_tone_n256"
               [v2m_dma]="tests/gen_dma/dma_poll_tone_n256" [v2m_dma_sw]="tests/gen_dma/dma_poll_tone_n256"
               [v2m_kf]="tests/kf/kf_open_loop" [v2m_sdram]="tests/sdram/sdram_fft_s2s"
               [v2m_sdram32]="tests/sdram/sdram_fft_s2s" [v2m_sdram_dbg]="tests/sdram/sdram_fft_s2s")
# the firmware build each run uses (both SDRAM widths run one image: the driver reads the width)
declare -A FWCORE=([v2m_sdram32]="v2m_sdram" [v2m_sdram_dbg]="v2m_sdram")
cores=("$@"); [ ${#cores[@]} -gt 0 ] || cores=(v2m v2mc)
fail=0
for c in "${cores[@]}"; do
  fw="sw/build/core_${FWCORE[$c]:-$c}/${FW[$c]}"
  out="fpga/out/d_125_200_$c"
  [ -f "$fw.hex" ] || { echo "$c: missing $fw.hex (SOC_CORE=$c python3 sw/build_fw.py)"; fail=$((fail + 1)); continue; }
  mkdir -p "$out"
  t0=$SECONDS
  nice -n 19 "$VIVADO" -mode batch -nojournal -nolog -source fpga/vivado/run_vivado.tcl \
      -tclargs "$out" 10.0 8.0 5 "$fw.hex" "$fw.data.hex" xc7k325tffg900-2 ${CFG[$c]} > "$out/vivado.log" 2>&1 || fail=$((fail + 1))
  echo "$c: $((SECONDS - t0)) s, $(grep -E '^(wns_cpu_ns|wns_dsp_ns|core) ' "$out/summary.txt" 2>/dev/null | tr '\n' ' ')"
done
[ $fail -eq 0 ]
