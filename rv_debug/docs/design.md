# rv_debug: design

This document describes how the debug system is built and why. Each block below gives its job, how it
works, and the design choices with their alternatives. The register-level contract (every field, every
error code) is `docs/spec.md`. The measured cost of each choice is in `docs/results.md`.

## 1. What it does

A RISC-V external debugger (OpenOCD, with GDB on top) connects to the SoC through five JTAG pins and can:

- halt the core, resume it and single-step it;
- read and write every general-purpose register and CSR, including `dpc` (where execution resumes) and
  `dcsr` (why it stopped);
- read and write any memory the firmware uses: instruction RAM, data RAM and MMIO, while the core runs
  or is halted;
- load a program (GDB `load`), set software breakpoints (`ebreak` written into code), two hardware
  breakpoints and two hardware watchpoints (load / store address triggers);
- reset the SoC without resetting the debugger (`ndmreset`).

This is the RISC-V External Debug Support specification 0.13.2, which stock OpenOCD 0.12 speaks. Nothing
is patched in OpenOCD or GDB.

## 2. Block diagram

```
           TCK domain                    │          clk_cpu domain
                                         │
 tck tms tdi trst_n ─▶ jtag_tap ─▶ dtm ──┼─▶ dmi_cdc u_req ─▶ dm_top ─▶ core debug port (halt, resume,
                         tdo ◀───────────┼── dmi_cdc u_resp ◀─┘   │       register access)  [RV32I debug.v]
                                         │                        └─▶ sba_router ─┬─▶ instruction RAM port D
                                         │                                        ├─▶ axi4_arb2 ─▶ data RAM (AXI4)
                                         │                                        └─▶ axil_arb2 ─▶ MMIO (AXI4-Lite)
```

| File | Lines | Job |
| --- | ---: | --- |
| `rtl/jtag_tap.sv` | 68 | IEEE 1149.1 TAP controller: 16-state machine, 5-bit IR, TDO on the falling edge |
| `rtl/dtm.sv` | 120 | Debug Transport Module: IDCODE, `dtmcs`, `dmi` (41 bits), BYPASS; one request in flight, busy protocol |
| `rtl/dmi_cdc.sv` | 45 | Two Project 1 `async_fifo` instances, depth 2: requests TCK → clk\_cpu, responses back |
| `rtl/dm_top.sv` | 257 | Debug Module registers: `dmcontrol`, `dmstatus`, abstract commands, system bus access |
| `rtl/sba_router.sv` | 179 | System bus access to the three memory paths, 8/16/32-bit |
| `rtl/rv_debug_top.sv` | 140 | Wires the above; TCK-domain reset synchronizer |
| `RV32IMC_Zicsr/src/debug.v` | 245 | Core v2.2: debug mode, `dcsr` / `dpc`, triggers, the register-access port |
| `rv_fft_soc/rtl/axil_arb2.sv`, `axi4_arb2.sv` | 103, 164 | SoC v2.3: two-master arbiters in front of MMIO and the data RAM |

## 3. JTAG and the DTM

**Theory.** JTAG moves bits serially through a chain of shift registers. TMS walks a 16-state machine
(Shift-IR, Shift-DR, Update-DR and so on), TDI shifts in and TDO shifts out on each TCK edge. The
instruction register (IR) selects which data register sits between TDI and TDO. The RISC-V DTM defines
two of them:

- `dtmcs`: version, address width, the `idle` hint and the error status;
- `dmi`: a 41-bit {address 7, data 32, op 2} word that carries one read or write of a debug-module
  register.

**One request in flight.** A DMI scan's Update-DR sends the request. The answer is collected by the
*next* scan's Capture-DR. If the answer is not back yet, the capture reports `op = 3` (busy). Busy is
**sticky**: every later scan answers busy, and ignores its own op, until the debugger writes
`dtmcs.dmireset`. OpenOCD then raises its `idle` count, the Run-Test/Idle cycles it inserts between
scans, and retries. So the slow clock crossing never loses or reorders a request, and the DTM needs no
queue.

