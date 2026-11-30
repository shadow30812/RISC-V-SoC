# axi4_xbar and axil2axi4 (rv_fft_soc v2.2)

Two small blocks that let rv_fft_soc v2.2 put an SDRAM beside the existing memory: an AXI4 crossbar
(`rtl/axi4_xbar.sv`) so that two masters, the DMA engine and the CPU, can each reach both the core's
data RAM and the SDRAM controller, and a bridge (`rtl/axil2axi4.sv`) that turns the CPU's uncached
load/store path (AXI4-Lite) into the crossbar's second master. Project 7 plan, section 2.8; the SDRAM controller itself is
`deps/sdram_ctrl` (Project 7). This document covers what the two blocks do, why they are built the way
they are, and how they were verified. The SoC integration (Phase 10) is described in `architecture.md`
when it lands.

## 1. Where they sit

```text
 M0: axi4_dma (bursts) ─────────────────────────────┐                ┌─► S0: core's data RAM (axi4_ram_port)
                                                    ├─► axi4_xbar ───┤       0x0001_0000, 16 KB
 M1: CPU ─► mmio2axil ─► axil_interconnect ─► axil2axi4  2 x 2       └─► S1: sdram_ctrl
                          (window 0x9000_0000)  (single beats, ID 0)         0x9000_0000, 256 MB window
```

Before v2.2 the DMA was wired point-to-point to the RAM port (Project 5). The CPU itself keeps its
direct path to its own RAM; it only uses the crossbar to reach SDRAM. The crossbar is parameterised in
NM and NS and was verified at 2 x 2.

**ID widths.** The DMA drives constant IDs (reads 0, writes 1), so one ID bit carries all its
information, and the crossbar's masters have 1-bit IDs. With the master index prepended, the slaves see
2 bits: exactly the fixed 2-bit ID of RV32IMC_Zicsr's `axi4_ram_port`, which v2.2 must not change. (The plan
said 3 bits, assuming the DMA's 2-bit ID port passes through whole; its upper bit is always 0.)

## 2. axi4_xbar: what it does

| Behaviour | How |
| --- | --- |
| Routing | Slave *s* answers addresses with `(addr & SLV_MASK[s]) == SLV_BASE[s]`; the first match wins. |
| Arbitration | Each slave has one round-robin arbiter for AW and one for AR. A granted request is held until its handshake (AXI forbids changing a presented address). |
| Write data | W beats follow the AW grant order at each slave (a 4-deep FIFO per master and per slave records it), so the beats of two bursts are never interleaved. W that arrives before its AW waits. |
| IDs | The master's index is prepended to its ID on the slave side (1 + 1 = 2 bits at 2 x 2). B and R are routed back by that bit. |
| Responses | Each master's B and R are arbitrated round-robin among the slaves. An R burst holds its grant until RLAST; a presented B or R is held until the master takes it. |
| Same-ID order | A master may have a given ID outstanding at one slave only (reads and writes counted separately, up to `MAX_OUT` = 15 each). A request with that ID to another slave waits until the earlier ones complete. |
| Unmapped addresses | An internal default slave takes the burst (and its W beats) and answers DECERR (reads: LEN + 1 beats of zero). |

Not carried: AxLOCK, AxCACHE, AxPROT, AxQOS, AxREGION (nothing in the SoC drives them).

### 2.1 Design choices

