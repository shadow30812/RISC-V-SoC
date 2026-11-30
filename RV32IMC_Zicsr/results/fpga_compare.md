| Run | Part | Config | WNS @ 150 MHz (ns) | Fmax (MHz) | Levels | Slice LUTs (logic / mem) | FF | DSP | BRAM tiles | Power total / dyn (W) |
|---|---|---|---|---|---|---|---|---|---|---|
| v1.0 | xc7k325tfbv900-3 | pre-ISA RTL (fpga/out/v1.0/src), RAM 4 KB + 4 KB | +1.028 | 177.4 | 11 | 2078 (1554 / 524) | 1030 | 0 | 2 | 0.203 / 0.045 |
| v1.0_ffg | xc7k325tffg900-2 | pre-ISA RTL, RAM 4 KB + 4 KB | +0.573 | 164.1 | 10 | 2081 (1557 / 524) | 1030 | 0 | 2 | 0.204 / 0.046 |
| v1.1 | xc7k325tfbv900-3 | full RV32I, RAM 4 KB + 4 KB | +0.173 | 154.0 | 13 | 2725 (2201 / 524) | 1077 | 0 | 2 | 0.186 / 0.028 |
| v1.1_ffg | xc7k325tffg900-2 | full RV32I, RAM 4 KB + 4 KB | +0.117 | 152.7 | 17 | 2731 (2207 / 524) | 1077 | 0 | 2 | 0.186 / 0.028 |
| v1.1_aw11 | xc7k325tfbv900-3 | full RV32I, RAM 8 KB + 8 KB | +0.183 | 154.2 | 15 | 2715 (2191 / 524) | 1078 | 0 | 4 | 0.188 / 0.03 |
| v1.1_aw12 | xc7k325tfbv900-3 | full RV32I, RAM 16 KB + 16 KB | +0.146 | 153.4 | 13 | 2714 (2190 / 524) | 1079 | 0 | 8 | 0.203 / 0.044 |
| v1.1_aw13 | xc7k325tfbv900-3 | full RV32I, RAM 32 KB + 32 KB | +0.368 | 158.8 | 15 | 2727 (2203 / 524) | 1080 | 0 | 16 | 0.201 / 0.042 |
| v1.1_aw12_ffg | xc7k325tffg900-2 | full RV32I, RAM 16 KB + 16 KB | +0.191 | 154.4 | 16 | 2733 (2209 / 524) | 1079 | 0 | 8 | 0.204 / 0.045 |
| v2.0_rv32i | xc7k325tfbv900-3 | rv32i (halt mode) | +0.274 | 156.4 | 14 | 2712 (2168 / 544) | 1051 | 0 | 8 | 0.191 / 0.033 |
| v2.0_rv32im | xc7k325tfbv900-3 | rv32im (halt mode) | +0.197 | 154.6 | 15 | 3290 (2746 / 544) | 1262 | 4 | 8 | 0.194 / 0.035 |
| v2.0_zicsr | xc7k325tfbv900-3 | zicsr (precise: Zicsr, traps, interrupts, counters) | +0.126 | 152.9 | 19 | 4199 (3655 / 544) | 2183 | 0 | 8 | 0.205 / 0.046 |
| v2.0_zicsr_m | xc7k325tfbv900-3 | zicsr_m (precise + M) | +0.253 | 155.9 | 13 | 4568 (4024 / 544) | 2390 | 4 | 8 | 0.222 / 0.063 |
| v2.0_zicsr_mc | xc7k325tfbv900-3 | zicsr_mc (precise + M + C) | +0.270 | 156.3 | 17 | 4762 (4210 / 552) | 2454 | 4 | 8 | 0.241 / 0.083 |
| v2.0_zicsr_m_ic8_4 | xc7k325tfbv900-3 | zicsr_m, I-cache 1 KB / 4-word lines | +0.300 | 157.1 | 15 | 4845 (4171 / 674) | 2398 | 4 | 8 | 0.216 / 0.057 |
| v2.0_zicsr_mc_ic8_4 | xc7k325tfbv900-3 | zicsr_mc, I-cache 1 KB / 4-word lines | +0.124 | 152.9 | 16 | 5022 (4340 / 682) | 2462 | 4 | 8 | 0.245 / 0.086 |

## Cost of each v2.0 feature

Difference between the two runs (value with the feature in brackets); Fmax without -> with; CoreMark from tests/results/coremark.json and icache_study.json. One place-and-route run per point: differences of about +-0.2 ns in WNS are placement noise (the v1.1 RAM sweep, README 7.2).

