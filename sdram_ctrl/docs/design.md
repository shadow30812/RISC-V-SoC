# sdram_ctrl design specification (Phase 2)

This is the specification the RTL is written from and the UVM environment is *not* written from (the
environment comes from the AXI4 specification, the SDRAM data sheet and `docs/interface.md`). It fixes
every decision before RTL: the blocks, the ordering contract, the scheduler rules, refresh,
initialisation, the address maps and the parameters. Numbers that came from a study say where.

Sources: Micron *256Mb: x4, x8, x16 SDRAM* data sheet, Rev. W 05/15 (`tmp/third_party/micron_sdram/`,
"DS" below, page numbers of that PDF); AMBA AXI4 specification (ARM IHI 0022); the policy study
(`docs/policy_study.md`).

## 1. What it is

An AXI4 slave that stores data in one MT48LC16M16A2 SDR SDRAM (×16) or two side by side (×32), at
clk\_cpu (125 MHz in the SoC). It accepts bursts of 1–256 beats of 32 bits, cuts them into the device's
column bursts, schedules ACTIVE / READ / WRITE / PRECHARGE / AUTO REFRESH commands under every timing
rule of the data sheet, and returns read data in the order the reads were accepted. A separate AXI4-Lite
slave holds the control, status, timing and policy registers and 16 performance counters
(`rdl/sdram_ctrl.rdl`, `docs/registers.md`).

```text
 s_axi AR ─► axi_front ──► read splitter ──► read queue  ──┐
 s_axi AW ─►   (checks,    write splitter ─► write queue ──┤
 s_axi W  ─►    buffers)                                   ▼
                  │ write data buffer (BRAM)          scheduler ◄── bank_fsm ×4, timing counters,
                  │ read reorder buffer (BRAM)            │         refresh_ctrl, init_seq
 s_axi R  ◄─ rob return ◄── read capture ◄────────────────┤ one command per cycle
 s_axi B  ◄─ (posted)                                     ▼
                                             cmd pipeline ─► sdram_phy ─► CS# RAS# CAS# WE# BA A DQM DQ CLK CKE
 s_axil   ─► sdram_csr (registers, counters) ◄─── perf_counters
```

*As built:* the blocks map onto the RTL files as follows. `axi_front` with both splitters is
`rtl/sdram_front.sv`, which also holds the two `rtl/addr_map.sv` instances; the scheduler and its queues are
`rtl/sdram_sched.sv`; the command pipeline (`cmd_issue` in §7) and the read capture are `rtl/sdram_backend.sv`,
which contains `rtl/sdram_timing.sv` (the per-bank state and timing counters), `init_seq`, `refresh_ctrl` and
`sdram_phy`; `sdram_csr` and `perf_counters` keep their names, and `rtl/sdram_ctrl_top.sv` joins them.

## 2. Parameters

