# **Pipelined RISC-V RV32IMC\_Zicsr Processor Core with Precise Traps, Interrupts, L1 Caches and Dynamic Branch Prediction**

## **Design Specification, Verification, and Microarchitectural Analysis (v2.0)**

## **1\. Executive Summary**

This repository contains a synthesizable Verilog implementation of a **5-stage pipelined RISC-V processor core**. **v2.0** (Project 4) extends the v1.1 RV32I core to **RV32IMC\_Zicsr\_Zicntr** in machine mode. Each extension is a parameter, so the v1.1 core is still built, cycle for cycle, by the defaults:

- **Zicsr, precise traps and interrupts** (`TRAP_MODE = "precise"`): machine-mode CSRs, exceptions detected in ID, EX and MEM and all taken precisely at the MEM commit point, three level-sensitive interrupt sources (software, timer, external) tagged to an instruction in ID, MRET, WFI with vectored or direct `mtvec`, bus errors from the MMIO port as access faults;
- **M extension** (`EN_M`): a DSP48 multiplier timed like a load (four 17 × 17 partial products, summed in MEM) and an early-out iterative divider in EX (at most 36 cycles, aborted cleanly by a trap);
- **C extension** (`EN_C`): 16-bit instructions expanded at the end of IF, a one-halfword carry buffer for 32-bit instructions that straddle two words, a halfword-indexed branch predictor;
- **performance counters**: `mcycle`, `minstret` and nine stall-cause counters with the exact identity `cycles = instret + Σ causes`, which turns CoreMark into a CPI stack;
- a parameterised **I-cache** (capacity and line length; streaming critical-word-first refill with early restart).

It keeps the v1.1 microarchitecture (§2–§6): a 256-entry BHT/BTB predictor with branch resolution in Decode, split 64-entry L1 caches and dual-port Block RAM. The two-clock SoC `../rv_fft_soc` runs on every configuration of this core (`rv_fft_soc/docs/phase_g.md`).

| | v1.1 | v2.0 (`zicsr_mc`: precise + M + C) |
| :--- | :--- | :--- |
| ISA | RV32I (40 instructions); other encodings halt | RV32IMC\_Zicsr\_Zicntr: + 8 M, 27 C, 6 CSR instructions, MRET, WFI; illegal encodings trap |
| Compliance | rv32ui 40/40 | rv32ui 40/40, rv32um 8/8, rv32uc 1/1, rv32mi 14/14 applicable; 378/378 runs, 0 lockstep mismatches |
| Random lockstep | 200 programs | 1,000 programs over 5 configurations, 14,214 traps and 5,991 interrupts compared, 0 mismatches |
| Mutation check | 9/9 | 35/35 functional, 3/3 timing-only controls undetected |
| riscv-formal | none | 173/173 checks pass on the three precise configurations (bounded proofs, cycle 12–18 from reset; `tests/results/formal.md`) |
| CoreMark/MHz (-O2, validated) | 0.846 (`rv32i`) | 1.810 (2.412 with a 1 KB / 4-word I-cache) |
| Kintex-7 `xc7k325tfbv900-3` @ 150 MHz | WNS +0.146 ns, 153.4 MHz | WNS +0.270 ns, 156.3 MHz |
| Slice LUTs / FF / DSP / RAMB36 | 2,714 / 1,079 / 0 / 8 | 4,762 / 2,454 / 4 / 8 |
| Legacy checksum program (halt mode) | 536 cycles, IPC 0.408 | unchanged |

Where v2.0 is documented:

| Topic | Document |
| --- | --- |
| Precise traps, interrupts, CSRs, counters: design, alternatives, measurements, verification map | `docs/trap_design.md` |
| Every bug and specification decision found while verifying v2.0 | `docs/v2_findings.md` |
| The I-cache study (40 geometries, CoreMark) | `docs/icache_study.md` |
| v2.0 summary, CoreMark, FPGA cost, verification | §10 of this README |
| v2.1: the DMA port for rv_fft_soc v2.0 (AXI4 slave on the data RAM, D-cache snoop, `fence i,r`) | §11 of this README, `docs/v2_1_findings.md` |
| v2.2: RISC-V external debug mode (`EN_DEBUG`, for rv_debug / rv_fft_soc v2.3) | §13 of this README, `../rv_debug/docs/design.md` §7 |

## **2\. Microarchitectural Topology**

*Sections 2–6 describe the datapath shared by every configuration, as built in v1.1. They are exactly the v2.0 core in halt mode (`TRAP_MODE = "halt"`, the default). What v2.0 adds to each stage is in §10.*

The processor implements a 5-stage pipeline with dynamic branch prediction in the Fetch stage, branch and jump resolution in Decode, and a split L1 cache hierarchy backed by Harvard Dual-Port Block RAM:

```
                    ┌─────────────────────────────────────────────────────┐
                    │             Branch Prediction Feedback              │
                    │       (actual_branch_valid, actual_mispredict)      │
                    │                                                     │
  [Fetch/IF] ────────> [Decode/ID] ────────> [Execute/EX] ────────> [Memory/MEM] ────────> [Writeback/WB]
  ┌──────────┐       ┌────────────┐          ┌──────────┐           ┌────────────┐         ┌────────────┐
  │ PC Gen   │       │ Instr Dec  │          │ ALU      │           │ Addr Demux │         │ WB MUX     │
  │ BHT/BTB  │       │ Imm Gen    │          │ Shifter  │           │ Cache/MMIO │         │ ALU/Mem/PC │
  │ Predictor│       │ Branch/JALR│          │ Fwd MUX  │           │ Byte lanes │         │            │
  │          │       │ Halt detect│          │ (3-to-1) │           │ Stall Gen  │         │            │
  └──────────┘       └────────────┘          └──────────┘           └────────────┘         └────────────┘
       |                   |                       |                       |                      |
       |<──────────────────+                       |                       |                      |
       |   (Mispredict     |                       |                       |                      |
       |    Recovery)      |                       |                       |                      |
       |              ┌────+───────────────────────+───────────────────────+──────────────────────+
       |              │            Hazard Detection & Forwarding Unit (hazard.v)                  │
       |              │  EX Forwarding (fwd_a/fwd_b)  |  ID Forwarding (rs1/rs2_data_fwd)        │
       |              │  Load-Use Stall | Branch Stall | Cache Stall | I-Cache Stall             │
       |              └──────────────────────────────────────────────────────────────────────────-┘
       |                   |                                              |
  ┌────+────┐         ┌────+────┐                                    ┌────+────┐
  │ L1      │         │ RegFile │                                    │ L1      │
  │ I-Cache │         │ (32x32) │                                    │ D-Cache │
  │ (64-ln) │         │ Bypass  │                                    │ (64-ln) │
  └────+────┘         └─────────┘                                    └────+────┘
       |   Port A                                                Port B   |  (byte enables)
  ┌────+──────────────────────────────────────────────────────────────────-+────┐
  │                    Dual-Port Block RAM (ram.v)                             │
  │     iram[0:2^RAM_ADDR_WIDTH-1]  |  dram[0:2^RAM_ADDR_WIDTH-1]              │
  │     (default RAM_ADDR_WIDTH = 12: 16 KB each)                              │
  └────────────────────────────────────────────────────────────────────────────┘
```

