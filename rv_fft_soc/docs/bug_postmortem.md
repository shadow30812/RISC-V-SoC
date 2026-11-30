# rv_fft_soc bug postmortem

Every defect found after a module's first complete version is recorded here
with: symptom, stimulus, expected result, actual result, waveform or log
reference, root cause, correction, and the regression test added (plan §0.5,
rule 7). Upstream defects are fixed upstream as patch releases and only
referenced here.

## S1. Stream-port STATUS words could contradict themselves

| | |
| :--- | :--- |
| **Symptom** | An RX STATUS read returned EMPTY = 1 with LEVEL = 1, and a TX STATUS read returned FULL = 1 with FREE = 1. |
| **Stimulus** | `tb_stream_ports` across the clock matrix: 10 of 74 stream runs failed, e.g. `stall` at 7.519 / 27.027 ns, `frames` at 5 / 11 ns, `fast` with one clock; the single 10 / 7 ns pair used during bring-up never hit it. |
| **Expected** | The fields of one STATUS word agree (EMPTY implies LEVEL = 0, FULL implies FREE = 0). |
| **Actual** | For one cycle after a pointer crossed, the registered flag and the combinational level disagreed. |
| **Log** | `results/unit/logs/tb_stream_ports_stall_c7519_d27027_s1.log`, first failure "TX STATUS FULL with FREE 1". |
| **Root cause** | Project 1's `wfull` / `rempty` are flops, while `wr_level` / `rd_level` are combinational from the local pointer and the synchronized remote one (`deps/async_fifo/docs/interface.md` §2, §4). After the remote pointer arrives, the level moves at once and the flag a cycle later. Each signal on its own is conservative, which is all the contract promises; the ports combined two of them into one word without reconciling them. |
| **Correction** | `axil2axis_tx`: FREE = 0 whenever FULL. `axis2axil_rx`: LEVEL = 0 whenever EMPTY. Both stay conservative and the word is self-consistent. `memory_map.md` updated. |
| **Regression** | The bench's consistency checks ("LEVEL > 0 while EMPTY", "FULL with FREE > 0") over the full clock matrix in `scripts/run_unit.py`. |

# v2.0 (Project 5: AXI4 burst DMA)

Defects found in the Project 5 RTL after its first complete version. Bench bugs, tool
limitations and plan corrections are in `docs/v2_findings.md` (P1–P4, P8–P15). The core
edit (RV32IMC_Zicsr v2.1) is in `RV32IMC_Zicsr/docs/bug_postmortem.md`. Every defect below was found by a
check written before the RTL ran, not by reading the RTL.

## S2. START with a new burst length used the previous one (`axi4_dma`, finding P5)

| | |
| :--- | :--- |
| **Symptom** | The first MM2S runs issued 16-beat read bursts while the CONTROL write had set BURST_LOG2 = 1. |
| **Stimulus** | `tb_axi4_dma`, mm2s profile, seed 1: one CONTROL write sets BURST_LOG2 and START together, which is how the firmware driver does it. |
| **Expected** | Every read burst at most 2^BURST_LOG2 beats, of the value written with START. |
| **Actual** | The slave model reported "read burst of 16 beats, BURST_LOG2 1": the channel used the reset value. |
| **Log** | The first failing run's log was overwritten by the passing rerun under the same name (`results/unit/logs/tb_axi4_dma_mm2s_s*.log`); the failure text is quoted above and in `docs/v2_findings.md` P5. |
| **Root cause** | The CONTROL write updates `blog2` with a nonblocking assignment, and the start, in the same cycle, copied `blog2` before that update. |
| **Correction** | The start takes `bl_eff`, which is the value on the write bus when the start comes from a CONTROL write, and `blog2` otherwise. |
| **Regression** | The bench's per-burst length check against the configuration under test, in every profile. Mutant `dma_bl_old_value` re-creates the bug and is detected. |

## S3. TLAST changed under a held beat when ABORT arrived (`axi4_dma`, finding P6)

| | |
| :--- | :--- |
| **Symptom** | `axis_protocol_sva`: "payload changed while TVALID && !TREADY" on the MM2S stream. |
| **Stimulus** | `tb_axi4_dma`, abort profile: an ABORT arriving while a beat waits for TREADY. |
| **Expected** | AXI4-Stream: TDATA and TLAST stay stable while TVALID is high and TREADY is low. |
| **Actual** | TLAST rose on the held beat, because the abort made it "the last outstanding burst". |
| **Log** | Overwritten by the passing reruns (`results/unit/logs/tb_axi4_dma_abort_s*.log`); the mutant re-creates the failure on demand. |
| **Root cause** | The TLAST decision used the issue side's stop flag (`mi_stop`) directly, and that flag can change in any cycle. |
| **Correction** | The stream side sees the stop through `ms_stop_vis`, which updates only when no beat is held. The cost is documented in the header and in `dma_design.md` §5.4: an abort that arrives after the last outstanding beat is presented leaves the frame open. |
| **Regression** | The protocol checker on every stream. Half of the abort iterations now throttle TREADY to 25 %, and mutant `dma_tlast_not_frozen` runs 40 iterations (finding P15: the first bench missed it in 2 × 20). |

