# Policy study (Phase 1): choosing the controller's defaults before any scheduler RTL

This document answers one question before the scheduler is written: which scheduler, page policy,
address mapping, burst length and queue depths should `sdram_ctrl` use by default? It does that with
a cycle-level model (`model/mc_model.py`) replayed on the SoC's real memory traffic. Every
configuration stays reachable at run time through the POLICY, MODE and ADDR\_MAP registers, so
Phase 11 re-runs the comparison on the RTL and compares it with this model.

Sections 1–4 were written **before the sweep was run** (29 Oct 2026); section 5 onwards is generated
by `scripts/policy_sweep.py` and then discussed.

## 1. What is modelled, and what is not

The model (`model/mc_model.py`, read its docstring for the full list) steps one controller clock at
a time and models:

- **Front end:** at most one AR and one AW accepted per cycle; a read is accepted only if the reorder
  buffer can hold its whole burst (2 KB by default); a write only if the write buffer can; each AXI
  burst is cut into **column bursts** (aligned blocks of BL device beats in one row), one per cycle per
  direction, into a read queue and a write queue (16 entries each by default).
- **Write data:** W beats arrive one per cycle after the AW; a column burst may issue only once all its
  bytes are in the buffer; B is returned as soon as the whole burst is buffered (a *posted* write).
- **Read return:** R beats leave in acceptance order (the reorder buffer), one per cycle, each as soon
  as the column burst holding it has been captured (`cmd_lat` 1 + `cap_lat` 2 cycles after the last
  data beat on DQ, an assumption about the PHY that Phase 11 checks).
- **Scheduler:** FCFS or FR-FCFS with an age cap; reads before writes except while draining
  (write-queue watermarks, hysteresis 12 → 4) or when every queued read is held by the
  read-after-write check; writes to overlapping bytes keep their order.
- **Page policy:** open (rows stay open until a conflict), closed (column command with auto-precharge
  unless another queued request hits the same row), adaptive (open, plus a PRECHARGE for a row idle for
  `PAGE_TIMEOUT` = 16 cycles with no queued hit).
- **Refresh:** one credit per tREFI; refresh is taken when nothing is queued, or forced (PRECHARGE ALL,
  then AUTO REFRESH, scheduler held) once more than `REF_POSTPONE` = 8 credits are owed.
- **Device timing:** every rule in the model docstring, from the datasheet (§2). `model/check_cmds.py`
  re-checks every command log with separate code; each sweep run must report 0 violations.

Not modelled: the crossbar and the CPU bridge (CPU requests enter the controller directly, ahead of
DMA requests in the same cycle); any arbitration delay before the controller; DQM timing (bursts are
never truncated, so DQM only masks write bytes); power-down and self-refresh.

## 2. Device timing used

Source: Micron *256Mb: x4, x8, x16 SDRAM* data sheet, `256Mb_sdr.pdf` Rev. W 05/15, Table 12
(AC operating conditions) and Table 13 (functional characteristics), copy in
`tmp/third_party/micron_sdram/` (SHA-256 `f94e2dbe…866ebf`). Conversion to cycles follows the data
sheet's rule (page 51): divide by tCK and round up.

| Set | Part | tCK | CL | tRCD | tRP | tRAS | tRC | tRRD | tWR | tRFC | tREFI |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `sdr_6a` (default) | MT48LC16M16A2-6A (revision G, in production) | 8 ns | 3 | 3 (18 ns) | 3 (18 ns) | 6 (42 ns) | 8 (60 ns) | 2 (12 ns) | 2 (12 ns) | 8 (60 ns) | 976 (64 ms / 8192) |
| `sdr_7e` | MT48LC16M16A2-7E | 8 ns | 2 | 2 (15 ns) | 2 (15 ns) | 5 (37 ns) | 8 (60 ns) | 2 (14 ns) | 2 (14 ns) | 9 (66 ns) | 976 |
| `ddr3_1600` | DDR3-1600K x16, **model only** | 1.25 ns | 11 (CWL 8) | 11 | 11 | 28 | 39 | 5 | 12 | 208 | 6,240 |

Why `-6A` with CL 3: at 125 MHz (tCK = 8 ns) the -6A part allows CL 2 only for tCK ≥ 10 ns (Table 12,
tCK(2)), so CL 3 is required. The -7E part allows CL 2 down to 7.5 ns; it is kept as a second set
because CAS latency is a run-time field of the MODE register.

Peak bandwidth at 125 MHz: 2 bytes per cycle (250 MB/s) for ×16, 4 bytes (500 MB/s) for ×32.
Refresh costs about tRFC / tREFI = 8 / 976 = 0.82 % of all cycles.

## 3. Traffic

1. **Real traces** (`model/traces/`, recorded by `scripts/record_traces.py` from rv\_fft\_soc v2.1 at
   the implemented 125 / 200 MHz, every run `RESULT: PASS`): `fft_stream` (16 FFT frames, double-buffered
   MM2S + S2MM), `fft_overlap` (the same with |X|² overlapped on the CPU), `fft_single` (one frame per
   DMA transfer, polled), `kf_batch` (the Kalman DMA batch). They are replayed *elastically*: a request
   is issued no earlier than in the recording, and it waits for every request that had completed
   before it was issued in the recording, shifted by the largest slip of those completions. This keeps
   the DMA's outstanding-request limit and the FFT's dependence on its input without modelling the DMA.
