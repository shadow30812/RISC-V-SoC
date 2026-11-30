# rv_debug v1.0 — Phase 1 specification

RISC-V external debug for the RV32I core (v2.2) and rv\_fft\_soc (v2.3): JTAG TAP, debug transport module
(DTM), DMI clock crossing, debug module (DM), core debug mode, and the SoC paths the DM uses. Every block
below is implemented exactly as written. A change after Phase 1 is a recorded spec change (§14, with the
reason; `docs/findings.md` if a defect caused it).

Where this specification decides differently from the project's original plan, §1 lists the change and the reason.

## 0. Sources and conventions

| Source | Used for |
| --- | --- |
| RISC-V External Debug Support, version 0.13.2 | the behaviour. The design reports `dtmcs.version = 1` and `dmstatus.version = 2` (0.13). Fields added in 1.0 (`ackunavail`, `setkeepalive`, `ndmresetpending`, `stickyunavail`, `relaxedpriv`, `dcsr.v`, `ebreakvs/vu`, `sizehi`) read 0 and ignore writes |
| OpenOCD v0.12.0 `src/target/riscv/debug_defines.h` (the header OpenOCD generates from the spec's XML) | every bit position in this document. Checked field by field on 2026-11-15 (§13) |
| OpenOCD v0.12.0 `riscv-013.c`, `riscv.c` (read at the v0.12.0 tag; the installed binary is xPack 0.12.0-7) | what the stock tool does with a DM that has no program buffer (§2) |
| `RV32IMC_Zicsr/docs/trap_design.md`, `RV32IMC_Zicsr/src/*.v`, `RV32IMC_Zicsr/sw/link.ld` | the core facts in §9–§10 |
| `rv_fft_soc/docs/memory_map.md`, `rv_fft_soc/rtl/soc_top.sv`, `axil_interconnect.sv`, `axi4_xbar.sv` | the SoC facts in §8 and §11 |
| `async_fifo/docs/interface.md` | the FIFO's latency and reset rules (§5) |

Field access types: **R** read-only, **RW** read/write, **W1** write 1 for an action (reads 0), **W1C** write
1 to clear, **WARL** write any value, read back a legal one, **0** reads 0 and ignores writes. "Reset" means
the DM's own reset (§3.2) unless it says otherwise.

## 1. Changes from the plan

| # | Plan (§) | This specification | Why |
| ---: | --- | --- | --- |
| C1 | Instruction RAM written through a debug-only alias window (e.g. `0xA000_0000`), so `load` needs an offset (§2.5) | **Unified debugger view** (§8.2): system bus accesses to `0x0000_0000 + [0, RAM size)` go to the **instruction RAM**, `0x0001_0000 + [0, RAM size)` to the data RAM, `0x8000_0000` and up to MMIO | The firmware linker script already keeps code and data at disjoint addresses (`.text` at 0, `DATA_BASE = 0x0001_0000`, `RAM_ADDR_WIDTH <= 14`). The debugger's view can therefore be the ELF's own view: GDB `load` works with **no offset**, disassembly reads real code, and software breakpoints (an `ebreak` written into instruction RAM) work. The CPU still cannot reach any of this path |
| C2 | SBA on a new master port of `axil_interconnect` (§2.4, §2.7) | An **SBA router** with three targets: the instruction-RAM debug port, the data RAM's AXI4 port, and `axil_interconnect` through a new 2-master arbiter (§8, §11) | The data RAM sits inside `rv32i_core` and never reaches the AXI4-Lite bus (`memory_map.md` §1); its only outside path is the AXI4 DMA port. `axil_interconnect` has exactly one master, so it gets an arbiter in front instead of a change |
| C3 | `sbaccess32` only (§2.4) | `sbaccess8`, `sbaccess16`, `sbaccess32` | OpenOCD picks the bus access size from the access (`sba_supports_access`); GDB reads strings byte by byte and writes a compressed `c.ebreak` as 2 bytes. The data and instruction RAMs have byte enables, so the cost is lane steering. MMIO stays word-only (§8.4) |
| C4 | DMI FIFOs of depth 4 (§2.3) | depth **2** (`ADDR_WIDTH = 1`) | At most one request is ever outstanding (the DTM answers busy otherwise, §4.3). Depth 2 is the smallest the FIFO allows. The plan contradicted itself (depth 2 in its options table, 4 in its decision) |
| C5 | `dscratch0`, `hartinfo.nscratch = 1` (§0.2, §2.4) | no `dscratch`; `nscratch = 0` | Only program-buffer code uses `dscratch`, and this DM has no program buffer. Saves 32 flip-flops |
| C6 | Two execute-address triggers (§2.6) | two `mcontrol` triggers with **execute, load and store** address match (`match = 0`), `action` 0 or 1 | OpenOCD sets watchpoints with the same `mcontrol` type and an exact-address match (`riscv.c` `add_trigger`). With load/store match, GDB `watch` is a hardware watchpoint instead of single-stepping every instruction over JTAG. The match runs in EX, where misaligned-access exceptions are already detected and the access is suppressed (§10.6). Value (data) triggers stay out, as planned |
| C7 | SBA arbitration "CPU first, SBA when idle" (§2.7) | **round-robin, parked on the CPU** (§11.2) | CPU-first starves the debugger forever when the firmware polls a status register in a loop. Round-robin bounds each master's wait to one transaction of the other. Parking on the CPU with a combinational pass-through keeps an idle debugger at zero cycles of cost |
| C8 | I-cache invalidate on resume (§2.5) | **I-cache and D-cache** flushed on every resume and step | The D-cache is write-through, so a flush loses nothing. It makes system-bus writes to data RAM made while the hart was halted visible in every `DMA_COHERENCY` mode, not only `"snoop"` |
| C9 | — | `dcsr.stopcount = 1` (read-only): `mcycle`, `minstret` and the hpm counters stop in debug mode | A debugging session does not pollute the performance counters, and the invariant `mcycle = minstret + sum(mhpmcounter3..11)` keeps holding |
| C10 | — | A register that does not exist answers abstract command error **3 (exception)**, never 2 (not supported) | OpenOCD 0.12 permanently disables abstract CSR access after one "not supported" on any CSR (`register_read_abstract`), and GDB's `info all-registers` probes all 4096 CSRs. With 2, one probe would make every later CSR access fail (§7.2) |
| C11 | "No software breakpoints" listed as a cost (§0.2) | Software breakpoints work (C1 + C8) | OpenOCD writes `ebreak` through system bus access; resume flushes the I-cache. Hardware triggers stay available for code it cannot write |
| C12 | IDCODE "to be fixed" (§2.2) | `0x1000_8001` (§3.3) | |
| C13 (Phase 4) | Trigger CSRs reachable by M-mode CSR instructions as well (§10.6 first draft) | `tselect`, `tdata1`, `tdata2`, `tinfo` are reachable **only through abstract commands**, like `dcsr` / `dpc`; an M-mode CSR instruction on them is an illegal instruction | Every trigger then belongs to the debugger, so `tdata1.dmode` needs no write protection logic and firmware can never move a debugger breakpoint. The cost is that M-mode code cannot use triggers for its own purposes (no such code exists here). riscv-tests `McontrolTest`, which programs triggers from M-mode, therefore cannot apply (Phase 6, `results/riscv_debug_suite_classified.json`) |

Unchanged: no program buffer; abstract *Access Register* only; one hart; the Project 1 async FIFO for the
DMI crossing (confirmed in §5); `EN_DEBUG` parameter, default 0, every earlier build bit-identical.

## 2. What stock OpenOCD 0.12 needs (read from its source)

These are the facts the design depends on. Phase 3 confirms each against OpenOCD's own debug log
(`-d3`) on the DM with a stub hart.

| # | OpenOCD behaviour (`riscv-013.c` / `riscv.c`, v0.12.0) | Consequence here |
| ---: | --- | --- |
| O1 | `examine` rejects `dtmcs.version != 1` and `dmstatus.version` other than 2 or 3 | `dtmcs.version = 1`, `dmstatus.version = 2` |
| O2 | Harts are enumerated by writing all ones to `hartsel`, reading back the implemented width, then reading `dmstatus` for each index until `anynonexistent` | `hartsello` / `hartselhi` have 0 implemented bits (read 0), so OpenOCD finds hart 0 only |
| O3 | `datacount` and `progbufsize` are read from `abstractcs` | `datacount = 1`, `progbufsize = 0` |
| O4 | XLEN: an abstract read of `s0` with `aarsize = 3` (64 bits); any failure means 32 | `aarsize != 2` answers `cmderr = 2` (§7.2). This is a GPR, so O5's disabling does not apply |
| O5 | `cmderr == NOT_SUPPORTED` on a CSR access sets `abstract_read_csr_supported = false` (or `..._write_...`) for the rest of the session | C10: unknown registers answer `cmderr = 3` |
| O6 | `misa` must be readable, or `examine` fails ("Fatal: Failed to read MISA") | `misa` (0x301) exists in `csr.v` (MXL = 1, I, M, C) |
| O7 | Memory access tries program buffer, then system bus, then abstract memory access. A method is skipped if the DM lacks it, and system bus is skipped for a size `sbcs` does not advertise | with `progbufsize = 0`, all memory goes through SBA (C3) |
| O8 | On `sbbusyerror` during a read burst, OpenOCD clears it, re-reads `sbaddress0`, raises its `bus_master_read_delay` and retries from there | the spec-literal `sbbusyerror` behaviour (§8.3) is handled; no extra DMI busy is needed for SBA |
| O9 | `execute_fence` uses the program buffer and is non-fatal without one (returns OK, logs "Unable to execute pre-fence") | C8: hardware flushes the caches on resume |
| O10 | Software breakpoints are written as a 4-byte `ebreak` or 2-byte `c.ebreak` with "write by any size" (read-modify-write fallback) | C1, C3 |
| O11 | Triggers: OpenOCD writes `tdata1` with `dmode = 1`, `action = 1`, `match = 0`, `m = 1` (and `s` / `u` only if `misa` has them), plus `execute` / `load` / `store`. It then reads `tdata1` back and **requires an exact match**, or the trigger counts as unavailable | every `tdata1` field OpenOCD writes must read back unchanged (§10.7). `maskmax`, `hit`, `select`, `timing`, `sizelo`, `chain` are 0 in what it writes and read 0 here |
| O12 | Reset-halt without `hasresethaltreq`: OpenOCD writes `dmcontrol` with `haltreq = 1` and `ndmreset = 1`, then with `ndmreset = 0`, keeping `haltreq` | a hart that leaves reset while `haltreq` is set halts before its first instruction (§10.2) |
| O13 | DMI busy: OpenOCD clears it with `dtmcs.dmireset`, increases its own Run-Test/Idle count and repeats the scan | `dtmcs.idle` is only a starting hint (§5.3) |

## 3. Structure, clocks and resets

### 3.1 Blocks

```text
 tck tms tdi trst_n -> tdo                    clk_cpu
 +-----------------------------+   req 41 b   +---------------------------------------+
 | jtag_tap.sv + dtm.sv        |--async_fifo->| dm_top.sv                             |
 |  TAP FSM, IR, IDCODE,       |   resp 34 b  |  dm_regs.sv: DMI registers (§6)       |--- hart interface (§9) ---> rv32i_core
 |  BYPASS, dtmcs, dmi         |<-async_fifo--|  abstract Access Register (§7)        |
 +-----------------------------+   (dmi_cdc)  |  dm_sba.sv: system bus access (§8)    |--- sba router (§8.2):
                                              +---------------------------------------+      instruction RAM debug port
                                                                                             data RAM AXI4 port (via axi4_arb2)
                                                                                             axil_interconnect (via axil_arb2)
```

`dmi_cdc.sv` holds the two `async_fifo` instances (§5). `dm_top` and everything to its right run on clk\_cpu.

### 3.2 Reset domains

| Reset | Source | Resets |
| --- | --- | --- |
| `tck_rst_n` | `rst_sync` in the TCK domain of `ext_rst_n`: asynchronous assert, release after 2 TCK edges | TAP controller, IR, DTM state (`pending`, `discard`, `sticky_busy`, last result), the TCK sides of both FIFOs |
| `trst_n` (optional JTAG pin) | asynchronous | forces the TAP controller into Test-Logic-Reset, nothing else |
| TAP Test-Logic-Reset state | 5 TCK edges with TMS = 1, or `trst_n` | IR (to IDCODE) and `dmistat`. An outstanding request is aborted as for `dmihardreset` (§4.3). The FIFOs are not reset |
| `dm_rst_n` | the SoC's clk\_cpu power-on reset (`ext_rst_n` through `rst_sync`) | the DM and its FIFO sides. **Not** `ndmreset` and not the core's reset |
| `dmactive = 0` | DM register | every DM register and state machine except `dmactive` itself (§6.2). The FIFOs and the DTM are not affected, and the DM keeps answering DMI requests |
| `ndmreset = 1` | DM register | everything in the SoC except the DM, the DTM, the DMI FIFOs and the JTAG pins: the core, caches, both RAM controllers' state (not RAM contents), clk\_cpu and clk\_dsp peripherals, the SDRAM controller (§11.4) |

The FIFO rule "both sides reset together from one source" (`async_fifo/docs/interface.md` §3) holds: both
FIFO sides are reset only by `ext_rst_n`. `trst_n` must not reach a FIFO, because a pulse on it would reset
one side only. It therefore acts exactly like Test-Logic-Reset, which the DTM already handles by aborting the
outstanding request and discarding its late answer. `trst_n` is optional on a probe (OpenOCD's
remote\_bitbang can drive it), so both the TMS and the `trst_n` paths are tested.

## 4. TAP and DTM

### 4.1 TAP controller (`jtag_tap.sv`)

- The 16-state IEEE 1149.1 controller, advanced on the rising TCK edge, asynchronous reset by `tck_rst_n` or `trst_n` to
  Test-Logic-Reset.
- TDO changes on the **falling** edge of TCK and is 0 when not shifting (1149.1 requires high impedance;
  the pin is a plain output in the SoC, and the qualification TAP did the same).
- Actions happen on the rising edge that **leaves** a state: Capture-xR loads the register, Shift-xR shifts
  in TDI at the MSB end and out at bit 0 (LSB first, as OpenOCD expects), Update-xR acts.
- IR is 5 bits. Capture-IR loads `5'b00001` (the two LSBs must be `01`). Test-Logic-Reset sets IR to IDCODE.

### 4.2 Instructions and data registers

| IR | Name | DR length | Capture-DR | Update-DR |
| --- | --- | ---: | --- | --- |
| `0x01` | IDCODE | 32 | `0x1000_8001` | — |
| `0x10` | DTMCS | 32 | `dtmcs` (§4.4) | the W1 bits act |
| `0x11` | DMI | 41 | the last DMI result (§4.3) | queue a request (§4.3) |
| `0x1F` and every other value | BYPASS | 1 | 0 | — |

### 4.3 `dmi` (IR 0x11): 41 bits

| Bits | Field | Shifted in (request) | Captured (result) |
| --- | --- | --- | --- |
| [40:34] | address | DM register address (`abits = 7`) | the address of the last request |
| [33:2] | data | write data | read data of the last completed read (0 after a write) |
| [1:0] | op | 0 nop, 1 read, 2 write, 3 reserved (treated as nop) | 0 success, 3 busy. (2 "failed" is never produced: no DM access can fail at the transport level) |

TCK-domain state: `pending` (a request is in the request FIFO or the DM, with its response not yet
popped), `discard` (count of responses still owed to aborted requests, 0..1), `sticky_busy` (= `dmistat`
of 3).

- **Update-DR** with op 1 or 2: if `pending` or `sticky_busy`, the request is ignored and `sticky_busy`
  is set (spec: an operation started while one is in progress fails sticky-busy). Otherwise it is pushed
  into the request FIFO and `pending` is set. Op 0 or 3 does nothing.
- **Capture-DR**: if `pending` and the response FIFO is empty, op = 3 and `sticky_busy` is set. If
  `pending` and the FIFO has the response, it is popped, op = `sticky_busy ? 3 : 0`, data = its data, and
  `pending` clears. If not `pending`, the last result is captured again, with op = `sticky_busy ? 3 : 0`.
- `dmireset` clears `sticky_busy` and nothing else, so a still-outstanding request completes normally.
- `dmihardreset` (and Test-Logic-Reset) abort the outstanding request: if `pending`, set `discard = 1` and
  clear `pending`. Both also clear `sticky_busy`. The DM always answers every request exactly once, so the
  next response that arrives while `discard = 1` is popped and dropped, and `discard` clears. Without this,
  an aborted request's late answer would be taken as the answer to the next request. A new request is not
  pushed while `discard = 1`; it counts as busy, as in the first rule.

### 4.4 `dtmcs` (IR 0x10): 32 bits

| Bits | Field | Access | Value |
| --- | --- | --- | --- |
| [31:18] | — | 0 | |
| [17] | dmihardreset | W1 | §4.3 |
| [16] | dmireset | W1 | §4.3 |
| [15] | — | 0 | |
| [14:12] | idle | R | Run-Test/Idle cycles hint, §5.3 (a parameter, `DTM_IDLE`) |
| [11:10] | dmistat | R | 0 or 3 (`sticky_busy`) |
| [9:4] | abits | R | 7 |
| [3:0] | version | R | 1 (spec 0.13 / 1.0 DTM) |

### 4.5 IDCODE

`0x1000_8001` = version `0x1`, part number `0x0008` (Project 8), manufacturer `0x000`, bit 0 = 1.

The manufacturer field holds the JEP106 code without its parity bit (bits [7:1]) and the bank number
(bits [11:8]). Code 0 in bank 0 corresponds to the JEP106 byte `0x80`, which is not assigned in any bank, so
the value names no real manufacturer. The qualification TAP's `0x2000_0913` decodes as bank 9, code 0x09,
which is SiFive's; it must not ship. `0x7F` (the reserved pattern 1149.1 forbids) is avoided as well.
OpenOCD prints an unknown manufacturer and continues. The Phase 2 gate checks that.

## 5. DMI clock crossing (`dmi_cdc.sv`)

### 5.1 Decision: Project 1's `async_fifo`, confirmed

| FIFO | Width | Write side | Read side | `ADDR_WIDTH` | `SYNC_STAGES` |
| --- | ---: | --- | --- | ---: | ---: |
| request | 41 (address 7, data 32, op 2) | TCK (`dtm`) | clk\_cpu (`dm_top`) | 1 | 2 |
| response | 34 (data 32, op 2; op is always 0 from the DM, kept for the format) | clk\_cpu | TCK | 1 | 2 |

### 5.2 The gated-TCK question (plan §2.3), answered

TCK toggles only while OpenOCD scans. The response FIFO's read side (TCK) sees a new word **3 TCK edges**
after it is written (SYNC\_STAGES + 1, measured in `async_fifo/results/latency_profile.json`, every clock
pair). Three facts make this harmless:

1. **No deadlock.** OpenOCD only waits for a response by scanning `dmi` again, and every scan clocks TCK
   (at least 41 + 5 edges), which runs the synchronizer. A response can be stranded only if TCK stops for
   good, and then nobody is waiting for it.
2. **No wrong data.** A capture before the response arrives returns op = busy (§4.3), which the spec
   defines and OpenOCD handles (O13). The response is popped exactly once, at a capture.
3. **The other direction does not depend on TCK.** The request is written in TCK at Update-DR, and its
   synchronizer into clk\_cpu runs on the free-running clk\_cpu. The read pointers that free FIFO space
   cross too, but the TCK side never has more than one entry in use, so the full flag never matters.

So the four-phase handshake fallback is not needed. Phase 2 measures the number of TCK edges per DMI round
trip on the real DTM at several clock ratios, and Phase 3 checks that a stream of DMI accesses at the
`dtmcs.idle` hint never answers busy at the bench's ratio.

### 5.3 `dtmcs.idle`

Round trip in TCK edges after the Update-DR edge that pushes a request: the clk\_cpu work (3 clk\_cpu edges
to see the request, about 2 to answer a register access, and the response write) must finish, then 3 more TCK
edges must pass, and the capture happens at a later edge. OpenOCD's shortest path from Update-DR to
Capture-DR is through Run-Test/Idle: 3 edges, plus the `idle` count. With clk\_cpu much faster than TCK (a
10 MHz probe and a 100 MHz core) the clk\_cpu part is under one TCK period, so about 4–5 edges are needed in
all, which means `idle` ≈ 2. `DTM_IDLE` is a parameter (default **2**). The Phase 2 measurement fixes the
value, and the bench at its own ratio proves it. SBA accesses do not depend on it: the DMI write that starts
an SBA access completes at once, and the access runs behind `sbbusy` (§8).

### 5.4 Constraints and sign-off

As for every crossing in the portfolio: `set_max_delay -datapath_only` (one destination period) on the Gray
pointers and the FIFO memory's read path, `set_bus_skew` on the pointers, and `report_cdc` between `tck` and
clk\_cpu, with 0 unsafe endpoints. `tck` is declared as a 30 MHz clock asynchronous to every other clock.
`ndmreset` (clk\_cpu) feeds `rst_sync` into the clk\_dsp domain, the same way `ext_rst_n` does today (a reset
crossing: asynchronous assert, synchronous release).

## 6. DM registers (`dm_regs.sv`)

### 6.1 Map

Every DMI address not listed reads 0 and ignores writes (spec: unimplemented DM registers). While
`dmactive = 0`, every register except `dmcontrol` reads 0 and ignores writes.

| Address | Register | Implemented |
| --- | --- | --- |
| 0x04 | `data0` | yes: argument / result of the abstract command |
| 0x05–0x0F | `data1`–`data11` | no (`datacount = 1`) |
| 0x10 | `dmcontrol` | yes |
| 0x11 | `dmstatus` | yes |
| 0x12 | `hartinfo` | yes, constant |
| 0x13 | `haltsum1` | reads 0 (one hart) |
| 0x14, 0x15 | `hawindowsel`, `hawindow` | no (`hasel` is 0) |
| 0x16 | `abstractcs` | yes |
| 0x17 | `command` | yes (write-only; reads 0) |
| 0x18 | `abstractauto` | reads 0 (no autoexec) |
| 0x19–0x1C | `confstrptr0`–`3` | 0 (`confstrptrvalid = 0`) |
| 0x1D | `nextdm` | 0 (one DM) |
| 0x20–0x2F | `progbuf0`–`15` | no (`progbufsize = 0`) |
| 0x30 | `authdata` | no (`authenticated = 1` always) |
| 0x34, 0x35 | `haltsum2`, `haltsum3` | 0 |
| 0x37 | `sbaddress3` | 0 |
| 0x38 | `sbcs` | yes |
| 0x39 | `sbaddress0` | yes |
| 0x3A, 0x3B | `sbaddress1`, `sbaddress2` | 0 (`sbasize = 32`) |
| 0x3C | `sbdata0` | yes |
| 0x3D–0x3F | `sbdata1`–`3` | 0 (no 64/128-bit access) |
| 0x40 | `haltsum0` | yes |

### 6.2 `dmcontrol` (0x10)

| Bits | Field | Access | Behaviour |
| --- | --- | --- | --- |
| [31] | haltreq | W, reads 0 | the hart's halt request is set to the written value. It is a level: the hart halts as soon as it can, and again whenever it is resumed while `haltreq` stays 1 |
| [30] | resumereq | W1 | if the hart is halted at the write: clear its resume-ack, then resume it once. If `haltreq = 1` in the same write, `resumereq` is ignored (spec). A running hart is not affected, except that its resume-ack clears |
| [29] | hartreset | 0 | not implemented (`ndmreset` resets the hart) |
| [28] | ackhavereset | W1 | clears the hart's `havereset` |
| [27] | ackunavail | 0 | (1.0) |
| [26] | hasel | 0 | |
| [25:16] | hartsello | 0 | no implemented bits (O2) |
| [15:6] | hartselhi | 0 | |
| [5], [4] | setkeepalive, clrkeepalive | 0 | (1.0) |
| [3], [2] | setresethaltreq, clrresethaltreq | 0 | `hasresethaltreq = 0`; reset-halt goes through O12 |
| [1] | ndmreset | RW | while 1, the SoC outside the debug logic is held in reset (§3.2, §11.4) |
| [0] | dmactive | RW | 0 resets the DM (§3.2). A write with `dmactive = 0` acts only on `dmactive`; the other fields of that write are ignored |

Reset: all 0. Clearing `dmactive` drops `haltreq` and `ndmreset` to 0. A halted hart stays halted (no
resume request is made); the next session sees it halted.

### 6.3 `dmstatus` (0x11), read-only

| Bits | Field | Value |
| --- | --- | --- |
| [24], [23] | ndmresetpending, stickyunavail | 0 |
| [22] | impebreak | 0 |
| [19], [18] | allhavereset, anyhavereset | `havereset` |
| [17], [16] | allresumeack, anyresumeack | `resumeack` |
| [15], [14] | allnonexistent, anynonexistent | 0 (hart 0 is always selected) |
| [13], [12] | allunavail, anyunavail | `unavail` = the hart is in reset (`ndmreset`, or the core's reset still asserted) |
| [11], [10] | allrunning, anyrunning | `!unavail && !halted` |
| [9], [8] | allhalted, anyhalted | `!unavail && halted` |
| [7] | authenticated | 1 |
| [6] | authbusy | 0 |
| [5] | hasresethaltreq | 0 |
| [4] | confstrptrvalid | 0 |
| [3:0] | version | 2 (spec 0.13) |

Per hart state in the DM: `havereset` is set while the hart is in reset (from the clk\_cpu power-on reset or
`ndmreset`) and stays set until `ackhavereset`. `resumeack` is cleared by `resumereq` and set when the core
reports that it has left debug mode (§9). `halted` is the core's `dbg_halted`.

### 6.4 `hartinfo` (0x12), constant 0

`nscratch = 0` (C5), `dataaccess = 0`, `datasize = 0`, `dataaddr = 0`: `data0` is not mapped into the hart's
memory (no program buffer needs it).

### 6.5 `haltsum0` (0x40)

Bit 0 = `dmstatus.allhalted`; the other bits read 0.

## 7. Abstract commands

### 7.1 `abstractcs` (0x16) and `data0` (0x04)

| Bits | Field | Access | Behaviour |
| --- | --- | --- | --- |
| [28:24] | progbufsize | R | 0 |
| [12] | busy | R | 1 from the `command` write until the command finishes |
| [11] | relaxedpriv | 0 | (1.0) |
| [10:8] | cmderr | W1C | the first error since it was last cleared; while non-zero, `command` writes are ignored |
| [3:0] | datacount | R | 1 |

`data0` is RW (reset 0). Its value is undefined while `busy` (it reads the stored value). Writes to
`command`, `abstractcs` or `data0` while `busy` set `cmderr = 1` (busy) if `cmderr` is 0, and are ignored
(spec). A read of `data0` while `busy` also sets `cmderr = 1`.

### 7.2 `command` (0x17): Access Register

| Bits | Field | Supported |
| --- | --- | --- |
| [31:24] | cmdtype | 0 (Access Register); any other value: `cmderr = 2` |
| [22:20] | aarsize | 2 (32 bits); 3 or 4: `cmderr = 2` (O4); 0, 1: `cmderr = 2` (sub-word register access is optional) |
| [19] | aarpostincrement | 0; 1: `cmderr = 2` |
| [18] | postexec | 0; 1: `cmderr = 2` (no program buffer) |
| [17] | transfer | 0: no register access, the command succeeds (aarsize is not checked); 1: access |
| [16] | write | 1: `data0` → register; 0: register → `data0` |
| [15:0] | regno | below |

Checks run in this order, and the first failing one sets `cmderr`: cmdtype and the unsupported fields
(2), then whether the hart is halted (4, "halt/resume": the hart must be halted for any transfer), then
whether the register exists (3, "exception", C10).

| regno | Register | Notes |
| --- | --- | --- |
| `0x1000` | `x0` | reads 0; writes ignored, and the command succeeds |
| `0x1001`–`0x101F` | `x1`–`x31` | through the register file's debug access (§9.3) |
| `0x0000`–`0x0FFF` | CSRs | an access behaves as the CSR instruction would in M-mode: `cmderr = 3` exactly where `csrrw` (write) or `csrrs x0` (read) would raise illegal instruction. In addition, `dcsr` (0x7B0) and `dpc` (0x7B1) are accessible only through this path (§10.4) |
| `0x1020`–`0x103F` (FPRs), `0x1040`–`0xBFFF`, `0xC000`–`0xFFFF` | — | `cmderr = 3` |

Timing: a GPR or CSR access finishes in a fixed number of clk\_cpu cycles (target: 3 from the `command`
write to `busy = 0`; measured in Phase 3). Without a transfer, `busy` lasts one cycle.

## 8. System bus access (`dm_sba.sv`, `sba_router.sv`)

### 8.1 `sbcs` (0x38), `sbaddress0` (0x39), `sbdata0` (0x3C)

| Bits | Field | Access | Behaviour |
| --- | --- | --- | --- |
| [31:29] | sbversion | R | 1 |
| [22] | sbbusyerror | W1C | §8.3 |
| [21] | sbbusy | R | an access is in progress |
| [20] | sbreadonaddr | RW | a write to `sbaddress0` starts a read |
| [19:17] | sbaccess | RW | 0 (8-bit), 1 (16-bit), 2 (32-bit). Other values are stored; an access then fails with `sberror = 4` |
| [16] | sbautoincrement | RW | after each **successful** access, `sbaddress0 += 2^sbaccess` |
| [15] | sbreadondata | RW | a read of `sbdata0` starts the next read (after returning the current data) |
| [14:12] | sberror | W1C (write 1 to each bit) | 0 none, 2 bad address, 3 misaligned, 4 unsupported size, 7 bus error. 1 (timeout) is never set (§8.4) |
| [11:5] | sbasize | R | 32 |
| [4:0] | sbaccess128 / 64 / 32 / 16 / 8 | R | `0b00111` |

Reset: `sbaccess = 2`, everything else 0. `sbaddress0` (RW, reset 0) is the address. `sbdata0` (RW, reset 0)
holds read data zero-extended from the access size, and a write to it starts a write of its low bytes.

### 8.2 Address map of the debugger's view (C1)

| Range | Target | Path |
| --- | --- | --- |
| `0x0000_0000` + [0, `RAM_BYTES`) | instruction RAM | `dbg_imem_*` port, iram's second BRAM port (§9.4) |
| `0x0001_0000` + [0, `RAM_BYTES`) | data RAM | an AXI4 master into the core's data-RAM port, through `axi4_arb2` (§11.3) |
| `0x8000_0000`–`0xFFFF_FFFF` | MMIO, including the SDRAM window at `0x9000_0000` | an AXI4-Lite master into `axil_interconnect`, through `axil_arb2` (§11.2) |
| everything else | — | `sberror = 2`, no bus access |

`RAM_BYTES = 4 << RAM_ADDR_WIDTH`. `EN_DEBUG` requires `RAM_ADDR_WIDTH <= 14` (an elaboration check), the
same limit as `link.ld`, so the two RAM ranges never overlap.

This is the debugger's view, not the CPU's. The CPU's data accesses to `0x0000_xxxx` alias into data RAM
(the core decodes data RAM modulo its size), while the debugger's go to instruction RAM. Firmware built
with `link.ld` never uses those aliases, so the debugger and the ELF agree on every address the firmware
uses. `docs/design.md` states it as the one place the views differ.

### 8.3 Access rules (spec 0.13.2 §3.12)

- A write to `sbaddress0` with `sbreadonaddr = 1`, a read of `sbdata0` with `sbreadondata = 1`, or a write to
  `sbdata0` starts an access, unless `sberror != 0` or `sbbusyerror = 1`, in which case nothing starts.
- If any of those happens while `sbbusy = 1`: `sbbusyerror = 1`, and the new access does not start (a write
  to `sbdata0` or `sbaddress0` while busy changes nothing). A read of `sbdata0` while busy returns the
  register's current content and sets `sbbusyerror`. OpenOCD's recovery is O8.
- Before the access: an address not aligned to the size gives `sberror = 3`, and an `sbaccess` outside 0–2
  gives 4, both with no bus access.
- The DMI request that starts an access completes at once. The access runs while `sbbusy = 1`, and
  `sbdata0` / `sbaddress0` update when it ends.

### 8.4 The three targets

- **Instruction RAM.** Byte enables from size and address; one cycle, never an error.
- **Data RAM.** AXI4, one beat (`AxLEN = 0`, `AxBURST = INCR`), **always `AxSIZE = 2`** with a word-aligned
  address. A sub-word write uses `WSTRB` lanes, and a sub-word read takes the lane from the word, because
  `axi4_ram_port` rejects every other size (SLVERR). Response SLVERR → `sberror = 7`.
- **MMIO.** Word accesses only (`memory_map.md` §1: every MMIO slave assumes words, and `axil_spi` ignores
  `WSTRB`, so a byte write would act as a word write). An 8- or 16-bit SBA access to MMIO answers
  `sberror = 7` **without a bus access**. AXI DECERR → 2, SLVERR → 7. A slave that never answers is ended by
  the interconnect's watchdog with SLVERR (`WDT_CYCLES`), so the SBA needs no timeout of its own and never
  reports 1.

### 8.5 Coherency

- **Data RAM.** The D-cache is write-through, so SBA reads always see the CPU's stores. SBA writes reach the
  RAM through the DMA port, whose snoop invalidates a D-cache copy in the same cycle when
  `DMA_COHERENCY = "snoop"` (the default). In every mode, resume and step flush the D-cache (C8). The BRAM
  same-word, same-cycle collision rule of `ram.v` (a write and a read on two ports) applies, and the
  simulation assertion counts it. The debugger normally writes memory with the hart halted, where no
  collision can happen.
- **Instruction RAM.** Resume and step flush the I-cache. A write while the hart runs reaches the RAM but may
  not be fetched until the next resume. This is documented, and it is what a hardware `fence.i` would need
  anyway.

## 9. DM ↔ core interface (clk\_cpu, both sides)

### 9.1 Signals (new `rv32i_core` ports, v2.2; tied off and ignored with `EN_DEBUG = 0`)

| Signal | Direction | Meaning |
| --- | --- | --- |
| `dbg_halt_req` | DM → core | level: `dmcontrol.haltreq` |
| `dbg_resume_req` | DM → core | one-cycle pulse; only sent while `dbg_halted` |
| `dbg_halted` | core → DM | level: in debug mode, pipeline empty, fetch held |
| `dbg_resume_ack` | core → DM | one-cycle pulse: the core left debug mode (fetch restarted at `dpc`) |
| `dbg_reg_req`, `dbg_reg_we`, `dbg_reg_no[15:0]`, `dbg_reg_wdata[31:0]` | DM → core | one register access; `req` is a one-cycle pulse, only while `dbg_halted` |
| `dbg_reg_ack`, `dbg_reg_err`, `dbg_reg_rdata[31:0]` | core → DM | completes it (`err` = the register does not exist, or a CSR write that would be illegal) |
| `dbg_imem_en`, `dbg_imem_we`, `dbg_imem_be[3:0]`, `dbg_imem_addr`, `dbg_imem_wdata`, `dbg_imem_rdata` | router → core | instruction RAM second port (§9.4) |

`ndmreset` is not a core port: the SoC gates the core's `rst_n` with it (§11.4).

### 9.2 Handshake rules (SVA in the core and the DM)

- `dbg_resume_ack` follows a `dbg_resume_req` with `dbg_halted` falling in the same cycle as the ack, and
  never happens otherwise.
- `dbg_reg_req` only while `dbg_halted`; exactly one `dbg_reg_ack` per request, after a fixed latency.
- `dbg_halted` rises only with `dbg_halt_req = 1`, or after an ebreak, trigger or step entry (§10.2).
- While `dbg_halted`, no instruction retires (`rvfi_valid = 0`), and nothing touches memory or MMIO.

### 9.3 Register access while halted

The pipeline is empty while halted, so the existing ports are free. `regfile` read port 1 and the WB write
port take the DM's address and data through a multiplexer that selects them only while `dbg_halted`. CSR
accesses drive the CSR unit's MEM-stage inputs (`mem_csr_*`) the same way, so a write has exactly the side
effects a CSR instruction's write has. No new register-file port is added.

### 9.4 Instruction RAM debug port

`ram.v`'s instruction array gains a second port (synchronous, byte write enables, read-first), the same
form as the data RAM's port C. On a 7-series BRAM it is the second port of the same RAMB36 that the I-cache
uses through port A, so it costs no BRAM. It exists only with `EN_DEBUG`.

## 10. Core debug mode (RV32IMC_Zicsr v2.2, `EN_DEBUG`)

### 10.1 Parameter

`EN_DEBUG = 0` (default) builds the v2.1 core, bit-identical. `EN_DEBUG = 1` requires
`TRAP_MODE = "precise"` (entry uses the precise commit machinery) and `RAM_ADDR_WIDTH <= 14`. Both are
elaboration errors otherwise.

### 10.2 Entering debug mode: the debug tag

Entry reuses the interrupt mechanism of `trap_design.md` §4. An instruction in ID is **tagged** instead of
issuing: it has no effects in EX or MEM, and when it reaches MEM the commit point enters debug mode. Every
older instruction has committed, every younger one is flushed, `dpc` = the tagged instruction's PC, and
fetch is held until resume. The causes:

| Cause (`dcsr.cause`) | Where detected | Tagged / entering instruction | `dpc` | Priority |
| --- | --- | --- | --- | ---: |
| 2 trigger, execute | ID: PC matches an armed execute trigger | the matching instruction (not executed: timing "before") | its PC | 4 (highest) |
| 2 trigger, load / store | EX: the access address matches an armed load or store trigger | the load or store, suppressed like a misaligned access (no register write, no memory or MMIO access) | its PC | 4 |
| 1 ebreak | MEM: an `ebreak` / `c.ebreak` with `dcsr.ebreakm = 1` | the ebreak (no breakpoint exception) | its PC | 3 |
| 3 haltreq | ID: `dbg_halt_req = 1` | the next instruction to issue | its PC | 1 |
| 4 step | ID: step armed (§10.5) | the instruction after the stepped one | its PC | 0 (lowest) |

When several apply to one instruction, the highest priority sets `cause` (spec 0.13.2 Table 4.2). A debug
tag has priority over an interrupt tag in the same cycle. The interrupt stays pending and is taken after
resume, unless `dcsr.step` masks it (§10.5).

- **WFI.** A WFI waiting in ID (`wfi_stall`) also ends when `dbg_halt_req = 1`. It completes as a no-op, and
  the next instruction is tagged, so `dpc` = the instruction after the WFI.
- **Halt latency** is bounded by the longest stall of the oldest instruction in flight: a divide, a cache
  refill, or an MMIO access that a slave delays (worst case the interconnect watchdog, `WDT_CYCLES`).
  Phase 6 measures it over the stall, miss, divide and blocking-MMIO cases.
- **Out of reset.** With `dbg_halt_req = 1` as the core leaves reset, the first instruction (PC 0) is tagged,
  so the hart halts before executing anything (O12).

### 10.3 Behaviour in debug mode

No instruction is fetched or executed (no program buffer). Interrupts are not taken, and their pending bits
keep their state. `mcycle`, `minstret` and `mhpmcounter3..11` do not count (`stopcount = 1`, C9). `mtime`
is outside the core (CLINT) and keeps running (`stoptime = 0`). Register and CSR access are §9.3.

### 10.4 Debug CSRs (accessible only through abstract commands; a CSR instruction gets illegal instruction)

**`dcsr` (0x7B0)**

| Bits | Field | Access | Value / behaviour |
| --- | --- | --- | --- |
| [31:28] | xdebugver | R | 4 (external debug as specified) |
| [17], [16] | ebreakvs, ebreakvu | 0 | |
| [15] | ebreakm | RW | `ebreak` in M-mode enters debug mode |
| [13], [12] | ebreaks, ebreaku | 0 | no S or U mode |
| [11] | stepie | 0 | interrupts disabled while stepping |
| [10] | stopcount | R | 1 (C9) |
| [9] | stoptime | R | 0 |
| [8:6] | cause | R | §10.2 |
| [5] | v | 0 | |
| [4] | mprven | 0 | |
| [3] | nmip | 0 | no NMI |
| [2] | step | RW | §10.5 |
| [1:0] | prv | R | 3 (M-mode only; writes ignored) |

Reset (core reset): `ebreakm = 0`, `step = 0`, `cause = 0`.

**`dpc` (0x7B1)**: RW. Bit 0 reads 0, and so does bit 1 without `EN_C`, as for `mepc`. Written by entry, and
used as the resume PC.

### 10.5 Resume and single step

- **Resume** (`dbg_resume_req`): flush the I-cache and D-cache (C8), restart fetch at `dpc`, leave debug
  mode, pulse `dbg_resume_ack`.
- **Step** (`dcsr.step = 1` at resume): the first instruction issues normally. From the next cycle the step is
  armed and every instruction reaching ID is debug-tagged (cause 4). Tagged instructions that a branch
  redirect flushes are discarded like any flushed instruction; the first one that reaches MEM enters debug
  mode. The result:
  - a plain instruction: `dpc` = the next PC;
  - a taken branch or jump: `dpc` = the target;
  - an instruction that raises an exception: the trap is taken (mepc, mcause, mtval written), and the
    handler's first instruction is tagged, so `dpc` = the handler address (the spec's rule for stepping into
    a trap);
  - `ebreak` with `ebreakm = 1`: enters with cause 1, not 4 (higher priority);
  - WFI: completes at once as a no-op (`dpc` = the next PC), since the step's halt ends the wait as in §10.2.
- With `step = 1` (`stepie = 0`), interrupts are not tagged while stepping, so a step never lands in an
  interrupt handler.

### 10.6 Trigger module

| CSR | Access | Behaviour |
| --- | --- | --- |
| `tselect` (0x7A0) | WARL 0..1 | a write of 0 or 1 is stored; any other value leaves it unchanged (OpenOCD counts triggers by reading back) |
| `tdata1` (0x7A1) | per trigger, `mcontrol` below | |
| `tdata2` (0x7A2) | RW, per trigger | the address to compare |
| `tdata3` (0x7A3) | does not exist | illegal / `cmderr = 3` |
| `tinfo` (0x7A4) | R | `0x0000_0004` (type 2 only) |
| `tcontrol` (0x7A5), `mcontext`, `scontext` | do not exist | |

These CSRs exist only with `EN_DEBUG = 1`, and only for the debugger (C13). An M-mode CSR instruction that
names one gets illegal instruction, as for `dcsr` / `dpc` (§10.4).

**`tdata1` as `mcontrol` (type 2), XLEN 32**

| Bits | Field | Access | Value / behaviour |
| --- | --- | --- | --- |
| [31:28] | type | R | 2 |
| [27] | dmode | RW from the debugger only | 1: only the debugger may write `tdata1` / `tdata2` of this trigger; M-mode writes are ignored |
| [26:21] | maskmax | R | 0 |
| [20] | hit | 0 | not implemented (allowed) |
| [19] | select | 0 | address match only (no data/value triggers) |
| [18] | timing | 0 | before the instruction or access |
| [17:16] | sizelo | 0 | any access size |
| [15:12] | action | WARL | 0 breakpoint exception (mcause 3, mtval = PC or the access address), 1 enter debug mode (only if `dmode = 1`; otherwise reads 0) |
| [11] | chain | 0 | |
| [10:7] | match | WARL | 0 only (address equal) |
| [6] | m | RW | the trigger is armed only if `m = 1` (all code runs in M-mode) |
| [4], [3] | s, u | 0 | |
| [2] | execute | RW | compare the PC of each instruction in ID |
| [1] | store | RW | compare the address of each store in EX |
| [0] | load | RW | compare the address of each load in EX |

Reset (core reset): `tdata1` = `0x2000_0000` (type 2, all disarmed), `tdata2` = 0, `tselect` = 0.

OpenOCD's exact read-back (O11) holds for every value it writes: `dmode = 1`, `action = 1`, `match = 0`,
`m = 1`, and any combination of execute, load and store come back unchanged. A load or store matches when
the access's byte address equals `tdata2`. A 1- or 2-byte access inside a watched word that does not start
at `tdata2` does not match. This is the documented limit of `match = 0`.

### 10.7 Reset and `havereset`

`ndmreset` resets the core like `ext_rst_n` does, including `dcsr`, `dpc` and the triggers. The DM sees the
core's reset and sets `havereset` (§6.3).

## 11. SoC integration (rv\_fft\_soc v2.3, `EN_DEBUG`)

### 11.1 Parameter

`EN_DEBUG = 0` (default) builds the v2.2 SoC with the same RTL paths. `EN_DEBUG = 1` requires `PRECISE = 1`
(as `EN_DMA` does) and turns the core's data-RAM AXI4 port on (`EN_DMA_PORT = EN_DMA || EN_DEBUG`). It adds
the TAP, DTM, DMI crossing, DM, SBA router, `axil_arb2`, `axi4_arb2` (only with `EN_DMA = 1`), the JTAG pins,
and the `ndmreset` reset gating.

### 11.2 `axil_arb2` (new, in front of `axil_interconnect`)

- Two AXI4-Lite masters: M0 the CPU's `mmio2axil` bridge, M1 the SBA. One transaction (one write: AW + W + B;
  or one read: AR + R) owns the downstream port at a time. Both masters issue one transaction at a time.