**Abort.** `dmihardreset`, Test-Logic-Reset or `trst_n` abandon a request. Its late answer must not be
returned to the next request. `discard` drops it when it arrives (findings D4 and `tb_dm` T5).

**Choices.**

- **TDO on the falling edge (IEEE 1149.1).** This gives the probe half a TCK period to sample. Shifting
  on the rising edge would leave the probe no hold margin.
- **IDCODE `0x1000_8001`.** There is no JEP106 manufacturer code, so the bits are kept recognisable.
- **`idle` = 2.** It is measured in the `tb_dm` T3 sweep. A real probe (≤ 30 MHz) with a 125 MHz core
  never sees busy.

## 4. The clock crossing

TCK comes from the probe, at any frequency and stopped most of the time. clk\_cpu is 125 MHz. They share
no clock, so every signal between them must cross safely.

**Choice: reuse Project 1's asynchronous FIFO**, two instances of depth 2.

- **Why:** it is already verified (formal, CDC sign-off, Sky130) and has its own constraint recipe.
- **Alternatives:** a four-phase req/ack handshake (simpler, but new CDC logic to verify), or clocking the
  DM from TCK (the DM must see the core while TCK is stopped).
- **Cost:** a response becomes visible 3 TCK edges after it is written. The busy protocol absorbs that.
- **Depth 2:** it is the minimum the FIFO allows, and one is enough because one request is in flight at
  most.

The FPGA constraints (`rv_fft_soc/fpga/vivado/constraints_jtag.xdc`) are the Project 1 recipe:

- Gray pointers: max delay (datapath only) and bus skew of one clock period;
- FIFO memory reads: one read-domain period;
- no clock-group exception.

`report_cdc` flagged three intended structures, waived with reasons (findings D12).

## 5. The debug module

`dm_top.sv` answers one DMI request per clk\_cpu cycle, combinationally, in the cycle it reads it from the
FIFO. Its registers:

| Register | Job |
| --- | --- |
| `dmcontrol` | `haltreq` (a level), `resumereq`, `ackhavereset`, `ndmreset`, `dmactive` (resets the DM) |
| `dmstatus` | halted / running / resumeack / havereset for the one hart, version 2, `authenticated` |
| `abstractcs`, `command`, `data0` | Access Register: read or write a GPR or CSR of the halted hart through `data0` |
| `sbcs`, `sbaddress0`, `sbdata0` | system bus access: memory reads and writes with read-on-address, read-on-data, auto-increment |

**No program buffer** (plan decision, kept). A program buffer lets the debugger run instructions on the
hart. It is needed for `fence.i` and for fast memory access through the core. Leaving it out saves a debug
ROM, a fetch path from the DM and a whole execution mode to verify.

- What replaces it: abstract register access for registers, system bus access for memory, and a cache
  flush on every resume instead of `fence.i`.
- Cost: some riscv-tests tests cannot apply, and GDB cannot call functions in the target (they need a
  return address in fetchable memory, findings D10).

**Errors are chosen for OpenOCD 0.12** (spec C10). A register that does not exist answers `cmderr = 3`,
never 2. One "not supported" answer would make OpenOCD stop all abstract CSR access for the session
(findings D3).

## 6. System bus access

**Unified view (spec C1).** The debugger sees one address map:

- instruction RAM at `0x0`;
- data RAM at `0x0001_0000`;
- MMIO from `0x8000_0000`.

This is exactly the ELF's view, so GDB `load`, disassembly and software breakpoints need no offsets.
The plan's alternative was a debug-only alias window. It would have forced every tool to translate
addresses.

**Three targets** (`sba_router.sv`):