### **Stage Pipeline Organization:**

1. **Instruction Fetch (IF)**: Generates the PC with priority-decoded control flow and holds the **256-entry dynamic branch predictor** (2-bit saturating-counter BHT, BTB and tag table). It fetches speculatively and redirects as soon as Decode signals a misprediction. Each fetched instruction carries its predicted direction *and* target into IF/ID.
2. **Instruction Decode (ID)**: Holds the register-file read ports, immediate generation (U/I/S/B/J types) and full RV32I decoding with a legality check. A **resolution unit** evaluates all six branch conditions, JAL, and JALR (whose target comes from a forwarded register) in one cycle, and it detects halts.
3. **Execute (EX)**: Runs the ALU: add/sub, logic, signed and unsigned compares, and a barrel shifter for SLL/SRL/SRA. Both operand inputs have **3-to-1 forwarding multiplexers**, and operand A can be the PC (AUIPC).
4. **Memory Access (MEM)**: Interfaces with the L1 Data Cache and the MMIO port. It routes by address bit 31, builds byte enables and lane-replicated store data for SB/SH, extracts and sign- or zero-extends sub-word loads, and stalls the pipeline on cache misses and MMIO wait states.
5. **Writeback (WB)**: Selects between the ALU result, memory-read data, or program counter link value (PC+4) to commit state back to the architectural register file.

## **3\. File Breakdown**

### **3.1. rv32i_core.v and system.v (Top Levels)**

* **`rv32i_core.v`**: everything except the SPI bridge: pipeline stages, hazard unit, both caches and the dual-port RAM. Its ports are the clock, reset, the MMIO port and the halt status:
  - MMIO port: `mmio_req`, `mmio_wr_en`, `mmio_addr`, `mmio_wdata`, `mmio_rdata`, `mmio_ready`;
  - halt status: `halted`, `halt_cause`, `halt_pc`, `halt_inst`.
  
  Its parameters are `INIT_HEX` (instruction image), `DINIT_HEX` (data image or `"none"`) and `RAM_ADDR_WIDTH`.
* **`system.v` (legacy top)**: the core plus the original MMIO-to-SPI bridge, with the same ports and behaviour as v1.0. The checksum and SPI programs run on it unchanged.
* **SPI registers**: data at `0x8000_0000`; CPHA/CPOL control and a read-only status word (FIFO full/empty, busy, RX valid) at `0x8000_0004`.

### **3.2. hazard.v (Hazard Detection and Forwarding Unit)**

* **Architectural Role**: Combinationally evaluates data dependencies across the pipeline and orchestrates structural flushes, pipeline freezes, and multi-stage data forwarding.
* **Features**:
  * **Two forwarding networks**:
    * **EX-stage forwarding** (`fwd_a`, `fwd_b`): 3-to-1 muxes on the ALU operand inputs, with MEM-stage priority over WB-stage over register-file data.
    * **ID-stage branch forwarding** (`rs1_data_fwd`, `rs2_data_fwd`): operands from MEM or WB feed the ID-stage comparators and the JALR target adder directly.
  * **Interlocks**:
    * **Load-use**: a 1-cycle bubble when a decoded instruction reads the destination of a load in EX.
    * **Branch data**: a branch or JALR whose operand is still being computed in EX, or loaded in MEM, waits in ID. It resolves only after the stall ends (`id_hazard_stall`).
  * **I-cache miss stall**: `stall_icache` freezes all stages during refills.
  * **Accurate source lists**: decode reports rs1/rs2 only for instructions that read them, so immediate bits never create false hazards (v1.0 defect 4).

### **3.3. icache.v (L1 Instruction Cache)**

* **Geometry**: 64 entries, one 32-bit word per line, direct-mapped. Index = `addr[7:2]`, Tag = `addr[31:8]`.
* **Miss handling**: a 3-state FSM (`IDLE`, `FETCH`, `READY`) requests the word from RAM port A, fills the line, and holds it for one cycle so the stalled pipeline can latch it.
* **Distributed RAM**: data and tag arrays are LUT RAM, for combinational reads.
* **Cost of 1-word lines**: code that runs once (straight-line code, a large library routine called once) misses on almost every instruction. The C self-test reaches only IPC 0.31 for this reason, while loop-heavy code reaches 0.73–0.90 (§8.5).

### **3.4. dcache.v (L1 Data Cache)**

* **Geometry**: as the I-cache: 64 entries, 1-word lines, direct-mapped.
* **Write-through, write-allocate**: a write hit updates the line and writes through to RAM. A write miss writes through and allocates the line.
* **Byte enables (v1.1)**: a 4-bit `be` input comes from the MEM stage.
  - Write hit: `data_array[index] <= merge(data_array[index], wdata, be)`.
  - Write miss: the line is filled with `merge(mem_rdata, wdata, be)`, using the old word that port B returns (it is read-first).
  - `mem_be` is latched together with the write-through address and data (the v1.0 defect 2 fix), so RAM sees the store's own byte lanes.

### **3.5. fetch.v (Fetch Stage with Dynamic Branch Prediction)**

* **256-entry predictor**: the BHT holds 2-bit saturating counters (taken when `bht[1]`), the BTB 32-bit targets, and the tag table 22-bit aliasing tags. A valid bit per entry is cleared on reset.
  - Prediction: `pred_taken = valid && tag match && bht[1]`.
  - Training happens once per resolved branch, on the `actual_branch_valid` pulse (v1.0 defect 5 fix).
  - On a tag mismatch, the counter is reinitialised to WT or WNT.
* **Predicted target (v1.1)**: `if_id_pred_target` carries the BTB target into ID, so decode can check JALR predictions by target, not only by direction.

### **3.6. decode.v (Decode, Resolution and Halt Detection)**

* **Full RV32I decode with a legality check**: every opcode / funct3 / funct7 combination outside the 40 instructions is illegal.
* **Branch unit**:
  - Conditions: BEQ, BNE, BLT, BGE (signed), BLTU, BGEU (unsigned).
  - Targets: JAL and branch targets are PC-relative. The JALR target is `(rs1 + imm) & ~1`, from the forwarded rs1.
* **Mispredict**: `actual_branch_valid && (pred_taken != taken || (is_jalr && pred_target != actual_target))`. A JALR is register-indirect, so a correct direction with a wrong target is still a mispredict (the return of a function called from two places, for example).
* **Halts** (§5.2): illegal encodings, ECALL, EBREAK, and a taken control transfer to a target with bit 1 set. The halting instruction has no effect: `issue = id_valid && !id_halt` gates its register write and memory access. The cause, PC and encoding are latched, and the hart stops once older instructions have drained.
* **Simulation assertions** (`ifndef SYNTHESIS`): one `[ASSERT]` message per illegal instruction, misaligned target or halt.

