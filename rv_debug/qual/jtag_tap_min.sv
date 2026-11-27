// jtag_tap_min.sv -- tool qualification only (Project 8 Phase 0): a minimal IEEE 1149.1 TAP with IDCODE
// and BYPASS, so OpenOCD can read the ID code through remote_bitbang into Verilator.
`default_nettype none
module jtag_tap_min #(parameter logic [31:0] IDCODE = 32'h2000_0913) (
  input  wire logic tck, tms, tdi, trst_n,
  output logic      tdo
);
  typedef enum logic [3:0] {RESET, IDLE, SEL_DR, CAP_DR, SH_DR, EX1_DR, PAU_DR, EX2_DR, UPD_DR,
                            SEL_IR, CAP_IR, SH_IR, EX1_IR, PAU_IR, EX2_IR, UPD_IR} st_t;
  st_t st;
  always_ff @(posedge tck or negedge trst_n)
    if (!trst_n) st <= RESET;
    else unique case (st)
      RESET:  st <= tms ? RESET  : IDLE;
      IDLE:   st <= tms ? SEL_DR : IDLE;
      SEL_DR: st <= tms ? SEL_IR : CAP_DR;
      CAP_DR: st <= tms ? EX1_DR : SH_DR;
      SH_DR:  st <= tms ? EX1_DR : SH_DR;
      EX1_DR: st <= tms ? UPD_DR : PAU_DR;
      PAU_DR: st <= tms ? EX2_DR : PAU_DR;
      EX2_DR: st <= tms ? UPD_DR : SH_DR;
      UPD_DR: st <= tms ? SEL_DR : IDLE;
      SEL_IR: st <= tms ? RESET  : CAP_IR;
      CAP_IR: st <= tms ? EX1_IR : SH_IR;
      SH_IR:  st <= tms ? EX1_IR : SH_IR;
      EX1_IR: st <= tms ? UPD_IR : PAU_IR;
      PAU_IR: st <= tms ? EX2_IR : PAU_IR;
      EX2_IR: st <= tms ? UPD_IR : SH_IR;
      UPD_IR: st <= tms ? SEL_DR : IDLE;
    endcase
  logic [4:0] ir, ir_sh;
  logic [31:0] dr;
  always_ff @(posedge tck or negedge trst_n)
    if (!trst_n) begin ir <= 5'h01; ir_sh <= '0; dr <= '0; end
    else begin
      if (st == RESET) ir <= 5'h01;                       // IDCODE after reset
      if (st == CAP_IR) ir_sh <= 5'b00001;                // 1149.1: capture ...01
      if (st == SH_IR)  ir_sh <= {tdi, ir_sh[4:1]};
      if (st == UPD_IR) ir <= ir_sh;
      if (st == CAP_DR) dr <= (ir == 5'h01) ? IDCODE : 32'h0;
      if (st == SH_DR)  dr <= (ir == 5'h01) ? {tdi, dr[31:1]} : {31'h0, tdi};   // BYPASS: one bit
    end
  always_ff @(negedge tck) tdo <= (st == SH_IR) ? ir_sh[0] : dr[0];
endmodule
`default_nettype wire