2. **CPU random:** single-word accesses one at a time (in-order core, uncached window), 30 % writes,
   think time 16, 64 or 256 cycles, uniform over 1 MB or with locality (80 % within the current 1 KB).
3. **Mixed:** `fft_stream` with CPU random running alongside (think 16 / 64 / 256).
4. **Synthetic stress** (saturating replay: every request issued as soon as the front end accepts it):
   row thrash in one bank, four bank-parallel streams, 4 KB strides, random single words.

Buffer placement for the FFT traces: the recorded MM2S (source) and S2MM (destination) buffers are
moved to SDRAM with three placements: `recorded` (both keep their offsets from the data RAM, so the
layout is exactly the firmware's), `aligned` (destination = source + 64 KB: under all three mappings
the two streams then start in the same bank, in different rows) and `shifted` (destination = source
+ 64 KB + one row, 1 KB on ×16 or 2 KB on ×32: under row-bank-column the streams start one bank apart,
under bank-row-column still in the same bank). Placement × mapping is the interaction the plan asks
about.

## 4. Sweep and choice rule (fixed before running)

**Sweep.** On `sdr_6a`: scheduler {FCFS, FR-FCFS} × page {open, closed, adaptive} × mapping
{row-bank-column, bank-row-column, bank XOR} × burst length {1, 2, 4, 8} × DQ width {16, 32}, on every
trace. Queue depth {4, 8, 16, 32} and watermarks {(12, 4), (8, 2), (15, 8)} are varied one at a time
around the defaults. `sdr_7e` repeats the run-time sweep at ×16. `ddr3_1600` (model only) runs the
scheduler × page × mapping grid at BL 8 on the saturating patterns, with the AXI side assumed to
keep up with DDR3 (one 4-byte beat per DRAM clock, which equals DDR3 ×16 peak bandwidth).

**Metrics.** Bandwidth efficiency = useful bytes / (peak bytes per cycle × cycles from the first
request to the last completion); MB/s; row hit / empty / conflict share of column bursts; read
latency (AR accepted → first R beat) mean / p99 / max; refresh share of cycles; turnarounds and ACTs
per KB.

**Choice rule.** For each DQ width, the defaults of the run-time fields (scheduler, page policy,
mapping, burst length) are the configuration with the **highest bandwidth efficiency on
`fft_stream`** (trace 1) whose **p99 read latency on `mixed_t64`** (trace 3, CPU think 64) is
**within 2× the best p99 in the sweep** for that width. Ties (within 0.1 % efficiency) go to the
lower p99. Queue depth (a build parameter): the smallest depth whose `fft_stream` efficiency is within
1 % of the best depth's. Watermarks: the highest `fft_stream` efficiency among the three pairs.

**Hypotheses written before running** (from the plan, §7.1): ×16 roughly halves streaming throughput
against BRAM and ×32 comes within the refresh, row-miss and turnaround losses of it; on pure DMA
streams row hits are high under row-bank-column, so FR-FCFS gains little over FCFS; under CPU
interference FR-FCFS cuts DMA loss at a cost in CPU latency tail that the age cap bounds; closed page
loses on streams and wins or ties on random single words; same-bank buffer placement shows row
conflicts.

<!-- sweep:begin (generated by scripts/policy_sweep.py) -->

## 5. Results (generated)

2932 model runs in 91 s; command-log re-check (`model/check_cmds.py`): **0 timing violations** over 2824 SDR runs (the DDR3 runs are not re-checked: the checker knows SDR rules only).

### 5.1 Chosen defaults (rule of section 4)

**×16: FCFS, open page, xor, BL 2.** `fft_stream` efficiency 0.860; `mixed_t64` p99 read latency 80 cycles (best in the sweep 80, limit 160). Configurations within 0.1 % of the best eligible efficiency: 2; the tie goes to the lowest p99. Queue depth (smallest within 1 % of the best on `fft_stream`): **16** (efficiency by depth: 4: 0.646, 8: 0.769, 16: 0.860, 32: 0.863). Watermarks (best on `fft_stream`): **12/4** (12/4: 0.860, 8/2: 0.860, 15/8: 0.860).

| Top 10 on fft_stream | Efficiency | mixed_t64 p99 | Within 2× p99 |
| --- | --- | --- | --- |
| frfcfs open rbc BL2 | 0.919 | 233 | **no** (p99) |
| frfcfs open xor BL2 | 0.919 | 211 | **no** (p99) |
| frfcfs open rbc BL4 | 0.918 | 232 | **no** (p99) |
| frfcfs open xor BL4 | 0.918 | 229 | **no** (p99) |
| frfcfs open rbc BL8 | 0.914 | 250 | **no** (p99) |
| frfcfs open xor BL8 | 0.914 | 245 | **no** (p99) |
| frfcfs closed rbc BL4 | 0.914 | 229 | **no** (p99) |
| frfcfs closed xor BL4 | 0.914 | 211 | **no** (p99) |
| frfcfs adaptive rbc BL4 | 0.914 | 229 | **no** (p99) |
| frfcfs adaptive xor BL4 | 0.914 | 211 | **no** (p99) |

