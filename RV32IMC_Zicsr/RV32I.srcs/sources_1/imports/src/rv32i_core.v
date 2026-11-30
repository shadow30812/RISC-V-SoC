`timescale 1ns / 1ps

/*
 * RV32I Core: 5-stage pipeline, hazard unit, L1 I/D caches and main memory,
 * with the MEM-stage MMIO handshake brought out as ports. Every peripheral
 * lives outside: the legacy SPI system (system.v) and the SoC's MMIO-to-AXI4-Lite
 * bridge both attach here.
 *
 * MMIO port contract (unchanged from v1.0; see memory.v):
 *   mmio_req    combinational level, high for every cycle a load/store with
 *               address bit 31 set sits in MEM (it stays high for the whole stall,
 *               and across back-to-back MMIO instructions)
 *   mmio_wr_en  store (1) or load (0); valid while mmio_req is high
 *   mmio_addr   byte address (ex_mem_alu_result)
 *   mmio_wdata  store data
 *   mmio_rdata  load data, muxed combinationally into the MEM/WB register: it must
 *               be valid in the cycle mmio_ready is high
 *   mmio_ready  completes the access; while it is low the pipeline stalls
 *
 * MMIO is word-only (no byte strobes): byte and halfword accesses to it are
 * reported by a simulation assertion in memory.v.
 *
 * Halt (execution environment, see decode.v): ECALL, EBREAK, an illegal
 * encoding or a jump to a misaligned target stops the hart. `halted` rises
 * once that instruction reaches WB (every older instruction has completed)
 * and stays high until reset; halt_cause / halt_pc / halt_inst describe it.
 */

module rv32i_core #(
    parameter INIT_HEX       = "imem.hex",  // program image (relative to the run directory)
    parameter DINIT_HEX      = "none",      // data RAM image, or "none"
    parameter RAM_ADDR_WIDTH = 12           // word address bits of each RAM (12 = 16 KB, 4 RAMB36)
) (
    // Control Signals
    input wire clk,
    input wire rst_n,

    // MMIO Port (addresses >= 0x8000_0000)
    output wire        mmio_req,
    output wire        mmio_wr_en,
    output wire [31:0] mmio_addr,
    output wire [31:0] mmio_wdata,
    input  wire [31:0] mmio_rdata,
    input  wire        mmio_ready,

    // Halt status
    output reg         halted,
    output wire [ 3:0] halt_cause,
    output wire [31:0] halt_pc,
    output wire [31:0] halt_inst
);
  // Main Memory and Cache Interconnect Wires
  wire [31:0] imem_addr, imem_data;
  wire icache_hit, stall_icache;
  wire icache_mem_req, icache_mem_ready;
  wire [RAM_ADDR_WIDTH-1:0] icache_mem_addr;
  wire [31:0] icache_mem_rdata;

  wire dcache_mem_req, dcache_mem_wr_en, dcache_mem_ready;
  wire [RAM_ADDR_WIDTH-1:0] dcache_mem_addr;
  wire [31:0] dcache_mem_wdata, dcache_mem_rdata;
  wire [3:0] dcache_mem_be;

  // Pipeline Interconnect Wires
  // IF/ID Pipeline Wires (Fetch -> Decode)
  wire [31:0] if_id_pc, if_id_inst, if_id_pred_target;
  wire if_id_pred_taken;

  // Halt: decode stops issuing; the flag travels ID/EX -> EX/MEM -> MEM/WB
  wire halt_req, id_ex_halt, ex_mem_halt, mem_wb_halt;

  // Branch Resolution (Decode -> Fetch)
  wire [31:0] actual_target, actual_pc;
  wire actual_branch_valid, actual_branch_taken, actual_mispredict;
  wire id_is_ctrl, id_hazard_stall;

  // Decode -> RegFile (Combinational)
  wire [31:0] rs1_data, rs2_data;
  wire [4:0] rs1_addr, rs2_addr;

  // ID/EX Pipeline Wires (Decode -> Execute)
  wire [31:0] id_ex_pc, id_ex_rs1_data, id_ex_rs2_data, id_ex_imm;
  wire [4:0] id_ex_rd_addr, id_ex_rs1_addr, id_ex_rs2_addr;
  wire [3:0] id_alu_op;
  wire [1:0] id_wb_sel;
  wire [2:0] id_mem_funct3;
  wire id_alu_src, id_alu_pc, id_mem_read, id_mem_write, id_reg_write;

  // EX/MEM Pipeline Wires (Execute -> Memory)
  wire [31:0] ex_mem_pc, ex_mem_alu_result, ex_mem_rs2_data;
  wire [4:0] ex_mem_rd_addr;
  wire [1:0] ex_wb_sel;
  wire [2:0] ex_mem_funct3;
  wire ex_mem_read, ex_mem_write, ex_reg_write;

  // MEM/WB Pipeline Wires (Memory -> Writeback)
  wire [31:0] mem_wb_pc, mem_wb_alu_result, mem_wb_read_data;
  wire [ 4:0] mem_wb_rd_addr;
  wire [ 1:0] mem_wb_sel;
  wire        mem_reg_write;

  // Writeback Wires (Writeback -> RegFile & Forwarding)
  wire [31:0] wb_fwd_data;
  wire [ 4:0] wb_rd_addr;
  wire        wb_reg_write;

  // Hazard Unit Controls & Forwarding Interconnects
  wire [31:0] rs1_data_fwd, rs2_data_fwd;
  wire [1:0] fwd_a, fwd_b;
  wire stall_if, stall_id, stall_ex, stall_mem, flush_ex;

  // Cache Interface
  wire [31:0] cache_addr, cache_wdata, cache_rdata;
  wire [3:0] cache_be;
  wire cache_req, cache_wr_en, cache_hit;

  assign stall_icache = !icache_hit;

  // Halted once the halting instruction reaches WB; sticky until reset
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) halted <= 1'b0;
    else if (mem_wb_halt) halted <= 1'b1;
  end

  (* DONT_TOUCH = "yes" *)
  // Physical Main Memory (Dual-Port BRAM)
  ram #(
      .ADDR_WIDTH(RAM_ADDR_WIDTH),
      .DATA_WIDTH(32),
      .INIT_HEX  (INIT_HEX),
      .DINIT_HEX (DINIT_HEX)
  ) u_ram (
      .clk   (clk),
      .ena   (icache_mem_req),
      .addra (icache_mem_addr),
      .douta (icache_mem_rdata),
      .readya(icache_mem_ready),
      .enb   (dcache_mem_req),
      .web   (dcache_mem_wr_en),
      .beb   (dcache_mem_be),
      .addrb (dcache_mem_addr),
      .dinb  (dcache_mem_wdata),
      .doutb (dcache_mem_rdata),
      .readyb(dcache_mem_ready)
  );

  // Pipeline Stage Instantiations
  (* DONT_TOUCH = "yes" *)
  // 1. Fetch Stage
  fetch u_fetch (
      .clk                (clk),
      .rst_n              (rst_n),
      .stall              (stall_if || halt_req),  // frozen once the hart halts
      .flush              (actual_mispredict),
      .actual_branch_valid(actual_branch_valid),
      .actual_branch_taken(actual_branch_taken),
      .actual_target      (actual_target),
      .actual_pc          (actual_pc),
      .actual_mispredict  (actual_mispredict),
      .imem_addr          (imem_addr),
      .imem_data          (imem_data),
      .if_id_pc           (if_id_pc),
      .if_id_inst         (if_id_inst),
      .if_id_pred_taken   (if_id_pred_taken),
      .if_id_pred_target  (if_id_pred_target)
  );

  // 2. Decode Stage
  decode u_decode (
      .clk                (clk),
      .rst_n              (rst_n),
      .stall              (stall_id),
      .flush              (flush_ex),
      .hold               (id_hazard_stall),
      .if_id_pc           (if_id_pc),
      .if_id_inst         (if_id_inst),
      .if_id_pred_taken   (if_id_pred_taken),
      .if_id_pred_target  (if_id_pred_target),
      .rs1_data_fwd       (rs1_data_fwd),
      .rs2_data_fwd       (rs2_data_fwd),
      .rs1_addr           (rs1_addr),
      .rs2_addr           (rs2_addr),
      .id_is_ctrl         (id_is_ctrl),
      .actual_branch_valid(actual_branch_valid),
      .actual_branch_taken(actual_branch_taken),
      .actual_target      (actual_target),
      .actual_pc          (actual_pc),
      .actual_mispredict  (actual_mispredict),
      .halt_req           (halt_req),
      .halt_cause         (halt_cause),
      .halt_pc            (halt_pc),
      .halt_inst          (halt_inst),
      .id_ex_pc           (id_ex_pc),
      .id_ex_rs1_data     (id_ex_rs1_data),
      .id_ex_rs2_data     (id_ex_rs2_data),
      .id_ex_imm          (id_ex_imm),
      .id_ex_rd_addr      (id_ex_rd_addr),
      .id_ex_rs1_addr     (id_ex_rs1_addr),
      .id_ex_rs2_addr     (id_ex_rs2_addr),
      .id_alu_op          (id_alu_op),
      .id_alu_src         (id_alu_src),
      .id_alu_pc          (id_alu_pc),
      .id_mem_read        (id_mem_read),
      .id_mem_write       (id_mem_write),
      .id_mem_funct3      (id_mem_funct3),
      .id_reg_write       (id_reg_write),
      .id_wb_sel          (id_wb_sel),
      .id_ex_halt         (id_ex_halt)
  );

  // 3. Register File
  regfile u_regfile (
      .clk      (clk),
      .rst_n    (rst_n),
      .rs1_addr (rs1_addr),
      .rs1_data (rs1_data),
      .rs2_addr (rs2_addr),
      .rs2_data (rs2_data),
      .reg_write(wb_reg_write),
      .rd_addr  (wb_rd_addr),
      .rd_data  (wb_fwd_data)
  );

  // 4. Execute Stage
  execute u_execute (
      .clk              (clk),
      .rst_n            (rst_n),
      .stall            (stall_ex),
      .flush            (1'b0),
      .id_ex_pc         (id_ex_pc),
      .id_ex_rs1_data   (id_ex_rs1_data),
      .id_ex_rs2_data   (id_ex_rs2_data),
      .id_ex_imm        (id_ex_imm),
      .id_ex_rd_addr    (id_ex_rd_addr),
      .id_alu_op        (id_alu_op),
      .id_alu_src       (id_alu_src),
      .id_alu_pc        (id_alu_pc),
      .id_mem_read      (id_mem_read),
      .id_mem_write     (id_mem_write),
      .id_mem_funct3    (id_mem_funct3),
      .id_reg_write     (id_reg_write),
      .id_wb_sel        (id_wb_sel),
      .id_ex_halt       (id_ex_halt),
      .mem_fwd_data     (ex_mem_alu_result),  // Forwarded from EX/MEM boundary
      .wb_fwd_data      (wb_fwd_data),        // Forwarded from Writeback
      .fwd_a            (fwd_a),
      .fwd_b            (fwd_b),
      .ex_mem_pc        (ex_mem_pc),
      .ex_mem_alu_result(ex_mem_alu_result),
      .ex_mem_rs2_data  (ex_mem_rs2_data),
      .ex_mem_rd_addr   (ex_mem_rd_addr),
      .ex_mem_read      (ex_mem_read),
      .ex_mem_write     (ex_mem_write),
      .ex_mem_funct3    (ex_mem_funct3),
      .ex_reg_write     (ex_reg_write),
      .ex_wb_sel        (ex_wb_sel),
      .ex_mem_halt      (ex_mem_halt)
  );

  // 5. Memory Stage
  memory u_memory (
      .clk              (clk),
      .rst_n            (rst_n),
      .ex_mem_pc        (ex_mem_pc),
      .ex_mem_alu_result(ex_mem_alu_result),
      .ex_mem_rs2_data  (ex_mem_rs2_data),
      .ex_mem_rd_addr   (ex_mem_rd_addr),
      .ex_mem_read      (ex_mem_read),
      .ex_mem_write     (ex_mem_write),
      .ex_mem_funct3    (ex_mem_funct3),
      .ex_reg_write     (ex_reg_write),
      .ex_wb_sel        (ex_wb_sel),
      .ex_mem_halt      (ex_mem_halt),
      .cache_req        (cache_req),
      .cache_wr_en      (cache_wr_en),
      .cache_addr       (cache_addr),
      .cache_wdata      (cache_wdata),
      .cache_be         (cache_be),
      .cache_rdata      (cache_rdata),
      .cache_hit        (cache_hit),
      .mmio_req         (mmio_req),
      .mmio_wr_en       (mmio_wr_en),
      .mmio_addr        (mmio_addr),
      .mmio_wdata       (mmio_wdata),
      .mmio_rdata       (mmio_rdata),
      .mmio_ready       (mmio_ready),
      .stall_mem        (stall_mem),
      .mem_wb_pc        (mem_wb_pc),
      .mem_wb_alu_result(mem_wb_alu_result),
      .mem_wb_read_data (mem_wb_read_data),
      .mem_wb_rd_addr   (mem_wb_rd_addr),
      .mem_reg_write    (mem_reg_write),
      .mem_wb_sel       (mem_wb_sel),
      .mem_wb_halt      (mem_wb_halt)
  );

  // 6. Writeback Stage
  writeback u_writeback (
      .mem_wb_pc        (mem_wb_pc),
      .mem_wb_alu_result(mem_wb_alu_result),
      .mem_wb_read_data (mem_wb_read_data),
      .mem_wb_rd_addr   (mem_wb_rd_addr),
      .mem_reg_write    (mem_reg_write),
      .mem_wb_sel       (mem_wb_sel),
      .wb_fwd_data      (wb_fwd_data),
      .wb_rd_addr       (wb_rd_addr),
      .wb_reg_write     (wb_reg_write)
  );

  // 7. Hazard Unit
  hazard u_hazard (
      // Hazard itself
      .stall_mem(stall_mem),
      .stall_icache(stall_icache),

      // ID Stage Inputs
      .id_ex_rs1_addr (rs1_addr),
      .id_ex_rs2_addr (rs2_addr),
      .id_is_branch   (id_is_ctrl),
      .id_rs1_data_reg(rs1_data),
      .id_rs2_data_reg(rs2_data),

      // EX Stage Inputs
      .ex_mem_rs1_addr(id_ex_rs1_addr),
      .ex_mem_rs2_addr(id_ex_rs2_addr),
      .ex_mem_rd_addr (id_ex_rd_addr),
      .ex_mem_read    (id_mem_read),
      .ex_reg_write   (id_reg_write),
      .ex_alu_result  (ex_mem_alu_result),

      // MEM Stage Inputs
      .mem_wb_rd_addr(ex_mem_rd_addr),
      .mem_reg_write (ex_reg_write),
      .mem_mem_read  (ex_mem_read),
      .mem_fwd_data  (ex_mem_alu_result),

      // WB Stage Inputs
      .wb_rd_addr  (mem_wb_rd_addr),
      .wb_reg_write(mem_reg_write),
      .wb_fwd_data (wb_fwd_data),

      // Outputs
      .fwd_a       (fwd_a),
      .fwd_b       (fwd_b),
      .rs1_data_fwd(rs1_data_fwd),
      .rs2_data_fwd(rs2_data_fwd),
      .stall_if    (stall_if),
      .stall_id    (stall_id),
      .stall_ex    (stall_ex),
      .flush_ex    (flush_ex),
      .id_hazard_stall(id_hazard_stall)
  );

  // 8a. L1 I-Cache
  icache #(
      .MEM_ADDR_WIDTH(RAM_ADDR_WIDTH)
  ) u_icache (
      .clk      (clk),
      .rst_n    (rst_n),
      .req      (1'b1),
      .addr     (imem_addr),
      .rdata    (imem_data),
      .hit      (icache_hit),
      .mem_req  (icache_mem_req),
      .mem_addr (icache_mem_addr),
      .mem_rdata(icache_mem_rdata),
      .mem_ready(icache_mem_ready)
  );

  // 8b. L1 Data Cache
  dcache #(
      .MEM_ADDR_WIDTH(RAM_ADDR_WIDTH)
  ) u_dcache (
      .clk      (clk),
      .rst_n    (rst_n),
      .req      (cache_req),
      .wr_en    (cache_wr_en),
      .addr     (cache_addr),
      .wdata    (cache_wdata),
      .be       (cache_be),
      .rdata    (cache_rdata),
      .hit      (cache_hit),
      .mem_req  (dcache_mem_req),
      .mem_wr_en(dcache_mem_wr_en),
      .mem_addr (dcache_mem_addr),
      .mem_wdata(dcache_mem_wdata),
      .mem_be   (dcache_mem_be),
      .mem_rdata(dcache_mem_rdata),
      .mem_ready(dcache_mem_ready)
  );


endmodule
