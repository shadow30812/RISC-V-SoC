# Memory map and register specification

Phase 1 specification. Every register below is implemented exactly as written.
A change after Phase 1 is a recorded spec change: the reason goes in this
file's change log and in `docs/bug_postmortem.md` if a defect caused it.

## 1. CPU address space

| Range | Target | Path |
| --- | --- | --- |
| `0x0000_0000` – `0x7FFF_FFFF` | RV32I instruction / data RAM (16 KB + 16 KB at the v1.1 default, aliasing modulo the RAM size) | inside `rv32i_core` (caches + BRAM); never reaches the bus |
| `0x8000_0000` – `0xFFFF_FFFF` | MMIO: every load or store with address bit 31 set | `rv32i_core` MMIO port → `mmio2axil` → `axil_interconnect` |

MMIO accesses are **word-only**. `rv32i_core` asserts against `lb`/`lh`/`sb`/`sh`
to MMIO space in simulation, and `mmio2axil` always drives `WSTRB = 4'hF`.

Firmware data layout (from RV32I v1.1 `sw/link.ld`): `.text` at 0; `.rodata`,
`.data`, `.bss` and the stack at `0x0001_0000` (data RAM index 0).

## 2. Bus decode (`axil_interconnect` parameter table)

A slave owns exactly the region below. Region sizes are powers of two, and the
match is `(addr & MASK) == BASE`. Any MMIO address outside every region goes to
the interconnect's internal default slave, which answers **DECERR** with read
data 0. Inside a region, the slave itself answers **SLVERR** for an offset
it does not implement. So DECERR always means "no device here" and SLVERR
means "a device, but not that register or not that access".

| Index | Slave | BASE | Size | MASK | Clock domain | Slave address bits used |
| ---: | --- | --- | ---: | --- | --- | ---: |
| 0 | `axil_spi` | `0x8000_0000` | 16 B | `0xFFFF_FFF0` | clk_cpu | 4 |
| 1 | FFT control: `axil_cdc` → `fft_top.s_axil` | `0x8001_0000` | 256 B | `0xFFFF_FF00` | clk_dsp | 8 (= `fft_top` `AXIL_ADDR_W`) |
| 2 | `axil2axis_tx` (sample TX port) | `0x8002_0000` | 16 B | `0xFFFF_FFF0` | clk_cpu | 4 |
| 3 | `axis2axil_rx` (result RX port) | `0x8003_0000` | 16 B | `0xFFFF_FFF0` | clk_cpu | 4 |
| 4 | `axil_timer` | `0x8004_0000` | 64 B | `0xFFFF_FFC0` | clk_cpu | 6 |
| 5 | `axil_clint` (precise-mode SoC only, §9) | `0x8006_0000` | 64 KB | `0xFFFF_0000` | clk_cpu | 16 |
| — | default slave | everything else ≥ `0x8000_0000` | | | clk_cpu | |

The plan's §1.3 bases are kept. The plan does not size the regions; exact sizes
are chosen so that a mistyped address fails loudly instead of aliasing a
register.

## 3. Common rules for the new slaves (SPI, TX, RX, timer)

* All four use `fft_amba/rtl/axi_lite_slave.sv` as their AXI4-Lite front end
  (one verified protocol implementation; register banks see `wr_req/wr_ack`,
  `rd_req/rd_ack`).
* Registers are 32-bit, word aligned. `AxADDR[1:0]` are ignored. The bridge
  only issues word addresses.
* `WSTRB ≠ 4'hF` → SLVERR and no side effect (TX, RX, timer). `axil_spi` keeps
  the legacy behaviour and ignores WSTRB.
* A read of a write-only register or a write of a read-only register → SLVERR,
  no side effect. The exception is `axil_spi`, which keeps legacy behaviour.
* Reserved bits read 0 and are ignored on write.
* Blocking registers (TX `DATA`/`DATA_LAST`, RX `DATA`) do not acknowledge
  until they can complete, so the B or R response is withheld and the CPU
  stalls in its MMIO instruction. The interconnect watchdog bounds this wait
  (§8).