- **Parked on M0.** While no transaction is in flight and the grant is M0, M0's channels are connected
  through combinationally, so the CPU sees exactly the v2.2 timing (the non-regression requirement).
- **Round-robin.** When the port is free and both masters present a valid, the one not served last wins. A
  master's wait is therefore at most one transaction of the other (its length bounded by the interconnect's
  watchdog).
- The owner is held from its first `AWVALID` / `WVALID` / `ARVALID` until its B or R handshake. The other
  master's valids wait (no ready).
- With `EN_DEBUG = 0` the arbiter is not built.

### 11.3 `axi4_arb2` (new, in front of the core's data-RAM port, `EN_DEBUG && EN_DMA`)

- M0 is the existing master of that port: `axi4_dma` (v2.1) or the crossbar's S0 (with `EN_SDRAM`), with
  2-bit IDs. M1 is the SBA: single beats, ID 0.
- The read and write directions are arbitrated independently. A master is granted a direction only while the
  other master has no outstanding transaction in that direction, so responses are routed back by the
  current owner and IDs pass through unchanged (no ID widening, so the core's 2-bit ID port stays as it is).
  W follows the AW owner.
- Parked on M0 with combinational pass-through, so DMA timing is unchanged while the debugger is idle.
  Round-robin between waiting masters per direction, granted at the end of the other's outstanding
  transactions.
- With `EN_DMA = 0` the SBA drives the port directly.

### 11.4 `ndmreset` and resets

`cpu_rst_n` and `dsp_rst_n` come from `rst_sync` of `ext_rst_n & !ndmreset` (asynchronous assert,
synchronous release in each domain). The DM, DTM, TCK logic and the DMI FIFOs keep `ext_rst_n` only. The
SDRAM controller is reset too and re-runs its initialisation (Project 7: about 100 µs plus its
configuration).

### 11.5 Pins, bench and FPGA

- `soc_top` gains `tck`, `tms`, `tdi`, `trst_n` (inputs) and `tdo` (output). With `EN_DEBUG = 0`, `tdo` = 0
  and the inputs are unused.
- The Verilator SoC bench gains `+jtag_rbb=<port>`. The remote\_bitbang server from `qual/tb_rbb.cpp`, moved
  to `tb/rbb_server.cpp` and shared, drives the pins. Its clk\_cpu cycles per TCK edge are a bench option.
- FPGA: `tck` is a 30 MHz clock asynchronous to clk\_cpu and clk\_dsp, with the §5.4 constraints, and CDC
  signed off with `report_cdc`.

## 12. Cost and benefit of each decision

| Decision | Benefit | Cost (measured in Phase 7 where it is a number) |
| --- | --- | --- |
| No program buffer | no debug ROM, no fetch path from the DM, no execution in debug mode to verify | debugger cannot run code on the hart (no `fence.i`, which C8 replaces, and no fast memory via program buffer); some riscv-tests debug tests are not applicable |
| Abstract register access through existing ports | no new register-file port; CSR writes keep their side effects | a multiplexer on regfile read port 1, the WB write port and the CSR inputs (LUTs, possibly on a timing path) |
| Unified debugger view (C1) | `load`, disassembly and software breakpoints with no offset or OpenOCD script tricks | the debugger's view of `0x0000_xxxx` differs from the CPU's data aliases (documented); one BRAM port of the instruction RAM used |
| SBA 8/16/32 (C3) | GDB byte and halfword accesses work | lane steering in the router |
| SBA router with three targets (C2) | reaches every memory the firmware uses; no change to `axil_interconnect` or the crossbar | two small arbiters to verify; the data-RAM port is enabled in builds without DMA |
| Round-robin, parked arbiters (C7) | bounded debugger latency; zero cycles when idle | one combinational multiplexer level on the CPU's MMIO path and the DMA's RAM path (timing checked in Phase 7) |
| Async FIFO crossing | reuses signed-off IP and its constraints | latency of 3 TCK edges per response, covered by `dtmcs.idle` and the busy protocol |
| Load/store triggers (C6) | hardware watchpoints in GDB | two 32-bit comparators on the EX address; a suppression path in EX |
| Cache flush on resume (C8) | correct code and data after any debugger write, in every coherency mode | refills after each resume or step (irrelevant to the debugger's speed, which is set by JTAG) |
| `stopcount = 1` (C9) | counters measure the program, not the session | gating on the counter increments |
| `cmderr = 3` for unknown registers (C10) | GDB's register probing cannot disable CSR access | none |

## 13. Review against the specification, section by section

Status: **checked**: the behaviour in this document follows the clause, and the bit positions match OpenOCD
v0.12.0's `debug_defines.h`. **Not applicable**: the feature is not built, and the register reads as the
spec says an absent feature must.

| Spec 0.13.2 section | Topic | Here | Status |
| --- | --- | --- | --- |
| 2 System overview | DTM / DM / hart blocks, one DM | §3 | checked |
| 3.1 Debug Module Interface | DMI addresses and data | §6.1 | checked |
| 3.2 Reset control | `ndmreset`, `dmactive`, `hartreset` | §3.2, §6.2, §11.4 | checked (`hartreset` not implemented, WARL 0) |
| 3.3 Selecting harts | `hartsel`, `hasel`, `hawindow` | §6.2 | checked (one hart, 0 implemented bits) |
| 3.4 Hart DM states | nonexistent / unavailable / running / halted | §6.3 | checked |
| 3.5 Run control | halt, resume, `resumeack`, `havereset` | §6.2, §6.3, §9.2 | checked |
| 3.6 Abstract commands | `abstractcs`, `command`, busy and `cmderr` rules | §7 | checked (Access Register only) |
| 3.6.1.1 Access Register | `aarsize`, `transfer`, `write`, `postexec`, regno map | §7.2 | checked |
| 3.6.1.2 Quick Access, 3.6.1.3 Access Memory | | — | not applicable (`cmderr = 2`) |
| 3.7 Program Buffer | | — | not applicable (`progbufsize = 0`, `impebreak = 0`) |
| 3.8 Overview of hart debug states | | §10.2–§10.5 | checked |
| 3.9 System Bus Access | `sbcs` rules, errors, autoincrement, readondata | §8 | checked |
| 3.10 Minimally / 3.11 full implementation | the required register set | §6.1 | checked: a "minimal" implementation needs only abstract register access and `dmcontrol` / `dmstatus` / `abstractcs`; SBA is extra |
| 3.12 Security / authentication | | — | not applicable (`authenticated = 1`) |
| 3.13 Version detection | | §6.3 | checked (`version = 2`) |
| 4.1 Debug mode | what is and is not allowed in debug mode | §10.3 | checked |
| 4.2 Load reserved / store conditional | | — | not applicable (no A extension) |
| 4.3 Wait for interrupt | WFI wakes on halt | §10.2 | checked |
| 4.4 Single step | step semantics, traps while stepping, `stepie` | §10.5 | checked |
| 4.5 Reset | halting out of reset | §10.2, O12 | checked |
| 4.8.1 `dcsr`, 4.8.2 `dpc`, 4.8.3 `dscratch` | | §10.4 | checked (`dscratch` absent, C5) |
| 5 Trigger module: `tselect`, `tdata1-3`, `tinfo`, `mcontrol` | | §10.6 | checked |
| 6.1 JTAG DTM: TAP, IR, IDCODE, BYPASS | | §4.1, §4.2, §4.5 | checked |
| 6.1.4 `dtmcs`, 6.1.5 `dmi` | busy, `dmireset`, `dmihardreset` | §4.3, §4.4 | checked |

Gaps found by the review and closed in this document: the aborted-request discard (§4.3), the read of `data0`
while busy (§7.1), and the order of `cmderr` checks (§7.2).

## 14. Change log

| Date | Change |
| --- | --- |
| 2026-11-15 | Phase 1 specification (changes C1–C12 from the plan, §1) |
| 2026-11-15 | Phase 4: C13, trigger CSRs debugger-only (§1, §10.6) |
| 2026-11-15 | Phase 6: §5.3 measured. The unit bench's ratio sweep (`tb_dm` T3, OpenOCD's retry rule) needs no busy answer and stays at `idle` 2 when the TCK period is at least 3.3 clk\_cpu periods (100 ns : 30 ns and 100 ns : 5 ns); at equal periods it settles at 5, and with TCK ten times faster than clk\_cpu at 34. A real probe (≤ 30 MHz) against the 125 MHz core is far on the slow side, so the default 2 stays |
| 2026-11-15 | Phase 7: §5.4 implemented in `rv_fft_soc/fpga/vivado/constraints_jtag.xdc`. `report_cdc` flagged three intended structures, waived there with reasons: the DM answering a request in the cycle it reads it (CDC-13), the `ext_rst_n & !ndmreset` gate (CDC-10), and the asynchronous `trst_n` (CDC-7) |
