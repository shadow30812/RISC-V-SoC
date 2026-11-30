# UVM environment architecture

The environment verifies `sdram_ctrl` (and, from Phase 9, the SoC's crossbar and bridge: `../rv_fft_soc/docs/xbar.md`) in UVM 1.2 on Vivado xsim 2026.1.
It is written from the AXI4 specification, the Micron SDR data sheet and `docs/interface.md`, never
from the RTL (plan rule 1). Every component below says what problem it solves here (plan rule 2); none
exists because tutorials have one.

## 1. Simulator constraints that shaped it

Phase 0 (`docs/uvm_qualification.md`) found these, and the environment is built around them:

| Finding | Consequence in the environment |
| --- | --- |
| The built-in random stream correlates consecutive values for some seeds (pair chi-square up to 9,254 against a 99.9 % point of 148); `dist` drifts beside other constraints; solutions are not uniform | All stimulus is drawn from `vip_rng` (xoshiro256\*\*, seeded per component from the run seed and the component's name: adding a component never shifts another's stream). Constraints are not used for distributions |
| `uvm_hdl_*` is compiled out, and `uvm_reg_backdoor`'s methods are not virtual | Generated registers derive from `sdram_bd_reg` (`dv/ral/sdram_bd_reg.svh`), which overrides `uvm_reg`'s virtual back-door hooks and reaches the RTL through an interface bound into the CSR block |
| `xcrg` needs a PRO licence (BASIC installed) | Coverage is counted twice: in covergroups (industry form, per-run percentages) and in named bins (`cov_bins`) that `coverage_report.py` merges across runs; each run cross-checks the two |
| Kernel crashes on a few legal constructs | Avoided, each with a comment at the place and a row in the qualification notes |

## 2. Components

| Component | Where | Problem it solves |
| --- | --- | --- |
| `axi4_agent` (master driver, reactive slave driver, monitor, coverage) | `dv/agents/axi4_agent` | The controller is an AXI4 slave with many transactions in flight; the crossbar has AXI4 on both sides. One agent, active as master or slave, serves both, which is the reuse claim |
| `axi4_master_driver` | same | Real masters overlap requests and stall on any channel; five threads (AW, W, AR, R, B) with random delay classes reproduce that, including W before AW |
| `axi4_slave_driver` + `axi4_slave_cb` callback | same | The crossbar needs memory-backed slaves with random latency and out-of-order IDs; the callback injects error responses without a second slave model |
| `axi4_monitor` | same | The scoreboard must see what happened on the pins, not what a driver intended; it publishes each transaction at acceptance (`ap_req`) and completion (`ap_done`), because the contract depends on both times |
| `axil_agent` + `axil_reg_adapter` | `dv/agents/axil_agent` | The register block is AXI4-Lite; the adapter lets the RAL model drive it front-door |
| `sdram_monitor` | `dv/agents/sdram_agent` | Turns pins into commands and data beats, following the mode register it sees itself (BL, CL), so nothing is taken from the RTL |
| `sdram_timing_checker` | same | An independent JEDEC-style checker from the data sheet's tables (one rule ID each); the Micron model, when available, is a second independent checker |
| `sdram_pin_driver` | same | Only for the checker self-test: exact legal and illegal command streams without a controller |
| `axi_mem_sb` (scoreboard) | `dv/env/axi_sb_pkg.sv` | A posted-write, read-reordering controller cannot be checked against one expected value without false failures or blind spots; it checks each read byte against the *set* of values the contract allows (value at acceptance, writes completed during the read, posted writes already seen) |
| RAL model (generated) | `dv/ral/` from `rdl/sdram_ctrl.rdl` | One source of truth for the registers; UVM's built-in hw\_reset, bit\_bash and access sequences prove the hand-written CSR RTL matches it |
| `uvm_reg_predictor` on the AXI4-Lite monitor | env | Keeps the mirror right whoever writes the registers (tests, firmware-like sequences) |
| Performance predictor (`ctrl_perf_pred`) | `dv/ctrl_env/ctrl_pkg.sv` (Phase 7) | Recomputes the counters from the pins and the AXI port only and compares them after the final snapshot: nine exactly (READS, WRITES, ACTS, PRES, REFS, DATA\_CYC, TURNS, RLAT\_SUM, RLAT\_MAX) plus the sum of the three row classes; the split between hit, empty and conflict depends on each request's first command, which the pins do not show, so it and the internal counters get bounds (`docs/interface.md` §5). A probe records the cycles of SNAPSHOT and CLEAR so events in the 3-cycle command pipeline fall on the right side of them |
| Virtual sequencer + virtual sequences | crossbar env (Phase 9) | Coordinating traffic on several AXI ports. The block env has one AXI master and the RAL; there the test's `traffic()` task forks the sequences and makes the register accesses itself (policy changes between phases, a mode reload under traffic), so a virtual sequencer would only add a layer. It appears where two masters must be coordinated |
| Placement check (address-map model + device back door) | `ctrl_base_test::check_placement` | After every test drains, each byte the scoreboard knows is looked up in the device model's storage at the bank / row / column the programmed map gives (written from `docs/design.md` §6, not from the RTL's `addr_map`). A mapping error applied the same way to reads and writes reads back correctly, so the scoreboard alone cannot see it |
| Factory overrides | tests | Swap in an error-injecting slave or a different driver per test, without changing the environment |
| `uvm_config_db` | everywhere | Virtual interfaces and per-agent configuration objects |
| Functional coverage (`ctrl_cov`) and probes (`ctrl_probe_if`) | `dv/ctrl_env` (Phase 8) | The plan's coverage groups (`docs/coverage.md`). Scheduler and refresh decisions are not visible on the pins, so a probe interface taps them; it feeds coverage only, never a pass / fail decision |
| Stall watchdog | `ctrl_base_test` | A hang fails the run after 20,000 cycles without an AXI completion instead of simulating until the time limit (Phase 5: an x32 splitter hang once grew one run until the machine ran out of memory) |

## 3. Validation before trust

1. `tests/checker_selftest` — the timing checker on 57 directed streams (50 in Phase 9, 57 now; T19 added four) (each rule silent on its legal
   case, firing alone on its illegal one) and the monitor decoding real pins. Result: 57 / 57
   (`results/uvm/checker_selftest__selftest__s1.json`, `selftest_cases`).
2. `ram_port_env` — the AXI4 agent and the scoreboard against RV32IMC_Zicsr v2.1's `axi4_ram_port`: 3 seeds
   clean (about 95,000 beats, 0 mismatches, 0 protocol-checker failures) and 3 RAM-port mutants (strobes
   ignored, read address step, write address stuck) all caught by the scoreboard
   (`results/uvm_ram_port_summary.json`).

## 4. Reporting

Each run prints machine-readable lines that `scripts/run_uvm.py` parses into the portfolio's
`rtl-regression-v1` JSON: `SBSTATS` (scoreboard), `SVASTATS` (Project 5's AXI4 checker and the other
bound assertions), `TIMINGSTATS` (SDRAM checker), `SELFTESTSTATS`, UVM report counts, and `COVBIN`
lines for coverage.
