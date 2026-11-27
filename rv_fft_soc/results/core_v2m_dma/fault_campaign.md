| Fault | Clock ratio | Skew (ps) | Runs | Flagged | Firmware | Scoreboard | Assertions | First flag (clk_cpu cycle) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| broken_binary_cdc (DMA) | cpu_faster | 3000 | 3 | 3 | 0 | 0 | 3 | assertions 3440 |
| broken_binary_cdc (DMA) | dsp_10x_slower | 3000 | 3 | 0 | 0 | 0 | 0 | - |
| broken_binary_cdc (DMA) | dsp_faster | 3000 | 3 | 3 | 0 | 0 | 3 | assertions 2830 |
| broken_sync_cdc (DMA) | cpu_faster | 3000 | 3 | 0 | 0 | 0 | 0 | - |
| broken_sync_cdc (DMA) | dsp_10x_slower | 3000 | 3 | 3 | 3 | 3 | 0 | firmware 11648, scoreboard 5915 |
| broken_sync_cdc (DMA) | dsp_faster | 3000 | 3 | 0 | 0 | 0 | 0 | - |
| dma_drop_wlast | cpu_faster | - | 2 | 2 | 2 | 0 | 2 | assertions 3635, firmware 4525 |
| dma_drop_wlast | dsp_faster | - | 2 | 2 | 2 | 0 | 2 | assertions 2930, firmware 3819 |
| dma_reissue | cpu_faster | - | 2 | 2 | 2 | 0 | 0 | firmware 4931 |
| dma_reissue | dsp_faster | - | 2 | 2 | 2 | 0 | 0 | firmware 4093 |
| skewed_gray_cdc (DMA) (control) | cpu_faster | 3000 | 3 | 0 | 0 | 0 | 0 | - |
| skewed_gray_cdc (DMA) (control) | dsp_10x_slower | 3000 | 3 | 0 | 0 | 0 | 0 | - |
| skewed_gray_cdc (DMA) (control) | dsp_faster | 3000 | 3 | 0 | 0 | 0 | 0 | - |

Injected-fault runs flagged: 17 / 26; control runs flagged: 0 / 9.
