`timescale 1ns / 1ps

/*
 * Fetch Stage with Dynamic Branch Prediction
 *
 * v2.0: `redirect` (trap entry or MRET, from the commit point in csr.v) has
 * priority over everything, including a stall: the PC jumps to redirect_pc
 * and IF/ID becomes a bubble. if_id_valid marks a real fetched instruction
 * (a reset or flush bubble is not one), and if_id_reason says why IF/ID is
 * empty, for the performance counters.
 *
 * C extension (EN_C = 1): instructions are 16-bit aligned and a 32-bit one
 * may straddle two words. A one-halfword carry buffer (cb_*), tagged with its
 * address, holds the upper half of the last word fetched:
 *   PC[1] = 0, low half compressed:   deliver it; its upper half -> buffer
 *   PC[1] = 0, 32-bit:                deliver the word
 *   PC[1] = 1, buffer hit, compressed: deliver the buffer (no I-cache access)
 *   PC[1] = 1, buffer hit, 32-bit:    fetch PC + 2, deliver {its low half, buffer},
 *                                     its upper half -> buffer
 *   PC[1] = 1, no buffer, compressed: fetch the word, deliver its upper half
 *   PC[1] = 1, no buffer, 32-bit:     fetch the word, its upper half -> buffer,
 *                                     no instruction this cycle (if_ready = 0);
 *                                     the next cycle is the buffer-hit case
 * so only a jump to a straddling 32-bit instruction costs a cycle. Compressed
 * instructions are expanded (rvc_expand.v) before the IF/ID register; an
 * illegal one becomes 0x00000000 with its encoding in if_id_cinst (mtval).
 * The branch predictor is indexed by PC[BT_ADDR_WIDTH:1], so two compressed
 * branches in one word do not share an entry.
 * if_ready (instruction available this cycle) replaces the I-cache hit as the
 * core's fetch stall; with EN_C = 0 it is exactly the hit.
 */

module fetch #(
    parameter PC_WIDTH      = 32,  // Program Counter bit-length
    parameter BT_ADDR_WIDTH = 8,   // 256 entry BHT/BTB
    parameter EN_C          = 0
) (
    // Control Signals
    input wire clk,
    input wire rst_n,

    // Pipeline Control (from Hazard Unit)
    input wire stall,  // Triggered for Data and Control Hazards
    input wire flush,  // Triggered on branch misprediction
    input wire redirect,                   // trap / MRET (highest priority)
    input wire [PC_WIDTH-1:0] redirect_pc,

    // Branch Resolution (from Decode Stage)
    input wire actual_branch_valid,
    input wire actual_branch_taken,
    input wire [PC_WIDTH-1:0] actual_target,
    input wire [PC_WIDTH-1:0] actual_pc,
    input wire actual_mispredict,
    input wire actual_len2,  // the resolved branch is a compressed instruction

    // Instruction Memory Interface
    output wire [PC_WIDTH-1:0] imem_addr,
    input wire [31:0] imem_data,  // RISC-V ISA specifies 32-bit instructions
    input wire imem_hit,

    // IF/ID Pipeline Registers
    output reg [PC_WIDTH-1:0] if_id_pc,
    output reg [31:0] if_id_inst,
    output reg if_id_pred_taken,
    output reg [PC_WIDTH-1:0] if_id_pred_target,  // BTB target used when predicted taken
    output reg if_id_valid,
    output reg [2:0] if_id_reason,               // bubble reason when !if_id_valid
    output reg if_id_len2,                       // compressed (EN_C)
    output reg [15:0] if_id_cinst,               // its 16-bit encoding
    output wire if_ready                         // an instruction is available (else: fetch stall)
);

  // Architectural constants
  localparam RV32I_NOA = 32'h0000_0000;  // No Action for resets
  localparam RV32I_NOP = 32'h00000013;  // Canonical NOP: addi x0, x0, 0
  localparam IDX_LSB   = EN_C ? 1 : 2;                       // halfword / word predictor index
  localparam TAG_WIDTH = PC_WIDTH - BT_ADDR_WIDTH - IDX_LSB;  // PC = [tag:index:alignment]

  // PC states
  reg  [PC_WIDTH-1:0] pc_reg;
  wire [PC_WIDTH-1:0] next_pc;

  // Table arrays
  localparam BT_DEPTH = 1 << BT_ADDR_WIDTH;
  reg [          0:0] val_table[0:BT_DEPTH-1];  // Valid bits

  // Synthesize to LUTs instead of discrete FFs
  (* ram_style = "distributed" *)reg [          1:0] bht_table[0:BT_DEPTH-1];  // 2-bit saturating counters
  (* ram_style = "distributed" *)reg [ PC_WIDTH-1:0] btb_table[0:BT_DEPTH-1];  // Cached target addresses
  (* ram_style = "distributed" *)reg [TAG_WIDTH-1:0] tag_table[0:BT_DEPTH-1];  // Aliasing protection tags

  // 2-bit BHT states
  localparam SNT = 2'b00;
  localparam WNT = 2'b01;
  localparam WT  = 2'b10;
  localparam ST  = 2'b11;

  // Branch Prediction Logic
  wire [BT_ADDR_WIDTH-1:0] fetch_idx = pc_reg[BT_ADDR_WIDTH+IDX_LSB-1:IDX_LSB];
  wire [    TAG_WIDTH-1:0] fetch_tag = pc_reg[PC_WIDTH-1:BT_ADDR_WIDTH+IDX_LSB];

  wire [              0:0] current_val = val_table[fetch_idx];
  wire [              1:0] current_bht = bht_table[fetch_idx];
  wire [     PC_WIDTH-1:0] current_btb = btb_table[fetch_idx];
  wire [    TAG_WIDTH-1:0] current_tag = tag_table[fetch_idx];

  wire                     tag_match = (current_tag == fetch_tag);
  wire                     pred_taken = current_val && tag_match && current_bht[1];
  wire [     PC_WIDTH-1:0] pred_target = current_btb;

  // Instruction alignment (EN_C): carry buffer, instruction select, expansion
  reg  [         15:0] cb_data;  // halfword at address {cb_addr, 1'b0}
  reg  [PC_WIDTH-1:1]  cb_addr;
  reg                  cb_valid;
  wire                 upper   = EN_C && pc_reg[1];
  wire                 cb_hit  = EN_C && cb_valid && (cb_addr == pc_reg[PC_WIDTH-1:1]);
  wire [         15:0] half0   = !upper ? imem_data[15:0] : cb_hit ? cb_data : imem_data[31:16];
  wire                 is32    = !EN_C || (half0[1:0] == 2'b11);
  wire                 cb_only = upper && cb_hit && !is32;   // compressed, from the buffer
  wire                 fill    = upper && !cb_hit && is32;   // first half of a straddling instruction
  wire [         31:0] inst32  = (upper && cb_hit) ? {imem_data[15:0], cb_data} : imem_data;
  wire [         31:0] c_inst;  // an illegal encoding expands to 0x00000000 (illegal in ID)
  generate
    if (EN_C) begin : g_rvc
      rvc_expand u_rvc (.c(half0), .inst(c_inst), .illegal());
    end else begin : g_no_rvc
      assign c_inst = 32'h0;
    end
  endgenerate
  wire [         31:0] fetch_inst = is32 ? inst32 : c_inst;
  wire [PC_WIDTH-1:0]  seq_pc     = pc_reg + (is32 ? 32'd4 : 32'd2);
  assign if_ready = (cb_only || imem_hit) && !fill;

  // Priority Decoder for next PC and Instruction Fetching
  // (with the buffer holding the first half, the I-cache reads the word at PC + 2)
  assign imem_addr = (upper && cb_hit) ? pc_reg + 32'd2 : pc_reg;
  assign next_pc   = redirect ? redirect_pc :
                     actual_mispredict ? (actual_branch_taken ? actual_target :
                                          actual_pc + (actual_len2 ? 32'd2 : 32'd4)) :
                     stall ? pc_reg :
                     pred_taken ? pred_target :
                     seq_pc;

  // Carry buffer: the upper half of the word just read, when the next
  // instruction may start there (address-tagged: instruction memory is fixed)
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cb_valid <= 1'b0;
      cb_data  <= 16'h0;
      cb_addr  <= {(PC_WIDTH - 1) {1'b0}};
    end else if (EN_C && imem_hit && !cb_only && (fill || !is32 || (upper && cb_hit))) begin
      cb_valid <= 1'b1;
      cb_data  <= imem_data[31:16];
      cb_addr  <= {imem_addr[PC_WIDTH-1:2], 1'b1};
    end
  end

  // Sequential Logic : PC Update and IF/ID Register
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pc_reg           <= RV32I_NOA;
      if_id_pc         <= RV32I_NOA;
      if_id_inst       <= RV32I_NOP;
      if_id_pred_taken <= 1'b0;
      if_id_pred_target <= RV32I_NOA;
      if_id_valid      <= 1'b0;
      if_id_reason     <= 3'd7;  // reset fill
      if_id_len2       <= 1'b0;
      if_id_cinst      <= 16'h0;

    end else begin
      pc_reg <= next_pc;
      // Pipeline Register Update (if not flushed)
      if (redirect || flush) begin
        if_id_inst       <= RV32I_NOP;
        if_id_pred_taken <= 1'b0;
        if_id_valid      <= 1'b0;
        if_id_reason     <= redirect ? 3'd5 : 3'd3;  // trap / mispredict
        if_id_len2       <= 1'b0;

      end else if (!stall) begin
        // Hold state if stalling
        if_id_pc         <= pc_reg;
        if_id_inst       <= fetch_inst;
        if_id_pred_taken <= pred_taken;
        if_id_pred_target <= pred_target;
        if_id_valid      <= 1'b1;
        if_id_len2       <= !is32;
        if_id_cinst      <= EN_C ? half0 : 16'h0;
      end
    end
  end

  // Synthesis maps into BRAM power-on initialization (INIT_xx parameters)
  integer i;
  initial begin
    for (i = 0; i < BT_DEPTH; i = i + 1) begin
      bht_table[i] = WNT;
      btb_table[i] = RV32I_NOA;
      tag_table[i] = {TAG_WIDTH{1'b0}};
    end
  end

  // Sequential Logic : BHT/BTB/Tag Update (from Decode)
  wire [BT_ADDR_WIDTH-1:0] update_idx = actual_pc[BT_ADDR_WIDTH+IDX_LSB-1:IDX_LSB];
  wire [    TAG_WIDTH-1:0] update_tag = actual_pc[PC_WIDTH-1:BT_ADDR_WIDTH+IDX_LSB];

  // Purely Synchronous RAM Writes
  always @(posedge clk) begin
    if (actual_branch_valid) begin
      btb_table[update_idx] <= actual_target;
      tag_table[update_idx] <= update_tag;

      if (tag_table[update_idx] != update_tag) begin
        bht_table[update_idx] <= actual_branch_taken ? WT : WNT;
      end else begin
        case (bht_table[update_idx])
          SNT:     bht_table[update_idx] <= actual_branch_taken ? WNT : SNT;
          WNT:     bht_table[update_idx] <= actual_branch_taken ? WT : SNT;
          WT:      bht_table[update_idx] <= actual_branch_taken ? ST : WNT;
          ST:      bht_table[update_idx] <= actual_branch_taken ? ST : WT;
          default: bht_table[update_idx] <= WT;
        endcase
      end
    end
  end
  // Valid Table Management (With async reset)
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (i = 0; i < BT_DEPTH; i = i + 1) begin
        val_table[i] <= 1'b0;
      end
    end else if (actual_branch_valid) begin
      val_table[update_idx] <= 1'b1;
    end
  end

endmodule
