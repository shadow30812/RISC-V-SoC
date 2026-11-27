# sdram_ctrl interface contract

What a user of `sdram_ctrl` may rely on, and what the UVM environment checks. It is written from the
outside: nothing here depends on how the RTL is built (`docs/design.md` says that). Frozen at `v1.0`.

## 1. Ports (`sdram_ctrl_top`)

| Group | Signals | Notes |
| --- | --- | --- |
| Clock, reset | `clk`, `rst_n` | One clock (clk\_cpu). `rst_n` active low, synchronous to `clk` (the SoC's `rst_sync` provides it) |
| AXI4 slave | `s_axi_aw*` (id, addr, len, size, burst, valid, ready), `s_axi_w*` (data, strb, last, valid, ready), `s_axi_b*` (id, resp, valid, ready), `s_axi_ar*`, `s_axi_r*` (id, data, resp, last, valid, ready) | 32-bit data, 32-bit address, `ID_W`-bit IDs. AxLOCK, AxCACHE, AxPROT, AxQOS, AxREGION are not present (the SoC never drives them) |
| AXI4-Lite slave | `s_axil_*` (aw, w, b, ar, r) | Registers: `docs/registers.md`; word access only |
| SDRAM | `sdram_clk`, `sdram_cke`, `sdram_cs_n`, `sdram_ras_n`, `sdram_cas_n`, `sdram_we_n`, `sdram_ba[1:0]`, `sdram_a[12:0]`, `sdram_dqm[DQ_WIDTH/8-1:0]`, `sdram_dq[DQ_WIDTH-1:0]` (inout) | For ×32, two devices share every signal except DQ and DQM: device 0 takes DQ[15:0], DQM[1:0] |

## 2. AXI4 behaviour

- **Accepted transfers:** INCR bursts of 1–256 beats of 4 bytes (AxSIZE = 2) at 4-byte-aligned
  addresses in `[BASE, BASE + device size)`, not crossing a 4 KB boundary.
- **Errors:** a FIXED or WRAP burst, AxSIZE ≠ 2, or a burst with any beat outside the device is answered
  with SLVERR on every R beat (data 0) or on B, and the device is not accessed. The controller still
  takes all W beats of an erroneous write. STATUS records the cause (sticky, write 1 to clear).
- **Backpressure:** AWREADY, WREADY and ARREADY may stay low for any number of cycles (for example
  while the buffers are full, during initialisation, a forced refresh or a mode reload). RREADY and
  BREADY low are honoured without losing data.
- **Outstanding transactions:** any number, limited by buffer space: a read is accepted only when the
  2 KB reorder buffer can hold its whole burst; a write only when the 2 KB write buffer can.
- **W and AW order:** a master may present W beats before their AW; WREADY stays low until that AW has
  been accepted (an AXI slave may wait for AW before accepting W). W beats of different bursts are
  never interleaved (AXI4).

## 3. Ordering and data contract

1. **R data returns in the order the ARs were accepted**, across all IDs (so same-ID order holds).
2. **B responses return in the order the AWs were accepted.**
3. **Posted writes:** B is sent once all of the write's data is buffered, before it reaches the device.
4. **Read after write:** a read accepted after the B of a write returns, for every byte that write
   covered (with its strobe set), that write's data or the data of a write whose B came later.
5. **Write after write:** writes reach memory in acceptance order; after both Bs, a byte holds the value
   of the later-accepted write.
6. **Concurrent read and write:** a read accepted before the B of an overlapping write may return, per
   byte, the value before or after that write (AXI orders nothing between the read and write channels).
7. **Persistence:** data written stays readable across refreshes and across a mode reload.

## 4. Timing on the SDRAM pins

Every command obeys the Micron 256Mb SDR data sheet (Rev. W 05/15) for the programmed TIMING, MODE and
CL: the rules are listed in `docs/design.md` §5.2 and are what the UVM timing checker checks. In
addition, at the interface:

- after reset, NOP (or DESELECT) for at least 100 µs, then PRECHARGE ALL, two AUTO REFRESH, LOAD MODE
  REGISTER, and STATUS.INIT\_DONE;
- no burst is truncated (no BURST TERMINATE, no READ or WRITE or PRECHARGE inside a burst);
- refresh: no gap between AUTO REFRESH commands longer than (POLICY.REF\_POSTPONE + 1) × TIMING2.TREFI
  cycles plus the time to close open rows;
- one driver on DQ at a time: the controller drives DQ only during write data cycles.

## 5. Registers and counters

`docs/registers.md` (generated from `rdl/sdram_ctrl.rdl`). Behaviour beyond the field descriptions:

- Counters are live inside the controller and readable only through their shadows: write
  CONTROL.SNAPSHOT = 1, then read. Their definitions are part of this contract. The UVM performance
  predictor recomputes from the pins and the AXI ports alone, and must match exactly: READS, WRITES,
  ACTS, PRES, REFS, DATA\_CYC, TURNS, RLAT\_SUM, RLAT\_MAX, and the sum ROW\_HITS + ROW\_EMPTY +
  ROW\_CONFL (= column commands). How that sum splits is a property of each request (the bank state its
  first command found), which the pins do not show; it is checked against bounds (EMPTY ≤ ACTS,
  CONFL ≤ PRES), as are REF\_MAXOWED (≤ REF\_POSTPONE + 1), AGE\_ESC, RAW\_HOLDS and EN\_CYC (within
  8 cycles of the time since initialisation ended).
- ADDR\_MAP written while STATUS.BUSY = 1 is ignored and sets STATUS.ERR\_LOCKED. MODE and TIMING take
  effect for commands issued after the write (MODE through RELOAD\_MODE); writing them while busy is the
  user's responsibility.

## 6. Latency (informative)

Measured, not promised: the results document reports read latency from AR handshake to first R beat
per traffic and policy. The fixed part for a row hit with an idle controller is the subject of the
`smoke` test and `docs/results.md`.
