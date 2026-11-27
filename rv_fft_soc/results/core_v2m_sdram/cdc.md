report_cdc, run d_125_200_v2m_sdram32:

| Source | Destination | Type | Exception | Endpoints | Safe | Unsafe | Unknown | No ASYNC_REG |
| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| clk_dsp_mmcm | clk_cpu_mmcm | Safely Timed | Max Delay Datapath Only | 123 | 123 | 0 | 0 | 0 |
| clk_cpu_mmcm | clk_dsp_mmcm | Safely Timed | Max Delay Datapath Only | 109 | 109 | 0 | 0 | 0 |
| input port clock | clk_cpu_mmcm | No Common Primary Clock | False Path | 1 | 1 | 0 | 0 | 0 |
| sdram_clk_out | clk_cpu_mmcm | Safely Timed | None | 32 | 32 | 0 | 0 | 0 |
| input port clock | clk_dsp_mmcm | No Common Primary Clock | False Path | 1 | 1 | 0 | 0 | 0 |

| Rule | Severity | Count | Description |
| --- | --- | ---: | --- |
| CDC-3 | Info | 24 | 1-bit synchronized with ASYNC_REG property |
| CDC-6 | Warning | 4 | Multi-bit synchronized with ASYNC_REG property |
| CDC-9 | Info | 2 | Asynchronous reset synchronized with ASYNC_REG property |
| CDC-15 | Warning | 184 | Clock enable controlled CDC structure detected |

Waived: {'CDC-1': 3} (CDC-1 on FIFO memory reads, fpga/vivado/constraints.xdc). Pointer buses constrained: 14 of 14. Signed off: yes.
