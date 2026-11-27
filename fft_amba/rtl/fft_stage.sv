// fft_stage.sv -- one radix-2 single-path delay-feedback (SDF) stage.
//
// Mathematics (decimation in frequency).  Stage s of an N = 2^FFT_LOG2
// point FFT works on blocks of 2D consecutive valid samples, D = N/2^(s+1).
// For each pair a = x[n], b = x[n+D] (n = 0 .. D-1) of a block it emits
//
//     first  D outputs:  round(a + b, SCALE)                     ("sums")
//     next   D outputs:  round((a - b) * W_(2D)^n, TW_W-1+SCALE) ("diffs")
//
// in that order.  For n = 0 the twiddle is exactly 1 and the multiplier is
// bypassed (diff = round(a - b, SCALE)).
//
// Architecture.  The stage owns a D-entry delay memory.
//   * First half of a block (in_pos < D): incoming samples are written to
//     address in_pos.  The memory then holds the a-operands.
//   * Second half (in_pos >= D): the incoming b meets a = mem[in_pos-D]; the
//     sum leaves the stage immediately and the raw difference a - b is
//     written back to the same address.
//   * The D stored differences are emitted, multiplied by their twiddles,
//     while the first half of the next block streams in -- or, when no
//     input arrives, autonomously.
//
// Valid-token control (why the core drains by itself).  Every cycle with
// adv = 1 is one "token slot"; in_valid says whether the slot carries a
// sample or a bubble.  The block position in_pos advances only on valid
// samples, so bubbles never misalign a block.  A second pointer, out_pos,
// counts how many stored differences have been emitted (D = none pending).
// In the first half a slot emits the next pending difference whether or not
// it also carries a sample, so a lone frame followed by bubbles flushes out
// completely, and a new frame may start at any time, even mid-flush.
// Invariant (checked by tb/assertions/fft_stage_sva.sv):
//     first half : pending -> out_pos >= in_pos      (slot already free)
//     second half: out_pos == D                      (nothing pending)
// so a sample is never written over an unread difference.
//
// Memory timing.  For D >= 2 the delay memory is a synchronous-read RAM
// (sdp_ram, BRAM-friendly).  Its read data must be ready when the slot
// that needs it arrives, so the read address is computed from the NEXT
// state and the RAM reads every cycle.  A write and the next read never
// target the same address for D >= 2 (see docs/architecture.md, "SDF
// memory schedule"), so no read-during-write behaviour is assumed.  D = 1
// uses a plain register.
//
// Memory implementation.  D < BRAM_MIN_D: distributed RAM with a
// registered read (fast clock-to-out, so read -> butterfly -> write fits
// one cycle).  D >= BRAM_MIN_D: block RAM, whose clock-to-out without the
// optional output register is ~1.8 ns on Kintex-7; to keep the
// read -> subtract -> write loop off the critical path the write is
// registered and lands one edge later ("delayed write").  This is safe
// for D >= 4: a prefetch read issued at the delayed-write edge targets the
// address of the slot after next, which differs from the address written
// one slot earlier unless the address space wraps within two slots (D <= 2).
// The derivation is in docs/architecture.md.
//
// Pipeline after the butterfly/memory: complex_mult (3 registers) and one
// rounding/output register, all enabled by adv: LATENCY = 4 slots.
//
// Widths.  Input IN_W, butterfly BW = IN_W+1 (exact), output
// OUT_W = IN_W + 1 - SCALE.  With the core's guard bit the narrowing after
// rounding never discards information (docs/fixed_point.md); fxp_narrow's
// ovf flags are checked by the bound assertions.