| Parameter | Default | Range | Meaning |
| --- | --- | --- | --- |
| `DQ_WIDTH` | 16 | 16, 32 | One device or two. Fixes the column-burst size and the address split |
| `ID_W` | 4 | 1–8 | AXI ID width (2 behind the SoC crossbar: its master index plus the master's 1-bit ID) |
| `RQ_DEPTH` / `WQ_DEPTH` | 16 (×16), 8 (×32) | 4–32, power of two | Column-burst queue entries. ×32 uses 8 by the policy study's rule (§5.1 there). With the reset watermarks 12/4 an 8-entry write queue never starts a drain (writes go when no read can, or by the age cap); modelled whole, this shipped combination streams as fast as 16 entries and keeps the CPU's p99 at 31 cycles (policy study §6.6) |
| `ROB_WORDS` / `WBUF_WORDS` | 512 | 256–1024, power of two | Read reorder buffer and write data buffer, 32-bit words (2 KB each: room for two 256-beat bursts) |
| `BASE` | 0x9000\_0000 | aligned to the device size | AXI address of byte 0 of the SDRAM |
| `INIT_WAIT` | 12,500 | ≥ 100 µs of cycles | Power-up wait (DS p. 44: 100 µs). Not shortened in simulation |
| `TRAS_MAX` | 15,000 | cycles | 120 µs at 8 ns (DS Table 12): a row is closed before this |
| `TIMING_RST` | `TIMING_6A_125` | a `timing_t` | Reset value of TIMING0–2. Initialisation runs before firmware can write TIMING, so it must be legal for the part actually fitted: a -7E part needs `TIMING_7E_125` (its tRFC is 66 ns = 9 cycles; the -6A value, 8, is too short; found by the CL 2 test, `docs/bug_postmortem.md` #5) |
| `RD_EXTRA` | 0 | cycles | Extra read-capture delay for the board's round trip (§7) |

Device geometry (DS Table 2, ×16 part): 4 banks, 8,192 rows, 512 columns. A row is 1 KB on ×16 and
2 KB on ×32; the device is 32 MB (×16) or 64 MB (×32).

## 3. AXI front end (`axi_front`)

### 3.1 What is accepted

- **Bursts:** INCR, AxSIZE = 2 (4 bytes), 1–256 beats, any 4-byte-aligned address, not crossing a 4 KB
  boundary (an AXI rule; asserted, not handled).
- **Answered with SLVERR, without touching the device:** FIXED or WRAP bursts, AxSIZE ≠ 2
  (STATUS.ERR\_BURST); any beat beyond the device size (STATUS.ERR\_RANGE). An erroneous read still
  returns all AxLEN + 1 beats (data 0, RRESP = SLVERR), in its place in the acceptance order. An
  erroneous write takes its W beats and discards them, then answers B = SLVERR. STATUS.ERR\_SLVERR is
  set for both.
- **One AR and one AW per cycle at most.** An AR is accepted only when the reorder buffer has room for
  its whole burst (space reserved at acceptance), so a read already accepted never waits for buffer
  space and reordered column bursts can always land. An AW is accepted only when the write buffer has
  room for its whole burst. Before INIT\_DONE, while CONTROL.ENABLE = 0, and while a mode reload or a
  forced refresh is pending, AR and AW are not accepted (masters simply wait: AXI allows any AxREADY
  delay).
- **WSTRB** maps to DQM: on ×16 an AXI beat is two DQ beats with WSTRB[1:0] then WSTRB[3:2] as the
  inverted DQM pair; on ×32 one DQ beat with all four.

### 3.2 Splitting into column bursts

A **column burst** is one READ or WRITE command: an aligned block of BL device beats in one row
(DS p. 48: "a block of columns equal to the burst length is effectively selected"). Its size is
BL × DQ\_WIDTH / 8 bytes: 4 bytes for the ×16 default (BL 2), 8 for ×32 (BL 2), up to 32 (×32, BL 8).
Each AXI burst is cut into the column bursts it touches, one per cycle per direction, by a splitter
that walks the burst's byte range. Bytes of a column burst that the AXI burst does not cover are masked
(DQM high) on writes and dropped on reads. Because the block is aligned, a burst never wraps inside a
block, and rows are never crossed inside one column burst.

A queue entry holds: bank, row, column (block-aligned), the buffer word index and the byte mask, the
AXI transaction tag, a global arrival sequence number (for FCFS order) and the cycle it entered (for the
age cap).

### 3.3 Buffers and responses

- **Write data buffer** (BRAM, `WBUF_WORDS`): W beats are written as they arrive, with their strobes.
  Space is returned in AW order, when every column burst of the oldest write has been issued.
- **B (posted write):** sent once (a) every W beat of the burst is in the buffer **and** (b) every one of
  its column bursts is in the write queue. Condition (b) is what makes the read-after-write check
  complete (§4): any read accepted after this B is compared with all of the write's column bursts.
- **Read reorder buffer** (BRAM, `ROB_WORDS`): each accepted read reserves AxLEN + 1 words at the tail.
  Column bursts may complete in any order; each writes its words and marks them present. R beats leave
  from the head, **in acceptance order**, one per cycle, as soon as the head word is present: legal AXI
  for any master (same-ID order is a subset of acceptance order). `R_ORDER = "per_id"` (out of order
  across IDs) is costed in the results, not built.

## 4. Ordering contract (also in `docs/interface.md`)

1. **A read accepted after the B of an overlapping write returns that write's data** (or a later
   write's). Enforced by the read-after-write (RAW) check: when a read column burst enters the read
   queue it is compared with every write-queue entry with the same block address; it may not issue
   until those entries have issued (their WRITE commands precede its READ on the device, so the device
   returns the new data). Cycles in which the oldest serviceable read is held this way are counted
   (RAW\_HOLDS). Forwarding from the write buffer is the costed alternative (not built).
2. **Writes to the same block reach the device in acceptance order** (write-after-write): a write
   column burst may not issue while an older write-queue entry has the same block address.
3. **A read and a write in flight together to the same address** (the read accepted before the write's
   B) may return the old data, the new data, or a per-byte mix, as AXI allows (no ordering between the
   read and write channels). The scoreboard checks a set of legal values (`docs/uvm_architecture.md`).
4. **Responses:** R in acceptance order (so same-ID order holds); B in AW order.

## 5. Scheduler

### 5.1 State

- **Per bank (`bank_fsm`):** IDLE or ACTIVE(row); down-counters until ACT, RD/WR and PRE are allowed
  (from tRP, tRC, tRCD, tRAS, tWR and the read-to-precharge rule), the cycle of the last access
  (adaptive page) and the ACT cycle (tRAS max guard).
- **Global:** earliest READ and earliest WRITE (data-bus rules), earliest ACT to any bank (tRRD), the
  refresh busy window (tRFC), the mode-register window (tMRD), the last data direction (turnarounds).

### 5.2 Command rules (SDR; the controller never truncates a burst)

`t` is the command's cycle; BL the programmed burst length; CL the CAS latency.

| Rule | Constraint | Source |
| --- | --- | --- |
| ACT to RD/WR, same bank | t ≥ ACT + tRCD (ns rounded up to cycles, p. 51) | DS Table 12 |
| ACT to ACT, same bank | t ≥ ACT + tRC | Table 12 |
| ACT to ACT, other bank | t ≥ ACT + tRRD | Table 12 |
| ACT to PRE | t ≥ ACT + tRAS, and a row is never open longer than tRAS max − 64 cycles | Table 12 |
| PRE to ACT | t ≥ PRE + tRP | Table 12 |
| RD to RD (any bank) | t ≥ RD + BL (no truncation) | p. 52 |
| WR to WR | t ≥ WR + BL | p. 61 |
| RD to WR | t ≥ RD + CL + BL + 1 (data has left DQ, plus one idle cycle) | p. 54: "at least a single-cycle delay should occur between the last read data and the WRITE command" |
| WR to RD | t ≥ WR + BL | Table 13 (tCDL = 1 after the last data-in), p. 62 |
| RD to PRE, same bank | t ≥ RD + BL | p. 55: PRECHARGE "x cycles before the clock edge at which the last desired data element is valid, where x = CL − 1" |
| WR to PRE, same bank | t ≥ WR + BL − 1 + tWR | p. 62: "tWR after the clock edge at which the last desired input data element is registered" |
| Auto-precharge | the bank precharges at the earliest PRE time above (p. 69: "as if an explicit PRECHARGE command was issued at the earliest possible time"); the data sheet does not say the device waits for tRAS, so the controller sets A10 **only if that time already meets ACT + tRAS**, otherwise it issues the column command without A10 and an explicit PRECHARGE later; the next ACT waits that time + tRP | p. 69 |
| REF | every bank precharged with tRP met; nothing but NOP for tRFC | p. 44, Table 12 |
| LMR | every bank idle; nothing but NOP for tMRD | p. 46, Table 13 |
| Command bus | one command per cycle | — |

DQM is used only to mask write bytes: because no read is ever truncated by a write, the data sheet's
DQM-before-WRITE rule (DQM latency 2, p. 54) never applies. The UVM timing checker still checks it.

### 5.3 Selection

Each cycle the scheduler picks at most one command (CONTROL.SCHED):

- **FCFS** (×16 default): the oldest queued column burst of either queue, by arrival sequence number, is
  the only one that may issue a command (its ACT, PRE or column command), when that command is legal.
  A write waits until its data is in the buffer. Reads and writes share one order, so the RAW hold never
  fires.
- **FR-FCFS** (×32 default), in priority order:
  1. any column burst older than POLICY.AGE\_MAX cycles, oldest first; while one exists and is not held
     by RAW, nothing younger may issue (the age cap);
  2. within the class being served, row hits (column commands), oldest first; then the oldest's ACT or
     PRE. A PRECHARGE is never issued to a row that still has a serviceable queued hit;
  3. the class served is reads, except while draining writes (the write queue reached POLICY.WM\_HI,
     until it falls to WM\_LO), or when no read is queued, or when every queued read is held by RAW.

**How the choice is built, so that it fits one 8 ns clock (Phase 12, bug_postmortem.md #8).** The
rules above were first written as one cycle of logic: look at the timing counters, classify every queued
entry (row hit? may its next command go now?), pick one, issue it and update the counters and queues. In
the SoC on the FPGA that path was 78 logic levels and 35.6 ns long, more than four 8 ns cycles. The rules
are unchanged; the work is now spread over three clock cycles:

1. *Classify.* Every cycle, each queued entry's facts are worked out and stored in flip-flops: which
   command it needs next (column command, ACTIVE or PRECHARGE), whether that command will be allowed in the
   next cycle (the timing engine supplies "allowed next cycle" alongside "allowed now"), row hit, held by a
   write (RAW), overdue; per bank, whether queued entries hit its open row, the tRAS max guard and the
   page-close candidates.
2. *Choose* from those stored facts, into an output register. The stored facts are one or two cycles old,
   so whatever the last command and the one being issued now changed is masked: their banks, any column
   command after a column command, any ACTIVE after an ACTIVE, everything after AUTO REFRESH, LOAD MODE or
   PRECHARGE ALL. The entry being issued now is not chosen again.
3. *Present* the registered command, after one last check against this cycle's real permissions. A
   choice the masks missed is dropped and chosen again next cycle; it never breaks a rule (the back end
   also asserts every command it receives, and the UVM timing checker checks the pins).

The queues are fixed slots (an entry never moves), each queue with an *age matrix*: one bit per pair of
slots saying which arrived first, so "the oldest entry with property P" is a single layer of AND-OR logic
instead of a scan through an ordered list. RAW and write-after-write holds are a mask of the write slots an
entry waits for, set on arrival and cleared when those writes issue.

What it costs, measured by the Phase 11 replay (`scripts/rtl_vs_model.py`, the reset MODE: BL 2): latency.
A request's first command goes out later (the first read's data 2 cycles later than with one stage), two
commands to one bank are at least two cycles apart (three after an ACTIVE or PRECHARGE, whose tRCD and tRP
are 2 or 3 cycles anyway), and a column command still follows another every second cycle, which is what
BL 2 needs. The `fft_stream` replay went from 23,344 to 23,807 cycles on x16 (+2.0 %) and from 14,798 to
15,165 on x32 (+2.5 %); the other traces moved by under 1 %. Two first attempts were measurably worse, and
show what each part is for. Masks that blocked every column command right after a column command, and every
command to the last command's bank, are safe, but at BL 2 they allow one column command in three cycles:
the same replay lost 27 % (x16) and 14 % (x32) of its throughput. And classifying with "allowed next cycle"
permissions, while the choice is presented a cycle after that, delayed every command that waits on a timing
rule (ACTIVE to READ, PRECHARGE to ACTIVE) by one cycle; FCFS, which can only serve the oldest request, lost
11 % to 19 % in all but one of its SoC benchmark configurations. The masks now follow the exact rules of 5.2 for the command two cycles
back, and the timing engine reports what will be allowed two cycles ahead. Under FCFS the SoC is more
sensitive to latency than the replay (`rv_fft_soc/docs/sdram_integration.md` 9): the shipped configurations
moved by under 1 %, but x32 FCFS lost up to 46 % with the bank-row-column map, where longer latency lets the
DMA's reads and writes arrive more finely interleaved into different rows of one bank (read-write turns and
row conflicts both doubled). Area, the whole controller
implemented alone before and after (`results/timing_history/`, `results/ooc_timing.json`): x16 13,578 to
13,772 LUTs and 6,905 to 7,945 flip-flops; x32 12,910 to 11,429 LUTs and 5,599 to 5,900 flip-flops (the
age matrices and stored classifications are the extra flip-flops; why the x32 LUT count fell was not
investigated). `scripts/ooc_timing.py`
implements the controller alone at 125 MHz; it meets timing on both widths (x16 worst slack +0.391 ns,
13 levels; x32 +0.274 ns, 17 levels, the front end writing a column burst into a queue).

What the age cap protects against, found in Phase 8 while building a test that needs it (the
`starve` scenario, `docs/coverage.md`). Reads cannot starve other reads for long. R returns in acceptance
order and the read table holds 8 reads, so reads accepted after a waiting one stop being accepted while it
waits; their row hits run out and its PRECHARGE goes ahead. Writes can starve reads: during a write drain
whose WM\_LO the queue never falls to (a write stream that never pauses), reads are served only by the cap.
The ×32 runs of that scenario (watermarks 6/4) measured a waiting read served after 277 cycles with AGE\_MAX
256; with the cap disabled, the bounded-liveness assertion fired at AGE\_MAX + 2,048. The cap bounds when a
request's commands issue, not its data. A read's R beats still follow every read accepted before it, up to
two 256-beat bursts ahead in the reorder buffer.

### 5.4 Page policy (CONTROL.PAGE)

Open (default): rows stay open until a conflict, refresh or the tRAS max guard closes them. Closed: a
column command uses auto-precharge unless another queued entry hits the same row, or auto-precharge
would break tRAS (§5.2); then the row is closed by an explicit PRECHARGE as soon as tRAS allows. Adaptive: open, and
in a cycle with no other command a row idle for POLICY.PAGE\_TIMEOUT cycles with no queued hit is
precharged.

### 5.5 Refresh (`refresh_ctrl`)

A credit is added every TIMING2.TREFI cycles (976 = 7.8125 µs = 64 ms / 8,192 rows). A refresh is taken
when credits are owed and no request is queued or being split; if more than POLICY.REF\_POSTPONE credits
are owed (default 8, 15 acts as 14), refresh is **forced**: AR/AW acceptance stops, no new ACT is issued,
open banks are closed with PRECHARGE ALL when their PRE rules allow and every bank closed by an
auto-precharge has begun that precharge (the device keeps such a bank active until tWR after a WRITE's last
data; bug_postmortem.md #9; the mode reload's PRECHARGE ALL, §5.6, waits for the same), AUTO REFRESH is issued, and a forced
episode continues until no more than half the postponement limit is owed. REF\_MAXOWED records the
largest debt. With REF\_POSTPONE ≤ 14, every row is closed by a refresh within 15 × 976 = 14,640 cycles,
under tRAS max (15,000); the tRAS max guard of §5.1 covers TREFI values programmed above 976.
Once a refresh's PRECHARGE ALL is issued the refresh is **committed**: the scheduler is held (AR/AW
acceptance is not) until the AUTO REFRESH follows tRP later, so a request arriving in between cannot leave
the rows closed with the credit still owed (bug_postmortem.md #7, found while chasing that defect).

### 5.6 Initialisation (`init_seq`) and mode reload

After reset (DS p. 44–46): CKE high, NOPs for `INIT_WAIT` cycles (100 µs), PRECHARGE ALL, tRP, AUTO
REFRESH, tRFC, AUTO REFRESH, tRFC, LOAD MODE REGISTER (BA = 0, A[2:0] = BL code, A3 = 0 sequential,
A[6:4] = CL, A[8:7] = 00, A9 = 0 burst writes, A[12:10] = 0), tMRD, then STATUS.INIT\_DONE. Refresh
credits start counting at INIT\_DONE. CONTROL.RELOAD\_MODE: stop accepting, wait until idle, PRECHARGE
ALL, LMR with the MODE register, tMRD, resume.

## 6. Address mapping (`addr_map`, ADDR\_MAP.MAP)

Byte address offset `a = addr − BASE`; `b` = a without its byte-in-word bits (1 bit on ×16, 2 on ×32).

| MAP | Column | Bank | Row | Effect |
| --- | --- | --- | --- | --- |
| 0 row-bank-column | b[8:0] | b[10:9] | b[23:11] | consecutive rows rotate through the banks |
| 1 bank-row-column | b[8:0] | b[23:22] | b[21:9] | each bank is a quarter of the device |
| 2 bank XOR (×16 default) | b[8:0] | b[10:9] ^ b[12:11] | b[23:11] | breaks power-of-two strides into different banks |

Writable only while STATUS.BUSY = 0; a write while busy is ignored and sets STATUS.ERR\_LOCKED.

## 7. Command pipeline and PHY (`cmd_issue`, `sdram_phy`)

- **Three stages.** The scheduler's choice is registered at edge E (stage 1). In the next cycle the
  write-data streamer presents the write buffer's BRAM address from stage 1 (registered, not
  combinational from the scheduler's selection, which keeps that long path out of the scheduler); at
  E + 1 the command moves to stage 2 while the BRAM reads; at E + 2 the command and the first data
  word enter the output registers (IOB) together, and the device registers them at the next device
  clock edge. Every timing counter works in scheduler cycles; the pipeline delays commands and data
  equally, so the spacing on the pins is the spacing the scheduler decided. (Written as two stages
  before RTL; the third was added when the write-data path was implemented.)
- **Outputs:** CS#, RAS#, CAS#, WE#, BA, A, DQM and DQ (with its output enable) are registered in IOBs;
  CKE is held high after reset; the clock is forwarded (an ODDR on the FPGA; in simulation the device
  clock is clk\_cpu delayed by a set skew, `SIM_CLK_SKEW`). As built: only the bench with Micron's model
  delays it (6.5 ns, a transport delay; that model checks setup and hold, the behavioural one does not),
  and the SDRAM agent samples on clk\_cpu in every bench (postmortem T18).
- **Read capture:** read data for a READ registered by the device at edge D is valid at edges D + CL …
  D + CL + BL − 1 (DS p. 50, "the data will be available by clock edge n + m"); it is sampled into the input
  registers at those edges and written to the reorder buffer one cycle later. Whether this capture
  closes at 125 MHz depends on board delays; §8 of the plan and the FPGA phase report it under a stated
  assumption, with a phase-shifted capture clock as the costed fallback.

## 8. Registers and counters (`sdram_csr`, `perf_counters`)

The map is `rdl/sdram_ctrl.rdl` (generated documentation: `docs/registers.md`). The CSR block is
hand-written on Project 2's `axi_lite_slave.sv`. Reset values follow the build: ×16 uses FCFS / bank
XOR / BL 2; ×32 uses FR-FCFS / row-bank-column / BL 2 (policy study §5.1). Counters are 32-bit live
counters; CONTROL.SNAPSHOT copies all 16 into the readable shadows in one cycle, so firmware reads a
consistent set; CONTROL.CLEAR\_COUNTERS zeroes them. Counter definitions are in the RDL.

## 9. Not in v1.0

DDR timing (tFAW, tWTR, tRTP, tCCD > 1, ODT, DQS) and a DFI back end; self-refresh and power-down;
ECC; multiple ranks; QoS beyond the age cap; FIXED and WRAP bursts; narrow (AxSIZE < 2) transfers;
read forwarding from the write buffer; per-ID out-of-order R.
