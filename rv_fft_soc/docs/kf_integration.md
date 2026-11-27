# kf_accel in the SoC (rv_fft_soc v2.1, Project 6 Phases 8–10)

This document specifies how the Kalman filter accelerator (`deps/kf_accel`, v1.0) joins the v2.0 SoC, how the
firmware drives it, and how the closed cart-pole loop is simulated and checked. Each design choice gives the
alternatives, the reason and the cost. Results are in `docs/kf_results.md` once measured.

`SOC_CORE=v2m_kf` builds it: the v2m_dma SoC (RV32IM, precise traps, DMA, interrupt controller) plus `EN_KF = 1`.
With `EN_KF = 0` the SoC is v2.0 exactly.

## 1. What is added

```text
clk_cpu: rv32i_core -> mmio2axil -> axil_interconnect -+-> [0]..[7]  as in v2.0
                                                       +-> [8]  kf_top          0x8008_0000  16 KB  registers, DESC, EXP, UCODE, MAT
                                                       +-> [9]  axil2axis_tx    0x8008_4000  16 B   u / z words -> FIFO -> kf s_axis
                                                       +-> [10] axis2axil_rx    0x8008_4010  16 B   kf m_axis -> FIFO -> x words
                                                       +-> [11] plant_io        0x8009_0000  64 KB  (simulation only: SOC_PLANT_IO)
kf_top.irq -> axil_intc source 4
```

| Address | Slave | Contents |
| --- | --- | --- |
| 0x8008_0000–0x8008_3FFF | kf_top | kf_accel's register map (`deps/kf_accel/docs/architecture.md` §6): CONTROL, STATUS, CONFIG, VERSION, STEP_COUNT, SAT_COUNT, CYCLES, OUT_EXP, DIV_CAUSE at 0x000–0x020; DESC 0x100; EXP 0x180; UCODE 0x200; MAT 0x2000 |
| 0x8008_4000 | kf TX port | DATA (push, TLAST 0), DATA_LAST (push, TLAST 1), STATUS (FREE, FULL): the SoC's `axil2axis_tx` |
| 0x8008_4010 | kf RX port | DATA (pop), STATUS (LEVEL, EMPTY, HEAD_LAST, LAST_POPPED): the SoC's `axis2axil_rx` |
| 0x8009_0000 | plant_io | simulation only, §5 |

## 2. Placement: clk_cpu