`default_nettype none

module fft_stage #(
  parameter  int FFT_LOG2    = 8,
  parameter  int STAGE_INDEX = 0,
  parameter  int IN_W        = 17,
  parameter  int SCALE       = 0,
  parameter  int TW_W        = 16,
  parameter  int ROUND_MODE  = 2,
  parameter  int BRAM_MIN_D  = 128,       // delay lines this long use block RAM
  localparam int OUT_W       = IN_W + 1 - SCALE
) (
  input  wire logic                    clk,
  input  wire logic                    rst_n,     // synchronous, active low
  input  wire logic                    clr,       // synchronous soft clear
  input  wire logic                    adv,       // slot enable (pipeline advance)
  input  wire logic                    in_valid,
  input  wire logic signed [IN_W-1:0]  in_re,
  input  wire logic signed [IN_W-1:0]  in_im,
  output logic                         out_valid,
  output logic signed [OUT_W-1:0]      out_re,
  output logic signed [OUT_W-1:0]      out_im
);
  localparam int LOG2_D  = FFT_LOG2 - 1 - STAGE_INDEX;
  localparam int D       = 1 << LOG2_D;
  localparam int BW      = IN_W + 1;
  localparam int AW      = (LOG2_D > 0) ? LOG2_D : 1;

  if (STAGE_INDEX < 0 || STAGE_INDEX >= FFT_LOG2) begin : g_bad_index
    $error("fft_stage: STAGE_INDEX=%0d outside [0, %0d]", STAGE_INDEX, FFT_LOG2 - 1);
  end
  if (SCALE != 0 && SCALE != 1) begin : g_bad_scale
    $error("fft_stage: SCALE must be 0 or 1");
  end

  // -------------------------------------------------------------------------
  // Control state
  // -------------------------------------------------------------------------
  logic [LOG2_D:0] in_pos, out_pos;          // 0..2D-1 and 0..D
  logic [LOG2_D:0] in_pos_n, out_pos_n;      // next state (incl. reset)
  logic            first_half, pending;
  logic [AW-1:0]   addr_in, addr_out;
  logic            acc;                      // a sample is consumed this slot

  localparam logic [LOG2_D:0] POS_NONE = (LOG2_D+1)'(D);     // out_pos: nothing pending
  localparam logic [LOG2_D:0] POS_LAST = (LOG2_D+1)'(2*D-1); // last slot of a block

  assign first_half = !in_pos[LOG2_D];
  assign pending    = !out_pos[LOG2_D];
  assign acc        = adv && in_valid;

  if (LOG2_D > 0) begin : g_addr
    assign addr_in  = in_pos[AW-1:0];
    assign addr_out = out_pos[AW-1:0];
  end else begin : g_addr1
    assign addr_in  = 1'b0;
    assign addr_out = 1'b0;
  end

  always_comb begin
    in_pos_n  = in_pos;
    out_pos_n = out_pos;
    if (!rst_n || clr) begin
      in_pos_n  = '0;
      out_pos_n = POS_NONE;
    end else if (adv) begin
      if (in_valid) in_pos_n = in_pos + 1'b1;          // wraps at 2D
      if (first_half && pending)
        out_pos_n = out_pos + 1'b1;
      else if (!first_half && in_valid && in_pos == POS_LAST)
        out_pos_n = '0;                                // D new differences
    end
  end

  always_ff @(posedge clk) begin
    in_pos  <= in_pos_n;
    out_pos <= out_pos_n;
  end

  // -------------------------------------------------------------------------
  // Delay memory: holds a-operands (first half) and raw differences
  // -------------------------------------------------------------------------
  logic signed [BW-1:0] mem_re, mem_im;     // value at the address this slot needs
  logic                 we;
  logic [2*BW-1:0]      wdata;

  logic signed [BW-1:0] in_re_x, in_im_x;
  assign in_re_x = BW'(in_re);              // signed: sign extension
  assign in_im_x = BW'(in_im);

  // Butterfly between the stored a and the incoming b (second half only)
  logic signed [BW-1:0] sum_re, sum_im, dif_re, dif_im;
  complex_add #(.W(IN_W)) u_bfly (
    .a_re   (mem_re[IN_W-1:0]),
    .a_im   (mem_im[IN_W-1:0]),
    .b_re   (in_re),
    .b_im   (in_im),
    .sum_re (sum_re),
    .sum_im (sum_im),
    .dif_re (dif_re),
    .dif_im (dif_im)
  );

  assign we    = acc;
  assign wdata = first_half ? {in_im_x, in_re_x} : {dif_im, dif_re};

  if (LOG2_D > 0) begin : g_ram
    logic [AW-1:0]     rd_addr_n;
    logic [2*BW-1:0]   rdata;
    // Prefetch: address needed by the slot after this edge.
    always_comb begin
      if (!in_pos_n[LOG2_D] && !out_pos_n[LOG2_D])
        rd_addr_n = out_pos_n[AW-1:0];      // first half: next pending difference
      else
        rd_addr_n = in_pos_n[AW-1:0];       // second half: matching a-operand
    end
    logic              we_m;
    logic [AW-1:0]     waddr_m;
    logic [2*BW-1:0]   wdata_m;
    if (D >= BRAM_MIN_D && D >= 4) begin : g_dly
      // registered (delayed) write for block RAM
      always_ff @(posedge clk) begin
        if (!rst_n) we_m <= 1'b0;
        else        we_m <= we;
        waddr_m <= addr_in;
        wdata_m <= wdata;
      end
    end else begin : g_imm
      assign we_m    = we;
      assign waddr_m = addr_in;
      assign wdata_m = wdata;
    end
    sdp_ram #(.DEPTH(D), .WIDTH(2*BW), .STYLE((D >= BRAM_MIN_D && D >= 4) ? 1 : 2)) u_mem (
      .clk   (clk),
      .we    (we_m),
      .waddr (waddr_m),
      .wdata (wdata_m),
      .re    (1'b1),
      .raddr (rd_addr_n),
      .rdata (rdata)
    );
    assign mem_re = rdata[BW-1:0];
    assign mem_im = rdata[2*BW-1:BW];
  end else begin : g_reg
    logic [2*BW-1:0] hold;
    always_ff @(posedge clk) if (we) hold <= wdata;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_addr;                 // a single-entry memory has no address
    assign unused_addr = ^addr_in;
    /* verilator lint_on UNUSEDSIGNAL */
    assign mem_re = hold[BW-1:0];
    assign mem_im = hold[2*BW-1:BW];
  end

  // -------------------------------------------------------------------------
  // Token emitted by this slot
  // -------------------------------------------------------------------------
  logic                 tok_valid, tok_mul;
  logic signed [BW-1:0] tok_re, tok_im;

  always_comb begin
    if (first_half) begin
      tok_valid = pending;                  // stored difference, if any
      tok_re    = mem_re;
      tok_im    = mem_im;
      tok_mul   = (addr_out != '0);         // W^0 = 1: bypass the multiplier
    end else begin
      tok_valid = in_valid;                 // sum of the butterfly
      tok_re    = sum_re;
      tok_im    = sum_im;
      tok_mul   = 1'b0;
    end
  end

  // -------------------------------------------------------------------------
  // Twiddle multiply (3 registers) + rounding/output register
  // -------------------------------------------------------------------------
  localparam int PW = BW + TW_W + 1;        // complex product width

  logic signed [PW-1:0] p_re, p_im;
  if (LOG2_D > 0) begin : g_mul
    logic signed [TW_W-1:0] tw_re, tw_im;
    twiddle_rom #(.SPAN_LOG2(LOG2_D + 1), .TW_W(TW_W)) u_rom (
      .clk  (clk),
      .addr (out_pos_n[AW-1:0]),            // prefetch, like the delay RAM
      .w_re (tw_re),
      .w_im (tw_im)
    );
    complex_mult #(.A_W(BW), .B_W(TW_W)) u_cmul (
      .clk  (clk),
      .ce   (adv),
      .a_re (tok_re),
      .a_im (tok_im),
      .b_re (tw_re),
      .b_im (tw_im),
      .p_re (p_re),
      .p_im (p_im)
    );
  end else begin : g_nomul                  // D = 1: W_2^0 = 1 only
    assign p_re = '0;
    assign p_im = '0;
  end

  // Side pipeline aligned with complex_mult's three registers
  logic                 v1, v2, v3;
  logic                 m1, m2, m3;
  logic signed [BW-1:0] b1_re, b1_im, b2_re, b2_im, b3_re, b3_im;

  always_ff @(posedge clk) begin
    if (!rst_n || clr) begin
      v1 <= 1'b0;
      v2 <= 1'b0;
      v3 <= 1'b0;
    end else if (adv) begin
      v1 <= tok_valid;
      v2 <= v1;
      v3 <= v2;
    end
  end

  always_ff @(posedge clk) begin
    if (adv) begin
      m1 <= tok_mul;      b1_re <= tok_re; b1_im <= tok_im;
      m2 <= m1;           b2_re <= b1_re;  b2_im <= b1_im;
      m3 <= m2;           b3_re <= b2_re;  b3_im <= b2_im;
    end
  end

  // Rounding: multiplied path drops TW_W-1 (+SCALE) bits, bypass drops SCALE
  localparam int MR_W = PW - (TW_W - 1 + SCALE) + 1;
  localparam int BR_W = BW - SCALE + 1;

  logic signed [MR_W-1:0]  mr_re, mr_im;
  logic signed [BR_W-1:0]  br_re, br_im;
  logic signed [OUT_W-1:0] mn_re, mn_im, bn_re, bn_im;
  logic                    ovf_mre, ovf_mim, ovf_bre, ovf_bim;

  fxp_round  #(.IN_W(PW), .SHIFT(TW_W - 1 + SCALE), .MODE(ROUND_MODE)) u_rmr (.x(p_re), .y(mr_re));
  fxp_round  #(.IN_W(PW), .SHIFT(TW_W - 1 + SCALE), .MODE(ROUND_MODE)) u_rmi (.x(p_im), .y(mr_im));
  fxp_round  #(.IN_W(BW), .SHIFT(SCALE),            .MODE(ROUND_MODE)) u_rbr (.x(b3_re), .y(br_re));
  fxp_round  #(.IN_W(BW), .SHIFT(SCALE),            .MODE(ROUND_MODE)) u_rbi (.x(b3_im), .y(br_im));
  fxp_narrow #(.IN_W(MR_W), .OUT_W(OUT_W)) u_nmr (.x(mr_re), .y(mn_re), .ovf(ovf_mre));
  fxp_narrow #(.IN_W(MR_W), .OUT_W(OUT_W)) u_nmi (.x(mr_im), .y(mn_im), .ovf(ovf_mim));
  fxp_narrow #(.IN_W(BR_W), .OUT_W(OUT_W)) u_nbr (.x(br_re), .y(bn_re), .ovf(ovf_bre));
  fxp_narrow #(.IN_W(BR_W), .OUT_W(OUT_W)) u_nbi (.x(br_im), .y(bn_im), .ovf(ovf_bim));

  always_ff @(posedge clk) begin
    if (!rst_n || clr)  out_valid <= 1'b0;
    else if (adv)       out_valid <= v3;
  end

  always_ff @(posedge clk) begin
    if (adv) begin
      out_re <= m3 ? mn_re : bn_re;
      out_im <= m3 ? mn_im : bn_im;
    end
  end

  // Observed only by tb/assertions/fft_stage_sva.sv (removed in synthesis)
  /* verilator lint_off UNUSEDSIGNAL */
  logic dbg_ovf;
  assign dbg_ovf = v3 && (m3 ? (ovf_mre || ovf_mim) : (ovf_bre || ovf_bim));
  /* verilator lint_on UNUSEDSIGNAL */
endmodule : fft_stage

`default_nettype wire