**Per-slave round-robin, not fixed priority.** A fixed priority (CPU first) is simpler and gives the CPU
the lowest latency, but a DMA stream could then be starved by a CPU loop that keeps the RAM busy, or the
reverse if DMA came first. Round-robin bounds every master's wait to one burst from the other master per
grant. Cost: the CPU can wait behind a 256-beat DMA burst; the SDRAM controller's own reordering
(Project 7's FR-FCFS) cannot help with that, because the crossbar has already serialised the two.
The fairness bound is an RTL assertion (`g_fair`, NM = 2): a slave never grants AW (or AR) to the same
master twice in a row while the other master was waiting.

**Same-ID stall instead of a reorder buffer.** AXI requires responses with one ID to return in order.
The two slaves have very different latencies (on-chip RAM: a few cycles; SDRAM: tens), so a burst sent to
the RAM after one to the SDRAM would overtake it. A reorder buffer would hold the RAM's response; the
stall simply delays the second request until the first completes. The DMA's transfers each stay in one
slave (a copy from SDRAM to RAM reads with ID 0 from one and writes with ID 1 to the other), and the
bridge has one access in flight, so the stall costs almost nothing in practice and needs no storage. The order test (section 4) forces the worst case on purpose.

**ID width + 1, not a remapping table.** Prepending the master index is the standard approach and needs
no state. It is why sdram_ctrl's `ID_W` is 2 in the SoC (`deps/sdram_ctrl/docs/design.md`), which also
matches RV32IMC_Zicsr's `axi4_ram_port`, whose ID is fixed at 2 bits.

**R grant held until RLAST.** AXI allows R bursts with different IDs to interleave, but the DMA was
verified only against the RAM port, which never interleaves (and the bridge makes single beats). Holding
the grant costs the other slave's waiting beats a few cycles.

**DECERR from inside the crossbar.** Without a default slave, a burst to an unmapped address would hang
the master forever. The internal slave also drains the W beats, which matters: a write's data must be
taken even when it will be discarded.

**W FIFO depth 4.** One entry per AW accepted but not yet fully written, so up to four writes can be
in flight per master and per slave (a smaller FIFO would serialise writes to the slow SDRAM); when a master's FIFO (or a slave's) is full, that master's next AW (or any
AW to that slave) waits (`w_route_fifo_full` coverage bin, hit in every random run).

## 3. axil2axi4: what it does

Each AXI4-Lite access becomes one AXI4 burst of one 4-byte beat (AxLEN 0, AxSIZE 2, INCR, ID 0):

- **Write**: AW and W are taken in either order into holding registers, then presented on the AXI4 side
  (each until its own handshake, WLAST = 1); the slave's BRESP is returned unchanged.
- **Read**: AR is taken and presented; the single R beat (RLAST = 1) comes back with its RRESP.
- A read and a write may be in flight together; each direction has one at a time.

**Why no cache, no bursts.** The CPU's path to the SDRAM window is uncached MMIO: `axil_interconnect`
issues one AXI4-Lite transaction at a time, so there is nothing to merge into bursts, and since nothing
caches SDRAM, there is nothing to keep coherent with the DMA engine. This is a stated decision, not an
omission: bulk data moves by DMA, and the CPU only touches SDRAM for set-up and checks. Cost: CPU reads
from SDRAM pay the full latency every time (measured in Phase 10).

## 4. Verification

The environment (`dv/xbar_env/`) is built from sdram_ctrl's UVM VIP (`deps/sdram_ctrl/dv/agents/`), not a
copy of it, and the regression reuses sdram_ctrl's driver (`scripts/run_xbar.py` imports
`deps/sdram_ctrl/scripts/run_uvm.py`), so every run is memory- and time-limited and leaves the same
records.

### 4.1 Crossbar bench (`tb_xbar`)

Two active AXI4 master agents (1-bit IDs) drive the crossbar. Two reactive slave agents answer it,
out of order across IDs, with random latencies and READY delays; 5 % of their legal bursts are answered
SLVERR. Checks:

| Check | What it catches |
| --- | --- |
| Routing scoreboard (`xbar_route_sb`) | Every master-side burst appears exactly once at the slave its address decodes to, with the same address, length, size, burst type, write data and strobes, and its response and read data come back unchanged. Unmapped bursts must be answered DECERR and reach no slave. Prints `XBARSTATS`. |
| Same-ID order check | Responses to one master with one ID come back in request order. |
| Project 5's AXI4 protocol checker | On all four ports (handshake stability, WLAST, outstanding limits). |
| RTL assertions | Round-robin fairness (`g_fair`), FIFO bounds. |
| Coverage | 25 crossbar bins via a probe interface (contention per slave and channel, same-ID stalls, W before AW, full W FIFO, R grant held while the other slave waits, B from both slaves at once, every master-to-slave route per direction and the unmapped route), plus the VIP's AXI4 port model on all four ports. |