- **Alternatives:** clk_dsp next to the FFT, behind `axil_cdc` and two more asynchronous FIFOs; or clk_cpu.
- **Choice:** clk_cpu (the plan's choice, argued here).
- **Reason:**
  - A control loop is latency-bound. Each step needs about 10 register accesses and 7 stream words. In v1.0 an MMIO
    access to a clk_cpu slave takes 8 cycles, and one through `axil_cdc` takes 12–69 (`docs/results.md`, MMIO
    latency).
  - The accelerator's own step is 325 cycles at 125 MHz, the clock it was closed at in Phase 6. clk_dsp's 200 MHz
    would save about 1 µs of the step. The crossing would cost about as much again on every access.
  - Nothing to verify for CDC: no new crossing, and `report_cdc` stays as it is.
- **Cost:** the accelerator runs at 125 MHz, not 200. Measured in Phase 10: loop cycles per sample (`docs/kf_results.md`).

## 3. Stream access: the SoC's PIO ports with a 16-word FIFO each way

- **Alternatives:**
  1. connect `axil2axis_tx` / `axis2axil_rx` straight to kf_top's streams;
  2. add data registers to kf_top (an AXI4-Lite window for u, z and x);
  3. PIO ports with a small FIFO in between;
  4. DMA only.
- **Choice:** 3, with Project 2's `sync_fifo` (16 entries × 33 bits, show-ahead, in flops), plus the DMA for batch
  mode (§7).
- **Reason:**
  - Both ports block: a DATA store is held until the stream accepts it, and a DATA load until a beat arrives. With 1,
    the firmware's store of z₀ would hold the bus for about 150 cycles, until the step reaches its IN z₀ operation.
    Nothing else could use the bus meanwhile, and an interrupt-driven loop would be impossible.
  - With FIFOs the firmware pushes u, z₀, z₁ (3 stores, no stalls), writes STEP and is free. When the interrupt
    comes, the 4 words of x̂ are waiting.
  - 2 would change kf_top v1.0, which is verified and tagged as it is, and would duplicate what the ports already do.
  - 4 alone needs DMA setup for 3 words per step. That costs more than the stores.
- **Cost:** two 16 × 33 FIFOs and two more interconnect slaves. The estimate here was about 1,100 FFs for FIFOs in
  flops. As built, Vivado maps them to distributed RAM: kf_subsys minus kf_top is 151 LUT (34 of them LUT RAM) and
  124 FF (`results/fpga_kf.md`). The ports, the FIFO and the checkers are all reused, verified designs.

## 4. Interrupt and driver protocol

- kf_top's `irq` (STATUS.DONE & CONTROL.IRQ_EN, a level) is axil_intc source 4. It has been reserved for this since
  v2.0. The handler clears DONE (STATUS write 1 to bit 1), which drops the level.
- **One step, interrupt-driven:** push u, z₀ … z_{m−1} (the last with DATA_LAST); write CONTROL = STEP | IRQ_EN;
  `wfi` until the intc claims source 4; clear DONE; pop n words of x̂.
- **One step, polled:** the same with IRQ_EN = 0, spinning on STATUS.DONE.
- **BATCH mode** (CONTROL.BATCH) starts a step whenever the engine is idle and the TX FIFO holds a word. The firmware
  then only pushes inputs and pops outputs, and the step starts on the first word. This is what the DMA uses (§7).
- **Errors:** STATUS.BAD_PROGRAM / BAD_INPUT / DIVERGED are checked after every step. An SLVERR from kf_top (read-only
  or unknown offset) is an access-fault trap in the precise SoC, so the driver only touches defined registers.

The driver is `sw/include/kf_drv.h`. The program image (microcode, descriptors, exponents, initial matrices) is
generated from `deps/kf_accel` by `sw/gen_kf.py` into `sw/vectors/kf_*.h`. The firmware loads exactly the words the
accelerator's block test loads.

## 5. The plant: `tb/plant_io.sv` (simulation only)

An AXI4-Lite slave in the testbench (`tb/plant_io.sv`), wired by soc_top as interconnect slave 11. It never reaches
synthesis: the slave and its decode entry exist only under `` `ifdef SOC_PLANT_IO ``, which `scripts/soclib.py` defines
for the system bench of the kf cores and no FPGA build defines (as built; the first draft named an `EN_EXT` port).

| Offset | Register | |
| --- | --- | --- |
| 0x00 | CONTROL | write 1: integrate one sample period with the current actuator value |
| 0x04 | STEPS | samples integrated since reset (R) |
| 0x08 | Z0 | cart position measurement, as a sensor word (R) |
| 0x0C | Z1 | pole angle measurement, as a sensor word (R) |
| 0x10 | U | actuator: force on the cart, a signed word in the accelerator's u format (RW) |
| 0x14 | STATUS | bit 0 FALLEN: \|θ\| exceeded the limit (0.5 rad, PyControls' theta_limit) at some step (R) |

- **Dynamics:** PyControls' nonlinear cart-pole (`modules/physics_engine.py` `pendulum_dynamics`, PENDULUM_PARAMS
  M = 1, m = 0.1, l = 0.5, b = 0.05, g = 9.81) integrated by fixed-step RK4 over dt = 0.01 s, with u held constant (zero-order
  hold), in SystemVerilog `real` (IEEE double). After each step, process noise w ~ N(0, 1e-4 I) is added. That is the Q
  the filter assumes, standing in for unmodelled effects.
- **Sensors:** z = (x, θ) + v, v ~ N(0, 0.01 I) (the filter's R), quantized like an ADC: round half to even to
  the accelerator's input format (LSB 2^e_z, e_z the static exponent of z in the program) and saturated to 18 bits. So
  the firmware pushes sensor words unchanged, like a sensor with a fixed LSB.
- **Noise:** read from a file the Python side writes (`+plant_noise=`), not drawn by `$dist_normal`.
  - *Alternative:* SystemVerilog's seeded generator.
  - *Reason:* with the same noise on both sides, Python can recompute the whole closed loop, so every actuator word the
    firmware writes can be predicted exactly (§6.3). SystemVerilog's generator cannot be reproduced in Python.
  - *Cost:* a file of 6 doubles per sample.
- **Pacing:** the plant advances when the firmware writes CONTROL, so the loop runs as fast as the firmware can.
  - *Alternative:* a real-time plant that advances every dt = 1.25 M cycles at 125 MHz.
  - *Reason:* that would simulate 1.25 M idle cycles per sample. The firmware's loop time per sample is measured
    instead, and the maximum rate follows from it.
  - The paced variant (the CLINT timer starts each sample) runs a shorter loop to show the firmware meets a deadline.
- **Log:** per sample, the testbench writes the true state, the measurement and the applied force to
  `+plant_log=<file>`. `scripts/kf_check_loop.py` checks it (§6.3).

## 6. The control law and the checks

### 6.1 LQR in fixed point

- u = −K x̂, with K = PyControls' `InvertedPendulum.dlqr_gain(dt = 0.01)` (its DARE solution; Q_lqr =
  diag(5, 1, 10, 1), R_lqr = 0.1), the same K as the study's truth.
- x̂ arrives from the accelerator's OUT in one format: OUT_EXP = e_x, the static exponent of x.
- K is stored as 18-bit integers K_q = round(K · 2^−e_K), with e_K chosen so that max \|K_q\| uses 17 bits. The firmware
  computes acc = Σ K_q[j] · x_q[j] in 64 bits (the M extension's `mul` / `mulh`), then u_q = −round(acc ·
  2^(e_K + e_x − e_u)) half to even, saturated to ±20 N (PyControls' lqr_clip) and to 18 bits. As built, the 18-bit
  limit binds first: e_u = −13, so U_MAX_Q = min(131,071, ⌊20 · 2^13⌋) = 131,071, ±15.9998 N. The float reference loop
  clips at the same value, and no sample of any measured loop saturates (`u_saturated_samples` 0).
- *Alternative:* soft-float LQR. *Reason:* four products do not need floating point, and an integer law can be
  predicted exactly. The K quantization error is reported.

### 6.2 What firmware checks on the SoC

| Test | What |
| --- | --- |
| `kf_regs` | VERSION, CONFIG, OUT_EXP sign extension, STEP_COUNT and SAT_COUNT through the CPU; the TX / RX ports' STATUS |
| `kf_open_loop` | 200 cart-pole steps from the study's truth: every x̂ word equal to `kf_fixed.py`'s, CYCLES = 325 every step, P read back at the end; half the steps interrupt-driven, half polled |
| `kf_batch` | the same steps in BATCH mode (§4) |
| `kf_loop` | the closed loop, §6.3 |

### 6.3 The closed-loop check

`sw/gen_kf.py` writes the noise file, and the firmware runs N samples. `scripts/kf_check_loop.py` then reads the plant
log and the firmware's results:

1. **Plant against Python:** re-integrate PyControls' `rk4_fixed_step(pendulum_dynamics, …)` from the logged forces
   and the same noise, and recompute every sensor word. The pass rule is 1e-9 relative, and every sensor word equal.
   As built, the states are equal exactly (0 of 2,000 doubles differ) once the simulator is compiled without fused
   multiply-adds (`docs/kf_findings.md` K1).
2. **Firmware against the bit-exact model:** run `kf_fixed.py` and the integer LQR of §6.1 on the logged sensor
   words. Every actuator word the firmware wrote must be equal. A corrupted log with one actuator word off by
   one LSB fails the check.
3. **Control quality (Phase 10):** pole stays up, regulation cost J = Σ (xᵀ Q_lqr x + uᵀ R_lqr u) and peak \|θ\|,
   against the same loop in float64 (PyControls' filter and float LQR) on the same plant and noise.

## 7. Batch mode through the DMA (Phase 9)

v2.0's stream routers choose PIO or DMA for the FFT's streams. v2.1 adds a third target: DMA MODE gets a field that
points MM2S and S2MM at kf_accel's FIFOs instead of the FFT's. MM2S then streams a logged sequence of (u, z) words
from RAM, and kf_top in BATCH mode runs one step per input group. S2MM writes the x̂ words back to RAM.

As built: MODE bit 2 (TARGET, `axi4_dma` parameter `EN_TARGET`) selects kf_accel; like bit 0 it can change only while
both channels are idle. With TARGET set the FFT's routers stay on PIO and kf_subsys's routers go to the DMA. The
PIO ports then read TX FREE 0 and RX LEVEL 0, so PIO firmware cannot interleave. The routers enforce this (the
deselected side sees TREADY / TVALID 0); the level overrides in `kf_subsys.sv` say it again and are redundant (K5). `kf_batch` queues one MM2S (3 words) and one S2MM
(4 words) transfer per step through NEXT_ADDR / NEXT_LENGTH, for 200 steps. The plan's example is 10,000, but
10,000 steps of inputs and outputs are 10,000 × 7 words × 4 B = 280 KB, and the data RAM is 16 KB. 200 steps take
5.6 KB. Their mean is 329 cycles per step, 4 above the engine's own 325 (steps do not overlap), so a longer run
has at most 4 cycles per step of start-up and transfer overhead left to amortize.
Measured: `docs/kf_results.md` §3.

## 8. Verification additions

- Protocol checkers: Project 2's AXI4-Lite checker on slaves 8–11, and Project 1's AXI4-Stream checker on kf_top's
  two streams.
- The system bench's MMIO latency histogram gains the new slaves, so §2's argument has its own numbers.
- The FIFO adapters are four assignments each (`rtl/kf_subsys.sv`) around blocks with their own unit benches
  (`axil2axis_tx`, `axis2axil_rx`: `tb/unit/tb_stream_ports.sv`; `sync_fifo`: Project 2). They are covered by
  the AXI4-Stream checkers on all four links and by the firmware tests, which push and pop every word through
  them. No separate unit bench was written.