**×32: FRFCFS, open page, rbc, BL 2.** `fft_stream` efficiency 0.730; `mixed_t64` p99 read latency 33 cycles (best in the sweep 33, limit 66). Configurations within 0.1 % of the best eligible efficiency: 1; the tie goes to the lowest p99. Queue depth (smallest within 1 % of the best on `fft_stream`): **8** (efficiency by depth: 4: 0.718, 8: 0.724, 16: 0.730, 32: 0.730). Watermarks (best on `fft_stream`): **12/4** (12/4: 0.730, 8/2: 0.724, 15/8: 0.730).

| Top 10 on fft_stream | Efficiency | mixed_t64 p99 | Within 2× p99 |
| --- | --- | --- | --- |
| frfcfs open rbc BL1 | 0.748 | 73 | **no** (p99) |
| frfcfs open xor BL1 | 0.748 | 71 | **no** (p99) |
| frfcfs adaptive rbc BL1 | 0.732 | 72 | **no** (p99) |
| frfcfs adaptive xor BL1 | 0.732 | 70 | **no** (p99) |
| frfcfs open rbc BL2 | 0.730 | 33 | yes |
| frfcfs open xor BL2 | 0.730 | 73 | **no** (p99) |
| frfcfs closed rbc BL1 | 0.730 | 81 | **no** (p99) |
| frfcfs closed xor BL1 | 0.730 | 70 | **no** (p99) |
| fcfs open rbc BL1 | 0.713 | 39 | yes |
| fcfs open xor BL1 | 0.713 | 39 | yes |

### 5.2 Scheduler × page policy (row-bank-column, BL 8)

Efficiency (row-hit share) per traffic. Timed traces are paced by the DMA, so their efficiency is capped by how fast the SoC asks, not only by the memory.

**×16**

| Traffic | FCFS open | FCFS closed | FCFS adaptive | FR-FCFS open | FR-FCFS closed | FR-FCFS adaptive |
| --- | --- | --- | --- | --- | --- | --- |
| fft_stream | 0.817 (0.93) | 0.807 (0.80) | 0.807 (0.80) | 0.914 (0.94) | 0.898 (0.86) | 0.898 (0.86) |
| fft_overlap | 0.227 (0.98) | 0.227 (0.97) | 0.227 (0.97) | 0.228 (0.98) | 0.228 (0.98) | 0.228 (0.98) |
| fft_single | 0.250 (0.98) | 0.250 (0.98) | 0.250 (0.98) | 0.250 (0.98) | 0.250 (0.98) | 0.250 (0.98) |
| kf_batch | 0.040 (0.37) | 0.041 (0.20) | 0.041 (0.20) | 0.040 (0.37) | 0.041 (0.20) | 0.041 (0.20) |
| mixed_t64 | 0.792 (0.80) | 0.794 (0.72) | 0.791 (0.72) | 0.835 (0.82) | 0.833 (0.78) | 0.832 (0.77) |
| cpu_uniform | 0.065 (0.00) | 0.069 (0.00) | 0.069 (0.00) | 0.065 (0.00) | 0.069 (0.00) | 0.069 (0.00) |
| cpu_local | 0.072 (0.79) | 0.068 (0.00) | 0.069 (0.14) | 0.072 (0.79) | 0.068 (0.00) | 0.069 (0.14) |
| syn_thrash | 0.839 (0.75) | 0.839 (0.75) | 0.839 (0.75) | 0.974 (0.96) | 0.974 (0.96) | 0.974 (0.96) |
| syn_bankpar | 0.841 (0.75) | 0.841 (0.75) | 0.841 (0.75) | 0.924 (0.89) | 0.924 (0.89) | 0.924 (0.89) |
| syn_stride | 0.549 (0.00) | 0.549 (0.00) | 0.549 (0.00) | 0.795 (0.69) | 0.795 (0.69) | 0.795 (0.69) |
| syn_random | 0.192 (0.00) | 0.192 (0.00) | 0.192 (0.00) | 0.226 (0.01) | 0.233 (0.00) | 0.225 (0.01) |

**×32**

| Traffic | FCFS open | FCFS closed | FCFS adaptive | FR-FCFS open | FR-FCFS closed | FR-FCFS adaptive |
| --- | --- | --- | --- | --- | --- | --- |
| fft_stream | 0.574 (0.79) | 0.568 (0.56) | 0.572 (0.60) | 0.604 (0.78) | 0.629 (0.46) | 0.616 (0.65) |
| fft_overlap | 0.121 (0.96) | 0.120 (0.74) | 0.121 (0.94) | 0.121 (0.96) | 0.120 (0.73) | 0.121 (0.94) |
| fft_single | 0.136 (0.97) | 0.134 (0.75) | 0.136 (0.97) | 0.136 (0.97) | 0.134 (0.75) | 0.136 (0.97) |
| kf_batch | 0.020 (0.23) | 0.020 (0.11) | 0.020 (0.11) | 0.020 (0.23) | 0.020 (0.11) | 0.020 (0.11) |
| mixed_t64 | 0.559 (0.64) | 0.559 (0.49) | 0.559 (0.51) | 0.614 (0.66) | 0.627 (0.45) | 0.619 (0.56) |
| cpu_uniform | 0.032 (0.01) | 0.034 (0.00) | 0.034 (0.00) | 0.032 (0.01) | 0.034 (0.00) | 0.034 (0.00) |
| cpu_local | 0.036 (0.79) | 0.034 (0.00) | 0.035 (0.14) | 0.036 (0.79) | 0.034 (0.00) | 0.035 (0.14) |
| syn_thrash | 0.729 (0.50) | 0.729 (0.50) | 0.729 (0.50) | 0.977 (0.96) | 0.977 (0.96) | 0.977 (0.96) |
| syn_bankpar | 0.729 (0.50) | 0.729 (0.50) | 0.729 (0.50) | 0.930 (0.89) | 0.931 (0.89) | 0.930 (0.89) |
| syn_stride | 0.801 (0.50) | 0.801 (0.50) | 0.801 (0.50) | 0.768 (0.50) | 0.759 (0.50) | 0.772 (0.50) |
| syn_random | 0.096 (0.00) | 0.096 (0.00) | 0.096 (0.00) | 0.113 (0.00) | 0.113 (0.00) | 0.114 (0.00) |