| Target | How it is reached | Sizes | Latency |
| --- | --- | --- | --- |
| Instruction RAM | a second BRAM port (port D of `ram.v`, only with `EN_DEBUG`) | 8/16/32 (byte enables) | 1 cycle |
| Data RAM | the core's AXI4 port, through `axi4_arb2` (shared with the DMA) | 8/16/32 (WSTRB lanes) | AXI handshake |
| MMIO | `axil_interconnect`, through `axil_arb2` (shared with the CPU) | 32 only (sub-word answers error 7) | AXI-Lite handshake |

Unmapped addresses answer `sberror = 2`, SLVERR becomes 7 and DECERR becomes 2.

**Arbiters: round-robin, parked on the existing master (spec C7).** While the debugger is idle the CPU's
(or DMA's) channels pass through combinationally, so the SoC behaves cycle for cycle as without the
debugger. The SoC non-regression checks this: 171 identical system runs.

- With both masters asking, the one not served last wins, so neither waits more than one transaction.
- Alternative: "CPU first". It would starve the debugger forever while firmware polls a status register.

**Coherency (spec C8).** The D-cache is write-through. Debugger writes to data RAM go around it, so every
resume and step flushes both caches. A flush loses nothing, and stale code after a software breakpoint is
impossible. The mutant `core_no_icache_flush` shows the failure when the flush is removed.

## 7. The core's debug mode (RV32IMC_Zicsr v2.2, `debug.v`)

**Entering debug mode uses the interrupt path.** Decode already tags an instruction "take an interrupt
before this one" and turns the tag into a precise trap at the commit point (MEM). A debug halt uses the
same tag with a different cause:

- **causes, by priority:** trigger 2 > `ebreak` 1 > halt request 3 > step 4;
- **at commit:** `dpc` = that instruction's PC, `dcsr.cause` is set, fetch is redirected and then held,
  and the instruction does not execute.

The alternative was a separate halt mechanism that drains the pipeline. That is a second way to stop
the core, and it would need its own precise-state argument. Reusing the tag gives precise halts for free,
and the lockstep checks them against the ISS.

**While halted** the pipeline is empty and fetch and decode are held. The debugger's register accesses
use:

- regfile read port 1 and the write port, muxed (no new register-file port);
- the CSR unit's own write path, so a CSR write keeps its side effects.

**Resume** redirects to `dpc` and flushes the caches. **Step** arms a tag on the next instruction that
retires. Interrupts are masked while stepping, so a step lands on the next instruction rather than in a
handler.

**Counters stop in debug mode** (`dcsr.stopcount = 1`, spec C9). A session does not distort `mcycle` /
`minstret`. The mutant `core_counters_run_halted` shows the failure.

**Triggers.** There are two `mcontrol` triggers with exact-address match:

- execute: compared in ID, where the PC of the instruction about to issue is known;
- load and store: compared in EX, on the computed address, where the access can still be suppressed.

They give GDB `hbreak` and hardware `watch`. Trigger CSRs are reachable only by the debugger (spec C13),
so firmware cannot move a debugger's breakpoint.

**`EN_DEBUG` parameter.** With 0 (the default) every debug signal is a constant and synthesis removes the
logic. The proof that nothing else changed is 3,077 RV32IMC_Zicsr regression runs identical to the published
records.

## 8. Reset

There are two reset domains on the debug side:

- the TCK side: `rst_sync(tck, ext_rst_n)`, plus `trst_n`, which acts like Test-Logic-Reset;
- the DM: `rst_sync(clk_cpu, ext_rst_n)`.

`ndmreset` gates the SoC's own reset (`sys_arst_n = ext_rst_n & !ndmreset`) and never the debugger's. So
`monitor reset halt` resets the system while the debugger stays connected, then halts the core at its
first instruction.

## 9. Where to look next

- `docs/verification.md`: every check, what it proves and how to run it.
- `docs/results.md`: every number (generated).
- `docs/findings.md`: what went wrong and what was learned.
