// kf_core.sv -- kf_accel Phase 4: skewed scratchpad, MAC lanes, BFP writeback pass, reciprocal,
// stream ops and the microcode sequencer (docs/architecture.md, docs/microcode.md).
//
// Bit-exact with python/kf_fixed.py FixedFilter (scaling "bfp", rounding "even", symmetry "upper"):
// the block test (tb/unit/tb_kf_core.sv) runs the program decoded from the same microcode words
// through the model and compares every matrix, every exponent and the counters after every step.
//
// Host port (kf_top, Phase 5, puts AXI4-Lite in front of it): word addresses of the 16 KB window,
// h_addr = byte offset >> 2. h_req is a one-cycle pulse; h_ack follows two cycles later with h_rdata.
//   0x040-0x05F DESC[0..31]   0x060-0x07F EXP[0..31]   0x080-0x0BF UCODE[0..63]
//   0x800-0xFFF MAT: id*64 + i*8 + k, reads of an upper-stored matrix reflect (i > k reads (k, i))
// Anything else answers h_err. Writes to DESC, EXP, UCODE and MAT while busy are ignored; MAT reads
// while busy return 0 (the scratchpad's addend port belongs to the sequencer then).
//
// Program check (microcode.md section 4): after any accepted write to DESC or UCODE, the next start
// first scans the program (one word per cycle, up to HALT). A bad program sets bad_program and
// done, and the step is not run. A checked program is not scanned again.
`default_nettype none

// Lint (verilator -Wall, scripts/lint.py): UNUSEDSIGNAL is off for this module. Descriptor and microcode
// words are decoded field by field (each function reads some of their bits), stream words carry W of 32
// bits, and the pipeline control struct carries fields that only some stages read.
/* verilator lint_off UNUSEDSIGNAL */
module kf_core #(
  parameter int W      = 18,
  parameter int LANES  = 4,          // 1, 2, 4 or 8
  parameter int DEPTH  = 256,        // words per bank (a power of two, >= the program's bank depth)
  parameter int G      = 2           // reciprocal guard bits
) (
  input  wire logic        clk,
  input  wire logic        rst_n,
  // control and status
  input  wire logic        start,          // one cycle: run one step (ignored while busy)
  output logic             busy,
  output logic             done,           // one cycle at the end of a step (or of a rejected start)
  input  wire logic signed [7:0] out_exp,  // exponent of the words on m_axis
  output logic [31:0]      step_count,
  output logic [31:0]      sat_count,
  input  wire logic        sat_clear,
  output logic [31:0]      cycles_last,
  output logic             diverged,       // sticky
  output logic [31:0]      div_cause,      // 7:0 cause (0 s <= 0, 1 negative diagonal, 2 exponent overflow),
                                           // 15:8 matrix id, 31:16 step count at the first event
  output logic             bad_program,    // sticky
  output logic             bad_input,      // sticky
  input  wire logic [2:0]  flags_clear,    // 0: diverged and div_cause, 1: bad_program, 2: bad_input
  // host port
  input  wire logic        h_req,
  input  wire logic        h_we,
  input  wire logic [11:0] h_addr,
  input  wire logic [31:0] h_wdata,
  output logic             h_ack,
  output logic             h_err,
  output logic [31:0]      h_rdata,
  // inputs u, z (s_axis) and the estimate (m_axis)
  input  wire logic [31:0] s_tdata,
  input  wire logic        s_tvalid,
  input  wire logic        s_tlast,
  output logic             s_tready,
  output logic [31:0]      m_tdata,
  output logic             m_tvalid,
  output logic             m_tlast,
  input  wire logic        m_tready
);
  localparam int WACC = 2 * W + 4;
  localparam int AW   = $clog2(DEPTH);
  localparam int NSTG = ((8 + LANES - 1) / LANES) * 8;     // staged elements of an 8 x 8 result
  localparam int SW   = $clog2(NSTG + 1);
  localparam int SIW  = $clog2(NSTG);                       // staging index (NSTG is a power of two)
  localparam int LBW  = (LANES > 1) ? $clog2(LANES) : 1;    // bank index
  localparam int BLW  = $clog2(WACC + 1);
  localparam int QW   = W + G + 1;
  localparam int SHW  = 10;
  localparam logic signed [W-1:0] VMAX = {1'b0, {(W-1){1'b1}}};
  localparam logic [3:0] OP_HALT = 4'd0, OP_GEMM = 4'd1, OP_RECIP = 4'd2, OP_IN = 4'd3, OP_OUT = 4'd4;

  // ------------------------------------------------------------------ descriptor, exponent, microcode
  logic [31:0]      desc [32];
  logic signed [7:0] expr [32];
  logic [31:0]      ucode [64];

  function automatic int d_base(input logic [31:0] d);  return int'(d[31:22]); endfunction
  function automatic int d_rows(input logic [31:0] d);  return int'(d[21:19]) + 1; endfunction
  function automatic int d_cols(input logic [31:0] d);  return int'(d[18:16]) + 1; endfunction
  function automatic logic d_upper(input logic [31:0] d); return d[15]; endfunction

  // a * c for a <= 7, c <= 8 (row block times columns): shifts and adds, so synthesis does not spend a DSP48
  function automatic int mul_small(input int a, input int c);
    return ((a & 1) != 0 ? c : 0) + ((a & 2) != 0 ? c << 1 : 0) + ((a & 4) != 0 ? c << 2 : 0);
  endfunction

  // element (i, k) of a matrix: bank and address, with the reflection of an upper-stored matrix
  function automatic int el_bank(input int i, input int k);
    return (i + k) % LANES;
  endfunction
  function automatic int el_addr(input logic [31:0] d, input int i, input int k);
    int r, c;
    r = i; c = k;
    if (d[15] && i > k) begin r = k; c = i; end
    return (d_base(d) + mul_small(r / LANES, d_cols(d)) + c) % DEPTH;
  endfunction

  // ------------------------------------------------------------------ scratchpad: LANES banks x 3 copies
  // copy 0: operand port, copy 1: broadcast port, copy 2: addend / single-element / host port.
  // Every copy of a bank is written together.
  logic [AW-1:0]          ra [3][LANES];
  logic signed [W-1:0]    rd [3][LANES];
  logic                   we [LANES];
  logic [AW-1:0]          wa [LANES];
  logic signed [W-1:0]    wd [LANES];

  for (genvar p = 0; p < 3; p++) begin : g_copy
    for (genvar b = 0; b < LANES; b++) begin : g_bank
      logic signed [W-1:0] mem [DEPTH];
      always_ff @(posedge clk) begin
        if (we[b]) mem[wa[b]] <= wd[b];
        rd[p][b] <= mem[ra[p][b]];
      end
    end
  end

  // ------------------------------------------------------------------ sequencer state
  typedef enum logic [4:0] {
    S_IDLE, S_CHECK, S_FETCH, S_ISSUE, S_DRAIN, S_WBSET, S_WB,
    S_RCRD, S_RCSTART, S_RCWAIT, S_IN, S_OUTRD, S_OUTWAIT, S_OUTCONV, S_OUTSEND, S_HALT, S_WBEND
  } state_t;
  state_t st;

  logic [5:0]  pc;
  logic        checked;
  logic [31:0] cyc;
  logic [31:0] dd, da, db, dD;         // descriptors of dst, a, b, addend
  logic [4:0]  id_dst, id_a;
  logic        tb_r, neg_r, sym_r, hasd_r, last_in;
  int          o_rows, o_cols, o_k;    // result rows / cols, inner dimension
  logic signed [11:0] e_c, e_new;
  logic [SHW-1:0]     sh_prod_r;       // >= 0
  logic signed [SHW-1:0] dsh_r;        // addend shift: > 0 left, < 0 right (rounded)
  logic signed [SHW-1:0] sh_wb;
  logic        over_r;
  int          i0, cc, kk;             // GEMM issue counters; IN / OUT element counters (i0, kk)
  logic        starved;                // TLAST came early: later inputs of this step are zeros

  // ------------------------------------------------------------------ program check (one word)
  function automatic logic word_ok(input logic [31:0] w);
    logic [3:0] op;
    logic [31:0] xd, xa, xb, xD;
    int ra_, ca_, rb_, cb_;
    op = w[31:28];
    xd = desc[w[27:23]]; xa = desc[w[22:18]]; xb = desc[w[16:12]]; xD = desc[w[10:6]];
    case (op)
      OP_HALT: return 1'b1;
      OP_GEMM: begin
        ra_ = d_rows(xa); ca_ = d_cols(xa);
        rb_ = w[11] ? d_cols(xb) : d_rows(xb);
        cb_ = w[11] ? d_rows(xb) : d_cols(xb);
        if (!xd[12] || !xa[12] || !xb[12] || (w[5] && !xD[12])) return 1'b0;
        if (w[17]) return 1'b0;                                       // ta = 0 in v1.0
        if (ca_ != rb_ || d_rows(xd) != ra_ || d_cols(xd) != cb_) return 1'b0;
        if (w[5] && (d_rows(xD) != ra_ || d_cols(xD) != cb_)) return 1'b0;
        if (w[3] && (!xd[15] || ra_ != cb_)) return 1'b0;             // sym: upper, square dst
        if (xd[15] && !w[3]) return 1'b0;                             // an upper dst is written by sym ops only
        if (w[27:23] == w[22:18] || w[27:23] == w[16:12]) return 1'b0;  // in place only as the addend
        return 1'b1;
      end
      OP_RECIP: return xd[12] && xa[12] && d_rows(xd) == 1 && d_cols(xd) == 1 && d_rows(xa) == 1 && d_cols(xa) == 1;
      OP_IN:    return xd[12] && xd[13] && !xd[15];
      OP_OUT:   return xa[12];
      default:  return 1'b0;
    endcase
  endfunction

  function automatic logic desc_fits(input logic [31:0] d);
    return !d[12] || (d_base(d) + mul_small((d_rows(d) + LANES - 1) / LANES, d_cols(d)) <= DEPTH);
  endfunction
  // registered: the descriptors change only through the host port, many cycles before a start
  logic descs_ok;
  always_ff @(posedge clk) begin
    logic ok;
    ok = 1'b1;
    for (int j = 0; j < 32; j++) if (!desc_fits(desc[j])) ok = 1'b0;
    descs_ok <= ok;
  end

  // ------------------------------------------------------------------ GEMM issue (addresses)
  // Lane l computes row i0 + l. Bank b holds the operand of lane (b - k) mod LANES and the addend /
  // result of lane (b - c) mod LANES (architecture.md section 4.2).
  logic [LANES-1:0] iss_mask;
  logic [AW-1:0]    addr_op [LANES], addr_ad [LANES], addr_bc;
  int               bank_bc;
  always_comb begin
    int rb_, cb_;
    for (int l = 0; l < LANES; l++)
      iss_mask[l] = (i0 + l < o_rows) && (!sym_r || i0 + l <= cc);
    for (int b = 0; b < LANES; b++) begin
      addr_op[b] = AW'(el_addr(da, i0 + ((b - kk) % LANES + LANES) % LANES, kk));
      addr_ad[b] = AW'(el_addr(dD, i0 + ((b - cc) % LANES + LANES) % LANES, cc));
    end
    rb_ = tb_r ? cc : kk;
    cb_ = tb_r ? kk : cc;
    bank_bc = el_bank(rb_, cb_);
    addr_bc = AW'(el_addr(db, rb_, cb_));
  end

  // ------------------------------------------------------------------ pipeline control
  // c1: scratchpad data out; c2: a, b registered (DSP A/B); c3: product (M); c4: accumulator (P);
  // c5: combine shifts registered; c6: sum registered -> staging.
  typedef struct packed {
    logic             v;
    logic             first;
    logic             last;
    logic [LANES-1:0] mask;
    logic [3:0]       i0;
    logic [2:0]       c;
    logic [2:0]       k;
    logic [2:0]       bbc;
  } pctl_t;
  pctl_t c1, c2, c3, c4, c5, c6;
  logic issuing;
  assign issuing = (st == S_ISSUE);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      c1 <= '0; c2 <= '0; c3 <= '0; c4 <= '0; c5 <= '0; c6 <= '0;
    end else begin
      c1.v <= issuing; c1.first <= (kk == 0); c1.last <= (kk == o_k - 1); c1.mask <= iss_mask;
      c1.i0 <= 4'(i0); c1.c <= 3'(cc); c1.k <= 3'(kk); c1.bbc <= 3'(bank_bc);
      c2 <= c1; c3 <= c2; c4 <= c3;
      c5 <= c4; c5.v <= c4.v && c4.last;
      c6 <= c5;
    end
  end

  // rotation from banks to lanes
  logic signed [W-1:0] a_l [LANES], d_l [LANES], b_bc;
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      a_l[l] = rd[0][(l + int'(c1.k)) % LANES];
      d_l[l] = rd[2][(l + int'(c1.c)) % LANES];
    end
    b_bc = rd[1][int'(c1.bbc) % LANES];
  end

  // ------------------------------------------------------------------ lanes
  function automatic logic signed [WACC-1:0] rsr(input logic signed [WACC-1:0] x, input int s_in);
    // x * 2^-s rounded half-even (s > 0), python/kf_fixed.py shift_round without sticky
    logic signed [WACC:0] q;
    logic [WACC-1:0] rem, half;
    int s;
    s = s_in;
    if (s <= 0) return x;
    if (s > WACC) s = WACC;
    q = (WACC+1)'(x >>> s);
    rem = WACC'(x) & ((WACC'(1) << s) - WACC'(1));
    half = WACC'(1) << (s - 1);
    if (s == WACC) begin
      rem = WACC'(x);
      half = WACC'(1) << (WACC - 1);
    end
    if ((rem > half) || ((rem == half) && q[0])) q = q + 1'b1;
    return WACC'(q);
  endfunction

  logic signed [W-1:0]    a_r [LANES], b_r, d2 [LANES], d3 [LANES], d4 [LANES];
  logic signed [2*W-1:0]  m_r [LANES];
  logic signed [WACC-1:0] p_r [LANES], rs_r [LANES], ad_r [LANES], sum_r [LANES];
  always_ff @(posedge clk) begin
    b_r <= b_bc;
    for (int l = 0; l < LANES; l++) begin
      a_r[l] <= a_l[l];
      d2[l] <= d_l[l]; d3[l] <= d2[l]; d4[l] <= d3[l];
      m_r[l] <= a_r[l] * b_r;
      if (c3.v) begin
        if (c3.first) p_r[l] <= neg_r ? -WACC'(m_r[l]) : WACC'(m_r[l]);
        else          p_r[l] <= neg_r ? p_r[l] - WACC'(m_r[l]) : p_r[l] + WACC'(m_r[l]);
      end
      // combine (c4 holds the finished dot product when c4.last)
      rs_r[l] <= rsr(p_r[l], int'(sh_prod_r));
      if (!hasd_r)            ad_r[l] <= '0;
      else if (dsh_r >= 0)    ad_r[l] <= WACC'(d4[l]) <<< int'(dsh_r);
      else                    ad_r[l] <= rsr(WACC'(d4[l]), -int'(dsh_r));
      sum_r[l] <= rs_r[l] + ad_r[l];
    end
  end

  // ------------------------------------------------------------------ BFP staging and running maximum
  logic signed [WACC-1:0] stg [LANES][NSTG];
  logic [LANES-1:0]       stg_mask [NSTG];
  logic [3:0]             stg_i0 [NSTG];
  logic [2:0]             stg_c [NSTG];
  logic                   stg_sticky;          // the reciprocal's remainder (lane 0, entry 0)
  logic [SW-1:0]          n_stg, wb_idx;
  logic [BLW-1:0]         bmax;
  logic [BLW-1:0]         bl6 [LANES];
  for (genvar l = 0; l < LANES; l++) begin : g_bl
    kf_blen #(.WI(WACC)) u_bl (.v(sum_r[l]), .bl(bl6[l]));
  end

  // ------------------------------------------------------------------ reciprocal
  logic rc_start, rc_done, rc_sticky, rc_bad, rc_bad_r;
  logic [QW-1:0] rc_q;
  logic [$clog2(W)-1:0] rc_c;
  logic signed [W-1:0] rc_s;
  logic [BLW-1:0] rc_bl;
  /* verilator lint_off PINCONNECTEMPTY */
  kf_recip #(.W(W), .G(G)) u_recip (.clk(clk), .rst_n(rst_n), .start(rc_start), .s(rc_s), .busy(),
                                    .done(rc_done), .q(rc_q), .sticky(rc_sticky), .c(rc_c), .bad(rc_bad));
  /* verilator lint_on PINCONNECTEMPTY */
  kf_blen #(.WI(WACC)) u_rcbl (.v(WACC'(rc_q)), .bl(rc_bl));

  // ------------------------------------------------------------------ writeback pass (and OUT)
  logic signed [W-1:0] wbv [LANES];
  logic                wbs [LANES];
  // the writeback units read registers (wbr_*), loaded by the pass (S_WB) or by OUT (S_OUTWAIT): the staging
  // read, the barrel shift with rounding and the rotation into the banks are three separate cycles (N18)
  logic signed [WACC-1:0] wb_in [LANES];
  logic signed [SHW-1:0]  wb_sh [LANES];
  logic                   wb_sticky [LANES];
  logic signed [W-1:0]    out_src;
  logic signed [WACC-1:0] wbr_acc [LANES];
  logic signed [SHW-1:0]  wbr_sh, out_sh_r;
  logic                   wbr_sticky, wbr_v, out_sat_r;
  logic [LANES-1:0]       wbr_mask;
  logic [3:0]             wbr_i0;
  logic [2:0]             wbr_c;
  for (genvar l = 0; l < LANES; l++) begin : g_wb
    kf_writeback #(.W(W), .SHW(SHW)) u_wb (.acc(wb_in[l]), .sh(wb_sh[l]), .trunc(1'b0), .sticky(wb_sticky[l]),
                                           .v(wbv[l]), .sat(wbs[l]));
  end
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      wb_in[l] = wbr_acc[l];
      wb_sh[l] = wbr_sh;
      wb_sticky[l] = (l == 0) && wbr_sticky;
    end
  end

  // pass registers (one cycle between the writeback and the scratchpad write)
  logic             pw_v;
  logic [LANES-1:0] pw_we;
  logic [AW-1:0]    pw_addr;
  logic signed [W-1:0] pw_d [LANES];       // indexed by bank
  int               pw_sat_n;
  logic             pw_neg_diag;

  // ------------------------------------------------------------------ host port
  logic [1:0]  h_ph;
  logic        h_we_r;
  logic [11:0] h_a;
  logic [31:0] h_wd;
  logic        h_mat_ok;
  logic [AW-1:0] h_maddr;
  int          h_mbank;
  logic [4:0]  h_id;
  int          h_i, h_k;
  always_comb begin
    h_id = h_a[10:6]; h_i = int'(h_a[5:3]); h_k = int'(h_a[2:0]);
    h_mat_ok = h_a[11] && desc[h_id][12] && h_i < d_rows(desc[h_id]) && h_k < d_cols(desc[h_id]);
    h_mbank = el_bank(h_i, h_k);
    h_maddr = AW'(el_addr(desc[h_id], h_i, h_k));
  end
  logic [LBW-1:0] h_rbank;

  // ------------------------------------------------------------------ scratchpad port muxes
  logic [AW-1:0] seq_raddr;            // RECIP / OUT single-element read (copy 2)
  int            seq_rbank;
  logic          in_we;
  logic [AW-1:0] in_addr;
  int            in_bank;
  logic signed [W-1:0] in_data;
  always_comb begin
    for (int b = 0; b < LANES; b++) begin
      ra[0][b] = addr_op[b];
      ra[1][b] = addr_bc;
      if (st == S_ISSUE)                          ra[2][b] = addr_ad[b];
      else if (st == S_RCRD || st == S_OUTRD)     ra[2][b] = seq_raddr;
      else                                        ra[2][b] = h_maddr;
      if (pw_v) begin
        we[b] = pw_we[b]; wa[b] = pw_addr; wd[b] = pw_d[b];
      end else if (in_we) begin
        we[b] = (b == in_bank); wa[b] = in_addr; wd[b] = in_data;
      end else begin
        we[b] = (h_ph == 2'd1) && h_we_r && h_mat_ok && !busy && (b == h_mbank);
        wa[b] = h_maddr; wd[b] = W'(h_wd);
      end
    end
  end

  // IN: element (i0, kk) of dst, row-major
  always_comb begin
    in_bank = el_bank(i0, kk);
    in_addr = AW'(el_addr(dd, i0, kk));
    in_data = starved ? '0 : W'(s_tdata);
    in_we = (st == S_IN) && (starved || s_tvalid);
  end
  assign s_tready = (st == S_IN) && !starved;

  // RECIP / OUT reads
  always_comb begin
    if (st == S_RCRD) begin
      seq_rbank = 0; seq_raddr = AW'(el_addr(da, 0, 0));
    end else begin
      seq_rbank = el_bank(i0, kk); seq_raddr = AW'(el_addr(da, i0, kk));
    end
  end
  logic [LBW-1:0] seq_rbank_r;
  assign rc_s = rd[2][seq_rbank_r];
  assign rc_start = (st == S_RCSTART);
  assign out_src = rd[2][seq_rbank_r];

  // ------------------------------------------------------------------ sequencer
  assign busy = (st != S_IDLE);

  task automatic flag_div(input logic [7:0] cause, input logic [4:0] id);
    diverged <= 1'b1;
    if (!diverged) div_cause <= {step_count[15:0], 3'b0, id, cause};
  endtask

  // writeback shift and new exponent from the running maximum (architecture.md section 3.3)
  task automatic wb_setup();
    int sh, en;
    sh = (bmax > 0) ? int'(bmax) - (W - 1) : 0;
    en = int'(e_c) + sh;
    over_r <= 1'b0;
    if (en > 127) begin sh = 127 - int'(e_c); over_r <= 1'b1; end
    else if (en < -128) sh = -128 - int'(e_c);
    sh_wb <= SHW'(sh);
    e_new <= 12'(int'(e_c) + sh);
    wb_idx <= '0;
  endtask

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= S_IDLE; pc <= '0; checked <= 1'b0; cyc <= '0; done <= 1'b0;
      step_count <= '0; sat_count <= '0; cycles_last <= '0;
      diverged <= 1'b0; div_cause <= '0; bad_program <= 1'b0; bad_input <= 1'b0;
      h_ph <= '0; h_ack <= 1'b0; h_err <= 1'b0; h_rdata <= '0;
      m_tvalid <= 1'b0; m_tlast <= 1'b0; m_tdata <= '0;
      pw_v <= 1'b0; wbr_v <= 1'b0; out_sat_r <= 1'b0; n_stg <= '0; wb_idx <= '0; bmax <= '0; starved <= 1'b0;
      i0 <= 0; cc <= 0; kk <= 0; stg_sticky <= 1'b0; rc_bad_r <= 1'b0;
      for (int j = 0; j < 32; j++) begin desc[j] <= '0; expr[j] <= '0; end
    end else begin
      done <= 1'b0;
      h_ack <= 1'b0;
      wbr_v <= 1'b0;
      if (sat_clear) sat_count <= '0;
      if (flags_clear[0]) begin diverged <= 1'b0; div_cause <= '0; end
      if (flags_clear[1]) bad_program <= 1'b0;
      if (flags_clear[2]) bad_input <= 1'b0;
      if (st != S_IDLE && st != S_CHECK) cyc <= cyc + 1;

      // ---- host port: phase 1 decodes and writes / starts the MAT read, phase 2 answers
      if (h_req && h_ph == 2'd0) begin
        h_ph <= 2'd1; h_we_r <= h_we; h_a <= h_addr; h_wd <= h_wdata;
      end else if (h_ph == 2'd1) begin
        h_ph <= 2'd2;
        h_rbank <= LBW'(h_mbank);
        h_err <= 1'b0;
        if (h_a >= 12'h040 && h_a < 12'h060) begin
          if (h_we_r && !busy) begin desc[h_a[4:0]] <= h_wd; checked <= 1'b0; end
          h_rdata <= desc[h_a[4:0]];
        end else if (h_a >= 12'h060 && h_a < 12'h080) begin
          if (h_we_r && !busy) expr[h_a[4:0]] <= h_wd[7:0];
          h_rdata <= {{24{expr[h_a[4:0]][7]}}, expr[h_a[4:0]]};
        end else if (h_a >= 12'h080 && h_a < 12'h0C0) begin
          if (h_we_r && !busy) begin ucode[h_a[5:0]] <= h_wd; checked <= 1'b0; end
          h_rdata <= ucode[h_a[5:0]];
        end else if (!h_a[11]) begin
          h_err <= 1'b1; h_rdata <= '0;
        end
      end else if (h_ph == 2'd2) begin
        h_ph <= 2'd0; h_ack <= 1'b1;
        if (h_a[11]) h_rdata <= (h_mat_ok && !busy) ? {{(32-W){rd[2][h_rbank][W-1]}}, rd[2][h_rbank]} : '0;
      end

      // ---- writeback pass, second register stage: write the scratchpad, count, check
      if (pw_v) begin
        pw_v <= 1'b0;
        sat_count <= sat_count + 32'(pw_sat_n);
        if (pw_neg_diag) flag_div(8'd1, id_dst);
      end

      case (st)
        S_IDLE: if (start) begin
          pc <= '0; cyc <= '0; starved <= 1'b0;
          st <= checked ? S_FETCH : S_CHECK;
        end

        S_CHECK: begin
          if (!descs_ok || !word_ok(ucode[pc]) || (pc == 6'd63 && ucode[pc][31:28] != OP_HALT)) begin
            bad_program <= 1'b1; done <= 1'b1; st <= S_IDLE;
          end else if (ucode[pc][31:28] == OP_HALT) begin
            checked <= 1'b1; pc <= '0; st <= S_FETCH;
          end else pc <= pc + 1'b1;
        end

        S_FETCH: begin
          // decode and the operation's exponents in one cycle (architecture.md section 3.2)
          logic [31:0] w;
          int ea, ec, eD;
          w = ucode[pc];
          id_dst <= w[27:23]; id_a <= w[22:18];
          dd <= desc[w[27:23]]; da <= desc[w[22:18]]; db <= desc[w[16:12]]; dD <= desc[w[10:6]];
          tb_r <= w[11]; hasd_r <= w[5]; neg_r <= w[4]; sym_r <= w[3];
          last_in <= w[22];
          ea = int'(expr[w[22:18]]) + int'(expr[w[16:12]]);
          eD = int'(expr[w[10:6]]);
          ec = (w[5] && (eD - (W + 3) > ea)) ? eD - (W + 3) : ea;
          e_c <= 12'(ec);
          sh_prod_r <= SHW'(ec - ea);
          dsh_r <= SHW'(eD - ec);
          o_rows <= d_rows(desc[w[27:23]]); o_cols <= d_cols(desc[w[27:23]]); o_k <= d_cols(desc[w[22:18]]);
          i0 <= 0; cc <= 0; kk <= 0;
          n_stg <= '0; bmax <= '0; stg_sticky <= 1'b0; rc_bad_r <= 1'b0;
          case (w[31:28])
            OP_GEMM:  st <= S_ISSUE;
            OP_RECIP: st <= S_RCRD;
            OP_IN:    st <= S_IN;
            OP_OUT:   st <= S_OUTRD;
            default:  st <= S_HALT;
          endcase
        end

        S_ISSUE: begin
          if (kk + 1 < o_k) kk <= kk + 1;
          else begin
            kk <= 0;
            if (cc + 1 < o_cols) cc <= cc + 1;
            else if (i0 + LANES < o_rows) begin
              i0 <= i0 + LANES;
              cc <= sym_r ? i0 + LANES : 0;
            end else st <= S_DRAIN;
          end
        end

        S_DRAIN: if (!c1.v && !c2.v && !c3.v && !c4.v && !c5.v && !c6.v) begin wb_setup(); st <= S_WB; end

        S_WBSET: begin wb_setup(); st <= S_WB; end

        S_WB: begin
          // pass, first stage: one staged (row block, column) into the writeback registers
          for (int l = 0; l < LANES; l++) wbr_acc[l] <= stg[l][wb_idx[SIW-1:0]];
          wbr_sh <= sh_wb; wbr_sticky <= stg_sticky; wbr_v <= 1'b1;
          wbr_mask <= stg_mask[wb_idx[SIW-1:0]]; wbr_i0 <= stg_i0[wb_idx[SIW-1:0]]; wbr_c <= stg_c[wb_idx[SIW-1:0]];
          wb_idx <= wb_idx + 1'b1;
          // an exponent overflow is known before the pass: report it before any diagonal check of this op
          if (wb_idx == '0 && over_r) flag_div(8'd2, id_dst);
          if (wb_idx + 1 == n_stg) begin
            expr[id_dst] <= 8'(e_new);
            st <= S_WBEND;
          end
        end

        // the last element is in the second stage now; its scratchpad write happens during the next FETCH,
        // before any read of the next operation
        S_WBEND: begin pc <= pc + 1'b1; st <= S_FETCH; end

        // ---- reciprocal: read s, divide, then the writeback pass of one element
        S_RCRD: begin seq_rbank_r <= '0; st <= S_RCSTART; end
        S_RCSTART: st <= S_RCWAIT;          // rc_start is combinational here, while rd holds s
        S_RCWAIT: if (rc_done) begin
          stg[0][0] <= WACC'(rc_q);
          stg_mask[0] <= LANES'(1);
          stg_i0[0] <= '0; stg_c[0] <= '0;
          stg_sticky <= rc_sticky;
          n_stg <= SW'(1);
          bmax <= rc_bl;
          e_c <= 12'(int'(rc_c) - int'(expr[id_a]) - (2 * W - 2 + G));
          rc_bad_r <= rc_bad;
          if (rc_bad) flag_div(8'd0, id_a);
          st <= S_WBSET;
        end

        // ---- IN: one element per word (zeros after an early TLAST)
        S_IN: if (starved || s_tvalid) begin
          logic lastel;
          lastel = (i0 + 1 == d_rows(dd)) && (kk + 1 == d_cols(dd));
          if (!starved) begin
            if (s_tlast && !(lastel && last_in)) begin bad_input <= 1'b1; starved <= 1'b1; end
            if (!s_tlast && lastel && last_in) bad_input <= 1'b1;
          end
          if (kk + 1 < d_cols(dd)) kk <= kk + 1;
          else begin
            kk <= 0;
            if (i0 + 1 < d_rows(dd)) i0 <= i0 + 1;
            else begin pc <= pc + 1'b1; st <= S_FETCH; end
          end
        end

        // ---- OUT: read, convert to OUT_EXP, send
        S_OUTRD: begin
          seq_rbank_r <= LBW'(seq_rbank);
          out_sh_r <= SHW'(int'(out_exp) - int'(expr[id_a]));
          st <= S_OUTWAIT;
        end
        S_OUTWAIT: begin
          wbr_acc[0] <= WACC'(out_src); wbr_sh <= out_sh_r; wbr_sticky <= 1'b0;
          st <= S_OUTCONV;
        end
        S_OUTCONV: begin
          m_tdata <= {{(32-W){wbv[0][W-1]}}, wbv[0]};
          m_tlast <= (i0 + 1 == d_rows(da)) && (kk + 1 == d_cols(da));
          m_tvalid <= 1'b1;
          out_sat_r <= wbs[0];              // counted next cycle, off the writeback path
          st <= S_OUTSEND;
        end
        S_OUTSEND: if (m_tready) begin
          m_tvalid <= 1'b0;
          m_tlast <= 1'b0;                  // TLAST only with TVALID (AXI4-Stream checker)
          if (kk + 1 < d_cols(da)) begin kk <= kk + 1; st <= S_OUTRD; end
          else if (i0 + 1 < d_rows(da)) begin kk <= 0; i0 <= i0 + 1; st <= S_OUTRD; end
          else begin pc <= pc + 1'b1; st <= S_FETCH; end
        end

        S_HALT: begin
          step_count <= step_count + 1;
          cycles_last <= cyc;
          done <= 1'b1;
          st <= S_IDLE;
        end
        default: st <= S_IDLE;
      endcase

      if (out_sat_r) begin sat_count <= sat_count + 1; out_sat_r <= 1'b0; end

      // ---- pass, second stage: writeback results rotated to the banks, counted, checked
      if (wbr_v) begin
        int ii, cl, ns;
        logic nd;
        ii = int'(wbr_i0); cl = int'(wbr_c);
        ns = 0; nd = 1'b0;
        for (int b = 0; b < LANES; b++) begin
          int l;
          l = ((b - cl) % LANES + LANES) % LANES;
          pw_we[b] <= wbr_mask[l];
          pw_d[b] <= (rc_bad_r && l == 0) ? VMAX : wbv[l];
        end
        for (int l = 0; l < LANES; l++) begin
          if (wbr_mask[l] && wbs[l]) ns++;
          if (wbr_mask[l] && dd[14] && ii + l == cl && wbv[l][W-1] && !(rc_bad_r && l == 0)) nd = 1'b1;
        end
        pw_addr <= AW'(el_addr(dd, ii, cl));
        pw_sat_n <= ns; pw_neg_diag <= nd;
        pw_v <= 1'b1;
      end

      // ---- staging writes from the lanes (c6) and the running maximum
      if (c6.v) begin
        logic [BLW-1:0] mx;
        mx = bmax;
        for (int l = 0; l < LANES; l++) begin
          stg[l][n_stg[SIW-1:0]] <= sum_r[l];
          if (c6.mask[l] && bl6[l] > mx) mx = bl6[l];
        end
        bmax <= mx;
        stg_mask[n_stg[SIW-1:0]] <= c6.mask;
        stg_i0[n_stg[SIW-1:0]] <= c6.i0;
        stg_c[n_stg[SIW-1:0]] <= c6.c;
        n_stg <= n_stg + 1'b1;
      end
    end
  end
endmodule
/* verilator lint_on UNUSEDSIGNAL */

`default_nettype wire