### 5.3 FFT streaming from SDRAM: model prediction against the written bounds

Frames/s here = 125 MHz / (trace cycles / 16 frames), first request to last completion. The recorded BRAM trace by the same definition gives 213,311 frames/s (the firmware-measured figure is 209,000). Bounds written before measuring (plan §7.1): about 122,000 frames/s on ×16 and 244,000 on ×32 at peak bandwidth.

| Width | Model frames/s | Peak-bandwidth bound | Of bound | Row hits | REF | Turnarounds |
| --- | --- | --- | --- | --- | --- | --- |
| ×16 (chosen defaults) | 104,926 | 122,070 | 86.0% | 0.98 | 18 | 527 |
| ×32 (chosen defaults) | 178,333 | 244,141 | 73.0% | 0.95 | 10 | 415 |

### 5.4 Burst length (FR-FCFS, open, row-bank-column)

| Traffic | BL 1 | BL 2 | BL 4 | BL 8 |
| --- | --- | --- | --- | --- |
| fft_stream ×16 | 0.850 / p99 73 | 0.919 / p99 92 | 0.918 / p99 99 | 0.914 / p99 126 |
| fft_stream ×32 | 0.748 / p99 27 | 0.730 / p99 28 | 0.688 / p99 32 | 0.604 / p99 40 |
| kf_batch ×16 | 0.041 / p99 13 | 0.041 / p99 13 | 0.041 / p99 15 | 0.040 / p99 19 |
| kf_batch ×32 | 0.021 / p99 12 | 0.021 / p99 13 | 0.021 / p99 15 | 0.020 / p99 19 |
| mixed_t64 ×16 | 0.813 / p99 222 | 0.881 / p99 233 | 0.873 / p99 232 | 0.835 / p99 250 |
| mixed_t64 ×32 | 0.712 / p99 73 | 0.728 / p99 33 | 0.693 / p99 34 | 0.614 / p99 45 |
| cpu_uniform ×16 | 0.075 / p99 13 | 0.075 / p99 13 | 0.071 / p99 15 | 0.065 / p99 22 |
| cpu_uniform ×32 | 0.038 / p99 12 | 0.037 / p99 13 | 0.036 / p99 15 | 0.032 / p99 22 |
| syn_random ×16 | 0.479 / p99 897 | 0.625 / p99 649 | 0.475 / p99 910 | 0.226 / p99 2106 |
| syn_random ×32 | 0.316 / p99 637 | 0.317 / p99 637 | 0.237 / p99 911 | 0.113 / p99 2100 |

### 5.5 Address mapping × buffer placement (FFT traces, BL 8)

Efficiency and row-conflict share. `aligned`: destination = source + 64 KB; `shifted`: + one more row; `recorded`: the data-RAM layout.

