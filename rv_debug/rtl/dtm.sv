// dtm.sv -- RISC-V JTAG debug transport module (rv_debug v1.0, docs/spec.md 4.2-4.5).
//
// TAP (jtag_tap.sv) plus the data registers: IDCODE (0x01), DTMCS (0x10), DMI (0x11), BYPASS (rest).
// DMI requests go to the debug module through dmi_cdc.sv; this module owns the TCK side of the
// protocol: one outstanding request (`pending`), sticky busy (`dmistat` = 3), and the discard of an
// aborted request's late answer after dmihardreset or Test-Logic-Reset (spec 4.3).
`default_nettype none

module dtm #(
  parameter logic [31:0] IDCODE   = 32'h1000_8001,  // spec 4.5: manufacturer 0x000 (no JEP106 owner)
  parameter int          DTM_IDLE = 2,              // dtmcs.idle hint (spec 5.3)
  localparam int         ABITS    = 7
) (
  input  wire logic             tck,
  input  wire logic             tck_rst_n,
  input  wire logic             trst_n,
  input  wire logic             tms,
  input  wire logic             tdi,
  output logic                  tdo,
  // DMI request FIFO (write side) and response FIFO (read side), TCK domain
  output logic                  req_winc,
  output logic [ABITS+33:0]     req_wdata,          // {address, data, op}
  input  wire logic             req_wfull,
  output logic                  resp_rinc,
  input  wire logic [33:0]      resp_rdata,         // {data, op}
  input  wire logic             resp_rempty
);
  localparam logic [3:0] ST_RESET = 4'd0, ST_CAP_DR = 4'd3, ST_SH_DR = 4'd4, ST_UPD_DR = 4'd8;
  localparam logic [4:0] IR_IDCODE = 5'h01, IR_DTMCS = 5'h10, IR_DMI = 5'h11;
  localparam int DMI_W = ABITS + 34;

  logic [3:0] state;
  logic [4:0] ir;
  logic [DMI_W-1:0] sr;   // one shift register for every data register (LSB first)

  jtag_tap u_tap (.tck(tck), .tck_rst_n(tck_rst_n), .trst_n(trst_n), .tms(tms), .tdi(tdi), .tdo(tdo),
                  .state(state), .ir(ir), .dr_tdo(sr[0]));

  // ------------------------------------------------------------------ DMI state (TCK domain)
  logic             pending, discard, sticky_busy;
  logic [ABITS-1:0] last_addr;
  logic [31:0]      last_data;

  wire logic cap_dr = (state == ST_CAP_DR);
  wire logic upd_dr = (state == ST_UPD_DR);
  wire logic tlr    = (state == ST_RESET);
  wire logic [1:0] upd_op = sr[1:0];
  wire logic upd_dmi_op   = upd_dr && ir == IR_DMI && (upd_op == 2'd1 || upd_op == 2'd2);
  wire logic hardreset    = (upd_dr && ir == IR_DTMCS && sr[17]) || tlr;
  wire logic dmireset     = upd_dr && ir == IR_DTMCS && sr[16];

  // the late answer of an aborted request is dropped as soon as it arrives
  wire logic drop_resp    = discard && !resp_rempty;
  wire logic take_resp    = cap_dr && ir == IR_DMI && pending && !resp_rempty;
  assign resp_rinc = drop_resp || take_resp;

  wire logic busy_now     = pending || sticky_busy || discard;
  assign req_winc  = upd_dmi_op && !busy_now;
  assign req_wdata = sr;                 // {address, data, op} as shifted in

  always_ff @(posedge tck or negedge tck_rst_n)
    if (!tck_rst_n) begin
      pending <= 1'b0; discard <= 1'b0; sticky_busy <= 1'b0;
      last_addr <= '0; last_data <= '0;
    end else begin
      if (drop_resp) discard <= 1'b0;
      if (take_resp) begin
        pending   <= 1'b0;
        last_data <= resp_rdata[33:2];
      end
      if (cap_dr && ir == IR_DMI && pending && resp_rempty) sticky_busy <= 1'b1;
      if (upd_dmi_op) begin
        if (busy_now) sticky_busy <= 1'b1;
        else begin
          pending   <= 1'b1;
          last_addr <= sr[DMI_W-1:34];
        end
      end
      if (dmireset) sticky_busy <= 1'b0;
      if (hardreset) begin
        sticky_busy <= 1'b0;
        if (pending && !take_resp) begin
          pending <= 1'b0;
          discard <= 1'b1;
        end
      end
    end

  // ------------------------------------------------------------------ data registers
  wire logic [31:0] dtmcs_v = {14'b0, 1'b0, 1'b0, 1'b0, 3'(DTM_IDLE), sticky_busy ? 2'd3 : 2'd0,
                               6'(ABITS), 4'd1};

  always_ff @(posedge tck or negedge tck_rst_n)
    if (!tck_rst_n) sr <= '0;
    else if (cap_dr) begin
      unique case (ir)
        IR_IDCODE: sr <= DMI_W'(IDCODE);
        IR_DTMCS:  sr <= DMI_W'(dtmcs_v);
        IR_DMI: begin
          if (pending && resp_rempty) sr <= {last_addr, last_data, 2'd3};
          else if (pending)           sr <= {last_addr, resp_rdata[33:2], sticky_busy ? 2'd3 : 2'd0};
          else                        sr <= {last_addr, last_data, sticky_busy ? 2'd3 : 2'd0};
        end
        default:   sr <= '0;                      // BYPASS
      endcase
    end else if (state == ST_SH_DR) begin
      unique case (ir)
        IR_IDCODE, IR_DTMCS: sr <= {{(DMI_W-32){1'b0}}, tdi, sr[31:1]};
        IR_DMI:              sr <= {tdi, sr[DMI_W-1:1]};
        default:             sr <= {{(DMI_W-1){1'b0}}, tdi};
      endcase
    end

`ifndef SYNTHESIS
  // a second request can never be queued: the FIFO is never full when one is pushed
  always @(posedge tck) if (req_winc && req_wfull) $display("[ASSERT] dtm: request pushed into a full FIFO");
`endif
endmodule

`default_nettype wire
