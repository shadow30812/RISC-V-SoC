# AXI interfaces

## AXI4-Stream (s_axis, m_axis)

| Rule | Implementation | Checked by |
| --- | --- | --- |
| payload `{imag, real}` | `tdata[2W−1:W]` = imag, `tdata[W−1:0]` = real, both directions | scoreboard (bit-exact) |
| handshake = TVALID ∧ TREADY on a rising edge | all blocks | — |
| TREADY may not depend combinationally on TVALID (good practice) | `s_axis_tready` is a flop (input register slice) | review |
| TVALID not withdrawn, payload stable until handshake | output register slice holds the beat; a soft reset keeps a presented beat | `axis_protocol_sva` on both ports |
| TLAST only with TVALID | `m_axis_tlast = m_axis_tvalid ∧ last_bit` | `axis_protocol_sva` |
| frame = N beats, TLAST on beat N−1 | count-based framer; output TLAST from the reorder/bit-reverse counter | scoreboard, `fft_top_sva` |
| backpressure | m_axis stall propagates back to s_axis_tready (no loss, no duplication) | scoreboard counts, `fft_top_sva` (outputs ≤ N × frames) |

Behaviours tested on purpose: TVALID gaps (random, 25–100 % density), TREADY
stalls (random, 25–100 %), frame boundaries back-to-back and with gaps, a single
frame followed by idle input, premature / missing TLAST, extra samples,
CONFIG.TLAST_IGNORE, CONTROL.ENABLE toggling during streaming, soft and hard
reset during an active frame and between frames.

## AXI4-Lite (s_axil)

`rtl/axi_lite_slave.sv`, a protocol front end reusable by every slave:

```text
          AW --> [aw_full] --+                      +--> B (bvalid/bresp flops)
                             +--> wr_req --> bank --+
          W  --> [w_full]  --+    (held until        wr_ack (+wr_err -> SLVERR)
                                   wr_ack)
          AR --> [ar_full] -----> rd_req --> bank ---> R (rvalid/rdata/rresp flops)
                                  (held until rd_ack; rd_data, rd_err sampled then)
```

* AW and W are accepted independently (W may come first, last, or together).
* `wr_req` = AW and W held and no B pending; `rd_req` = AR held and no R
  pending. One write and one read may be in progress at once.
* The bank may insert any number of wait states; each request is acknowledged
  exactly once (asserted in `tb_axi_lite_slave`: the request drops in the cycle
  after its acknowledgement, and side-effect count = reads issued).
* The holding registers free up at the acknowledgement, so the next AW/W can be
  accepted while B is still waiting for BREADY.
* Responses: OKAY, or SLVERR when the bank flags an error (unmapped offset in
  `fft_control`). DECERR is reserved for interconnects.
* Minimum latency with a single-cycle bank: B/R valid two cycles after the last
  request handshake.

`tb/assertions/axil_protocol_sva.sv` (standalone, Project 3 binds it to every
interconnect port):

* VALID held and payload stable until READY on all five channels;
* no X on any VALID after reset (4-state simulators);
* BVALID only with an accepted, unanswered AW **and** W; RVALID only with an
  accepted, unanswered AR (one response per request, none without);
* outstanding counts within `MAX_OUTSTANDING`.

The register map, reset values and sticky-bit semantics are in
[interface.md](interface.md) §5. Register behaviour tested (`tb_fft +regs=1`):
reset values of all eight registers, CONFIG fields against the build
parameters, SCALE write/read for 0…15 with clamping, WSTRB = 0 has no effect,
RO registers ignore writes, CONTROL bits, SLVERR on three unmapped offsets
(read and write), W1C of each sticky bit individually without disturbing the
others (end of every run), FRAME_COUNT / SAT_COUNT / PEAK_EXP after every run.