Tests: `xbar_rand_test` (random mix incl. 5 % unmapped, 4 seeds), `xbar_contend_test` (both masters on
one slave, one seed per slave), `xbar_order_test` (ID 0 alternating between a fast and a slow slave,
the worst case for the same-ID rule; 2 seeds).

### 4.2 Bridge bench (`tb_bridge`)

The VIP's AXI4-Lite master agent drives the bridge; a reactive AXI4 slave agent answers it (DECERR
outside its window, SLVERR injected on 10 % of bursts by a callback). A scoreboard pairs each AXI4-Lite
access with the AXI4 burst made from it and requires one single-beat INCR burst with ID 0, the same
address, data and strobes, and the slave's response (and read data) passed back unchanged. Project 2's
AXI4-Lite protocol checker sits on one side and Project 5's AXI4 checker on the other. Prints
`BRIDGESTATS`. 3 seeds of 400 accesses.

### 4.3 Mutation

Eight planted bugs (`scripts/run_xbar.py`, `--suite xbar_mut`); each must make at least one run fail:

| Mutant | Bug |
| --- | --- |
| `w_route_any` | W beats sent to whichever slave won AW last |
| `id_no_index` | master index not prepended (responses routed by the slave's ID alone) |
| `no_id_stall` | same-ID ordering stall removed |
| `rr_stuck` | round-robin pointer never advances |
| `decerr_okay` | default slave answers OKAY |
| `r_no_lock` | R grant released after every beat |
| `br_bresp_okay` | bridge always answers OKAY to writes |
| `br_strb_full` | bridge writes every byte regardless of strobes |

What the first campaign taught (2026-10-30): `r_no_lock` survived. Interleaving R bursts with different
IDs is legal AXI, so no protocol checker can object; "never interleave" is this design's own rule (section
2.1), and nothing checked it. The RTL now asserts it (`g_rburst`), which kills the mutant. The same campaign
showed `no_id_stall` as "crashed": it had been caught, but its runs logged over 10,000 errors and the
regression driver misread the five-digit count (sdram_ctrl `docs/bug_postmortem.md` T13). Mutant runs now
also stop at their first 20 errors.

### 4.4 Results

<!-- xbar:begin -->
Regression (`--suite xbar`): **11 of 11 runs pass**, 31.5 s wall (builds reused from an earlier run, 4 simulations at a time).

| Bench | Runs | Checked | Error responses checked |
| --- | --- | --- | --- |
| crossbar | 8 | 24000 bursts (m0→s0 5842, m0→s1 5831, m1→s0 5952, m1→s1 5749) | 626 unmapped (DECERR) |
| bridge | 3 | 1200 AXI4-Lite accesses | 86 SLVERR, 123 DECERR |

Mutation (`--suite xbar_mut`): **8 of 8 planted bugs caught.**

| Mutant | Runs | Runs that failed | First failing layer(s) |
| --- | --- | --- | --- |
| `w_route_any` | 8 | 8 | AXI protocol SVA (7), AXI agent check (1) |
| `id_no_index` | 8 | 8 | AXI protocol SVA (8) |
| `no_id_stall` | 8 | 6 | AXI protocol SVA (6) |
| `rr_stuck` | 8 | 8 | RTL assertion (8) |
| `decerr_okay` | 8 | 4 | scoreboard (4) |
| `r_no_lock` | 8 | 4 | RTL assertion (4) |
| `br_bresp_okay` | 3 | 3 | scoreboard (3) |
| `br_strb_full` | 3 | 3 | scoreboard (3) |
<!-- xbar:end -->