| Traffic | rbc rec | rbc aligned | rbc shifted | brc rec | brc aligned | brc shifted | xor rec | xor aligned | xor shifted |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| fft_stream ×16 frfcfs open | 0.750 (0.05) | 0.914 (0.06) | 0.912 (0.06) | 0.699 (0.17) | 0.845 (0.21) | 0.845 (0.21) | 0.746 (0.06) | 0.914 (0.06) | 0.912 (0.06) |
| fft_stream ×16 fcfs open | 0.695 (0.04) | 0.817 (0.05) | 0.813 (0.05) | 0.637 (0.16) | 0.745 (0.19) | 0.745 (0.19) | 0.691 (0.05) | 0.817 (0.05) | 0.813 (0.05) |
| fft_stream ×16 frfcfs closed | 0.743 (0.02) | 0.898 (0.03) | 0.896 (0.03) | 0.699 (0.08) | 0.845 (0.10) | 0.845 (0.10) | 0.740 (0.02) | 0.898 (0.03) | 0.896 (0.03) |
| fft_stream ×32 frfcfs open | 0.622 (0.00) | 0.604 (0.19) | 0.610 (0.15) | 0.542 (0.27) | 0.576 (0.39) | 0.576 (0.39) | 0.622 (0.00) | 0.604 (0.19) | 0.610 (0.15) |
| fft_stream ×32 fcfs open | 0.552 (0.00) | 0.574 (0.19) | 0.581 (0.15) | 0.471 (0.26) | 0.524 (0.39) | 0.524 (0.39) | 0.552 (0.00) | 0.574 (0.19) | 0.581 (0.15) |
| fft_stream ×32 frfcfs closed | 0.603 (0.00) | 0.629 (0.09) | 0.633 (0.08) | 0.542 (0.13) | 0.604 (0.20) | 0.604 (0.20) | 0.603 (0.00) | 0.629 (0.09) | 0.633 (0.08) |
| fft_overlap ×16 frfcfs open | 0.221 (0.00) | 0.228 (0.00) | 0.227 (0.02) | 0.220 (0.03) | 0.227 (0.02) | 0.227 (0.02) | 0.221 (0.01) | 0.228 (0.00) | 0.227 (0.02) |
| fft_overlap ×16 fcfs open | 0.220 (0.00) | 0.227 (0.00) | 0.227 (0.02) | 0.220 (0.03) | 0.227 (0.02) | 0.227 (0.02) | 0.220 (0.01) | 0.227 (0.00) | 0.227 (0.02) |
| fft_overlap ×16 frfcfs closed | 0.221 (0.00) | 0.228 (0.00) | 0.228 (0.01) | 0.220 (0.01) | 0.227 (0.01) | 0.227 (0.01) | 0.221 (0.01) | 0.228 (0.00) | 0.228 (0.01) |
| fft_overlap ×32 frfcfs open | 0.118 (0.00) | 0.121 (0.01) | 0.121 (0.03) | 0.118 (0.03) | 0.121 (0.04) | 0.121 (0.04) | 0.118 (0.00) | 0.121 (0.01) | 0.121 (0.03) |
| fft_overlap ×32 fcfs open | 0.118 (0.00) | 0.121 (0.01) | 0.121 (0.03) | 0.117 (0.03) | 0.121 (0.04) | 0.121 (0.04) | 0.118 (0.00) | 0.121 (0.01) | 0.121 (0.03) |
| fft_overlap ×32 frfcfs closed | 0.118 (0.00) | 0.120 (0.00) | 0.120 (0.01) | 0.118 (0.01) | 0.120 (0.02) | 0.120 (0.02) | 0.118 (0.00) | 0.120 (0.00) | 0.120 (0.01) |
| fft_single ×16 frfcfs open | 0.248 (0.00) | 0.250 (0.00) | 0.250 (0.00) | 0.247 (0.02) | 0.250 (0.00) | 0.250 (0.00) | 0.248 (0.00) | 0.250 (0.00) | 0.250 (0.00) |
| fft_single ×16 fcfs open | 0.248 (0.00) | 0.250 (0.00) | 0.250 (0.00) | 0.247 (0.02) | 0.250 (0.00) | 0.250 (0.00) | 0.248 (0.00) | 0.250 (0.00) | 0.250 (0.00) |
| fft_single ×16 frfcfs closed | 0.248 (0.00) | 0.250 (0.00) | 0.250 (0.00) | 0.247 (0.00) | 0.250 (0.00) | 0.250 (0.00) | 0.248 (0.00) | 0.250 (0.00) | 0.250 (0.00) |
| fft_single ×32 frfcfs open | 0.135 (0.00) | 0.136 (0.01) | 0.136 (0.00) | 0.135 (0.02) | 0.136 (0.01) | 0.136 (0.01) | 0.135 (0.00) | 0.136 (0.01) | 0.136 (0.00) |
| fft_single ×32 fcfs open | 0.135 (0.00) | 0.136 (0.01) | 0.136 (0.00) | 0.135 (0.02) | 0.136 (0.01) | 0.136 (0.01) | 0.135 (0.00) | 0.136 (0.01) | 0.136 (0.00) |
| fft_single ×32 frfcfs closed | 0.133 (0.00) | 0.134 (0.00) | 0.134 (0.00) | 0.133 (0.00) | 0.134 (0.00) | 0.134 (0.00) | 0.133 (0.00) | 0.134 (0.00) | 0.134 (0.00) |

### 5.6 One-at-a-time around the chosen configuration

Each row changes one setting of the configuration chosen in 5.1 (queues 16, watermarks 12/4, age cap 256, page timeout 16, refresh postponement 8 unless the row says otherwise). Columns: `fft_stream` efficiency, CPU read latency p99 on `mixed_t64` and `mixed_t16`, the maximum on `mixed_t16`, and forced refreshes during `fft_stream`.

**×16**

| Setting | fft_stream eff. | mixed_t64 CPU p99 | mixed_t16 CPU p99 | mixed_t16 CPU max | forced REF (stream) |
| --- | --- | --- | --- | --- | --- |
| chosen: fcfs open xor BL2 | 0.860 | 83 | 144 | 238 | 0 |
| queues 4 | 0.646 | 149 | 202 | 236 | 0 |
| queues 8 | 0.769 | 154 | 139 | 179 | 0 |
| queues 32 | 0.863 | 108 | 140 | 273 | 0 |
| watermarks 8/2 | 0.860 | 83 | 144 | 238 | 0 |
| watermarks 15/8 | 0.860 | 83 | 144 | 238 | 0 |
| age cap 64 | 0.860 | 83 | 144 | 238 | 0 |
| age cap 1024 | 0.860 | 83 | 144 | 238 | 0 |
| age cap off | 0.860 | 83 | 144 | 238 | 0 |
| adaptive, timeout 4 | 0.837 | 103 | 123 | 209 | 0 |
| adaptive, timeout 64 | 0.860 | 80 | 120 | 209 | 0 |
| refresh postponement 0 | 0.851 | 102 | 137 | 238 | 19 |
| no refresh (reference) | 0.863 | 89 | 144 | 238 | 0 |
| FR-FCFS instead, age cap 64 | 0.911 | 111 | 123 | 179 | 0 |
| FR-FCFS instead, age cap 256 | 0.919 | 270 | 267 | 270 | 2 |