## 4. `axil_spi` (index 0, `0x8000_0000`)

The legacy RV32I SPI master (`core.v`, `fifo.v`, `top.v`: TX FIFO depth 8,
`CLK_DIV = 4`), unchanged, behind an AXI4-Lite slave. The two legacy registers
keep their offsets, bit positions and side effects, so the RV32I
`spi_loopback` program runs unchanged.

| Offset | Name | Access | Fields |
| --- | --- | --- | --- |
| 0x0 | DATA | W | [7:0] byte pushed into the SPI TX FIFO (written as in `system.v`, which does not check FULL: firmware checks `TX_FULL` first) |
| 0x0 | DATA | R | [7:0] last received byte (`rx_data`, held until the next transfer completes); [31:8] 0 |
| 0x4 | CTRL_STATUS | W | [0] CPHA · [1] CPOL |
| 0x4 | CTRL_STATUS | R | [0] CPHA · [1] CPOL · [2] TX_FULL · [3] TX_EMPTY · [4] BUSY · [5] RX_VALID (one-cycle pulse when a byte arrives; legacy, not reliable for polling) |
| 0x8, 0xC | — | | SLVERR |

**Change from legacy:** `system.v` answered 0 for every other MMIO address. In
the SoC, other offsets in the region answer SLVERR, and addresses outside it
answer DECERR.

## 5. FFT control (index 1, `0x8001_0000`)

`fft_top`'s own register file (`fft_amba/docs/interface.md` §5, authoritative),
reached through `axil_cdc` in clk_dsp. The summary below is for convenience
only:

| Offset | Name | Access | Fields |
| --- | --- | --- | --- |
| 0x00 | CONTROL | RW | [0] ENABLE (reset 1) · [1] SOFT_RESET (W1, reads 0) · [2] CLEAR_COUNT (W1, reads 0) |
| 0x04 | STATUS | RO / W1C | [0] BUSY · [1] DONE (W1C) · [2] ERROR · [3] SAT (W1C) · [4] ERR_EARLY_TLAST (W1C) · [5] ERR_MISSING_TLAST (W1C) · [8] IN_FRAME |
| 0x08 | CONFIG | RW / RO | [0] TLAST_IGNORE · [7:4] LOG2_N · [8] NATURAL_ORDER · [10:9] ROUND_MODE · [15:11] W_IN · [20:16] W_INT · [25:21] TW_W · [29:26] S_MAX · [30] SCHEDULE |
| 0x0C | SCALE | RW | [3:0] OUT_SHIFT (clamped to S_MAX) |
| 0x10 | VERSION | RO | 0x4601_0000 for v1.0.0 |
| 0x14 | FRAME_COUNT | RO | frames delivered on `m_axis` |
| 0x18 | SAT_COUNT | RO | saturated output components in the last frame |
| 0x1C | PEAK_EXP | RO | [4:0] peak magnitude-bit count of the last frame · [31] VALID |
| 0x20 – 0xFF | — | | SLVERR (from `fft_top`) |

`SCALE` and `CONFIG.TLAST_IGNORE` apply to a frame if their **B response**
arrives before the frame's first sample is handshaken at the FFT input. The B
response crosses back through `axil_cdc`, and the CPU only issues its first TX
write after that B, so "write SCALE, then push the frame" is always correct
(firmware rule F3, `architecture.md` §7).

## 6. `axil2axis_tx` (index 2, `0x8002_0000`)

| Offset | Name | Access | Fields / behaviour |
| --- | --- | --- | --- |
| 0x0 | DATA | W | [31:16] imag · [15:0] real. Pushes one beat with TLAST = 0. The B response is withheld until the beat is handshaken into the TX FIFO (`s_axis_tready`), so a write to a full FIFO stalls the CPU. |
| 0x4 | DATA_LAST | W | as DATA, with TLAST = 1 |
| 0x8 | STATUS | R | [15:0] FREE = `TX_DEPTH − wr_level`, and 0 whenever FULL: never more than the true free space (`wr_level` is conservative, Project 1 interface §4). [16] FULL = `!s_axis_tready`. |
| 0xC | — | | SLVERR |