### 4.5 Coverage

Merged with sdram_ctrl's coverage script:

```text
python3 deps/sdram_ctrl/scripts/coverage_report.py --cov results/xbar/uvm/cov --prefix "" \
    --runs results/uvm_xbar_summary.json --json results/xbar/coverage.json --doc docs/xbar.md --write-doc
```

<!-- cov:begin -->
Merged over 11 runs. Total: 273 of 273 bins hit (100.0 %).

| Group | Runs | Bins hit | Defined | % | Fewest hits on a bin | Holes |
| --- | --- | --- | --- | --- | --- | --- |
| `axi4:m0` | 8 | 57 | 57 | 100.0 | 27 | none |
| `axi4:m1` | 8 | 57 | 57 | 100.0 | 29 | none |
| `axi4:s0` | 8 | 57 | 57 | 100.0 | 51 | none |
| `axi4:s1` | 8 | 57 | 57 | 100.0 | 54 | none |
| `axi4:sagt` | 3 | 20 | 20 | 100.0 | 2 | none |
| `xbar` | 8 | 25 | 25 | 100.0 | 22 | none |

Excluded bins:

| Group | Bin | Reason |
| --- | --- | --- |
| `axi4:m0` | `id_2` | the port's ID is 1 bit wide |
| `axi4:m0` | `id_3` | the port's ID is 1 bit wide |
| `axi4:m1` | `id_2` | the port's ID is 1 bit wide |
| `axi4:m1` | `id_3` | the port's ID is 1 bit wide |
| `axi4:sagt` | `id_1` | the port's master only uses ID 0 |
| `axi4:sagt` | `id_2` | the port's master only uses ID 0 |
| `axi4:sagt` | `id_3` | the port's master only uses ID 0 |
| `axi4:sagt` | `len_16_rd` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `len_16_wr` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `len_17_255_rd` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `len_17_255_wr` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `len_256_rd` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `len_256_wr` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `len_2_15_rd` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `len_2_15_wr` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `out_1` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `out_2_3` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `out_4_7` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `out_8p` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_16_out_0` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_16_out_1` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_16_out_2_3` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_16_out_4_7` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_16_out_8p` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_17_255_out_0` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_17_255_out_1` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_17_255_out_2_3` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_17_255_out_4_7` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_17_255_out_8p` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_1_out_1` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_1_out_2_3` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_1_out_4_7` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_1_out_8p` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_256_out_0` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_256_out_1` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_256_out_2_3` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_256_out_4_7` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_256_out_8p` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_2_15_out_0` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_2_15_out_1` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_2_15_out_2_3` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_2_15_out_4_7` | axil2axi4 makes single-beat bursts, one at a time |
| `axi4:sagt` | `x_len_2_15_out_8p` | axil2axi4 makes single-beat bursts, one at a time |
<!-- cov:end -->

Bins that cannot be hit by construction are excluded, each with its reason (table above): the masters'
IDs are 1 bit wide (no ID classes 2 and 3), and the bridge makes only single-beat ID-0 bursts one at a
time. The first merge had two real holes: no SLVERR had ever passed through the crossbar (the reactive
slaves never produced one, while sdram_ctrl does), and the shared AXI4 port model had no DECERR bins for
a port behind an interconnect. Both were fixed (SLVERR injection, `axi4_cfg.allow_decerr`) before the
numbers above.

### 4.6 Bugs found

`docs/bug_postmortem.md` S6: a presented R or B response could change before the master took it (found
by the protocol checker on the first run; fixed with response locks).

## 5. What this does not show

- The crossbar was verified at 2 x 2 with 1-bit master IDs, the SoC configuration. Other NM / NS values
  elaborate but were not simulated; the fairness assertion is written for NM = 2.
- The slaves are reactive models, not the on-chip RAM and sdram_ctrl themselves; the SoC-level
  regression (Phase 10) runs the real ones.
- Latency through the crossbar and the bridge is measured in the SoC, not here.