### **3.7. execute.v (Execute Stage)**

* **ALU operations**: ADD, SUB, AND, OR, XOR, SLT, SLTU, SLL, SRL, SRA. The shift amount is `alu_in2[4:0]`, from rs2 or the immediate.
* **Operand A**: forwarded rs1, or the PC (`id_alu_pc`) for AUIPC.
* **Link value**: JAL and JALR put PC+4 in the EX/MEM result, so every forward of a jump's result is its link value (v1.0 defect 1 fix, reused by JALR).
* **Pass-through**: funct3 (access size and sign) and the halt flag continue to MEM.

### **3.8. memory.v (Memory Stage)**

* **Routing**: address bit 31 selects MMIO (`>= 0x8000_0000`) or the D-cache.
* **Stores**: SB uses `be = 1 << addr[1:0]`, SH `be = addr[1] ? 4'b1100 : 4'b0011`, SW `4'b1111`, with the data replicated across lanes.
* **Loads**: the byte or halfword at the access's lane is extracted from the word (cache or MMIO) and sign- or zero-extended by `funct3[2]`.
* **MMIO is word-only**: `mmio_wdata` is the raw rs2. A sub-word MMIO access raises a simulation assertion (§5.3).
* **Stall**: `stall_mem = (is_cache && !cache_hit) || (is_mmio && !mmio_ready)`.

### **3.9. ram.v (Dual-Port Block RAM)**

* **Two arrays**: `iram` and `dram`, each `2^RAM_ADDR_WIDTH` words, `(* ram_style = "block" *)`.
* **Port A**: synchronous read for the I-cache.
* **Port B**: synchronous read-first read/write for the D-cache, with **per-byte write enables** (`beb`).
* **Initialisation**: `INIT_HEX` → `iram`, `DINIT_HEX` → `dram`. `"none"` leaves an array zeroed. Loads never read `iram`, so program constants must be in the data image (§6).
* **Aliasing**: addresses wrap modulo the RAM size, since only `addr[RAM_ADDR_WIDTH+1:2]` is used.

### **3.10. regfile.v, writeback.v**

* **regfile.v**: 32 × 32 LUT RAM with a write-to-read bypass and a hardwired x0.
* **writeback.v**: selects the ALU result, load data or PC+4 for the register file and the WB forwarding bus.

### **3.11. Testbenches**

* **`test_risc.v`**: the original system-level benchmark bench. It checks all 31 registers after the checksum program and reports cycles, retired instructions, IPC, branch resolutions, mispredictions and branch accuracy.
* **`tests/tb_regress.v`**: the v1.0 defect regressions on the legacy top (§8.2).
* **`tests/tb_core.v`**: the v1.1 core-level bench (§8.3), with:
  - an MMIO model: 64 scratch words, TOHOST, CONSOLE, CYCLE, with fixed or random wait states;
  - checks of registers, data RAM, branch count, halt cause, TOHOST and MMIO;
  - a commit trace (`+trace`) for lockstep comparison with the ISS.

## **4\. Design Trade-offs**

### **Dynamic vs. Static Branch Prediction**

A static "not taken" policy pays the penalty on every taken branch. The 256-entry dynamic predictor learns behaviour at run time.
- **Legacy checksum program**: 74% accuracy (32 of 43 branches and jumps).
- **C firmware**: 79–91% (§8.5).
- **Penalty**: 0 cycles when correct, 1 cycle when mispredicted (resolution in ID).

### **Early Resolution vs. Critical Path**

Resolving in ID keeps the mispredict penalty at 1 cycle (2 if resolved in EX), but the forwarding network, the comparators, the JALR adder and the target comparison all sit on one combinational path into the PC and predictor update.
- **v1.0**: the path ended at the BHT, with 11 logic levels and +1.028 ns slack at 150 MHz.
- **v1.1**: the path runs through the JALR/branch resolve logic and ends in the Fetch stage (the PC register, or the IF/ID register enable, which depends on the redirect and stall decisions). Slack at 150 MHz is +0.146 ns on the -3 part and +0.191 ns on the -2 part, in the default configuration.

The plan was to move JALR resolution to EX (+1 cycle per JALR mispredict) if WNS went negative. It did not, so v1.1 keeps the 1-cycle penalty for every control transfer. The cost is Fmax: 177 → 153 MHz on the -3 part.

### **Hardware Interlocking vs. Compiler-Inserted NOPs**

The hazard unit resolves every dependency in hardware, so code from a standard toolchain runs unchanged. That is what lets GCC output and riscv-tests run without modification (§8.4, §8.5).

### **Split L1 Caches**

Separate I- and D-caches on separate RAM ports remove the fetch/data structural hazard. The price is a strict Harvard model: data loads cannot read instruction memory (§6).

### **Write-Through Data Cache**

There are no dirty bits and no eviction write-back, and RAM is always current. Byte stores merge into the cached word and the RAM word independently, using the same latched byte enables.

## **5\. Instruction Set and Execution Environment**

### **5.1. Implemented Instructions (RV32I, 40 of 40)**

| Group | Instructions | Notes |
| :--- | :--- | :--- |
| Upper immediate | `LUI`, `AUIPC` | AUIPC: PC as ALU operand A |
| Jumps | `JAL`, `JALR` | link = PC+4; JALR target `(rs1 + imm) & ~1`, predicted by the BTB and checked by target |
| Branches | `BEQ`, `BNE`, `BLT`, `BGE`, `BLTU`, `BGEU` | resolved in ID |
| Loads | `LB`, `LH`, `LW`, `LBU`, `LHU` | sign / zero extension in MEM |
| Stores | `SB`, `SH`, `SW` | byte enables through D-cache, write-through path and RAM port B |
| ALU immediate | `ADDI`, `SLTI`, `SLTIU`, `XORI`, `ORI`, `ANDI`, `SLLI`, `SRLI`, `SRAI` | shift amount `imm[4:0]`; `imm[11:5]` must be 0 (0100000 for SRAI) |
| ALU register | `ADD`, `SUB`, `SLL`, `SLT`, `SLTU`, `XOR`, `SRL`, `SRA`, `OR`, `AND` | shift amount `rs2[4:0]` |
| Memory ordering | `FENCE` | architectural no-op (§5.2) |
| System | `ECALL`, `EBREAK` | halt the hart (§5.2) |

Decode coverage: each instruction is exercised by a directed test (`tests/programs/isa_*.s`), the matching riscv-tests program, and the random generator. `illegal_*.s` covers 20 encodings outside the set.

### **5.2. Execution Environment**

In v1.1 the core has no CSRs, traps or privilege modes (v2.0 adds Zicsr and precise traps, §10), so the execution environment of v1.1 is defined as follows:

* **Reset**: PC = 0. All registers are 0, and data RAM holds the `DINIT_HEX` image or zeros.
* **FENCE is a no-op.** One in-order hart issues every load, store and MMIO access in program order and blocks until it completes; MMIO stalls the pipeline until `mmio_ready`. The D-cache is write-through, with no store buffer or write combining. No memory operation can be observed out of order, so there is nothing for FENCE to order. The `pred`/`succ` fields are ignored (all are legal).
* **Halts**: ECALL, EBREAK, an illegal encoding, and a taken jump or branch to a target with bit 1 set (instruction-address-misaligned, since IALIGN is 32 without the C extension) all stop the hart:
  - the halting instruction has no architectural effect;
  - older instructions complete;
  - `halted` rises, and `halt_cause` uses the RISC-V `mcause` exception codes. The cause, `halt_pc` and `halt_inst` stay valid until reset.

  | Cause | Code |
  | :--- | :---: |
  | instruction address misaligned | 0 |
  | illegal instruction | 2 |
  | breakpoint (EBREAK) | 3 |
  | environment call (ECALL) | 11 |

  A precise trap would need `mtvec`/`mepc`/`mcause`. A halt with the same cause codes is the closest behaviour without Zicsr, and it lets a testbench (or the SoC) treat ECALL as "program finished".
* **Program reporting** (riscv-tests convention, used by the riscv-tests environment and `sw/crt0.S`): store to TOHOST (`0x8000_1000` in `tb_core.v`), then ECALL. TOHOST = 1 means pass; `(n << 1) | 1` means failure code n.

### **5.3. Alignment Policy and Out-of-Scope Tests**

* **Misaligned loads and stores** (LH/LHU/SH at an odd address, LW/SW not at a multiple of 4) are performed at the aligned address: the low address bits pick the byte lane for halfwords and are ignored for words. They raise a simulation assertion and are not trapped or split. RISC-V allows an execution environment to make misaligned accesses non-atomic or raise an exception; this core does neither, so firmware must not rely on them.
* **MMIO is word-only.** `sb`/`sh` to MMIO space send the raw rs2 word, and `lb`/`lh` extract from the returned word. Both raise a simulation assertion.
* **rv32ui tests out of scope**:
  - `fence_i`: Zifencei. FENCE.I halts as illegal, and stores never update instruction RAM.
  - `ma_data`: misaligned data access, under the policy above.

## **6\. Memory Map**

| Address range | Target | Access | Description |
| :--- | :--- | :--- | :--- |
| `0x0000_0000` – `0x7FFF_FFFF` | Instruction RAM (fetch) / data RAM (loads and stores) | instruction fetch: 32-bit; data: 8/16/32-bit | Through the L1 caches. Each RAM is `4 · 2^RAM_ADDR_WIDTH` bytes (16 KB by default); addresses alias modulo that size. |
| `0x8000_0000` | SPI data (legacy top) | 32-bit | Write: push TX FIFO (low byte); read: RX data |
| `0x8000_0004` | SPI control / status (legacy top) | 32-bit | see below |

On `tb_core.v`, the MMIO space instead holds 64 scratch words at `0x8000_0000`, TOHOST at `0x8000_1000`, CONSOLE at `0x8000_1004` and CYCLE at `0x8000_1008`.

**Firmware layout** (`sw/link.ld`):
- `.text` at 0, in instruction RAM.
- All data at `DATA_BASE = 0x0001_0000`: `.rodata`, `.data`, `.bss` and the stack, which grows down from the top of data RAM.
- `DATA_BASE` is a multiple of every supported RAM size, so it is data-RAM index 0. Instruction RAM cannot be read by loads, so constants are linked into data RAM.

### **SPI Control & Status Register (0x8000\_0004):**

\[31:6\] Reserved (0)
\[5\]    RX Valid (RO)
\[4\]    Busy (RO)
\[3\]    TX FIFO Empty (RO)
\[2\]    TX FIFO Full (RO)
\[1\]    CPOL (R/W)
\[0\]    CPHA (R/W)

## **7\. FPGA Implementation Results**

Vivado 2026.1, non-project flow (`fpga/run_vivado.tcl`: synth → opt → place → phys_opt → route), top `system`, 150 MHz constraint (6.666 ns). Two parts:
- `xc7k325tfbv900-3`: the part of the v1.0 numbers;
- `xc7k325tffg900-2`: the part used across the portfolio.

`python3 scripts/fpga_compare.py` regenerates the table below from the run directories (`results/fpga_compare.md`).

### **7.1. v1.0 versus v1.1**

| Run | Part | RAM (I + D) | WNS (ns) | Fmax (MHz) | Logic levels | Slice LUTs (logic / LUTRAM) | FF | RAMB36 |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| v1.0 | fbv900-3 | 4 + 4 KB | +1.028 | 177.4 | 11 | 2,078 (1,554 / 524) | 1,030 | 2 |
| v1.1 | fbv900-3 | 4 + 4 KB | +0.173 | 154.0 | 13 | 2,725 (2,201 / 524) | 1,077 | 2 |
| **v1.1 (default)** | **fbv900-3** | **16 + 16 KB** | **+0.146** | **153.4** | 13 | **2,714 (2,190 / 524)** | **1,079** | **8** |
| v1.0 | ffg900-2 | 4 + 4 KB | +0.573 | 164.1 | 10 | 2,081 (1,557 / 524) | 1,030 | 2 |
| v1.1 | ffg900-2 | 4 + 4 KB | +0.117 | 152.7 | 17 | 2,731 (2,207 / 524) | 1,077 | 2 |
| v1.1 (default) | ffg900-2 | 16 + 16 KB | +0.191 | 154.4 | 16 | 2,733 (2,209 / 524) | 1,079 | 8 |

Fmax = 1 / (6.666 ns − WNS). Every run meets 150 MHz, with hold slack ≥ +0.040 ns. Notes:
- **Logic**: the ISA completion costs about +640 logic LUTs (+41%) and +47 FF. The LUTs go to the barrel shifter, the load extract/extend and store byte-lane logic, the JALR target adder and target comparator, the unsigned comparators and full legality decoding.
- **LUTRAM** is unchanged (predictor tables, register file, cache arrays).
- **Critical path**: from `if_id_inst` through decode, forwarding and branch/JALR resolution into the Fetch stage: the PC register, or the clock enable of IF/ID or of the predicted-target register (v1.0: to the BHT write port). The worst endpoint differs from run to run (`results/fpga_compare.md`).
- **Published v1.0 numbers**: +0.993 ns / 2,079 LUTs. They came from the project-mode run after the v1.0 defect fixes; the non-project flow reproduces them within 0.04 ns.
- **Power**: Vivado reports 0.19–0.20 W total, almost all device static. The estimate is vectorless (default toggle rates), so the dynamic power differences between runs (28–46 mW) are indicative only.

### **7.2. RAM Size (RAM_ADDR_WIDTH Sweep, v1.1, fbv900-3)**

