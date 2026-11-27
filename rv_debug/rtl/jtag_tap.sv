// jtag_tap.sv -- IEEE 1149.1 TAP controller and instruction register (rv_debug v1.0, docs/spec.md 4.1).
//
//   * 16-state controller on the rising TCK edge; asynchronous reset to Test-Logic-Reset by tck_rst_n
//     (power-on, from ext_rst_n) or by the optional trst_n pin.
//   * 5-bit IR. Capture-IR loads 5'b00001; Test-Logic-Reset selects IDCODE (0x01).
//   * Actions happen on the rising edge that leaves a state: the data registers (dtm.sv) look at
//     `state` and act on that edge. TDO changes on the falling edge: the IR's or the selected data
//     register's bit 0 while shifting, 0 otherwise.
`default_nettype none

module jtag_tap (
  input  wire logic       tck,
  input  wire logic       tck_rst_n,   // power-on reset of the TCK domain (rst_sync of ext_rst_n)
  input  wire logic       trst_n,      // JTAG TRST* pin (1 when unused)
  input  wire logic       tms,
  input  wire logic       tdi,
  output logic            tdo,
  output logic [3:0]      state,       // jtag_tap_pkg-free encoding below (ST_*)
  output logic [4:0]      ir,
  input  wire logic       dr_tdo       // bit 0 of the selected data register
);
  localparam logic [3:0] ST_RESET = 4'd0, ST_IDLE = 4'd1, ST_SEL_DR = 4'd2, ST_CAP_DR = 4'd3,
                         ST_SH_DR = 4'd4, ST_EX1_DR = 4'd5, ST_PAU_DR = 4'd6, ST_EX2_DR = 4'd7,
                         ST_UPD_DR = 4'd8, ST_SEL_IR = 4'd9, ST_CAP_IR = 4'd10, ST_SH_IR = 4'd11,
                         ST_EX1_IR = 4'd12, ST_PAU_IR = 4'd13, ST_EX2_IR = 4'd14, ST_UPD_IR = 4'd15;

  wire logic arst_n = tck_rst_n & trst_n;

  always_ff @(posedge tck or negedge arst_n)
    if (!arst_n) state <= ST_RESET;
    else unique case (state)
      ST_RESET:  state <= tms ? ST_RESET  : ST_IDLE;
      ST_IDLE:   state <= tms ? ST_SEL_DR : ST_IDLE;
      ST_SEL_DR: state <= tms ? ST_SEL_IR : ST_CAP_DR;
      ST_CAP_DR: state <= tms ? ST_EX1_DR : ST_SH_DR;
      ST_SH_DR:  state <= tms ? ST_EX1_DR : ST_SH_DR;
      ST_EX1_DR: state <= tms ? ST_UPD_DR : ST_PAU_DR;
      ST_PAU_DR: state <= tms ? ST_EX2_DR : ST_PAU_DR;
      ST_EX2_DR: state <= tms ? ST_UPD_DR : ST_SH_DR;
      ST_UPD_DR: state <= tms ? ST_SEL_DR : ST_IDLE;
      ST_SEL_IR: state <= tms ? ST_RESET  : ST_CAP_IR;
      ST_CAP_IR: state <= tms ? ST_EX1_IR : ST_SH_IR;
      ST_SH_IR:  state <= tms ? ST_EX1_IR : ST_SH_IR;
      ST_EX1_IR: state <= tms ? ST_UPD_IR : ST_PAU_IR;
      ST_PAU_IR: state <= tms ? ST_EX2_IR : ST_PAU_IR;
      ST_EX2_IR: state <= tms ? ST_UPD_IR : ST_SH_IR;
      ST_UPD_IR: state <= tms ? ST_SEL_DR : ST_IDLE;
      default:   state <= ST_RESET;
    endcase

  logic [4:0] ir_sh;
  always_ff @(posedge tck or negedge arst_n)
    if (!arst_n) begin
      ir    <= 5'h01;
      ir_sh <= 5'h00;
    end else begin
      if (state == ST_RESET)  ir    <= 5'h01;            // IDCODE after Test-Logic-Reset
      if (state == ST_CAP_IR) ir_sh <= 5'b00001;         // 1149.1: the two LSBs capture 01
      if (state == ST_SH_IR)  ir_sh <= {tdi, ir_sh[4:1]};
      if (state == ST_UPD_IR) ir    <= ir_sh;
    end

  always_ff @(negedge tck or negedge arst_n)
    if (!arst_n) tdo <= 1'b0;
    else tdo <= (state == ST_SH_IR) ? ir_sh[0] : (state == ST_SH_DR) ? dr_tdo : 1'b0;
endmodule

`default_nettype wire
