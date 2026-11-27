# DMA frame model (prediction, before the DMA exists)

scripts/dma_model.py; inputs results/bench/cycle_breakdown.json and mmio_latency.json (v1.0 measurements). Cycles are clk_cpu cycles per frame.

| N | ratio | PIO (measured) | DMA (predicted) | speedup (pred.) | FFT-limited bound | fraction of bound | streaming bound at 125 MHz (frames/s) |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 64 | dsp_faster | 1932 | 244.0 | 7.92x | 18.7x | 0.423 | 976,562 |
| 64 | near_equal | 1932 | 286.0 | 6.75x | 9.3x | 0.726 | 600,962 |
| 64 | cpu_faster | 1982 | 465.0 | 4.26x | 5.2x | 0.82 | 325,182 |
| 64 | dsp_10x_slower | 2677 | 2175.0 | 1.23x | 1.3x | 0.947 | 60,386 |
| 64 | dsp_10x_faster | 1932 | 211.2 | 9.15x | 34.7x | 0.264 | 976,562 |
| 256 | dsp_faster | 7318 | 720.0 | 10.16x | 18.9x | 0.538 | 244,141 |
| 256 | near_equal | 7435 | 856.9 | 8.68x | 9.5x | 0.913 | 160,483 |
| 256 | cpu_faster | 7638 | 1519.9 | 5.03x | 5.3x | 0.948 | 86,848 |
| 256 | dsp_10x_slower | 9863 | 7855.0 | 1.26x | 1.3x | 0.966 | 16,129 |
| 256 | dsp_10x_faster | 7308 | 613.6 | 11.91x | 94.3x | 0.126 | 244,141 |
| 1024 | dsp_faster | 29120 | 2628.0 | 11.08x | 19.1x | 0.58 | 61,035 |
| 1024 | near_equal | 29598 | 3148.3 | 9.4x | 9.6x | 0.979 | 40,713 |
| 1024 | cpu_faster | 30413 | 5754.2 | 5.29x | 5.4x | 0.979 | 22,032 |
| 1024 | dsp_10x_slower | 38741 | 30655.0 | 1.26x | 1.3x | 0.972 | 4,092 |
| 1024 | dsp_10x_faster | 28816 | 2224.0 | 12.96x | 94.3x | 0.137 | 61,035 |

Parts of the N = 256, dsp_faster frame: setup 48.0, input 256.0, pipeline 131.5, output 256.0, crossing 4.5, done 24