Exactly one beat enters the TX FIFO per acknowledged DATA / DATA_LAST write;
an erroring write (bad WSTRB) pushes nothing.

## 7. `axis2axil_rx` (index 3, `0x8003_0000`)

| Offset | Name | Access | Fields / behaviour |
| --- | --- | --- | --- |
| 0x0 | DATA | R | [31:16] imag · [15:0] real of the head beat, which is popped. The R response is withheld while the RX FIFO is empty, so the read stalls the CPU until a result arrives. The popped beat's TLAST is recorded in STATUS.LAST_POPPED. |
| 0x4 | STATUS | R | [15:0] LEVEL = `rd_level`, and 0 whenever EMPTY: never more than the true occupancy. [16] EMPTY. [17] HEAD_LAST: TLAST of the head beat (0 when empty). [18] LAST_POPPED: TLAST of the beat returned by the most recent DATA read (0 after reset). |
| 0x8, 0xC | — | | SLVERR |

Exactly one beat leaves the RX FIFO per DATA read that receives an R response.
A STATUS read never pops.

## 8. `axil_timer` (index 4, `0x8004_0000`)

| Offset | Name | Access | Fields / behaviour |
| --- | --- | --- | --- |
| 0x00 | CYCLE_LO | R | low word of the free-running 64-bit clk_cpu cycle counter (0 at reset release). The same read latches the high word into CYCLE_HI. |
| 0x04 | CYCLE_HI | R | high word latched by the last CYCLE_LO read: reading LO then HI gives one consistent 64-bit sample |
| 0x08 | BUS_ERR | R / W1C | sticky: [0] SLVERR (a response with SLVERR, including watchdog and orphan responses) · [1] DECERR · [2] WDT_TIMEOUT · [3] ORPHAN (an access to a slave that still owes a timed-out response, §8 of `architecture.md`) · [4] OVERFLOW (an error occurred while ERR_ADDR already held one) · [8] ERR_WRITE (the error in ERR_ADDR was a write). A set event in the same cycle as the clearing write wins. |
| 0x0C | ERR_ADDR | R | address of the first error since BUS_ERR[1:0] were last both clear |
| 0x10 | ERR_COUNT | R / W | number of error responses since reset or since the last write (any written value clears it); saturates at `0xFFFF_FFFF` |
| 0x14 | TX_HWM | R / W | highest TX `wr_level` seen since reset or since the last write (any value clears it) |
| 0x18 | RX_HWM | R / W | highest RX `rd_level` seen, same rules |
| 0x1C | TEST | R / W | test signature register (§8.1). Plain storage in hardware; on FPGA its output is unconnected and optimised away. |
| 0x20 | CONSOLE | W | [7:0] a character for the testbench console; reads 0 |
| 0x24 | VERSION | R | `{8'h53 ('S'), major, minor, patch}` = 0x5301_0000 for v1.0.0 |
| 0x28 | WDT_LIMIT | R | the interconnect watchdog limit in clk_cpu cycles (a parameter), so firmware and benches can read it |
| 0x2C – 0x3C | — | | SLVERR |

The error flags come from `mmio2axil`, which sees every error response with its
address and direction, and from the interconnect's watchdog and orphan events.
The high-water marks use the FIFO levels that are local to clk_cpu (TX
`wr_level`, RX `rd_level`), so no signal crosses a clock domain to reach the
timer.

### 8.1 TEST signatures

| Value written | Meaning for the testbench |
| --- | --- |
| `0x600D_C0DE` | firmware finished, every check passed: end the run, PASS |
| `{8'hFA, code[7:0], index[15:0]}` | check `code` failed at element `index`: end the run, FAIL |
| anything else | progress marker: logged with the cycle count, the run continues |

## 9. `axil_clint` (index 5, `0x8006_0000`; precise-mode SoC only)

