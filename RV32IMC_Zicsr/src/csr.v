`timescale 1ns / 1ps

/*
 * Machine-mode CSR file, trap unit and performance counters (Zicsr, Zicntr,
 * Zihpm-style mhpmcounters), used when the core is built with
 * TRAP_MODE = "precise" (docs/trap_design.md).
 *
 * The commit point is the MEM stage. Every architectural side effect of an
 * instruction happens there or later (stores and MMIO in MEM, register writes
 * in WB), so an instruction that reaches MEM with an exception flag can be
 * cancelled precisely: its own effects were already suppressed in the stage
 * that detected the exception, and nothing younger has had any effect.
 *
 * This module owns everything that happens at the commit point:
 *   - CSR reads and writes of the CSR instruction in MEM (rd gets the old
 *     value through the load path of memory.v: csr_rdata);
 *   - trap entry (mepc, mcause, mtval, mstatus.MPIE/MIE) and MRET;
 *   - the fetch redirect for both (redirect, redirect_pc);
 *   - bus-error traps: an MMIO access that completes with mmio_err raises a
 *     load/store access fault one cycle later (fault_pending), when the
 *     faulting instruction has moved to WB without writing rd; the younger
 *     instruction then in MEM is squashed before it can access memory;
 *   - mip from the interrupt inputs, and the "interrupt pending and enabled"
 *     signal that decode uses to tag the next instruction it issues;
 *   - mcycle, minstret and the hardware performance counters.
 *
 * CSR map (any other address is an illegal instruction, see csr_map):
 *   0x300 mstatus   MIE (3), MPIE (7); MPP (12:11) reads 11 (M-mode only)
 *   0x301 misa      read-only: MXL = 1, I, M if EN_M, C if EN_C
 *   0x304 mie       MSIE (3), MTIE (7), MEIE (11)
 *   0x305 mtvec     BASE (31:2), MODE bit 0 (0 direct, 1 vectored); bit 1 reads 0
 *   0x310 mstatush  reads 0
 *   0x320 mcountinhibit  CY (0), IR (2), HPM3..HPM11 (3..11)
 *   0x323-0x33F mhpmevent3..31  read 0, writes ignored (events are fixed)
 *   0x340 mscratch
 *   0x341 mepc      bit 0 reads 0 (bit 1 too without C)
 *   0x342 mcause    interrupt bit (31) and a 4-bit code
 *   0x343 mtval
 *   0x344 mip       MSIP, MTIP, MEIP: read-only, from the inputs
 *   0xB00/0xB80 mcycle(h), 0xB02/0xB82 minstret(h)
 *   0xB03-0xB1F / 0xB83-0xB9F mhpmcounter3..31(h): 3..11 count, the rest read 0
 *   0xC00/0xC80 cycle(h), 0xC01/0xC81 time(h), 0xC02/0xC82 instret(h): read-only
 *   0xF11 mvendorid, 0xF12 marchid, 0xF13 mimpid, 0xF14 mhartid, 0xF15 mconfigptr: read 0
 *
 * Performance counters: each cycle in which no instruction retires is
 * charged to exactly one cause (perf_cause one-hot, built in the core), so
 *   mcycle = minstret + sum(mhpmcounter3..11)
 * holds exactly while no counter is written or inhibited:
 *   3 I-cache miss    4 D-cache miss    5 MMIO wait     6 load/CSR/multiply-use or
 *   branch-operand interlock            7 branch/jump mispredict  8 divider busy
 *   9 trap / MRET / squash   10 WFI sleep   11 other (reset fill, halt drain)
 *
 * v2.2 debug (EN_DEBUG; rv_debug/docs/spec.md 10): an instruction in MEM carrying a debug tag (mem_dbg)
 * enters debug mode in debug.v instead of trapping: no mepc / mcause / mtval / mstatus change, and it
 * does not retire. While count_stop (= in debug mode, dcsr.stopcount = 1) mcycle, minstret and the hpm
 * counters do not count. The debug module reads and writes CSRs through dbg_csr_* while the hart is
 * halted (the pipeline is empty then): the same read mux and write side effects as a CSR instruction's
 * CSRRW. All of it is constant 0 with EN_DEBUG = 0.
 */

module csr #(
    parameter EN_M    = 0,
    parameter EN_C    = 0,
    parameter EN_PERF = 1,  // 0: mhpmcounter3..11 read 0 (saves ~600 FF)
    parameter EN_DEBUG = 0  // v2.2: debug entry, stopcount, debugger CSR port
) (
    input wire clk,
    input wire rst_n,

    // Instruction at the commit point (EX/MEM register)
    input wire        mem_valid,     // a real instruction (not a bubble)
    input wire        mem_exc,       // it carries an exception or a taken-interrupt tag
    input wire        mem_intr,      // ... and it is an interrupt
    input wire [ 3:0] mem_cause,
    input wire [31:0] mem_tval,
    input wire [31:0] mem_pc,
    input wire        mem_csr,       // CSR instruction
    input wire [ 1:0] mem_csr_op,    // 01 RW, 10 RS, 11 RC (funct3[1:0])
    input wire        mem_csr_wr,    // it writes the CSR (decode: rs1 / zimm != 0 for RS/RC)
    input wire [11:0] mem_csr_addr,
    input wire [31:0] mem_csr_src,   // rs1 value or zimm
    input wire        mem_mret,
    input wire        stall_mem,

    // Bus error of the access completing in MEM (memory.v)
    input wire        mem_fault,
    input wire        mem_fault_store,
    input wire [31:0] mem_fault_addr,

    // Interrupt inputs (level) and the platform timer
    input wire        irq_software,
    input wire        irq_timer,
    input wire        irq_external,
    input wire [63:0] mtime,

    // Performance events: one-hot cause of a non-retiring cycle (bits 3..11)
    input wire [11:3] perf_cause,

    // v2.2 debug (ignored with EN_DEBUG = 0)
    input wire        mem_dbg,        // the MEM instruction is debug-tagged: no trap
    input wire        count_stop,     // in debug mode: counters stop
    input wire        dbg_csr_sel,    // debugger access this cycle (hart halted)
    input wire        dbg_csr_we,
    input wire [11:0] dbg_csr_addr,
    input wire [31:0] dbg_csr_wdata,

    // Outputs
    output wire [31:0] csr_rdata,
    output wire        retire,         // an instruction leaves MEM and completes
    output wire        redirect,       // trap entry or MRET this cycle
    output wire [31:0] redirect_pc,
    output reg         fault_pending,  // squash MEM, trap next to WB's faulting access
    output wire        irq_pend_en,    // an enabled interrupt is pending and mstatus.MIE = 1
    output wire [ 3:0] irq_cause,      // its cause (11 MEI > 3 MSI > 7 MTI)
    output wire        wfi_wake,       // any interrupt pending and enabled in mie (WFI ends)
    output wire        trap_taken,     // for the testbench trace
    output wire [31:0] mcycle_lo       // for the testbench (CPI identity check)
);

  // ------------------------------------------------------------- state
  reg        mstatus_mie, mstatus_mpie;
  reg        mie_msie, mie_mtie, mie_meie;
  reg [31:0] mtvec_r;     // [1] always 0
  reg [31:0] mscratch, mepc_r, mtval_r;
  reg        mcause_int;
  reg [ 3:0] mcause_code;
  reg [63:0] mcycle, minstret;
  reg [11:0] mcountinhibit;  // bits 0, 2, 3..11 implemented
  reg [63:0] hpm [3:11];

  reg [31:0] fault_pc, fault_addr;
  reg        fault_store;

  // ------------------------------------------------------------- mip / interrupts
  wire [31:0] mip_v = {20'b0, irq_external, 3'b0, irq_timer, 3'b0, irq_software, 3'b0};
  wire [31:0] mie_v = {20'b0, mie_meie, 3'b0, mie_mtie, 3'b0, mie_msie, 3'b0};
  wire [31:0] pend  = mip_v & mie_v;
  assign wfi_wake    = |pend;
  assign irq_pend_en = mstatus_mie && wfi_wake;
  assign irq_cause   = pend[11] ? 4'd11 : pend[3] ? 4'd3 : 4'd7;

  // ------------------------------------------------------------- commit decisions
  wire mem_ok   = mem_valid && !stall_mem && !fault_pending;   // MEM instruction completes now
  wire dbg_on   = (EN_DEBUG != 0);
  wire exc_now  = mem_ok && mem_exc && !(dbg_on && mem_dbg);
  wire mret_now = mem_ok && !mem_exc && mem_mret;
  wire csr_we   = mem_ok && !mem_exc && mem_csr && mem_csr_wr;
  assign retire = mem_ok && !mem_exc && !mem_fault;
  assign trap_taken = fault_pending || exc_now;
  assign redirect   = trap_taken || mret_now;

  wire        t_intr  = !fault_pending && mem_intr;
  wire [ 3:0] t_cause = fault_pending ? (fault_store ? 4'd7 : 4'd5) : mem_cause;
  wire [31:0] t_pc    = fault_pending ? fault_pc : mem_pc;
  wire [31:0] t_tval  = fault_pending ? fault_addr : mem_tval;
  wire [31:0] tvec_base = {mtvec_r[31:2], 2'b00};
  wire [31:0] tvec_pc   = (mtvec_r[0] && t_intr) ? tvec_base + {26'b0, t_cause, 2'b00} : tvec_base;
  wire [31:0] mepc_v    = {mepc_r[31:2], EN_C ? mepc_r[1] : 1'b0, 1'b0};
  assign redirect_pc = trap_taken ? tvec_pc : mepc_v;
  assign mcycle_lo   = mcycle[31:0];

  // ------------------------------------------------------------- read mux
  wire [31:0] misa_v = 32'h4000_0100 | (EN_M ? 32'h0000_1000 : 32'h0) | (EN_C ? 32'h0000_0004 : 32'h0);
  wire [31:0] mstatus_v = {19'b0, 2'b11, 3'b0, mstatus_mpie, 3'b0, mstatus_mie, 3'b0};
  // the CSR addressed this cycle: the debugger's while it accesses, else the MEM instruction's
  wire        dsel = dbg_on && dbg_csr_sel;
  wire [11:0] ca   = dsel ? dbg_csr_addr : mem_csr_addr;
  wire        stop = dbg_on && count_stop;
  wire [ 4:0] hpm_n = ca[4:0];
  wire        hpm_impl = EN_PERF && (hpm_n >= 5'd3) && (hpm_n <= 5'd11);
  wire [63:0] hpm_v = hpm_impl ? hpm[hpm_n] : 64'h0;

  reg [31:0] rd_v;
  // casez priority is intended: the explicit addresses above the hpm ranges win
  // (mcycle / minstret at 0xB00 / 0xB02 / 0xB80 / 0xB82)
  // verilator lint_off CASEOVERLAP
  always @(*) begin
    casez (ca)
      12'h300: rd_v = mstatus_v;
      12'h301: rd_v = misa_v;
      12'h304: rd_v = mie_v;
      12'h305: rd_v = {mtvec_r[31:2], 1'b0, mtvec_r[0]};
      12'h320: rd_v = {20'b0, mcountinhibit[11:2], 1'b0, mcountinhibit[0]};
      12'h340: rd_v = mscratch;
      12'h341: rd_v = mepc_v;
      12'h342: rd_v = {mcause_int, 27'b0, mcause_code};
      12'h343: rd_v = mtval_r;
      12'h344: rd_v = mip_v;
      12'hB00, 12'hC00: rd_v = mcycle[31:0];
      12'hB80, 12'hC80: rd_v = mcycle[63:32];
      12'hB02, 12'hC02: rd_v = minstret[31:0];
      12'hB82, 12'hC82: rd_v = minstret[63:32];
      12'hC01: rd_v = mtime[31:0];
      12'hC81: rd_v = mtime[63:32];
      12'b1011_000?_????: rd_v = hpm_v[31:0];    // 0xB00-0xB1F (0, 2 handled above)
      12'b1011_100?_????: rd_v = hpm_v[63:32];   // 0xB80-0xB9F
      default: rd_v = 32'h0;  // mstatush, mhpmevent*, ID registers
    endcase
  end
  // verilator lint_on CASEOVERLAP
  assign csr_rdata = rd_v;

  reg [31:0] wdata;
  always @(*) begin
    if (dsel) wdata = dbg_csr_wdata;
    else case (mem_csr_op)
      2'b01:   wdata = mem_csr_src;
      2'b10:   wdata = rd_v | mem_csr_src;
      default: wdata = rd_v & ~mem_csr_src;
    endcase
  end
  wire wr_any = csr_we || (dsel && dbg_csr_we);

  wire wr_mcycle_lo   = wr_any && ca == 12'hB00;
  wire wr_mcycle_hi   = wr_any && ca == 12'hB80;
  wire wr_minstret_lo = wr_any && ca == 12'hB02;
  wire wr_minstret_hi = wr_any && ca == 12'hB82;
  // An instruction that writes mcountinhibit is itself counted under the new
  // value (as in Spike): the increments of its cycle use the written bits
  wire [11:0] inhibit_now = (wr_any && ca == 12'h320) ? {wdata[11:2], 1'b0, wdata[0]} : mcountinhibit;

  // ------------------------------------------------------------- sequential
  integer i;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mstatus_mie   <= 1'b0;
      mstatus_mpie  <= 1'b0;
      mie_msie      <= 1'b0;
      mie_mtie      <= 1'b0;
      mie_meie      <= 1'b0;
      mtvec_r       <= 32'h0;
      mscratch      <= 32'h0;
      mepc_r        <= 32'h0;
      mtval_r       <= 32'h0;
      mcause_int    <= 1'b0;
      mcause_code   <= 4'd0;
      mcountinhibit <= 12'h0;
      fault_pending <= 1'b0;
      fault_pc      <= 32'h0;
      fault_addr    <= 32'h0;
      fault_store   <= 1'b0;
    end else begin
      // bus error: the access completed in MEM this cycle; trap on the next
      fault_pending <= mem_fault && !fault_pending;
      if (mem_fault && !fault_pending) begin
        fault_pc    <= mem_pc;
        fault_addr  <= mem_fault_addr;
        fault_store <= mem_fault_store;
      end

      if (trap_taken) begin
        mepc_r       <= t_pc;
        mcause_int   <= t_intr;
        mcause_code  <= t_cause;
        mtval_r      <= t_tval;
        mstatus_mpie <= mstatus_mie;
        mstatus_mie  <= 1'b0;
      end else if (mret_now) begin
        mstatus_mie  <= mstatus_mpie;
        mstatus_mpie <= 1'b1;
      end else if (wr_any) begin
        case (ca)
          12'h300: begin
            mstatus_mie  <= wdata[3];
            mstatus_mpie <= wdata[7];
          end
          12'h304: begin
            mie_msie <= wdata[3];
            mie_mtie <= wdata[7];
            mie_meie <= wdata[11];
          end
          12'h305: mtvec_r <= {wdata[31:2], 1'b0, wdata[0]};
          12'h320: mcountinhibit <= {wdata[11:2], 1'b0, wdata[0]};
          12'h340: mscratch <= wdata;
          12'h341: mepc_r <= {wdata[31:1], 1'b0};
          12'h342: begin
            mcause_int  <= wdata[31];
            mcause_code <= wdata[3:0];
          end
          12'h343: mtval_r <= wdata;
          default: ;
        endcase
      end
    end
  end

  // Counters: a CSR write takes effect instead of that cycle's increment
  // (so "csrw minstret, x; csrr rd, minstret" reads x, as the spec requires)
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mcycle   <= 64'h0;
      minstret <= 64'h0;
    end else begin
      if (wr_mcycle_lo) mcycle[31:0] <= wdata;
      else if (wr_mcycle_hi) mcycle[63:32] <= wdata;
      else if (!inhibit_now[0] && !stop) mcycle <= mcycle + 64'd1;

      if (wr_minstret_lo) minstret[31:0] <= wdata;
      else if (wr_minstret_hi) minstret[63:32] <= wdata;
      else if (!inhibit_now[2] && retire && !stop) minstret <= minstret + 64'd1;
    end
  end

  // Hardware performance counters (constant 0, and optimised away, when EN_PERF = 0)
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (i = 3; i <= 11; i = i + 1) hpm[i] <= 64'h0;
    end else if (EN_PERF) begin
      for (i = 3; i <= 11; i = i + 1) begin
        if (wr_any && ca == (12'hB00 | i)) hpm[i][31:0] <= wdata;
        else if (wr_any && ca == (12'hB80 | i)) hpm[i][63:32] <= wdata;
        else if (!inhibit_now[i] && perf_cause[i] && !stop) hpm[i] <= hpm[i] + 64'd1;
      end
    end
  end

endmodule


/*
 * CSR address map: which addresses exist and which are read-only. Decode
 * uses it for the illegal-instruction check, so the check and the CSR file
 * above always agree.
 */
module csr_map (
    input  wire [11:0] addr,
    output reg         exists,
    output wire        read_only
);
  assign read_only = (addr[11:10] == 2'b11);  // the spec's encoding: 0xC00-0xFFF are read-only
  // casez priority is intended: 0x320 (mcountinhibit) is listed before the
  // mhpmevent range, whose arm would give 0 for it anyway
  // verilator lint_off CASEOVERLAP
  always @(*) begin
    casez (addr)
      12'h300, 12'h301, 12'h304, 12'h305, 12'h310, 12'h320,
      12'h340, 12'h341, 12'h342, 12'h343, 12'h344,
      12'hC00, 12'hC01, 12'hC02, 12'hC80, 12'hC81, 12'hC82,
      12'hF11, 12'hF12, 12'hF13, 12'hF14, 12'hF15: exists = 1'b1;
      12'b0011_001?_????: exists = (addr[4:0] >= 5'd3);  // mhpmevent3..31 (0x323-0x33F)
      12'b1011_000?_????: exists = (addr[4:0] != 5'd1);  // mcycle, minstret, mhpmcounter3..31
      12'b1011_100?_????: exists = (addr[4:0] != 5'd1);  // ... their high halves
      default: exists = 1'b0;
    endcase
  end
  // verilator lint_on CASEOVERLAP
endmodule
