# sdram_ctrl: an AXI4 SDR SDRAM controller, verified with UVM

Project 7 of the EE Core portfolio. An AXI4 slave that stores data in one Micron MT48LC16M16A2 SDR SDRAM
(×16, 32 MB) or two side by side (×32, 64 MB), at the SoC's 125 MHz. It cuts AXI bursts into the chip's
column bursts, schedules ACTIVE / READ / WRITE / PRECHARGE / AUTO REFRESH under every timing rule of the
data sheet, reorders for row hits (FR-FCFS with an age cap) while returning read data in acceptance order,
refreshes with postponement, and exposes its policy, timing and 16 performance counters through AXI4-Lite
registers generated from one SystemRDL source. It is verified by a UVM 1.2 environment on Vivado xsim,
written from the AXI4 specification and the data sheet rather than from the RTL, whose agents are then reused
unchanged to verify the SoC's new 2 × 2 AXI4 crossbar (`../rv_fft_soc`, v2.2).

**Status: done (Phases 0–12): v1.0, the crossbar, SoC integration, benchmarks and FPGA.** Measured numbers are in `docs/results.md`, generated from the run records by
`scripts/write_results.py`; nothing there is typed by hand.

| Phase | State |
| --- | --- |
| 0, tools | done: xsim's UVM qualified feature by feature (15 PASS, 7 GAP, each gap with its workaround: `docs/uvm_qualification.md`); PeakRDL pinned in the uv env `sdramrdl`; Micron's Verilog model in `../third_party/micron_sdram/` (a second, independent timing checker: it found RTL bug #6). The EDA Playground portability check is left to the end |
| 1, policy study | done: a cycle-level Python model (`model/mc_model.py`) replaying traffic recorded from the SoC, a rule for choosing written before the results, and the chosen defaults: ×16 FCFS, open page, bank-XOR map; ×32 FR-FCFS, open page, row-bank-column. Predicted 104,926 FFT frames/s on ×16 and 178,333 on ×32 (`docs/policy_study.md`, `results/policy_defaults.json`) |
| 2, specification | done: `docs/design.md` (blocks, queues, scheduler rules, refresh, maps, parameters), `docs/interface.md` (the ordering contract and the counters' promises), `rdl/sdram_ctrl.rdl`, `docs/uvm_architecture.md` |
| 3, VIP | done: AXI4, AXI4-Lite and SDRAM agents; an independent timing checker (57/57 self-test cases); the agents and scoreboard proven first on RV32IMC_Zicsr v2.1's RAM port, including three planted bugs |
| 4–7, RTL | done: back end (timing engine, initialisation, refresh, 3-stage pipeline, PHY), front end (splitter, write buffer, reorder buffer, RAW check), scheduler (FCFS / FR-FCFS, age cap, page policies, write drain, three address maps; three pipeline stages since Phase 12, so that it meets 125 MHz: `docs/design.md` 5.3, postmortem #8), registers and counters. `verilator -Wall` clean at both widths (`scripts/lint.py`) |
| 8, v1.0 | done: the block regression (smoke, random, 11 scenarios, register tests, the full policy matrix, at both widths), coverage merged to every defined bin (`docs/coverage.md`), and a 14-mutant campaign (`docs/results.md`) |
| 9, crossbar | done in `../rv_fft_soc`: `axi4_xbar` and `axil2axi4`, verified with these agents (`../rv_fft_soc/docs/xbar.md`): 100 % coverage, 8/8 mutants |
| 10–12 | done: the SoC with the controller behind the crossbar (rv_fft_soc v2.2), firmware, benchmarks, non-regression of v2.1 (143 records identical); the RTL against the model's predictions (`docs/rtl_vs_model.md`); the scheduler redesigned for 125 MHz (postmortem #8) and the FPGA build of the whole SoC: both widths meet 125 MHz and the SDRAM pins' data-sheet timing (`rv_fft_soc/results/fpga_sdram.md`, `rv_fft_soc/docs/sdram_integration.md` §10) |

## Design choices

Each major choice, what else could have been done, why this one, and what it costs. The crossbar's choices are in `../rv_fft_soc/docs/xbar.md` §2.1.

| Choice | Alternatives | Why | Cost |
| --- | --- | --- | --- |
| Policies chosen by a cycle-level model on recorded SoC traffic (`docs/policy_study.md`), by a rule written before the results | Pick the knobs by experience, then tune the RTL | The performance is decided by measurement before any RTL exists, and the RTL can then be checked against a prediction | A model, its own command checker and a sweep to build first |
| Scheduler: FCFS on ×16, FR-FCFS with an age cap on ×32 | One scheduler for both | Each width's choice by the rule: FR-FCFS with the cap at 256 failed the latency rule on ×16 | Two configurations to verify |
| Open page on both widths | Closed page (auto-precharge); adaptive | Streams favour open rows | A conflict costs PRECHARGE + ACTIVE before the READ |
| Bank XOR map on ×16, row-bank-column on ×32 | One map for both; bank-row-column | The study's best for each width | Placement must be checked separately, since a wrong map applied consistently still reads back correctly |
| Refresh credits: postpone up to 8 while busy, refresh when idle, force beyond | Refresh exactly every 976 cycles | A stream is not interrupted at the worst moment; the 64 ms budget is what counts | A forced episode is a burst of up to nine refreshes that delays everything queued |
| Posted writes: B as soon as the data is buffered and queued | B after the data reaches the chip | A CPU store does not wait for a row activation | The read-after-write check: a later read of the same column burst waits for the queued write |
| Read data in acceptance order, through a 2 KB reorder buffer | Per-ID reordering (all AXI requires) | Simpler for every master; nothing in the SoC needs one ID to overtake another | A read is accepted only when the buffer can hold its whole burst |
| Never cut a burst short | Interrupt a burst with a READ, WRITE or PRECHARGE (legal) | Simpler to verify; with short bursts it costs nothing | None measured |
| Timing in registers, with a reset value set per fitted part (TIMING_RST) | Timing fixed in the RTL | Another speed grade or clock needs no new RTL; initialisation is already legal before firmware runs | A build parameter to set for the part (found by the CL 2 test, postmortem #5) |
| Registers from one SystemRDL file (RTL hand-written, model and header generated) | Write the registers, the header and the model by hand | Firmware, testbench and document cannot disagree; UVM's register tests prove the RTL matches | A generator in the build (PeakRDL) |
| A UVM environment | A directed, self-checking testbench like the earlier projects | The correct behaviour is a set of legal outcomes, the stimulus space is large, and the agents are reused (the crossbar in Phase 9) | Vivado xsim's UVM had to be qualified first, and its gaps worked around |


## Documents

| Document | Content |
| --- | --- |
| `docs/design.md` | the specification the RTL is written from (the choices are summarised under "Design choices" above) |
| `docs/interface.md` | what a master may rely on: ordering, responses, the counters |
| `docs/policy_study.md` | Phase 1: the model, the traces, the choice rule and its result |
| `docs/registers.md` | the register map (generated from `rdl/sdram_ctrl.rdl`) |
| `docs/uvm_architecture.md` | every component of the environment and the problem it solves |
| `docs/uvm_qualification.md` | Phase 0: what xsim's UVM does and does not do, and the workarounds |
| `docs/coverage.md` | the coverage model, the merged result, the holes and how they were closed |
| `docs/results.md` | measured results (generated) |
| `docs/bug_postmortem.md` | every defect after first writing: RTL (#1–#9), testbench and scripts (T1–T19), and what found each |
| `docs/rtl_vs_model.md` | Phase 11: the RTL replaying the policy study's traces against the model's predictions (generated) |
| `docs/vip_reuse.md` | which environments use each VIP unit, and how much of each is shared code (generated) |
| `results/timing_history/` | Vivado reports of each step of the scheduler's redesign for 125 MHz (postmortem #8) |

## Running

```bash
. ../tools_env.sh
python3 scripts/run_uvm.py --suite checker_selftest   # the timing checker's self-test
python3 scripts/run_uvm.py --suite ram_port           # the VIP on a known-good design
python3 scripts/run_uvm.py --suite backend            # Phase 4: the back end alone
python3 scripts/run_uvm.py --suite ctrl_full          # the block regression (212 runs)
python3 scripts/run_uvm.py --suite ctrl_mut           # the mutation campaign
python3 scripts/coverage_report.py --runs results/uvm_ctrl_full_summary.json --write-doc
python3 scripts/write_results.py
python3 scripts/lint.py
python3 scripts/ooc_timing.py                          # the controller alone in Vivado at 125 MHz, both widths
python3 scripts/rtl_vs_model.py                        # Phase 11 (needs --suite ctrl_trace first)
```

Every simulation runs at `nice 19` on cores 0 to min(cores, 12) − 1 (`0-11` here; `SDRAM_CPUS` overrides, e.g. `SDRAM_CPUS=0-3`) in a memory-limited systemd scope (`scripts/xsimlib.py`).
Parallelism is set by memory, not cores: each run reserves 1.2 × its last measured resident peak plus 0.15 GB (2 GB when it has no record; `estimate_gb` in `scripts/run_uvm.py`) (simulations take
0.4–2 GB), all of them share a 5 GB ceiling, and at most four run at once. Fixed job counts (12, then 4)
ran the 13 GB development laptop out of memory on 2026-10-30; `scripts/xsimlib.py` explains the numbers.

## Setup

- Vivado 2026.1 (xsim with its precompiled UVM 1.2). xsim must run with the normal `HOME` (licence check).
- Verilator 5.030 for lint (`../tools_env.sh`).
- PeakRDL (and matplotlib for the policy sweep plot), pinned in `requirements.txt`, in the uv env `sdramrdl`:
  `bash ../setup_python.sh sdram_ctrl` makes it;
  `sdramrdl/bin/python scripts/gen_regs.py --check` confirms the generated files are current.
- Micron's MT48LC16M16A2 Verilog model in `../third_party/micron_sdram/` (needs a Micron sign-in to download;
  not redistributed here).