**×32**

| Setting | fft_stream eff. | mixed_t64 CPU p99 | mixed_t16 CPU p99 | mixed_t16 CPU max | forced REF (stream) |
| --- | --- | --- | --- | --- | --- |
| chosen: frfcfs open rbc BL2 | 0.730 | 33 | 71 | 77 | 0 |
| queues 4 | 0.718 | 140 | 129 | 182 | 0 |
| queues 8 | 0.724 | 112 | 168 | 244 | 0 |
| queues 32 | 0.730 | 31 | 94 | 182 | 0 |
| watermarks 8/2 | 0.724 | 45 | 75 | 168 | 0 |
| watermarks 15/8 | 0.730 | 32 | 141 | 204 | 0 |
| age cap 64 | 0.729 | 37 | 78 | 80 | 0 |
| age cap 1024 | 0.730 | 32 | 77 | 226 | 0 |
| age cap off | 0.730 | 32 | 77 | 226 | 0 |
| adaptive, timeout 4 | 0.710 | 32 | 68 | 88 | 0 |
| adaptive, timeout 64 | 0.730 | 37 | 75 | 94 | 0 |
| refresh postponement 0 | 0.725 | 33 | 75 | 77 | 11 |
| no refresh (reference) | 0.731 | 48 | 75 | 226 | 0 |

### 5.7 Interference: DMA slowdown and CPU latency (×16, row-bank-column, BL 8)

DMA slowdown = mixed trace cycles / `fft_stream` cycles for the same configuration.

| Scheduler / page | CPU think | CPU accesses | DMA slowdown | CPU mean | CPU p99 | CPU max | DMA p99 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| fcfs open | 16 | 362 | 1.101 | 58.0 | 146 | 175 | 138 |
| fcfs open | 64 | 213 | 1.059 | 44.1 | 154 | 154 | 119 |
| fcfs open | 256 | 71 | 1.017 | 44.4 | 154 | 154 | 103 |
| fcfs closed | 16 | 362 | 1.087 | 58.0 | 146 | 175 | 138 |
| fcfs closed | 64 | 213 | 1.043 | 43.6 | 154 | 154 | 119 |
| fcfs closed | 256 | 72 | 1.012 | 46.5 | 149 | 149 | 106 |
| fcfs adaptive | 16 | 362 | 1.088 | 58.1 | 146 | 175 | 138 |
| fcfs adaptive | 64 | 213 | 1.046 | 44.1 | 154 | 154 | 119 |
| fcfs adaptive | 256 | 72 | 1.012 | 46.7 | 149 | 149 | 106 |
| frfcfs open | 16 | 366 | 1.209 | 55.2 | 276 | 276 | 171 |
| frfcfs open | 64 | 194 | 1.121 | 50.6 | 276 | 281 | 156 |
| frfcfs open | 256 | 64 | 1.036 | 48.7 | 276 | 276 | 133 |
| frfcfs closed | 16 | 369 | 1.186 | 54.7 | 273 | 275 | 169 |
| frfcfs closed | 64 | 194 | 1.103 | 51.4 | 274 | 279 | 156 |
| frfcfs closed | 256 | 64 | 1.029 | 50.3 | 273 | 273 | 133 |
| frfcfs adaptive | 16 | 369 | 1.187 | 54.7 | 273 | 275 | 169 |
| frfcfs adaptive | 64 | 194 | 1.105 | 52.2 | 275 | 284 | 156 |
| frfcfs adaptive | 256 | 64 | 1.028 | 50.3 | 273 | 273 | 133 |

### 5.8 CAS latency 2 (-7E) against CAS latency 3 (-6A), ×16

| Traffic (FR-FCFS open rbc BL8) | eff. CL3 | eff. CL2 | mean read lat. CL3 | mean read lat. CL2 |
| --- | --- | --- | --- | --- |
| fft_stream | 0.914 | 0.933 | 31.673 | 30.508 |
| fft_overlap | 0.228 | 0.228 | 50.015 | 49.612 |
| fft_single | 0.250 | 0.250 | 51.688 | 51.312 |
| kf_batch | 0.040 | 0.041 | 17.170 | 14.770 |
| mixed_t64 | 0.835 | 0.865 | 44.653 | 41.548 |
| syn_random | 0.226 | 0.235 | 1401.508 | 1295.933 |

### 5.9 Does the ranking survive DDR3 timing? (model only, saturating replay, BL 8)

Each scheduler × page × mapping configuration ranked by efficiency under `sdr_6a` and under `ddr3_1600`; Spearman's rank correlation per pattern, and the best configuration under each.

