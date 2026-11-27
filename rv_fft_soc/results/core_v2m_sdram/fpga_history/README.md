# Earlier FPGA builds of the v2.2 SoC (Project 7, Phase 12)

Kept because `fpga/run_cores.sh` overwrites `fpga/out/`. Kintex-7 xc7k325tffg900-2, clk_cpu 125 MHz.

| Files | Build | clk_cpu worst slack | SDRAM pins: out setup / out hold / in setup / in hold (ns) |
| --- | --- | ---: | --- |
| `1_single_stage_x16_*` | single-cycle scheduler, DQ enable one fabric flop, device clock phase 292.5 degrees | -27.619 | 4.113 / -1.428 / -0.883 / 11.382 |
| `1_single_stage_x32_summary.txt` | the same, x32 | -11.591 | in the file |
| `2_phase292_x16_*` | three-stage scheduler (postmortem #8, #9), one enable flop per pin (not placed in the IOBs: stored active high, an inverter sat before each pin), phase 292.5 degrees | -0.883 (the read setup); inside the FPGA -0.043 on 3 endpoints, kf_accel's scratchpad address path (+0.099 in v2.1) | 0.991 / -0.177 / -0.883 / 3.382 |

From the second build the shipped one moved the device clock 2 ns earlier (202.5 degrees) and stored the enable
active low. Result (`results/fpga_sdram.md`): x16 clk_cpu +0.125 ns, pins 2.113 / 0.572 / 1.117 / 1.382, 69 of 69
flops packed; x32 clk_cpu +0.128 ns, pins 2.120 / 0.557 / 1.072 / 1.388, 119 of 119.
