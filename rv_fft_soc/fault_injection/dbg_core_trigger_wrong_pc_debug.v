`timescale 1ns / 1ps

/*
 * Core debug unit (RV32I v2.2, EN_DEBUG): debug mode, debug CSRs, trigger module and the debug module's
 * register port (rv_debug/docs/spec.md sections 9 and 10).
 *
 * Debug mode is entered at the commit point (MEM) by an instruction that decode or execute tagged
 * (dbg_entry from the core: haltreq, step, ebreak with dcsr.ebreakm, or a trigger with action 1). On
 * entry: dpc = that instruction's PC, dcsr.cause = its debug cause, a redirect flushes everything
 * younger, and fetch / decode hold (dbg_hold) until a resume request. Resume redirects fetch to dpc and
 * flushes the I-cache and the D-cache (spec C8). With dcsr.step the first instruction issues normally
 * and every later one is tagged (cause 4) until one reaches MEM.
 *
 * Register port (only while halted): the request is registered, the access happens in the next cycle
 * (GPRs through the register file's read port 1 and write port, CSRs through csr.v's debug port, the
 * debug CSRs here), and the ack with data / error follows one cycle later.
 *
 * Triggers: two mcontrol (type 2) address triggers, match = 0 (equal), timing "before", m-mode only.
 * Execute triggers compare the PC in ID; load and store triggers compare the address in EX. action 1
 * enters debug mode (needs dmode = 1), action 0 raises a breakpoint exception. The trigger CSRs are
 * reached only through the debug module (spec change C13).
 */

module debug #(
    parameter EN_C           = 0,
    parameter RAM_ADDR_WIDTH = 12
) (
    input wire clk,
    input wire rst_n,

    // debug module interface (rv_debug/docs/spec.md 9.1)
    input  wire        halt_req,
    input  wire        resume_req,
    output reg         halted,
    output reg         resume_ack,
    input  wire        reg_req,
    input  wire        reg_we,
    input  wire [15:0] reg_no,
    input  wire [31:0] reg_wdata,
    output reg         reg_ack,
    output reg         reg_err,
    output reg  [31:0] reg_rdata,

    // pipeline
    input  wire        entry,          // a debug-tagged instruction commits (MEM) this cycle
    input  wire [31:0] entry_pc,
    input  wire [ 2:0] entry_cause,
    input  wire        id_issue,       // an instruction leaves ID (step arming)
    output wire        hold,           // stall fetch and decode
    output wire        redirect,       // entry flush, or the resume jump to dpc
    output wire [31:0] redirect_pc,
    output wire        flush_caches,   // resume: invalidate the I-cache and the D-cache
    output wire        tag_req,        // tag the next instruction in ID (haltreq or step)
    output wire [ 2:0] tag_cause,
    output wire        ebreakm,
    output wire        step,           // dcsr.step: interrupts masked, WFI does not wait
    output wire        wfi_release,

    // triggers
    input  wire [31:0] id_pc,
    output wire        exe_dbg_hit,    // execute trigger, action 1
    output wire        exe_bp_hit,     // execute trigger, action 0
    input  wire [31:0] ex_addr,        // load / store address in EX
    input  wire        ex_load,
    input  wire        ex_store,
    output wire        ls_dbg_hit,
    output wire        ls_bp_hit,

    // register file access
    output wire        gpr_sel,
    output wire [ 4:0] gpr_addr,
    output wire        gpr_we,
    output wire [31:0] gpr_wdata,
    input  wire [31:0] gpr_rdata,
    // csr.v debug port
    output wire        csr_sel,
    output wire        csr_we,
    output wire [11:0] csr_addr,
    output wire [31:0] csr_wdata,
    input  wire [31:0] csr_rdata
);
  // ------------------------------------------------------------------ debug CSRs
  reg        dcsr_ebreakm, dcsr_step;
  reg [ 2:0] dcsr_cause;
  reg [31:0] dpc_r;
  reg        tsel;
  reg [31:0] tdata2_r [0:1];
  reg        t_dmode [0:1], t_action [0:1], t_m [0:1], t_exe [0:1], t_st [0:1], t_ld [0:1];

  wire [31:0] dcsr_v = {4'd4, 12'b0, dcsr_ebreakm, 1'b0, 1'b0, 1'b0, 1'b0, 1'b1, 1'b0, dcsr_cause, 1'b0,
                        1'b0, 1'b0, dcsr_step, 2'b11};
  wire [31:0] dpc_v  = {dpc_r[31:2], EN_C ? dpc_r[1] : 1'b0, 1'b0};
  function [31:0] tdata1_v;
    input t;
    tdata1_v = {4'd2, t_dmode[t], 6'd0, 1'b0, 1'b0, 1'b0, 2'b00, 3'b000, t_action[t], 1'b0, 4'd0, t_m[t],
                1'b0, 1'b0, 1'b0, t_exe[t], t_st[t], t_ld[t]};
  endfunction

  assign ebreakm = dcsr_ebreakm;
  assign step    = dcsr_step;

  // register port state (the access cycle `acc` follows the registered request)
  reg        acc;            // the access cycle
  reg        acc_we;
  reg [15:0] acc_no;
  reg [31:0] acc_wdata;
  wire       dpc_we;

  // ------------------------------------------------------------------ run control
  reg stepping, step_armed;
  wire resume_now = halted && resume_req;
  assign hold         = halted && !resume_now;
  assign redirect     = entry || resume_now;
  assign redirect_pc  = entry ? entry_pc : dpc_v;
  assign flush_caches = resume_now;
  assign tag_req      = halt_req || step_armed;
  assign tag_cause    = halt_req ? 3'd3 : 3'd4;
  assign wfi_release  = halt_req || stepping;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      halted     <= 1'b0;
      resume_ack <= 1'b0;
      stepping   <= 1'b0;
      step_armed <= 1'b0;
      dpc_r      <= 32'h0;
      dcsr_cause <= 3'd0;
    end else begin
      resume_ack <= 1'b0;
      if (entry) begin
        halted     <= 1'b1;
        dpc_r      <= entry_pc;
        dcsr_cause <= entry_cause;
        stepping   <= 1'b0;
        step_armed <= 1'b0;
      end else if (resume_now) begin
        halted     <= 1'b0;
        resume_ack <= 1'b1;
        stepping   <= dcsr_step;
        step_armed <= 1'b0;
      end else if (stepping && id_issue) begin
        step_armed <= 1'b1;
      end
      if (dpc_we) dpc_r <= {acc_wdata[31:1], 1'b0};
    end
  end

  // ------------------------------------------------------------------ triggers
  wire [1:0] exe_hit, ls_hit;
  genvar g;
  generate
    for (g = 0; g < 2; g = g + 1) begin : g_trig
      assign exe_hit[g] = t_m[g] && t_exe[g] && (id_pc == tdata2_r[g] + 32'd4);
      assign ls_hit[g]  = t_m[g] && ((t_ld[g] && ex_load) || (t_st[g] && ex_store)) && (ex_addr == tdata2_r[g]);
    end
  endgenerate
  // a trigger with action 1 (debug mode) wins over one with action 0 in the same instruction
  assign exe_dbg_hit = !halted && ((exe_hit[0] && t_action[0]) || (exe_hit[1] && t_action[1]));
  assign exe_bp_hit  = !halted && ((exe_hit[0] && !t_action[0]) || (exe_hit[1] && !t_action[1]));
  assign ls_dbg_hit  = !halted && ((ls_hit[0] && t_action[0]) || (ls_hit[1] && t_action[1]));
  assign ls_bp_hit   = !halted && ((ls_hit[0] && !t_action[0]) || (ls_hit[1] && !t_action[1]));

  // ------------------------------------------------------------------ register port

  wire is_gpr  = acc_no >= 16'h1000 && acc_no <= 16'h101F;
  wire is_csr  = acc_no <= 16'h0FFF;
  wire [11:0] ca = acc_no[11:0];
  wire is_dcsr = is_csr && ca == 12'h7B0;
  wire is_dpc  = is_csr && ca == 12'h7B1;
  wire is_tsel = is_csr && ca == 12'h7A0;
  wire is_td1  = is_csr && ca == 12'h7A1;
  wire is_td2  = is_csr && ca == 12'h7A2;
  wire is_tinf = is_csr && ca == 12'h7A4;
  wire is_dbgcsr = is_dcsr || is_dpc || is_tsel || is_td1 || is_td2 || is_tinf;
  wire map_exists, map_ro;
  csr_map u_map (.addr(ca), .exists(map_exists), .read_only(map_ro));
  wire core_csr = is_csr && !is_dbgcsr && map_exists;
  wire acc_err  = !is_gpr && !is_dbgcsr && !(core_csr && !(map_ro && acc_we));

  assign gpr_sel   = acc && is_gpr;
  assign gpr_addr  = acc_no[4:0];
  assign gpr_we    = acc && is_gpr && acc_we;
  assign gpr_wdata = acc_wdata;
  assign csr_sel   = acc && core_csr;
  assign csr_we    = acc && core_csr && acc_we && !map_ro;
  assign csr_addr  = ca;
  assign csr_wdata = acc_wdata;
  assign dpc_we    = acc && is_dpc && acc_we;

  wire [31:0] acc_rdata = is_gpr ? gpr_rdata : is_dcsr ? dcsr_v : is_dpc ? dpc_v : is_tsel ? {31'b0, tsel} :
                          is_td1 ? tdata1_v(tsel) : is_td2 ? tdata2_r[tsel] : is_tinf ? 32'h4 :
                          core_csr ? csr_rdata : 32'h0;

  // tdata1 as the debugger writes it (WARL, spec 10.6)
  wire        w_dmode  = acc_wdata[27];
  wire        w_action = w_dmode && acc_wdata[15:12] == 4'd1;

  integer t;   // trigger index in the reset loop
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      acc <= 1'b0; acc_we <= 1'b0; acc_no <= 16'h0; acc_wdata <= 32'h0;
      reg_ack <= 1'b0; reg_err <= 1'b0; reg_rdata <= 32'h0;
      dcsr_ebreakm <= 1'b0; dcsr_step <= 1'b0; tsel <= 1'b0;
      for (t = 0; t < 2; t = t + 1) begin
        tdata2_r[t] <= 32'h0; t_dmode[t] <= 1'b0; t_action[t] <= 1'b0; t_m[t] <= 1'b0;
        t_exe[t] <= 1'b0; t_st[t] <= 1'b0; t_ld[t] <= 1'b0;
      end
    end else begin
      acc     <= reg_req && halted;
      reg_ack <= acc;
      if (reg_req) begin
        acc_we    <= reg_we;
        acc_no    <= reg_no;
        acc_wdata <= reg_wdata;
      end
      if (acc) begin
        reg_err   <= acc_err;
        reg_rdata <= (is_gpr && acc_no[4:0] == 5'd0) ? 32'h0 : acc_rdata;
        if (acc_we && is_dcsr) begin
          dcsr_ebreakm <= acc_wdata[15];
          dcsr_step    <= acc_wdata[2];
        end
        if (acc_we && is_tsel && acc_wdata < 32'd2) tsel <= acc_wdata[0];
        if (acc_we && is_td2) tdata2_r[tsel] <= acc_wdata;
        if (acc_we && is_td1) begin
          t_dmode[tsel]  <= w_dmode;
          t_action[tsel] <= w_action;
          t_m[tsel]      <= acc_wdata[6];
          t_exe[tsel]    <= acc_wdata[2];
          t_st[tsel]     <= acc_wdata[1];
          t_ld[tsel]     <= acc_wdata[0];
        end
      end
    end
  end

`ifndef SYNTHESIS
  always @(posedge clk) begin
    if (rst_n && reg_req && !halted) $display("[ASSERT] t=%0t: debug register access while not halted", $time);
    if (rst_n && resume_req && !halted) $display("[ASSERT] t=%0t: resume request while not halted", $time);
  end
`endif

  wire unused = &{1'b0, RAM_ADDR_WIDTH[0]};
endmodule