| Pattern | Spearman ρ | Best (SDR) | eff. | Best (DDR3, model only) | eff. |
| --- | --- | --- | --- | --- | --- |
| fft_stream | +0.99 | frfcfs adaptive rbc | 0.961 | frfcfs adaptive rbc | 0.914 |
| kf_batch | +0.99 | frfcfs adaptive rbc | 0.686 | frfcfs adaptive rbc | 0.639 |
| syn_thrash | +0.50 | frfcfs adaptive brc | 0.974 | frfcfs adaptive xor | 0.998 |
| syn_bankpar | +0.98 | fcfs adaptive brc | 1.000 | frfcfs adaptive brc | 0.998 |
| syn_stride | +0.79 | frfcfs closed xor | 0.982 | frfcfs closed xor | 0.922 |
| syn_random | +0.83 | frfcfs closed xor | 0.240 | frfcfs adaptive xor | 0.107 |


<!-- sweep:end -->

## 6. Discussion (written after the sweep)

*Rerun on 29 Oct 2026 after the auto-precharge rule of `docs/design.md` §5.2 (A10 only when the
implied precharge already meets tRAS; found while writing the UVM timing checker) was added to the
model. Every figure in sections 5 and 6 is from that rerun; no choice and no quoted figure changed.*

### 6.1 The defaults, and what the rule did not look at

The rule of section 4 picks **FCFS, open page, bank XOR, BL 2, queues 16** for ×16 and **FR-FCFS,
open page, row-bank-column, BL 2, queues 8** for ×32 (watermarks 12/4 for both; FCFS never drains,
so all three watermark pairs tie for it). These become the reset values of CONTROL, MODE, POLICY and
ADDR\_MAP for each width and the `RQ_DEPTH` / `WQ_DEPTH` defaults. Every alternative stays one register
write away.

Two consequences of the rule are worth stating plainly, because the rule was fixed before the data:

- **×16 chose FCFS although FR-FCFS streams 6–7 % faster.** With the age cap at 256 (the value held
  in stage 1), FR-FCFS lets a CPU read that conflicts with a streaming bank wait until the cap: its p99
  sits at 211–250 cycles on `mixed_t64`, more than 2× FCFS's 80. Stage 2 shows that FR-FCFS with an
  age cap of 64 would have met the latency limit (p99 111 ≤ 160) at 0.911 efficiency. The rule did not
  sweep the age cap, so it could not find that point. Both are run-time settings (CONTROL.SCHED,
  POLICY.AGE\_MAX); Phase 11 measures FCFS and FR-FCFS/64 on the RTL.
- **×32 chose 8-entry queues** because 8 is within 1 % of 16 in efficiency (0.724 against 0.730),
  and on that axis the CPU p99 on `mixed_t64` rose from 33 to 112 cycles. That axis scaled the
  watermarks with the depth (6/2 at 8 entries); the shipped ×32 configuration keeps 12/4, and modelled
  whole it has neither cost (§6.6: 0.730 and a CPU p99 of 31). *Corrected 30 Oct 2026; the first
  version of this paragraph quoted the depth-axis figure as the cost of the shipped default.*

### 6.2 Hypotheses (plan §7.1) against the model

| Hypothesis written before running | Model result | Verdict |
| --- | --- | --- |
| ×16 roughly halves streaming throughput against BRAM | 104,926 against 213,311 frames/s by the same trace-span definition: 0.49× | holds |
| ×32 comes within the refresh, row-miss and turnaround losses of BRAM | 178,333 frames/s, 0.84× BRAM; 73 % of its own 244,141 bound, with 415 read/write turnarounds, 5 % row misses and 10 refreshes | holds, with a 16 % gap |
| On pure DMA streams FR-FCFS gains little over FCFS | FR-FCFS 0.914 against FCFS 0.817 (×16, open, row-bank-column, BL 8): **+12 %**, with the same row-hit share (0.94 / 0.93) and the same turnarounds (419 / 417) | **does not hold**: strict FCFS cannot open the next bank while the current burst transfers, so every row change costs its full tRP + tRCD |
| Under CPU interference FR-FCFS cuts DMA loss, at a CPU-tail cost bounded by the age cap | FR-FCFS finishes the mixed trace sooner in absolute cycles (21,660 against 22,074 at think 16), but its relative slowdown is larger (1.21 against 1.10) because it started faster; the CPU p99 sits at the cap (≈ 270–276 cycles with the cap at 256) | holds; the bound is exactly the cap |
| Closed page loses on streams, wins or ties on random single words | streams 0.898 against 0.914 (open); `cpu_uniform` 0.069 against 0.065; `syn_random` 0.233 against 0.226 | holds; both effects are small |
| Same-bank buffer placement shows row conflicts | bank-row-column (both streams always in one bank) has 16–21 % conflicts against 4–6 % for row-bank-column on ×16, and 7–9 % lower efficiency | holds; under row-bank-column the `aligned` / `shifted` placements barely differ, because banks rotate every row (1 KB) |

### 6.3 Other findings

- **Burst length 2 beats 8 here.** With BL 8, ×32 loses 17 % on `fft_stream` (0.604 against 0.730): a
  32-byte column burst ties up the bus longer at every read/write switch, and first-beat latency grows.
  BL 1 on ×16 is command-bound (two column commands per AXI beat) and loses 7.5 % (0.850 against 0.919).
- **CAS latency 2 (-7E)** is worth 2 % on streams and 14 % on the Kalman batch's mean read latency
  (14.8 against 17.2 cycles), because that traffic is latency-bound, not bandwidth-bound.
