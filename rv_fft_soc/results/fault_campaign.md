| Fault | Clock ratio | Skew (ps) | Runs | Flagged | Firmware | Scoreboard | Assertions | First flag (clk_cpu cycle) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| broken_binary_cdc | cpu_faster | 1000 | 6 | 6 | 0 | 0 | 6 | assertions 6304 |
| broken_binary_cdc | dsp_10x_slower | 1000 | 6 | 0 | 0 | 0 | 0 | - |
| broken_binary_cdc | dsp_faster | 1000 | 6 | 0 | 0 | 0 | 0 | - |
| broken_binary_cdc | cpu_faster | 3000 | 6 | 6 | 0 | 0 | 6 | assertions 6419 |
| broken_binary_cdc | dsp_10x_slower | 3000 | 6 | 0 | 0 | 0 | 0 | - |
| broken_binary_cdc | dsp_faster | 3000 | 6 | 6 | 0 | 0 | 6 | assertions 6038 |
| broken_sync_cdc | cpu_faster | 1000 | 6 | 0 | 0 | 0 | 0 | - |
| broken_sync_cdc | dsp_10x_slower | 1000 | 6 | 6 | 6 | 6 | 0 | firmware 13802, scoreboard 6825 |
| broken_sync_cdc | dsp_faster | 1000 | 6 | 0 | 0 | 0 | 0 | - |
| broken_sync_cdc | cpu_faster | 3000 | 6 | 0 | 0 | 0 | 0 | - |
| broken_sync_cdc | dsp_10x_slower | 3000 | 6 | 6 | 6 | 6 | 0 | firmware 13802, scoreboard 6825 |
| broken_sync_cdc | dsp_faster | 3000 | 6 | 0 | 0 | 0 | 0 | - |
| mmio2axil_double_issue | cpu_faster | - | 1 | 1 | 1 | 0 | 1 | assertions 1921, firmware 2950 |
| mmio2axil_double_issue | dsp_faster | - | 1 | 1 | 1 | 0 | 1 | assertions 1913, firmware 7075 |
| skewed_gray_cdc (control) | cpu_faster | 1000 | 6 | 0 | 0 | 0 | 0 | - |
| skewed_gray_cdc (control) | dsp_10x_slower | 1000 | 6 | 0 | 0 | 0 | 0 | - |
| skewed_gray_cdc (control) | dsp_faster | 1000 | 6 | 0 | 0 | 0 | 0 | - |
| skewed_gray_cdc (control) | cpu_faster | 3000 | 6 | 0 | 0 | 0 | 0 | - |
| skewed_gray_cdc (control) | dsp_10x_slower | 3000 | 6 | 0 | 0 | 0 | 0 | - |
| skewed_gray_cdc (control) | dsp_faster | 3000 | 6 | 0 | 0 | 0 | 0 | - |

Injected-fault runs flagged: 32 / 74; control runs flagged: 0 / 36.