Present only when `soc_top` is built with `PRECISE = 1` (the v2.0 core in
precise mode: `SOC_CORE=v2`, `v2m`, `v2mc`); the v1 SoC keeps five slaves and
`0x8006_0000` stays a DECERR address there. The offsets are the standard
SiFive / QEMU CLINT layout, so the region is 64 KB although only five words
exist (everything else answers SLVERR). `0x8005_0000` is not used, because
`bus_test.c` uses it as its known-unmapped address on every core.

| Offset | Name | Access | Reset | Meaning |
| --- | --- | --- | --- | --- |
| `0x0000` | MSIP | R/W | 0 | [0] machine software interrupt pending (drives `irq_software`) |
| `0x4000` | MTIMECMP_LO | R/W | `0xFFFF_FFFF` | timer compare, low word |
| `0x4004` | MTIMECMP_HI | R/W | `0xFFFF_FFFF` | timer compare, high word |
| `0xBFF8` | MTIME_LO | R/W | 0 | 64-bit counter, +1 per clk_cpu cycle |
| `0xBFFC` | MTIME_HI | R/W | 0 | |

`irq_timer = (mtime >= mtimecmp)`: a level, cleared by writing a later
compare value. Firmware writes the compare high word to all ones first, then
the low word, then the high word, so that no intermediate value causes a
spurious interrupt. `mtime` also drives the core's `time` / `timeh` CSRs.
A write with `WSTRB != 4'hF` answers SLVERR and changes nothing.
`irq_external` of the core is tied to 0 in Phase G (Project 5's DMA
completion is its first planned user).

## 10. v2.0 and v2.1 slaves (`EN_DMA`, `EN_KF`)

The decode of the larger builds. The register maps are in the documents named.

| Index | Slave | BASE | Size | MASK | Build | Registers |
| ---: | --- | --- | ---: | --- | --- | --- |
| 5 | `axil_intc` | `0x8005_0000` | 16 B | `0xFFFF_FFF0` | v2.0+ | `docs/dma_design.md` §7; source 4 is kf_accel in v2.1 |
| 6 | `axil_clint` (moved from index 5) | `0x8006_0000` | 64 KB | `0xFFFF_0000` | v2.0+ | §9 |
| 7 | `axi4_dma` | `0x8007_0000` | 256 B | `0xFFFF_FF00` | v2.0+ | `docs/dma_design.md` §5.2; v2.1 adds MODE bit 2 TARGET (`docs/kf_integration.md` §7) |
| 8 | `kf_top` (in `kf_subsys`) | `0x8008_0000` | 16 KB | `0xFFFF_C000` | v2.1 | `deps/kf_accel/docs/architecture.md` §6; `docs/kf_integration.md` §1 |
| 9 | kf TX port (`axil2axis_tx`) | `0x8008_4000` | 16 B | `0xFFFF_FFF0` | v2.1 | §6, with FREE from the 16-word FIFO (0 while the DMA owns it) |
| 10 | kf RX port (`axis2axil_rx`) | `0x8008_4010` | 16 B | `0xFFFF_FFF0` | v2.1 | §7, with LEVEL from the 16-word FIFO (0 while the DMA owns it) |
| 11 | `plant_io` (simulation only, `SOC_PLANT_IO`) | `0x8009_0000` | 64 KB | `0xFFFF_0000` | v2.1 bench | `docs/kf_integration.md` §5 |

In every build, the addresses of the slaves it lacks are DECERR (the default slave).

## Change log

| Date | Change |
| --- | --- |
| 2026-10-18 | Phase 1 specification |
| 2026-10-18 | TX FREE is 0 whenever FULL; RX LEVEL is 0 whenever EMPTY (`bug_postmortem.md` S1) |
| 2026-10-18 | Project 4 Phase G: slave 5 `axil_clint` at `0x8006_0000` in the precise-mode SoC (§9); with the v2.0 core in precise mode an error response (SLVERR / DECERR, watchdog, orphan) is also a load / store access-fault trap (`docs/phase_g.md`) |
| 2026-10-20 | v2.1 (Project 6): slaves 8–11 (§10): kf_accel, its two stream ports, and the simulation-only plant; DMA MODE.TARGET |