| Added | Slice LUTs | FF | DSP | BRAM tiles | Fmax (MHz) | CoreMark/MHz (-O2) | .text (-O2, B) |
|---|---|---|---|---|---|---|---|
| M in halt mode | +578 (3290) | +211 (1262) | +4 | +0 | 156.4 -> 154.6 | 0.8464 -> 1.5734 | 12748 -> 11700 |
| Zicsr + precise traps + interrupts + 11 counters | +1487 (4199) | +1132 (2183) | +0 | +0 | 156.4 -> 152.9 | 0.8464 -> 0.8458 | 12748 -> 13296 |
| M on the precise core | +369 (4568) | +207 (2390) | +4 | +0 | 152.9 -> 155.9 | 0.8458 -> 1.5722 | 13296 -> 12248 |
| C (on zicsr_m) | +194 (4762) | +64 (2454) | +0 | +0 | 155.9 -> 156.3 | 1.5722 -> 1.8102 | 12248 -> 8622 |
| I-cache 256 B / 1 word -> 1 KB / 4 words (zicsr_m) | +277 (4845) | +8 (2398) | +0 | +0 | 155.9 -> 157.1 | 1.5722 -> 2.4133 |  |
| I-cache 256 B / 1 word -> 1 KB / 4 words (zicsr_mc) | +260 (5022) | +8 (2462) | +0 | +0 | 156.3 -> 152.9 | 1.8102 -> 2.4119 |  |
| v1.1 -> v2.0 in halt mode (same configuration) | -2 (2712) | -28 (1051) | +0 | +0 | 153.4 -> 156.4 |  |  |

Critical paths:

- `v1.0`: `u_core/u_fetch/if_id_inst_reg[0]/C` -> `u_core/u_fetch/bht_table_reg_128_255_0_0/DP.HIGH/I`
- `v1.0_ffg`: `u_core/u_fetch/if_id_inst_reg[2]/C` -> `u_core/u_fetch/bht_table_reg_0_127_1_1/DP.HIGH/I`
- `v1.1`: `u_core/u_fetch/if_id_inst_reg[0]/C` -> `u_core/u_fetch/pc_reg_reg[2]/D`
- `v1.1_ffg`: `u_core/u_fetch/if_id_inst_reg[4]/C` -> `u_core/u_fetch/if_id_inst_reg[3]/CE`
- `v1.1_aw11`: `u_core/u_fetch/if_id_inst_reg[1]/C` -> `u_core/u_fetch/if_id_pred_target_reg[15]/CE`
- `v1.1_aw12`: `u_core/u_fetch/if_id_inst_reg[2]/C` -> `u_core/u_fetch/if_id_inst_reg[0]/CE`
- `v1.1_aw13`: `u_core/u_fetch/if_id_inst_reg[4]/C` -> `u_core/u_fetch/pc_reg_reg[2]_rep__0/D`
- `v1.1_aw12_ffg`: `u_core/u_fetch/if_id_inst_reg[3]/C` -> `u_core/u_fetch/pc_reg_reg[23]/D`
- `v2.0_rv32i`: `u_core/u_fetch/if_id_inst_reg[0]/C` -> `u_core/u_fetch/bht_table_reg_0_127_1_1/DP.HIGH/I`
- `v2.0_rv32im`: `u_core/u_fetch/if_id_inst_reg[5]/C` -> `u_core/u_fetch/pc_reg_reg[4]_rep/CE`
- `v2.0_zicsr`: `u_core/u_fetch/if_id_inst_reg[3]/C` -> `u_core/u_fetch/pc_reg_reg[4]/D`
- `v2.0_zicsr_m`: `u_core/u_fetch/if_id_inst_reg[0]/C` -> `u_core/u_fetch/pc_reg_reg[29]/CE`
- `v2.0_zicsr_mc`: `u_core/u_fetch/if_id_inst_reg[3]/C` -> `u_core/u_fetch/if_id_pc_reg[22]/CE`
- `v2.0_zicsr_m_ic8_4`: `u_core/u_fetch/if_id_inst_reg[1]/C` -> `u_core/u_fetch/pc_reg_reg[5]/D`
- `v2.0_zicsr_mc_ic8_4`: `u_core/u_fetch/if_id_valid_reg/C` -> `u_core/u_fetch/bht_table_reg_0_127_0_0/DP.HIGH/I`