## S4. An error beat and the next AR in one cycle let one extra beat through (`axi4_dma`, finding P7)

| | |
| :--- | :--- |
| **Symptom** | 55 beats on the stream where 54 were expected, with TLAST on the 55th. |
| **Stimulus** | `tb_axi4_dma`, err profile, MAX_OUTSTANDING ≥ 2, a SLVERR at a random beat: 1 case in 30. |
| **Expected** | The transfer stops at the end of the failing burst, and no later burst's data reaches the stream. |
| **Actual** | A burst whose AR was issued on the same edge as the failing beat emitted its first beat. |
| **Log** | Overwritten by the passing reruns (`results/unit/logs/tb_axi4_dma_err_s*.log`); the mutant re-creates the failure on demand. |
| **Root cause** | The stop flag becomes visible one edge after the error beat. In that edge the issue side loaded the next AR, and the drain decision then saw no outstanding burst and no pending AR. |
| **Correction** | No AR is loaded in the cycle an error beat or an abort arrives. |
| **Regression** | The bench predicts the cut point from the RTL's own burst-split rule, over random error positions and outstanding depths. Mutant `dma_error_edge_load` is detected. |

## S5. The RX FIFO's read data reached LUT-RAM write enables in the DMA (`soc_top` / `axis_route_rx`, finding P16)

| | |
| :--- | :--- |
| **Symptom** | `report_cdc` on the first DMA implementation: 351 clk_dsp → clk_cpu endpoints, 124 of them unsafe (CDC-13). v1.0 had 90 and 0. Timing was met. |
| **Stimulus** | `fpga/run_cores.sh`, run `d_125_200_v2m_dma`, then `scripts/cdc_report_parse.py`. |
| **Expected** | The same crossings as v1.0 with 0 unsafe: the DMA adds no clock domain (`dma_design.md` §3). |
| **Actual** | Example endpoint: `u_rx_fifo/.../mem_reg/CLK → g_dma.u_dma/en_len_reg/RAMA/WE`. |
| **Log** | The first run's `cdc_details.txt` was replaced by the run after the fix (`fpga/out/d_125_200_v2m_dma/`); the counts are quoted in `docs/v2_findings.md` P16. |
| **Root cause** | The async FIFO's memory is written in clk_dsp and read combinationally in clk_cpu (first-word fall-through). The sign-off pattern needs that read to land in flip-flops, as it does on the PIO path. Connected straight to the DMA, it fed the S2MM record and data FIFOs, which are LUT RAM. No new crossing was added, but the existing crossing gained a new consumer. |
| **Correction** | A one-entry register slice on the RX router's DMA side. It costs about 34 FF and one cycle of latency, and no throughput (9,612 against 9,606 cycles for 16 streamed frames). |
| **Regression** | The FPGA flow's CDC sign-off: 123 + 109 endpoints, 0 unsafe (`results/core_v2m_dma/cdc.md`). The DMA system suites rerun after the change: 281/281. Mutant `route_rx_ready_pio` was updated to the new code. |

## S6. A presented R or B response could change before the master took it (`axi4_xbar`, v2.2 Phase 9)

| | |
| --- | --- |
| **Symptom** | Project 5's AXI4 protocol checker on the crossbar's master-facing ports: `R: valid dropped or payload changed before RREADY` (seeds 3 and 4 of `xbar_rand_test`, first run of the crossbar environment). |
| **Stimulus** | `python3 scripts/run_xbar.py --suite xbar`: two masters, two out-of-order reactive slaves, random READY delays. |
| **Expected** | Once RVALID (or BVALID) is shown to a master, it and its payload stay until the handshake (AXI4 A3.2.1). |
| **Actual** | Between bursts, each master's R and B arbiter picked a slave every cycle. A response from a slave nearer the round-robin pointer, arriving while the master held RREADY low, replaced the one already shown. |
| **Root cause** | The R grant was held only from the first accepted beat to RLAST, and the B grant not at all; a presented but unaccepted response was not treated as granted. |
| **Correction** | A presented B or R beat locks its master's grant until the handshake (R until RLAST). The R path also checks that the beat carries the master's index while the grant is held, so a slave that interleaves bursts of different masters cannot hand one master's data to the other. |
| **Regression** | `xbar` suite 8/8 after the change, routing scoreboard and same-ID order check clean. Mutant `r_no_lock` (the R grant released after every beat) is in the crossbar mutation suite. |
