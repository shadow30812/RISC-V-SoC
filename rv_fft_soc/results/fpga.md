| Run | clk_cpu target / WNS / Fmax | clk_dsp target / WNS / Fmax | Both met | LUT | FF | RAMB36 | RAMB18 | DSP |
| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| a_125_250 | 125.0 MHz / +0.268 ns / 129.3 MHz | 250.0 MHz / -0.091 ns / 244.4 MHz | no | 6239 | 4724 | 9 | 4 | 28 |
| b_150_240 | 149.99 MHz / -0.570 ns / 138.2 MHz | 239.98 MHz / +0.083 ns / 244.9 MHz | no | 6332 | 4740 | 9 | 4 | 28 |
| c_120_240 | 120.0 MHz / +0.300 ns / 124.5 MHz | 239.98 MHz / -0.065 ns / 236.3 MHz | no | 6231 | 4683 | 9 | 4 | 28 |
| d_125_200 | 125.0 MHz / +0.263 ns / 129.2 MHz | 200.0 MHz / +0.499 ns / 222.2 MHz | yes | 6221 | 4159 | 9 | 4 | 28 |

Per-block utilization, run d_125_200:

| Block | LUT | logic LUT | LUTRAM | SRL | FF | RAMB36 | RAMB18 | DSP |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| rv32i_core | 2626 | 2102 | 524 | 0 | 962 | 8 | 0 | 0 |
| mmio2axil | 15 | 15 | 0 | 0 | 141 | 0 | 0 | 0 |
| axil_interconnect | 237 | 237 | 0 | 0 | 182 | 0 | 0 | 0 |
| axil_spi | 83 | 83 | 0 | 0 | 149 | 0 | 0 | 0 |
| axil_timer | 122 | 122 | 0 | 0 | 293 | 0 | 0 | 0 |
| axil2axis_tx | 14 | 14 | 0 | 0 | 51 | 0 | 0 | 0 |
| TX axis_async_fifo | 54 | 30 | 24 | 0 | 40 | 0 | 0 | 0 |
| RX axis_async_fifo | 277 | 101 | 176 | 0 | 72 | 0 | 0 | 0 |
| axil_cdc (5 FIFOs) | 68 | 28 | 40 | 0 | 80 | 0 | 0 | 0 |
| fft_top | 2490 | 2342 | 34 | 114 | 2142 | 1 | 4 | 28 |
| **soc_top total** | 6018 | 5106 | 798 | 114 | 4158 | 9 | 4 | 28 |