| RAM_ADDR_WIDTH | Instruction + data RAM | RAMB36 | WNS (ns) | Slice LUTs | FF |
| :---: | :--- | ---: | ---: | ---: | ---: |
| 10 | 4 + 4 KB | 2 | +0.173 | 2,725 | 1,077 |
| 11 | 8 + 8 KB | 4 | +0.183 | 2,715 | 1,078 |
| **12 (default)** | **16 + 16 KB** | **8** | **+0.146** | **2,714** | **1,079** |
| 13 | 32 + 32 KB | 16 | +0.368 | 2,727 | 1,080 |

The BRAM cost is exactly 2 · 2^(N−10) RAMB36 (one 1K × 32 column per 4 KB per RAM), and timing does not depend on RAM size: the critical path stays in Decode/Fetch, and the ±0.2 ns spread is place-and-route variation. Why the default is 12:
- the 256-point software FFT test needs width 11 (4,168 bytes of data, bss and stack against a 4 KB data RAM, `sw/build_fw.py`);
- 1024-point frames and several vector sets for the SoC firmware (`rv_fft_soc/sw`) need 16 KB;
- 8 RAMB36 is 1.8% of the device.

## **8\. Verification**

| Suite | Bench | Scope | Result |
| :--- | :--- | :--- | :--- |
| Legacy benchmark | `test_risc.v` | checksum program, 31 registers | pass: 536 cycles, 219 instr, IPC 0.408, 43 branches, 11 mispredicts, 74% |
| Legacy-top regressions | `tests/tb_regress.v` | 5 v1.0 defect programs + SPI loopback in 4 modes | 6/6 |
| Directed | `tests/tb_core.v` | 37 programs × MMIO modes = 72 runs | 72/72; 767 checks, 22 expected halts |
| Random lockstep | `tests/tb_core.v` + `tests/iss.py` | 200 programs of 250 instructions | 200/200; 87,353 instructions, 64,638 register writes and 10,383 stores compared, 0 mismatches |
| rv32ui compliance | riscv-tests | 40 tests × 6 MMIO runs = 240 | 40/40 tests, 240/240 runs, 0 lockstep mismatches |
| asm.py cross-check | GNU objdump | all rv32ui and C `.text` | 9,368 + 1,477 instruction words, 0 encoding differences |
| C firmware | `sw/` + `tests/tb_core.v` | 3 programs × 6 MMIO runs | 18/18, 0 lockstep mismatches |
| Mutation | `tests/mutation_check.py` | 9 injected defects + 1 control | 9/9 detected, control undetected |
| Lint | Verilator 5.030 `-Wall` | `system` with SPI sources, `-DSYNTHESIS` | 0 errors; 13 warnings: 11 unused signals or bits (halt status not brought out of the legacy top, address bits [1:0] the caches ignore, the register file's reset port, MMIO write bits the SPI bridge ignores), 1 unused parameter, 1 width warning in the SPI code (`tests/results/lint/`) |

Every run writes a JSON record in the shared `rtl-regression-v1` schema (the same as the async FIFO and FFT projects) under `tests/results/<suite>/`, and every suite writes an `rtl-regression-summary-v1` roll-up to `tests/results/<suite>_summary.json`.

### **8.1. Legacy Benchmark**

The 6-part self-checking program (`imem.s`) covers ALU hazards, cache store/load, a Fibonacci loop, Euclid's GCD, a multiplication loop and a 30-register checksum (x31 = `0xAEEABACA`). Its counts did not change with v1.1: 536 cycles, 219 instructions, IPC 0.408, 43 branches and jumps, 11 mispredicts. Each branch or jump is counted once, when it resolves, and instructions are counted as they leave Decode; both counts match a reference ISS.

### **8.2. Legacy-Top Regressions**

`tests/run_regression.sh` runs the programs whose `.exp` uses only register, data-RAM and branch-count checks on `tests/tb_regress.v`, the legacy top with the SPI bridge:
- `checksum`;
- `bug1_jal_link_forward`, `bug2_dcache_writethrough`, `bug3_stale_branch`, `bug4_jal_false_dependency`;
- `spi_loopback`. The bench wires MISO to MOSI, and the program sends three bytes in each of the four CPOL/CPHA modes, polling STATUS until each transfer ends. All 12 must come back unchanged; with MISO tied low, all 12 fail.

Bug 5 is covered by the branch counts. The bench also fails if a branch resolves during an ID hazard stall. Root causes are in `docs/bug_postmortem.md`.

### **8.3. Directed Suite (`tests/run_tests.py`)**

Each program in `tests/programs/` runs in up to four MMIO timing modes:
- `wait0`, `wait1`, `wait3`: fixed wait states;
- `rand4`: 0–4 random wait states, with 3 seeds.

The `.exp` file lists registers, data-RAM words, the branch count, the halt cause, TOHOST and MMIO scratch words. Programs:
- **`isa_*`** (11): shifts, compares, upper immediates, unsigned branches, JALR (prediction by target, bit-0 clearing), loads and stores of every width and sign, FENCE/EBREAK, halt drain, x0, and misaligned jump/branch targets.
- **`illegal_*`** (20, generated by `tests/gen_illegal.py`): all-zero and all-ones words, C, Zicsr, Zifencei, M, RV64, privileged and custom encodings, and bad funct3/funct7 fields. Each must halt with cause 2, leaving no effect from the instruction or anything after it.
- **`mmio`**: word MMIO loads and stores, including back-to-back accesses in a warm loop.

### **8.4. Random Lockstep and Compliance**

* **`tests/random_test.py`** generates RV32I programs of 250 instructions. They mix every instruction class, forward branches, counted loops, JAL/JALR with alternating targets (JALR target mispredicts) and odd offsets (bit-0 clearing), and MMIO bursts. Each program runs on the RTL in a random MMIO mode and on the ISS. The ordered register-write and store streams and the retired-instruction count must be identical.
* **`tests/iss.py`** is the reference ISS. It is written from the unprivileged spec, not the RTL, and models this execution environment.
* **`tests/run_riscv_tests.py`** builds the upstream rv32ui tests (`third_party/riscv-tests`, commit `d7e86f7`) against a minimal environment (`sw/riscv-tests/env/riscv_test.h`: TOHOST + ECALL, no CSRs). Each test runs in all MMIO modes in lockstep with the ISS. The objdump listing is also fed through `asm.py`, which must reproduce every word.

### **8.5. C Firmware (`sw/`, `tests/run_c_tests.py`)**

`sw/build_fw.py` builds each program with the xPack GNU RISC-V toolchain (GCC 15.2): `-march=rv32i -mabi=ilp32 -O2 -nostdlib`, with `sw/crt0.S`, `sw/lib/rt.c` and `-lgcc`, which supplies multiply and divide. It reports each program's size against the RAM budget. The pieces:
- `sw/crt0.S`: gp, sp, `.bss` clear, `main`, then the TOHOST report and ECALL;
- `sw/lib/rt.c`: console output, `memcpy`/`memset`/`memmove`/`memcmp`;
- `sw/elf2hex.py`: splits the ELF into the instruction and data images.

| Program | What it exercises | Code / data + bss (B) | Instructions | Cycles | IPC | Branch accuracy |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `selftest` | libgcc mul/div (32 and 64-bit), signed/unsigned shifts, byte/half arrays, struct copies, recursion, function pointers, jump tables, `.data`/`.bss`/`.rodata` | 3,024 / 124 | 17,631 | 56,883 | 0.310 | 78.6% |
| `crc32` | bitwise and table-driven CRC-32 (check value `0xCBF43926`) | 1,212 / 1,576 | 59,202 | 66,045 | 0.896 | 90.8% |
| `fft256` | 256-point Q15 radix-2 FFT, bit-exact against `sw/gen_fft_vectors.py` | 1,672 / 3,656 | 571,615 | 785,745 | 0.727 | 84.4% |

Cycle counts are at `wait0`. The FFT figure (786k cycles per 256-point frame, including bit reversal and the check loop) was the first software baseline for the accelerator comparison. The SoC's benchmark uses a different C FFT, a bit-exact port of the accelerator's own fixed-point model (`rv_fft_soc/sw/bench/sw_fft_body.h`): 2,708,315 cycles at N = 256 against 7,318 through the accelerator (`rv_fft_soc/results/bench/speedup.json`).

## **9\. How to Run**

Tools: Icarus Verilog and Python 3. The C and compliance flows also need the RISC-V GCC, expected at `../toolchains/xpack-riscv-none-elf-gcc-15.2.0-1` (`riscv-none-elf-gcc`), and riscv-tests at `../third_party/riscv-tests`. Vivado 2026.1 and Verilator are optional.

```bash
# from RV32IMC_Zicsr/
python3 tests/run_tests.py              # directed suite (72 runs)
python3 tests/random_test.py --count 200
python3 tests/run_riscv_tests.py        # rv32ui compliance
python3 sw/build_fw.py                  # build C firmware, size report
python3 tests/run_c_tests.py            # C firmware on the RTL, lockstep with the ISS
python3 tests/mutation_check.py         # harness self-check
tests/run_regression.sh                 # v1.0 defect regressions on the legacy top
vivado -mode batch -nojournal -nolog -source fpga/run_vivado.tcl -tclargs fpga/out/<run>/impl xc7k325tffg900-2 6.666 src
python3 scripts/fpga_compare.py
```

`run_tests.py`, `run_riscv_tests.py` and `run_c_tests.py` accept `--only name,...`; a filtered run writes its roll-up to `tests/results/<suite>_only_summary.json`, so it never replaces the full suite's summary.

The legacy benchmark (from the directory that contains `RV32IMC_Zicsr/`; the SPI sources are the copies imported into the Vivado project):

```bash
I=RV32IMC_Zicsr/RV32I.srcs/sources_1/imports/src
iverilog -o RV32IMC_Zicsr/sim.out RV32IMC_Zicsr/src/*.v $I/core.v $I/fifo.v $I/top.v RV32IMC_Zicsr/test_risc.v && vvp RV32IMC_Zicsr/sim.out
```

## **10\. v2.0: Privileged Architecture, M, C, CoreMark**

### **10.1. Configurations**

| Parameter | Values | Adds |
| :--- | :--- | :--- |
| `TRAP_MODE` | `"halt"` (default) / `"precise"` | `csr.v`: CSRs, traps, interrupts, MRET, WFI, counters |
| `EN_M` | 0 / 1 | `muldiv.v`: MUL, MULH, MULHSU, MULHU, DIV, DIVU, REM, REMU |
| `EN_C` | 0 / 1 | `rvc_expand.v` and the fetch carry buffer |
| `ICACHE_ADDR_BITS`, `ICACHE_LINE_WORDS` | 6, 1 (default) | I-cache capacity (2^n words) and line length |
| `EN_PERF` | 1 (default) | the nine stall-cause counters |

Regression configurations: `rv32i`, `rv32im` (halt mode) and `zicsr`, `zicsr_m`, `zicsr_mc` (precise). Zicsr exists only in precise mode: without traps, an illegal CSR access has nowhere to go.

### **10.2. What changed in each stage**

* **IF (`fetch.v`)**: a redirect from the commit point (trap entry or MRET) has priority over everything, including a stall. With C: instruction alignment, the carry buffer, expansion before IF/ID, and predictor index `PC[8:1]`.
* **ID (`decode.v`)**: legality for Zicsr, M and C. Exceptions become flags with a cause and `mtval` instead of halts. Interrupt tagging (`irq_tag`) is held off while a CSR instruction or MRET is in flight, and while an interrupt line is high the instruction behind it waits (`irq_wait`, finding T3). WFI waits here.
* **EX (`execute.v`, `muldiv.v`)**: misaligned-address exceptions, the multiplier's partial products, the divider (`stall_ex` while busy, `abort` when flushed).
* **MEM (`memory.v`, `csr.v`)**: the commit point. CSR reads and writes, trap entry, MRET, bus-error faults (`fault_pending`), and the multiply sum on the load-data path.
* **Hazards (`hazard.v`)**: CSR reads and multiplies are late results covered by the load-use interlock; there is no new forwarding path.

Design, alternatives, latency and the verification map: `docs/trap_design.md`.

### **10.3. CoreMark and the CPI stack**

`sw/coremark/coremark_run.py` (Verilator; cross-checked cycle-identical with iverilog), 10 iterations, CoreMark's CRC validation passed in every run. These are simulation runs, not EEMBC-valid scores (an official score needs at least 10 s of execution). From `tests/results/coremark.md`:

| Config | -O2 CoreMark/MHz | CPI | I-cache | D-cache | Hazard | Mispredict | `.text` (B) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `rv32i` | 0.8464 | 1.638 | 0.339 | 0.070 | 0.157 | 0.072 | 12,748 |
| `zicsr_m` | 1.5722 | 2.207 | 0.846 | 0.171 | 0.175 | 0.015 | 12,248 |
| `zicsr_mc` | 1.8102 | 1.917 | 0.554 | 0.171 | 0.177 | 0.015 | 8,622 |

* M nearly doubles the score although CPI rises: one MUL replaces a library routine of many cheap instructions.
* 38 % of RV32IM cycles are I-cache misses (64 one-word lines). With C the code is 30 % smaller and fits better.
* **I-cache study** (`docs/icache_study.md`): 1 KB with 4-word lines gives **2.413** (zicsr_m, +53 %) and **2.412** (zicsr_mc). The v2.0 default stays at 256 B / 1 word so that every published number keeps its meaning.

### **10.4. FPGA cost per configuration (Phase H)**

`fpga/phase_h.sh` (`system.v` top, 16 KB + 16 KB RAM, `xc7k325tfbv900-3`, 150 MHz; in precise mode the top gives the trap logic real inputs: three interrupt pins, a 64-bit time counter, bus errors for unmapped MMIO), tabulated by `scripts/fpga_compare.py` (`results/fpga_compare.md`):

| Run | WNS (ns) | Fmax (MHz) | Slice LUTs (logic / LUTRAM) | FF | DSP | BRAM tiles |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `rv32i` | +0.274 | 156.4 | 2,712 (2,168 / 544) | 1,051 | 0 | 8 |
| `rv32im` | +0.197 | 154.6 | 3,290 (2,746 / 544) | 1,262 | 4 | 8 |
| `zicsr` | +0.126 | 152.9 | 4,199 (3,655 / 544) | 2,183 | 0 | 8 |
| `zicsr_m` | +0.253 | 155.9 | 4,568 (4,024 / 544) | 2,390 | 4 | 8 |
| `zicsr_mc` | +0.270 | 156.3 | 4,762 (4,210 / 552) | 2,454 | 4 | 8 |
| `zicsr_m`, I-cache 1 KB / 4 | +0.300 | 157.1 | 4,845 (4,171 / 674) | 2,398 | 4 | 8 |
| `zicsr_mc`, I-cache 1 KB / 4 | +0.124 | 152.9 | 5,022 (4,340 / 682) | 2,462 | 4 | 8 |

| Feature | Slice LUTs | FF | DSP | CoreMark/MHz (-O2) |
| :--- | ---: | ---: | ---: | :--- |
| M (halt mode) | +578 | +211 | +4 | 0.846 → 1.573 |
| Zicsr + precise traps + interrupts + 11 64-bit counters | +1,487 | +1,132 | 0 | 0.846 → 0.846 |
| M on the precise core | +369 | +207 | +4 | 0.846 → 1.572 |
| C | +194 | +64 | 0 | 1.572 → 1.810 (code −30 %) |
| I-cache 1 KB / 4-word lines (zicsr_m) | +277 | +8 | 0 | 1.572 → 2.413 |

Every configuration meets 150 MHz. The critical path is unchanged from v1.1: from `if_id_inst` through decode, forwarding and branch / JALR resolution into the fetch stage. Each point is one place-and-route run, and WNS differences of ±0.2 ns are placement noise (the v1.1 RAM sweep in §7.2 shows the same spread). Most of the Zicsr flip-flops are the eleven 64-bit counters (704 FF). The 4 DSPs are the multiplier's partial products (17 × 17 each, as designed). M costs fewer LUTs on the precise core than in halt mode (+369 against +578). Synthesis shares more logic there, but the difference has not been broken down per block.

### **10.5. Verification (v2.0)**

`tests/regress_all.sh` runs every suite in every configuration (`tests/results/regress_all/summary.txt`; last run: 0 failing suites):

| Suite | rv32i | rv32im | zicsr | zicsr_m | zicsr_mc |
| :--- | ---: | ---: | ---: | ---: | ---: |
| Directed runs | 72/72 | 75/75 | 40/40 | 50/50 | 46/46 |
| riscv-tests runs | 240/240 | 288/288 | 324/324 | 372/372 | 378/378 |
| Random lockstep programs | 200/200 | 200/200 | 200/200 | 200/200 | 200/200 |
| C programs (runs) | 18/18 | 18/18 | 24/24 | 24/24 | 24/24 |

Also: Verilator lint of every configuration (0 errors); RVFI port check 84/84 runs; the compressed expander checked exhaustively (49,152 encodings) against the ISS and GNU objdump; `asm.py` re-assembles GCC's RV32IMC code word for word; mutation check 35/35 functional mutants detected and 3/3 timing-only controls not detected (`tests/results/mutation.json`); interrupt latency 6–15 cycles without M and 6–32 with M (`tests/results/irq_latency.json`, `docs/trap_design.md` §8). riscv-tests exclusions: `fence_i` (no Zifencei), `ma_data` (misaligned accesses trap), `breakpoint` (no debug triggers), `pmpaddr` (no PMP). riscv-formal (`formal/run_formal.py`, summary `formal/summarize.py` → `tests/results/formal.md`): **all 173 checks pass** (44 on `zicsr`, 52 on `zicsr_m`, 77 on `zicsr_mc`: every instruction, `reg`, `pc_fwd`, `pc_bwd`, `causal`, `unique`, `liveness`, `cover`). Each pass is a bounded proof: instruction checks and `pc_fwd` to cycle 12 from reset (`pc_fwd` to 14 on `zicsr_m`), `reg` to 15, the others to 18, and liveness within a 44-cycle window when M is built in. Deeper runs (branch checks at 20, `pc_fwd` at 15–18) ran out of time; the attempts are listed in the summary. Every input of the core is a free solver variable except the instruction memory, which is arbitrary but fixed, as in the real system. The v2.1 formal run found one harness assumption (F6), one tool behaviour (F7: Yosys dropped an ALTOPS assignment) and one check-window rule (F8), and no RTL bug within those depths. A later, deeper run (Project 8: `pc_fwd` at depth 18 with a 1-hour limit) found one RTL bug that v2.1 already had: F9, a wrong-path fetch at a misaligned PC trains the branch predictor on a core without C. It is open, with a proposed one-gate fix (`docs/v2_findings.md`). The same project found that the liveness fairness assumption is stronger than its comment: it forbids every memory wait, WFI stall and halt after the first cycles, so the liveness passes hold for a core that is never stalled (`rv_debug/docs/findings.md` D14). Under a corrected assumption (`formal/run_formal.py --fair-runs --irq-hold`), liveness holds on all three configurations (core without debug) with a 13-cycle window on `zicsr`. Without held interrupts it shows F10: a WFI can miss an interrupt raised for a single cycle. That is open, and this SoC's interrupt sources cannot produce one.

### **10.6. How to run (v2.0)**

```bash
tests/regress_all.sh                                  # every suite x every configuration
python3 tests/run_tests.py --config zicsr_mc          # one suite, one configuration
python3 tests/random_v2.py --config zicsr_m --count 200
python3 sw/coremark/coremark_run.py                   # CoreMark matrix + CPI stack
python3 tests/icache_study.py                         # I-cache sweep
python3 formal/run_formal.py --config zicsr_mc --jobs 2
fpga/phase_h.sh && python3 scripts/fpga_compare.py    # FPGA cost per configuration
```

### **10.7. Not in v2.0**

User mode and PMP; debug mode and triggers (added in v2.2, §13); the A, F, D and B extensions; misaligned-access hardware (misaligned accesses trap); an EEMBC-certified CoreMark run; a re-check of interrupts at MEM (a tagged interrupt is taken even if its source drops two cycles later; `docs/trap_design.md` §4).

## **11\. v2.1: a DMA port on the data RAM (for rv_fft_soc v2.0)**

v2.1 exists for one user: the AXI4 burst DMA of rv_fft_soc v2.0 (Project 5), which the SoC's v2.1 (Project 6) keeps. With the
defaults (`EN_DMA_PORT = 0`) it is v2.0 cycle for cycle, and the full regression gives the
same counts.

| Parameter | Values | What it adds |
| --- | --- | --- |
| `EN_DMA_PORT` | 0 (default), 1 | `s_axi_*` ports on `rv32i_core`: an AXI4 slave (`src/axi4_ram_port.v`) on the data RAM's unused second BRAM port. INCR bursts of 1–256 beats, WSTRB, SLVERR outside the data RAM, one beat per cycle, chained reads with no gap, up to 5 short reads outstanding |
| `DMA_COHERENCY` | `"snoop"` (default), `"software"`, `"none"` | snoop: every DMA write beat invalidates the D-cache line holding that word, and a write during a fill poisons the fill. software: `fence i,r` invalidates the whole D-cache in one cycle (plain `fence` stays a no-op). none: for the negative test only |

*Why the second BRAM port.* The data RAM is a true dual-port BRAM, and its port A was
unused. Sharing the D-cache port would stall the CPU on every DMA beat and touch the MEM
stage's critical path. A separate buffer RAM would make the CPU copy data into it, which is
the work a DMA exists to remove. The cost is an adapter of 256 LUT and 208 FF (161 LUT in the
software build), and one rule for firmware: do not touch a buffer while its DMA runs.
`src/ram.v` asserts in simulation that the two ports never collide on one address.

*Why a snoop.* The D-cache is write-through, so the DMA always reads current data. Only DMA
writes can leave a stale line. The lines are one word long, so one tag compare per beat is
exact. It costs one LUT-RAM tag read port and a comparator (95 LUT against the software
build) and no cycles. The software build costs 16–29 cycles per 3 frames in refills, and
the firmware must remember the fence.

Verification of the new logic lives in rv_fft_soc: `tb/unit/tb_dma_ram_port.sv` and 8 mutants
(`rp_*`, `dc_*` in `scripts/mutation_check.py`), all detected. Measured results:
`rv_fft_soc/docs/dma_results.md`.

**Seen from Project 6.** rv_fft_soc v2.1 runs firmware for a Kalman filter accelerator on this core (`v2m_kf`: precise,
M, DMA port) and uses the counters of §10 to explain its software baselines. With the default 256-byte, one-word-line
I-cache, 59 % of the cycles of the bit-exact C filter are I-cache misses, and a timer-paced loop loses about 320 cycles
per sample to refetching its code after each interrupt (`rv_fft_soc/docs/kf_findings.md` K4). The I-cache study's longer
lines (`docs/icache_study.md`) address exactly this, and are not built into that SoC.


## **12\. On a chip process: Sky130 place and route**

The v2.0 `zicsr_mc` build (RV32IMC + Zicsr, precise traps, default caches: the CoreMark 1.810 build) was taken through
Yosys and a full OpenROAD place-and-route flow on SkyWater 130 nm, typical corner (`../asic_flow`). The two 16 KB RAMs (262,144 bits) are cut out as SRAM macros, with no area claimed for them;
the register file, both caches and the branch predictor are built from flip-flops, which is why the core has 25,141
sequential cells.

| | Sky130 HD, post-route |
| --- | --- |
| Standard-cell area | 1,177,733 µm² (80,265 cells, 25,141 sequential) on a 1,649 × 1,649 µm die |
| Timing | 15.0 ns met: WNS +0.671 ns, register-to-register Fmax 69.8 MHz; hold +0.445 ns; clock skew 0.369 ns |
| Checks | 0 routing, slew, capacitance and antenna violations |
| Run time | 4,960 s for the main flow (detailed routing is most of it), then 1,032 s of antenna repair and a 400 s slew fix |

The main flow left 3 antenna violations; `asic_flow/antenna_fix.tcl` added 251 diodes and cleared them, and two of those
diodes slowed one net past the slew limit, which `asic_flow/eco_upsize.tcl` fixed by swapping its driver for the next
stronger cell (`o22ai_1` → `o22ai_2`). The Fmax is far below the Kintex-7 figure because this is 130 nm standard cells
against a 28 nm FPGA with hard carry chains and DSP blocks, and because every small memory became flip-flops.

## **13\. v2.2: debug mode for an external debugger (Project 8)**

v2.2 adds what a RISC-V external debugger (RISC-V Debug Specification 0.13.2, OpenOCD + GDB) needs from the core. The
debug module, JTAG TAP and DTM are in `../rv_debug`; the SoC wiring is rv_fft_soc v2.3. It is built in only with the new
parameter `EN_DEBUG = 1` (it needs `TRAP_MODE "precise"`). With `EN_DEBUG = 0`, the default, every debug signal is a
constant and the core is v2.1: **3,077 regression runs were rerun on the v2.2 sources and match the published v2.1
records field for field**, including result, counters, cycles and per-cause cycles
(`../rv_debug/results/rv32i_nonreg_compare.json`).

| Part | What it does |
| --- | --- |
| `src/debug.v` (new) | `dcsr`, `dpc`; two `mcontrol` triggers (execute in ID, load / store in EX); halt, resume and step control; the register-access port for abstract commands |
| Halt | the decode-stage interrupt tag reused with a debug cause (priority: trigger > `ebreak` > halt request > step); precise at the commit point; fetch and decode held while halted |
| Resume / step | jump to `dpc`, I-cache and D-cache flushed; a step stops after one instruction (also over a WFI), with interrupts masked while stepping |
| Registers | debugger reads and writes through regfile read port 1, the write port and the CSR unit's write path (no new port); `dcsr`, `dpc` and the trigger CSRs exist for the debugger only |
| Counters | `dcsr.stopcount = 1`: `mcycle`, `minstret` and the hpm counters stop in debug mode |
| `ram.v` | port D: the debugger's access to the instruction RAM (GDB `load`, software breakpoints) |

Verification:
- **Debug lockstep with the ISS:** 300 random programs over `zicsr`, `zicsr_m` and `zicsr_mc`, with 3,855 random
  halts and 5,805 single steps; 0 state and 0 trace mismatches.
- **riscv-formal with free debug inputs** (`formal/wrapper.sv`, `RV32I_FORMAL_DEBUG`).
- **The riscv-tests debug suite** and OpenOCD / GDB sessions on the SoC.
- **Mutation** (`../rv_debug/scripts/mutation.py`).

Cost on the Kintex-7 SoC build: the core grows by 413 LUTs and 198 FFs (`../rv_fft_soc/fpga/out/d_125_200_v2m_sdram_dbg/utilization_hier.txt`). All numbers: `../rv_debug/docs/results.md`.

A deeper riscv-formal run made for this project found **F9**, a bug that v2.1 already had (`docs/v2_findings.md`). It is
not fixed in v2.2, so that the `EN_DEBUG = 0` non-regression stays exact; it is the first item for the next version. The
same project's liveness rework found **F10** (a waiting WFI can miss an interrupt raised for a single cycle), also open
(`docs/v2_findings.md`, §10.5).