- **Refresh** costs 0.82 % of cycles by construction; postponement saves about 1 % on streams (0.851
  against 0.860 on ×16), and no forced refresh occurred with the chosen defaults.
- **DDR3 (model only):** on the real address streams the configuration ranking under DDR3-1600 timing
  matches SDR almost exactly (Spearman ρ = +0.99 on `fft_stream` and `kf_batch`), and the best
  configuration is the same. On the row-thrash pattern it does not (ρ = +0.50), because DDR3's eight
  banks and tFAW change which mapping spreads the thrash best. So the policy conclusions carry over for
  the SoC's real traffic, not for every pattern.

### 6.4 What Phase 11 compares, and the outcome

The model predicts, for the chosen defaults on `fft_stream`: **104,926 frames/s on ×16** and
**178,333 on ×32** (trace-span definition), with the row-hit shares, REF and turnaround counts of
table 5.3. Both figures hold for the configurations exactly as shipped (§6.6); the ×32 one was first
computed with 16-entry queues. Phase 11 replays the same traces through the RTL in UVM and reports the model
error per trace (`scripts/rtl_vs_model.py`). The PHY latencies assumed here (`cmd_lat` 1, `cap_lat` 2) are the
first thing that comparison checks.

**Outcome (Phase 11, `docs/rtl_vs_model.md`).** The RTL streams `fft_stream` at 84,009 frames/s on ×16 and
131,883 on ×32: 80 % and 74 % of these predictions (85,675 and 135,153 before the Phase 12 scheduler
redesign for 125 MHz, `docs/bug_postmortem.md` #8). The model had three things wrong, all fixed costs per
request: the RTL cuts a write into column bursts only after its last data beat (the model overlapped the two),
sends B only once every piece is queued, and has a read pipeline 7–8 cycles longer than `cmd_lat` + `cap_lat`.
With those three in the model (options, off by default so the tables above are unchanged), it is within 0.9 % of
the RTL on every recorded trace except `fft_stream` on ×32 (5.0 %). The streaming ranking mostly survives
the corrections: re-ranking the 18 scheduler × page × map configurations on `fft_stream` gives the same best
configuration at both widths (FR-FCFS, open, row-bank-column) and a rank correlation of 0.92; ×32's shipped
configuration stays first, and ×16's (FCFS, chosen for CPU latency, §6.1) moves from 8th to 11th. The
absolute frames/s figures above are the model's, not the hardware's.

**In the SoC (Phase 10, `rv_fft_soc/docs/sdram_integration.md` §9).** On the real system the ×16 choice does not
hold up: with the DMA streaming FFT frames from SDRAM, FR-FCFS (AGE\_MAX 256) streams 69 % faster than FCFS and
the CPU's random SDRAM reads are not slower under it (mean 347 against 378 cycles). The model's CPU traffic was
synthetic (§6.5) and the trade-off it found does not appear with this SoC's CPU. The reset value is unchanged
(v1.0 ships what the rule chose); CONTROL.SCHED = 1 is the recommended setting for streaming firmware on ×16.

### 6.5 Threats to validity

- The elastic replay keeps every recorded dependency, including ones the DMA does not really have, so
  it can only overstate slowdowns.
- CPU traffic is synthetic; its rate and locality are sweep parameters, not measurements.
- The crossbar and bridge latencies are not in the model; they add a constant to CPU latency and do
  not change rankings.
- The DDR3 set is labelled model-only everywhere; it is a sanity check on the policy ranking, not a
  claim about a DDR3 controller.

### 6.6 The shipped configurations, modelled whole (added 30 Oct 2026)

Each parameter above was chosen on its own axis: scheduler, page, map and BL on the stage-1 grid, which
runs 16-entry queues with watermarks 12/4; queue depth on an axis that scales the watermarks with the
depth. The ×32 build ships the combination 8-entry queues with watermarks 12/4, which no row of the
sweep contains. With an 8-entry write queue a high watermark of 12 is never reached, so write drain
never starts: writes are scheduled when no read can be served (none queued, or every queued read held
by a read-after-write dependency) or when the age cap promotes them. Found in Phase 8 while defining the
coverage bins for write drain. `scripts/predict_defaults.py` runs the model on exactly the reset values
(`results/policy_defaults.json`):

| Configuration (×32: FR-FCFS, open page, row-bank-column, BL 2) | `fft_stream` frames/s | efficiency | `mixed_t64` CPU p99 (cycles) |
| --- | --- | --- | --- |
| ×16 as shipped (FCFS, open, bank XOR, BL 2, queues 16, watermarks 12/4) | 104,926 | 0.860 | 83 |
| ×32 as shipped: queues 8, watermarks 12/4 | 178,333 | 0.730 | 31 |
| ×32 as the grid ran it: queues 16, watermarks 12/4 | 178,333 | 0.730 | 33 |
| ×32 queues 8 with the depth axis's watermarks 6/2 | 176,866 | 0.724 | 112 |

So the published predictions stand for the shipped builds, and the shipped ×32 combination is the best of
the three on both measures. On these traces, draining writes in batches at 6 costs reads more than it
saves in turnarounds. The defaults are kept. Write drain is still a run-time setting
(POLICY.WM\_HI ≤ 8 on ×32) and is covered by the verification (`docs/coverage.md`).
