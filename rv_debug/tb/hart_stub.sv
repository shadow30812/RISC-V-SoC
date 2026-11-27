// hart_stub.sv -- a behavioural hart for testing the debug module before the core has debug mode
// (Phase 3). It is NOT a reference for the core: it only obeys the DM <-> hart interface of
// docs/spec.md 9 and keeps a register file, a few CSRs and two mcontrol triggers.
//   * halt_req -> halted after HALT_LAT cycles (dcsr.cause = 3); resume_req -> running after 2 cycles with
//     a resume_ack pulse; with dcsr.step the stub "executes" one instruction (dpc += 4) and halts again
//     (cause = 4).
//   * register access: ack REG_LAT cycles after the request; GPRs, misa, mstatus, mhartid, mepc, mcause,
//     dcsr, dpc, tselect, tdata1/2, tinfo; anything else answers err (cmderr 3).
`default_nettype none

module hart_stub #(
  parameter int HALT_LAT = 5,
  parameter int REG_LAT  = 2,
  parameter logic [31:0] MISA = 32'h4000_1104      // RV32IMC
) (
  input  wire logic        clk,
  input  wire logic        rst_n,      // the hart's reset (system reset or ndmreset)
  input  wire logic        halt_req,
  input  wire logic        resume_req,
  output logic             halted,
  output logic             resume_ack,
  input  wire logic        reg_req,
  input  wire logic        reg_we,
  input  wire logic [15:0] reg_no,
  input  wire logic [31:0] reg_wdata,
  output logic             reg_ack,
  output logic             reg_err,
  output logic [31:0]      reg_rdata
);
  logic [31:0] gpr [32];
  logic [31:0] mstatus, mepc, mcause, dpc, tdata2 [2];
  logic [3:0]  tsel_action [2];
  logic [31:0] tdata1 [2];
  logic        ebreakm, step, tselect;
  logic [2:0]  cause;
  logic [7:0]  cnt;
  logic        halting, stepping, resuming;
  logic [15:0] rcnt;
  logic        rbusy, rwe;
  logic [15:0] rno;
  logic [31:0] rwd;
  logic [31:0] pc_run;

  wire logic [31:0] dcsr = {4'd4, 12'b0, ebreakm, 1'b0, 1'b0, 1'b0, 1'b0, 1'b1, 1'b0, cause, 3'b0, step, 2'b11};

  function automatic logic [31:0] tdata1_warl(input logic [31:0] v);
    logic dmode;
    logic [3:0] action;
    dmode  = v[27];
    action = (v[15:12] == 4'd1 && dmode) ? 4'd1 : 4'd0;
    tdata1_warl = {4'd2, dmode, 6'd0, 1'b0, 1'b0, 1'b0, 2'b00, action, 1'b0, 4'd0, v[6], 1'b0, 2'b00, v[2:0]};
  endfunction

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      halted <= 1'b0; resume_ack <= 1'b0; reg_ack <= 1'b0; reg_err <= 1'b0; reg_rdata <= 32'b0;
      for (int i = 0; i < 32; i++) gpr[i] <= 32'(i) * 32'h0101_0101;
      mstatus <= 32'h1800; mepc <= 0; mcause <= 0; dpc <= 0; ebreakm <= 0; step <= 0; tselect <= 0;
      cause <= 0; cnt <= 0; halting <= 0; stepping <= 0; resuming <= 0; rcnt <= 0; rbusy <= 0;
      rwe <= 0; rno <= 0; rwd <= 0; pc_run <= 0;
      for (int i = 0; i < 2; i++) begin tdata1[i] <= 32'h2000_0000; tdata2[i] <= 0; end
    end else begin
      resume_ack <= 1'b0;
      reg_ack    <= 1'b0;
      if (!halted) pc_run <= pc_run + 4;
      // ---------------- run control
      if (!halted && !halting && (halt_req || stepping)) begin halting <= 1'b1; cnt <= 0; end
      if (halting) begin
        cnt <= cnt + 1;
        if (cnt == 8'(HALT_LAT)) begin
          halting <= 1'b0; halted <= 1'b1;
          cause   <= stepping && !halt_req ? 3'd4 : 3'd3;
          dpc     <= stepping ? dpc + 4 : pc_run;
          stepping <= 1'b0;
        end
      end
      if (halted && resume_req) begin resuming <= 1'b1; cnt <= 0; end
      if (resuming) begin
        cnt <= cnt + 1;
        if (cnt == 8'd1) begin
          resuming <= 1'b0; halted <= 1'b0; resume_ack <= 1'b1; pc_run <= dpc;
          if (step) stepping <= 1'b1;
        end
      end
      // ---------------- register access
      if (reg_req) begin rbusy <= 1'b1; rcnt <= 0; rwe <= reg_we; rno <= reg_no; rwd <= reg_wdata; end
      if (rbusy) begin
        rcnt <= rcnt + 1;
        if (rcnt == 16'(REG_LAT - 1)) begin
          rbusy <= 1'b0; reg_ack <= 1'b1; reg_err <= 1'b0; reg_rdata <= 32'b0;
          if (rno >= 16'h1000 && rno <= 16'h101F) begin
            reg_rdata <= rno == 16'h1000 ? 32'b0 : gpr[rno[4:0]];
            if (rwe && rno != 16'h1000) gpr[rno[4:0]] <= rwd;
          end else unique case (rno)
            16'h0300: begin reg_rdata <= mstatus; if (rwe) mstatus <= rwd & 32'h88; end
            16'h0301: reg_rdata <= MISA;
            16'h0341: begin reg_rdata <= mepc; if (rwe) mepc <= rwd & ~32'h1; end
            16'h0342: begin reg_rdata <= mcause; if (rwe) mcause <= rwd; end
            16'h0F11, 16'h0F12, 16'h0F13, 16'h0F14: reg_rdata <= 32'b0;
            16'h07B0: begin reg_rdata <= dcsr; if (rwe) begin ebreakm <= rwd[15]; step <= rwd[2]; end end
            16'h07B1: begin reg_rdata <= dpc; if (rwe) dpc <= rwd & ~32'h1; end
            16'h07A0: begin reg_rdata <= {31'b0, tselect}; if (rwe && rwd < 2) tselect <= rwd[0]; end
            16'h07A1: begin reg_rdata <= tdata1[tselect]; if (rwe) tdata1[tselect] <= tdata1_warl(rwd); end
            16'h07A2: begin reg_rdata <= tdata2[tselect]; if (rwe) tdata2[tselect] <= rwd; end
            16'h07A4: reg_rdata <= 32'h4;
            default:  reg_err <= 1'b1;
          endcase
        end
      end
    end

  wire logic unused = &{1'b0, tsel_action[0], tsel_action[1]};
endmodule

`default_nettype wire
