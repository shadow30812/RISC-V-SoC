// dm_top.sv -- RISC-V debug module, one hart, spec 0.13.2 (rv_debug v1.0, docs/spec.md 6-8).
//
// clk_cpu domain. Takes one DMI request at a time from the request FIFO (dmi_cdc.sv), performs it in the
// cycle it is seen (register read and its side effects), and pushes the response in the same cycle.
//   * dmcontrol / dmstatus / hartinfo / haltsum0 (spec 6.2-6.5): run control of the hart, ndmreset,
//     havereset, resumeack.
//   * abstractcs / command / data0 (spec 7): Access Register only, executed through the hart's register
//     port (no program buffer). cmderr: 2 unsupported form, 4 hart not halted, 3 register does not exist.
//   * sbcs / sbaddress0 / sbdata0 (spec 8): system bus access, 8/16/32 bits, through a request/ack port
//     to sba_router.sv (which steers lanes and reports the bus error class).
`default_nettype none

module dm_top (
  input  wire logic        clk,
  input  wire logic        rst_n,          // DM power-on reset (not ndmreset)
  // DMI from dmi_cdc (clk_cpu side)
  input  wire logic        req_rempty,
  input  wire logic [40:0] req_rdata,      // {address[6:0], data[31:0], op[1:0]}
  output logic             req_rinc,
  output logic             resp_winc,
  output logic [33:0]      resp_wdata,     // {data, op = 0}
  // hart run control
  output logic             halt_req,       // level
  output logic             resume_req,     // pulse, only while halted
  input  wire logic        hart_halted,
  input  wire logic        hart_resume_ack,// pulse
  input  wire logic        hart_unavail,   // the hart is in reset
  // hart register access (only while halted)
  output logic             reg_req,
  output logic             reg_we,
  output logic [15:0]      reg_no,
  output logic [31:0]      reg_wdata,
  input  wire logic        reg_ack,
  input  wire logic        reg_err,
  input  wire logic [31:0] reg_rdata,
  // system reset request
  output logic             ndmreset,
  // system bus access port (to sba_router)
  output logic             sb_req,         // held until sb_ack
  output logic             sb_we,
  output logic [31:0]      sb_addr,
  output logic [1:0]       sb_size,        // 0: 8, 1: 16, 2: 32 bits
  output logic [31:0]      sb_wdata,       // in the low bits
  input  wire logic        sb_ack,
  input  wire logic [31:0] sb_rdata,       // zero-extended
  input  wire logic [2:0]  sb_err          // sberror code with sb_ack (0: none)
);
  localparam logic [6:0] A_DATA0 = 7'h04, A_DMCONTROL = 7'h10, A_DMSTATUS = 7'h11, A_HARTINFO = 7'h12,
                         A_ABSTRACTCS = 7'h16, A_COMMAND = 7'h17, A_SBCS = 7'h38, A_SBADDRESS0 = 7'h39,
                         A_SBDATA0 = 7'h3C, A_HALTSUM0 = 7'h40;

  // ------------------------------------------------------------------ the DMI request of this cycle
  wire logic        dmi_valid = !req_rempty;
  wire logic [6:0]  dmi_addr  = req_rdata[40:34];
  wire logic [31:0] dmi_wdata = req_rdata[33:2];
  wire logic [1:0]  dmi_op    = req_rdata[1:0];
  wire logic        rd = dmi_valid && dmi_op == 2'd1;
  wire logic        wr = dmi_valid && dmi_op == 2'd2;
  assign req_rinc  = dmi_valid;
  assign resp_winc = dmi_valid;

  // ------------------------------------------------------------------ state
  logic        dmactive;
  logic        havereset, resumeack, resume_pend;
  logic        abs_busy, abs_wait;       // abs_wait: waiting for the hart's reg_ack
  logic [2:0]  cmderr;
  logic        abs_write;
  logic [31:0] data0;
  logic        sb_busy, sbbusyerror, sbreadonaddr, sbautoincrement, sbreadondata;
  logic [2:0]  sbaccess, sberror;
  logic [31:0] sbaddress0, sbdata0;
  logic [1:0]  sb_size_q;

  wire logic halted   = hart_halted && !hart_unavail;
  wire logic running  = !hart_halted && !hart_unavail;

  // ------------------------------------------------------------------ register read values
  wire logic [31:0] dmcontrol_v = {30'b0, ndmreset, dmactive};
  wire logic [31:0] dmstatus_v  = {12'b0, havereset, havereset, resumeack, resumeack, 2'b00,
                                   hart_unavail, hart_unavail, running, running, halted, halted,
                                   1'b1, 1'b0, 1'b0, 1'b0, 4'd2};
  wire logic [31:0] abstractcs_v = {3'b0, 5'd0, 11'b0, abs_busy, 1'b0, cmderr, 4'b0, 4'd1};
  wire logic [31:0] sbcs_v = {3'd1, 6'b0, sbbusyerror, sb_busy, sbreadonaddr, sbaccess, sbautoincrement,
                              sbreadondata, sberror, 7'd32, 5'b00111};

  logic [31:0] rdata;
  always_comb begin
    rdata = 32'b0;
    if (dmi_addr == A_DMCONTROL) rdata = dmcontrol_v;
    else if (dmactive) unique case (dmi_addr)
      A_DATA0:      rdata = data0;
      A_DMSTATUS:   rdata = dmstatus_v;
      A_HARTINFO:   rdata = 32'b0;
      A_ABSTRACTCS: rdata = abstractcs_v;
      A_SBCS:       rdata = sbcs_v;
      A_SBADDRESS0: rdata = sbaddress0;
      A_SBDATA0:    rdata = sbdata0;
      A_HALTSUM0:   rdata = {31'b0, halted};
      default:      rdata = 32'b0;
    endcase
  end
  assign resp_wdata = {rd ? rdata : 32'b0, 2'b00};

  // ------------------------------------------------------------------ abstract command decode
  wire logic [7:0]  c_type    = dmi_wdata[31:24];
  wire logic [2:0]  c_size    = dmi_wdata[22:20];
  wire logic        c_postinc = dmi_wdata[19];
  wire logic        c_postexe = dmi_wdata[18];
  wire logic        c_xfer    = dmi_wdata[17];
  wire logic        c_write   = dmi_wdata[16];
  wire logic [15:0] c_regno   = dmi_wdata[15:0];
  wire logic c_unsupported = c_type != 8'd0 || c_postinc || c_postexe || (c_xfer && c_size != 3'd2);
  wire logic c_regno_ok    = c_regno <= 16'h0FFF || (c_regno >= 16'h1000 && c_regno <= 16'h101F);

  // ------------------------------------------------------------------ system bus access start
  wire logic [1:0] sz_req = sbaccess[1:0];
  function automatic logic misaligned(input logic [31:0] a, input logic [2:0] acc);
    misaligned = (acc == 3'd1 && a[0]) || (acc == 3'd2 && a[1:0] != 2'b00);
  endfunction

  wire logic dm_wr = wr && dmactive;
  wire logic dm_rd = rd && dmactive;
  // the three ways to start an access (spec 8.3)
  wire logic sb_trig_addr  = dm_wr && dmi_addr == A_SBADDRESS0 && sbreadonaddr;
  wire logic sb_trig_wdata = dm_wr && dmi_addr == A_SBDATA0;
  wire logic sb_trig_rdata = dm_rd && dmi_addr == A_SBDATA0 && sbreadondata;
  wire logic sb_rd_busy    = dm_rd && dmi_addr == A_SBDATA0 && sb_busy;     // read while busy
  wire logic sb_trigger    = sb_trig_addr || sb_trig_wdata || sb_trig_rdata;
  wire logic [31:0] sb_start_addr = sb_trig_addr ? dmi_wdata : sbaddress0;

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      dmactive <= 1'b0; ndmreset <= 1'b0; halt_req <= 1'b0;
      havereset <= 1'b1; resumeack <= 1'b0; resume_pend <= 1'b0; resume_req <= 1'b0;
      abs_busy <= 1'b0; abs_wait <= 1'b0; cmderr <= 3'd0; abs_write <= 1'b0; data0 <= 32'b0;
      reg_req <= 1'b0; reg_we <= 1'b0; reg_no <= 16'b0; reg_wdata <= 32'b0;
      sb_busy <= 1'b0; sbbusyerror <= 1'b0; sbreadonaddr <= 1'b0; sbautoincrement <= 1'b0;
      sbreadondata <= 1'b0; sbaccess <= 3'd2; sberror <= 3'd0; sbaddress0 <= 32'b0; sbdata0 <= 32'b0;
      sb_req <= 1'b0; sb_we <= 1'b0; sb_addr <= 32'b0; sb_size <= 2'd2; sb_wdata <= 32'b0; sb_size_q <= 2'd2;
    end else begin
      reg_req    <= 1'b0;
      resume_req <= 1'b0;

      // ---------------- hart events (also while dmactive = 0: havereset tracks the hart)
      if (hart_unavail) havereset <= 1'b1;
      if (hart_resume_ack) resumeack <= 1'b1;
      if (resume_pend && !abs_busy) begin
        resume_pend <= 1'b0;
        if (halted) resume_req <= 1'b1;
      end

      // ---------------- abstract command completion
      if (abs_busy && !abs_wait) abs_busy <= 1'b0;             // transfer = 0: one cycle
      if (abs_wait && reg_ack) begin
        abs_wait <= 1'b0;
        abs_busy <= 1'b0;
        if (reg_err) cmderr <= 3'd3;
        else if (!abs_write) data0 <= reg_rdata;
      end else if (abs_wait && hart_unavail) begin             // reset while the access was pending
        abs_wait <= 1'b0;
        abs_busy <= 1'b0;
        cmderr   <= 3'd4;
      end

      // ---------------- system bus access completion
      if (sb_busy && sb_ack) begin
        sb_busy <= 1'b0;
        sb_req  <= 1'b0;
        if (sb_err != 3'd0) sberror <= sb_err;
        else begin
          if (!sb_we) sbdata0 <= sb_rdata;
          if (sbautoincrement) sbaddress0 <= sbaddress0 + (32'd1 << sb_size_q);
        end
      end

      // ---------------- DMI writes
      if (wr && dmi_addr == A_DMCONTROL) begin
        dmactive <= dmi_wdata[0];
        if (dmi_wdata[0]) begin
          ndmreset <= dmi_wdata[1];
          halt_req <= dmi_wdata[31];
          if (dmi_wdata[28] && !hart_unavail) havereset <= 1'b0;          // ackhavereset
          if (dmi_wdata[30] && !dmi_wdata[31]) begin                      // resumereq
            resumeack <= 1'b0;
            if (halted) resume_pend <= 1'b1;
          end
        end
      end
      if (dm_wr) unique case (dmi_addr)
        A_DATA0:
          if (abs_busy) begin if (cmderr == 3'd0) cmderr <= 3'd1; end
          else data0 <= dmi_wdata;
        A_ABSTRACTCS:
          if (abs_busy) begin if (cmderr == 3'd0) cmderr <= 3'd1; end
          else cmderr <= cmderr & ~dmi_wdata[10:8];
        A_COMMAND:
          if (abs_busy) begin if (cmderr == 3'd0) cmderr <= 3'd1; end
          else if (cmderr == 3'd0) begin
            if (c_unsupported)          cmderr <= 3'd2;
            else if (!c_xfer)           abs_busy <= 1'b1;
            else if (!halted)           cmderr <= 3'd4;
            else if (!c_regno_ok)       cmderr <= 3'd3;
            else begin
              abs_busy  <= 1'b1;
              abs_wait  <= 1'b1;
              abs_write <= c_write;
              reg_req   <= 1'b1;
              reg_we    <= c_write;
              reg_no    <= c_regno;
              reg_wdata <= data0;
            end
          end
        A_SBCS: begin
          sbreadonaddr    <= dmi_wdata[20];
          sbaccess        <= dmi_wdata[19:17];
          sbautoincrement <= dmi_wdata[16];
          sbreadondata    <= dmi_wdata[15];
          sberror         <= sberror & ~dmi_wdata[14:12];
          if (dmi_wdata[22]) sbbusyerror <= 1'b0;
        end
        A_SBADDRESS0: if (sb_busy) sbbusyerror <= 1'b1; else sbaddress0 <= dmi_wdata;
        A_SBDATA0:    if (sb_busy) sbbusyerror <= 1'b1; else sbdata0 <= dmi_wdata;
        default: ;
      endcase
      if (dm_rd && dmi_addr == A_DATA0 && abs_busy && cmderr == 3'd0) cmderr <= 3'd1;
      if (sb_rd_busy) sbbusyerror <= 1'b1;

      // ---------------- start a system bus access
      if (sb_trigger && !sb_busy && sberror == 3'd0 && !sbbusyerror) begin
        if (sbaccess > 3'd2)                         sberror <= 3'd4;
        else if (misaligned(sb_start_addr, sbaccess)) sberror <= 3'd3;
        else begin
          sb_busy   <= 1'b1;
          sb_req    <= 1'b1;
          sb_we     <= sb_trig_wdata;
          sb_addr   <= sb_start_addr;
          sb_size   <= sz_req;
          sb_size_q <= sz_req;
          sb_wdata  <= dmi_wdata;
        end
      end else if (sb_trigger && sb_busy) sbbusyerror <= 1'b1;

      // ---------------- dmactive = 0 resets everything else (spec 6.2)
      if (!dmactive || (wr && dmi_addr == A_DMCONTROL && !dmi_wdata[0])) begin
        ndmreset <= 1'b0; halt_req <= 1'b0; resume_pend <= 1'b0;
        cmderr <= 3'd0; data0 <= 32'b0;
        sbbusyerror <= 1'b0; sbreadonaddr <= 1'b0; sbautoincrement <= 1'b0; sbreadondata <= 1'b0;
        sbaccess <= 3'd2; sberror <= 3'd0; sbaddress0 <= 32'b0; sbdata0 <= 32'b0;
        // an abstract command or bus access in flight finishes (its result is dropped)
        if (!abs_wait) abs_busy <= 1'b0;
      end
    end

  wire logic unused = &{1'b0, sz_req};
endmodule

`default_nettype wire
