// axi4_xbar.sv -- AXI4 crossbar, NM masters x NS slaves (rv_fft_soc v2.2; built 2 x 2).
//
// Project 7 plan section 2.8 (Project 5's listed future work):
//   * Each slave has its own round-robin arbiter for AW and one for AR, granting one burst at a time
//     (a granted request is held until its handshake: AXI forbids changing a presented address).
//   * W follows the AW grant order at every slave, so the W beats of different bursts are never
//     interleaved; a master's W beats go to the slave its oldest unfinished AW went to. W presented before
//     its AW waits (WREADY low), which AXI allows.
//   * The master index is prepended to the ID on the slave side (slave ID width ID_W + log2 NM), and B / R
//     are routed back by it. Each master's R and B are arbitrated round-robin among the slaves; an R
//     burst is not interleaved with another (the grant holds until RLAST).
//   * Same-ID ordering: a master may have one ID outstanding at only one slave at a time (reads and
//     writes tracked separately). A new request with that ID to another slave waits until the earlier
//     ones complete, so responses with one ID can never overtake each other (AXI4 A5.3).
//   * An address that no slave decodes goes to an internal default slave: writes take their W beats and
//     answer DECERR; reads return LEN + 1 beats of zero with DECERR.
// Slave s decodes addresses with (addr & SLV_MASK[s]) == SLV_BASE[s]; the first match wins.
// AxLOCK, AxCACHE, AxPROT, AxQOS, AxREGION are not carried (nothing in the SoC drives them).
`default_nettype none

module axi4_xbar #(
  parameter int NM = 2,
  parameter int NS = 2,
  parameter int ID_W = 1,                              // master-side ID bits
  parameter logic [NS*32-1:0] SLV_BASE = {32'h9000_0000, 32'h0001_0000},   // slave s in bits [32*s +: 32]
  parameter logic [NS*32-1:0] SLV_MASK = {32'hF000_0000, 32'hFFFF_C000},
  parameter int MAX_OUT = 15,                          // outstanding bursts per master and ID, each direction
  localparam int MI_W = (NM > 1) ? $clog2(NM) : 1,
  localparam int SID_W = ID_W + MI_W                   // slave-side ID bits
) (
  input  wire logic                clk,
  input  wire logic                rst_n,
  // slave ports (from masters)
  input  wire logic [ID_W-1:0]     s_awid    [NM],
  input  wire logic [31:0]         s_awaddr  [NM],
  input  wire logic [7:0]          s_awlen   [NM],
  input  wire logic [2:0]          s_awsize  [NM],
  input  wire logic [1:0]          s_awburst [NM],
  input  wire logic                s_awvalid [NM],
  output logic                     s_awready [NM],
  input  wire logic [31:0]         s_wdata   [NM],
  input  wire logic [3:0]          s_wstrb   [NM],
  input  wire logic                s_wlast   [NM],
  input  wire logic                s_wvalid  [NM],
  output logic                     s_wready  [NM],
  output logic [ID_W-1:0]          s_bid     [NM],
  output logic [1:0]               s_bresp   [NM],
  output logic                     s_bvalid  [NM],
  input  wire logic                s_bready  [NM],
  input  wire logic [ID_W-1:0]     s_arid    [NM],
  input  wire logic [31:0]         s_araddr  [NM],
  input  wire logic [7:0]          s_arlen   [NM],
  input  wire logic [2:0]          s_arsize  [NM],
  input  wire logic [1:0]          s_arburst [NM],
  input  wire logic                s_arvalid [NM],
  output logic                     s_arready [NM],
  output logic [ID_W-1:0]          s_rid     [NM],
  output logic [31:0]              s_rdata   [NM],
  output logic [1:0]               s_rresp   [NM],
  output logic                     s_rlast   [NM],
  output logic                     s_rvalid  [NM],
  input  wire logic                s_rready  [NM],
  // master ports (to slaves)
  output logic [SID_W-1:0]         m_awid    [NS],
  output logic [31:0]              m_awaddr  [NS],
  output logic [7:0]               m_awlen   [NS],
  output logic [2:0]               m_awsize  [NS],
  output logic [1:0]               m_awburst [NS],
  output logic                     m_awvalid [NS],
  input  wire logic                m_awready [NS],
  output logic [31:0]              m_wdata   [NS],
  output logic [3:0]               m_wstrb   [NS],
  output logic                     m_wlast   [NS],
  output logic                     m_wvalid  [NS],
  input  wire logic                m_wready  [NS],
  input  wire logic [SID_W-1:0]    m_bid     [NS],
  input  wire logic [1:0]          m_bresp   [NS],
  input  wire logic                m_bvalid  [NS],
  output logic                     m_bready  [NS],
  output logic [SID_W-1:0]         m_arid    [NS],
  output logic [31:0]              m_araddr  [NS],
  output logic [7:0]               m_arlen   [NS],
  output logic [2:0]               m_arsize  [NS],
  output logic [1:0]               m_arburst [NS],
  output logic                     m_arvalid [NS],
  input  wire logic                m_arready [NS],
  input  wire logic [SID_W-1:0]    m_rid     [NS],
  input  wire logic [31:0]         m_rdata   [NS],
  input  wire logic [1:0]          m_rresp   [NS],
  input  wire logic                m_rlast   [NS],
  input  wire logic                m_rvalid  [NS],
  output logic                     m_rready  [NS]
);
  localparam int NT = NS + 1;                          // targets: the slaves and the default (DECERR) slave
  localparam int T_W = $clog2(NT + 1);
  localparam int NID = 1 << ID_W;
  localparam int FD = 4;                               // W routing FIFO depth (bursts in flight per master / slave)
  localparam int C_W = $clog2(MAX_OUT + 1);
  localparam logic [T_W-1:0] DEF = T_W'(NS);
  localparam int SI_W = (NS > 1) ? $clog2(NS) : 1;     // slave-port index bits
  localparam int QI_W = $clog2(FD);                    // FIFO slot index bits
  localparam int N_W = $clog2(FD + 1);                 // FIFO occupancy bits

  function automatic logic [T_W-1:0] decode(logic [31:0] a);
    for (int s = 0; s < NS; s++)
      if ((a & SLV_MASK[32 * s +: 32]) == SLV_BASE[32 * s +: 32]) return T_W'(s);
    return DEF;
  endfunction

  // round-robin: the first requester at or after ptr
  function automatic logic [MI_W:0] rr_pick(logic [NM-1:0] req, logic [MI_W-1:0] ptr);   // {found, index}
    for (int k = 0; k < NM; k++) begin
      logic [MI_W-1:0] i = MI_W'((int'(ptr) + k) % NM);
      if (req[i]) return {1'b1, i};
    end
    return '0;
  endfunction

  function automatic logic [T_W:0] rr_pick_t(logic [NT-1:0] req, logic [T_W-1:0] ptr);
    for (int k = 0; k < NT; k++) begin
      logic [T_W-1:0] i = T_W'((int'(ptr) + k) % NT);
      if (req[i]) return {1'b1, i};
    end
    return '0;
  endfunction

  // default slave's AXI side (index NS in the target arrays below)
  logic             d_awready, d_wready, d_bvalid, d_arready, d_rvalid, d_rlast;
  logic [SID_W-1:0] d_bid, d_rid;

  // target-indexed views (slaves 0 .. NS-1, then the default slave)
  logic             t_awready [NT], t_wready [NT], t_bvalid [NT], t_arready [NT], t_rvalid [NT], t_rlast [NT];
  logic [SID_W-1:0] t_bid [NT], t_rid [NT];
  logic [1:0]       t_bresp [NT], t_rresp [NT];
  logic [31:0]      t_rdata [NT];
  always_comb begin
    for (int s = 0; s < NS; s++) begin
      t_awready[s] = m_awready[s]; t_wready[s] = m_wready[s]; t_arready[s] = m_arready[s];
      t_bvalid[s] = m_bvalid[s]; t_bid[s] = m_bid[s]; t_bresp[s] = m_bresp[s];
      t_rvalid[s] = m_rvalid[s]; t_rid[s] = m_rid[s]; t_rresp[s] = m_rresp[s]; t_rdata[s] = m_rdata[s];
      t_rlast[s] = m_rlast[s];
    end
    t_awready[NS] = d_awready; t_wready[NS] = d_wready; t_arready[NS] = d_arready;
    t_bvalid[NS] = d_bvalid; t_bid[NS] = d_bid; t_bresp[NS] = 2'b11;
    t_rvalid[NS] = d_rvalid; t_rid[NS] = d_rid; t_rresp[NS] = 2'b11; t_rdata[NS] = 32'h0; t_rlast[NS] = d_rlast;
  end

  // ------------------------------------------------------------------ same-ID ordering state
  logic [C_W-1:0] wcnt [NM][NID], rcnt [NM][NID];
  logic [T_W-1:0] wslv [NM][NID], rslv [NM][NID];
  logic [T_W-1:0] aw_t [NM], ar_t [NM];
  logic [NM-1:0]  aw_ok, ar_ok;
  always_comb
    for (int m = 0; m < NM; m++) begin
      aw_t[m] = decode(s_awaddr[m]);
      ar_t[m] = decode(s_araddr[m]);
      aw_ok[m] = (wcnt[m][s_awid[m]] == 0 || wslv[m][s_awid[m]] == aw_t[m]) && wcnt[m][s_awid[m]] != C_W'(MAX_OUT);
      ar_ok[m] = (rcnt[m][s_arid[m]] == 0 || rslv[m][s_arid[m]] == ar_t[m]) && rcnt[m][s_arid[m]] != C_W'(MAX_OUT);
    end

  // ------------------------------------------------------------------ W routing FIFOs
  // wr_q[m]: targets of master m's accepted AWs whose last W beat has not passed (oldest first)
  // wo_q[t]: masters of target t's accepted AWs whose last W beat has not passed
  logic [T_W-1:0]  wr_q [NM][FD];
  logic [N_W-1:0] wr_n [NM];
  logic [MI_W-1:0] wo_q [NT][FD];
  logic [N_W-1:0] wo_n [NT];

  // ------------------------------------------------------------------ AW arbitration (per target)
  logic [MI_W-1:0] aw_ptr [NT], aw_gnt [NT];
  logic [NT-1:0]   aw_lock;                            // a granted AW is presented and not yet accepted
  logic [NT-1:0]   aw_hs;                              // handshake at target t this cycle
  logic [MI_W-1:0] aw_win [NT];
  logic [NT-1:0]   aw_have;
  always_comb
    for (int t = 0; t < NT; t++) begin
      logic [NM-1:0] req;
      logic [MI_W:0] p;
      for (int m = 0; m < NM; m++)
        req[m] = s_awvalid[m] && aw_t[m] == T_W'(t) && aw_ok[m] && 32'(wr_n[m]) < FD && 32'(wo_n[t]) < FD;
      p = rr_pick(req, aw_ptr[t]);
      aw_have[t] = aw_lock[t] ? 1'b1 : p[MI_W];
      aw_win[t] = aw_lock[t] ? aw_gnt[t] : p[MI_W-1:0];
    end

  always_comb begin
    for (int m = 0; m < NM; m++) s_awready[m] = 1'b0;
    for (int t = 0; t < NT; t++) begin
      aw_hs[t] = aw_have[t] && s_awvalid[aw_win[t]] && t_awready[t];
      if (aw_have[t] && t_awready[t]) s_awready[aw_win[t]] = 1'b1;
    end
    for (int s = 0; s < NS; s++) begin
      m_awvalid[s] = aw_have[s] && s_awvalid[aw_win[s]];
      m_awid[s]    = {aw_win[s], s_awid[aw_win[s]]};
      m_awaddr[s]  = s_awaddr[aw_win[s]];
      m_awlen[s]   = s_awlen[aw_win[s]];
      m_awsize[s]  = s_awsize[aw_win[s]];
      m_awburst[s] = s_awburst[aw_win[s]];
    end
  end

  // ------------------------------------------------------------------ AR arbitration (per target)
  logic [MI_W-1:0] ar_ptr [NT], ar_gnt [NT];
  logic [NT-1:0]   ar_lock, ar_hs, ar_have;
  logic [MI_W-1:0] ar_win [NT];
  always_comb
    for (int t = 0; t < NT; t++) begin
      logic [NM-1:0] req;
      logic [MI_W:0] p;
      for (int m = 0; m < NM; m++) req[m] = s_arvalid[m] && ar_t[m] == T_W'(t) && ar_ok[m];
      p = rr_pick(req, ar_ptr[t]);
      ar_have[t] = ar_lock[t] ? 1'b1 : p[MI_W];
      ar_win[t] = ar_lock[t] ? ar_gnt[t] : p[MI_W-1:0];
    end

  always_comb begin
    for (int m = 0; m < NM; m++) s_arready[m] = 1'b0;
    for (int t = 0; t < NT; t++) begin
      ar_hs[t] = ar_have[t] && s_arvalid[ar_win[t]] && t_arready[t];
      if (ar_have[t] && t_arready[t]) s_arready[ar_win[t]] = 1'b1;
    end
    for (int s = 0; s < NS; s++) begin
      m_arvalid[s] = ar_have[s] && s_arvalid[ar_win[s]];
      m_arid[s]    = {ar_win[s], s_arid[ar_win[s]]};
      m_araddr[s]  = s_araddr[ar_win[s]];
      m_arlen[s]   = s_arlen[ar_win[s]];
      m_arsize[s]  = s_arsize[ar_win[s]];
      m_arburst[s] = s_arburst[ar_win[s]];
    end
  end

  // ------------------------------------------------------------------ W: master m -> head of wr_q[m], if m heads that target's wo_q
  logic [NM-1:0] w_go;                                 // master m's W beat is routed this cycle
  logic [T_W-1:0] w_dst [NM];
  logic [NT-1:0] w_last_hs;                            // a last W beat passed to target t
  always_comb begin
    for (int s = 0; s < NS; s++) begin
      m_wvalid[s] = 1'b0; m_wdata[s] = '0; m_wstrb[s] = '0; m_wlast[s] = 1'b0;
    end
    for (int t = 0; t < NT; t++) w_last_hs[t] = 1'b0;
    for (int m = 0; m < NM; m++) begin
      w_dst[m] = wr_q[m][0];
      w_go[m] = wr_n[m] != 0 && wo_n[w_dst[m]] != 0 && wo_q[w_dst[m]][0] == MI_W'(m);
      s_wready[m] = w_go[m] && t_wready[w_dst[m]];
      if (w_go[m] && w_dst[m] != DEF) begin
        m_wvalid[SI_W'(w_dst[m])] = s_wvalid[m];
        m_wdata[SI_W'(w_dst[m])]  = s_wdata[m];
        m_wstrb[SI_W'(w_dst[m])]  = s_wstrb[m];
        m_wlast[SI_W'(w_dst[m])]  = s_wlast[m];
      end
      if (w_go[m] && s_wvalid[m] && s_wready[m] && s_wlast[m]) w_last_hs[w_dst[m]] = 1'b1;
    end
  end

  // ------------------------------------------------------------------ B and R back to masters
  logic [T_W-1:0] b_ptr [NM], r_ptr [NM], r_gnt [NM], b_gnt [NM];
  logic [NM-1:0]  r_lock, b_lock;                     // a presented response is held until its handshake
  logic [T_W-1:0] b_win [NM], r_win [NM];
  logic [NM-1:0]  b_have, r_have;
  logic [NT-1:0]  t_bready, t_rready;
  always_comb begin
    for (int t = 0; t < NT; t++) begin t_bready[t] = 1'b0; t_rready[t] = 1'b0; end
    for (int m = 0; m < NM; m++) begin
      logic [NT-1:0] breq, rreq;
      logic [T_W:0] p;
      for (int t = 0; t < NT; t++) begin
        breq[t] = t_bvalid[t] && t_bid[t][SID_W-1 -: MI_W] == MI_W'(m);
        rreq[t] = t_rvalid[t] && t_rid[t][SID_W-1 -: MI_W] == MI_W'(m);
      end
      p = rr_pick_t(breq, b_ptr[m]);
      b_have[m] = b_lock[m] ? 1'b1 : p[T_W];
      b_win[m] = b_lock[m] ? b_gnt[m] : p[T_W-1:0];
      p = rr_pick_t(rreq, r_ptr[m]);
      r_have[m] = r_lock[m] ? 1'b1 : p[T_W];
      r_win[m] = r_lock[m] ? r_gnt[m] : p[T_W-1:0];
      s_bvalid[m] = b_have[m];
      s_bid[m]    = t_bid[b_win[m]][ID_W-1:0];
      s_bresp[m]  = t_bresp[b_win[m]];
      // the beat must be this master's even while the grant is held (a slave may interleave R bursts)
      s_rvalid[m] = r_have[m] && t_rvalid[r_win[m]] && t_rid[r_win[m]][SID_W-1 -: MI_W] == MI_W'(m);
      s_rid[m]    = t_rid[r_win[m]][ID_W-1:0];
      s_rdata[m]  = t_rdata[r_win[m]];
      s_rresp[m]  = t_rresp[r_win[m]];
      s_rlast[m]  = t_rlast[r_win[m]];
      if (b_have[m]) t_bready[b_win[m]] = s_bready[m];
      if (r_have[m] && t_rid[r_win[m]][SID_W-1 -: MI_W] == MI_W'(m)) t_rready[r_win[m]] = s_rready[m];
    end
    for (int s = 0; s < NS; s++) begin m_bready[s] = t_bready[s]; m_rready[s] = t_rready[s]; end
  end

  // ------------------------------------------------------------------ state
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int t = 0; t < NT; t++) begin
        aw_ptr[t] <= '0; aw_gnt[t] <= '0; ar_ptr[t] <= '0; ar_gnt[t] <= '0; wo_n[t] <= '0;
        for (int k = 0; k < FD; k++) wo_q[t][k] <= '0;
      end
      aw_lock <= '0; ar_lock <= '0; r_lock <= '0; b_lock <= '0;
      for (int m = 0; m < NM; m++) begin
        wr_n[m] <= '0; b_ptr[m] <= '0; r_ptr[m] <= '0; r_gnt[m] <= '0; b_gnt[m] <= '0;
        for (int k = 0; k < FD; k++) wr_q[m][k] <= '0;
        for (int i = 0; i < NID; i++) begin wcnt[m][i] <= '0; rcnt[m][i] <= '0; wslv[m][i] <= '0; rslv[m][i] <= '0; end
      end
    end else begin
      // AW / AR grant locks and round-robin pointers
      for (int t = 0; t < NT; t++) begin
        if (aw_hs[t]) begin aw_lock[t] <= 1'b0; aw_ptr[t] <= MI_W'((int'(aw_win[t]) + 1) % NM); end
        else if (aw_have[t] && s_awvalid[aw_win[t]]) begin aw_lock[t] <= 1'b1; aw_gnt[t] <= aw_win[t]; end
        if (ar_hs[t]) begin ar_lock[t] <= 1'b0; ar_ptr[t] <= MI_W'((int'(ar_win[t]) + 1) % NM); end
        else if (ar_have[t] && s_arvalid[ar_win[t]]) begin ar_lock[t] <= 1'b1; ar_gnt[t] <= ar_win[t]; end
      end
      // W routing FIFOs: push on AW handshake, pop on the last W beat
      for (int t = 0; t < NT; t++) begin
        logic [N_W-1:0] n;
        n = wo_n[t];
        if (w_last_hs[t]) begin
          for (int k = 0; k < FD - 1; k++) wo_q[t][k] <= wo_q[t][k + 1];
          n = n - 1'b1;
        end
        if (aw_hs[t]) wo_q[t][QI_W'(n)] <= aw_win[t];
        wo_n[t] <= n + N_W'(aw_hs[t]);
      end
      for (int m = 0; m < NM; m++) begin
        logic [N_W-1:0] n;
        logic pushed;
        logic [T_W-1:0] dst;
        n = wr_n[m];
        pushed = 1'b0; dst = '0;
        for (int t = 0; t < NT; t++) if (aw_hs[t] && aw_win[t] == MI_W'(m)) begin pushed = 1'b1; dst = T_W'(t); end
        if (w_go[m] && s_wvalid[m] && s_wready[m] && s_wlast[m]) begin
          for (int k = 0; k < FD - 1; k++) wr_q[m][k] <= wr_q[m][k + 1];
          n = n - 1'b1;
        end
        if (pushed) wr_q[m][QI_W'(n)] <= dst;
        wr_n[m] <= n + N_W'(pushed);
      end
      // same-ID outstanding counts
      for (int m = 0; m < NM; m++) begin
        for (int i = 0; i < NID; i++) begin
          logic inc_w, dec_w, inc_r, dec_r;
          inc_w = 1'b0; inc_r = 1'b0;
          for (int t = 0; t < NT; t++) begin
            if (aw_hs[t] && aw_win[t] == MI_W'(m) && s_awid[m] == ID_W'(i)) inc_w = 1'b1;
            if (ar_hs[t] && ar_win[t] == MI_W'(m) && s_arid[m] == ID_W'(i)) inc_r = 1'b1;
          end
          dec_w = s_bvalid[m] && s_bready[m] && s_bid[m] == ID_W'(i);
          dec_r = s_rvalid[m] && s_rready[m] && s_rlast[m] && s_rid[m] == ID_W'(i);
          wcnt[m][i] <= wcnt[m][i] + C_W'(inc_w) - C_W'(dec_w);
          rcnt[m][i] <= rcnt[m][i] + C_W'(inc_r) - C_W'(dec_r);
          if (inc_w) wslv[m][i] <= aw_t[m];
          if (inc_r) rslv[m][i] <= ar_t[m];
        end
        // B / R round-robin among targets. A presented B or R beat keeps its grant until its handshake
        // (AXI: VALID and payload stay until READY); an R burst keeps it until RLAST.
        if (s_bvalid[m] && s_bready[m]) begin b_lock[m] <= 1'b0; b_ptr[m] <= T_W'((int'(b_win[m]) + 1) % NT); end
        else if (s_bvalid[m]) begin b_lock[m] <= 1'b1; b_gnt[m] <= b_win[m]; end
        if (s_rvalid[m] && s_rready[m]) begin
          if (s_rlast[m]) begin r_lock[m] <= 1'b0; r_ptr[m] <= T_W'((int'(r_win[m]) + 1) % NT); end
          else begin r_lock[m] <= 1'b1; r_gnt[m] <= r_win[m]; end
        end else if (s_rvalid[m]) begin r_lock[m] <= 1'b1; r_gnt[m] <= r_win[m]; end
      end
    end
  end

  // ------------------------------------------------------------------ default slave (DECERR)
  // Writes: AW accepted (the AW arbiter's FIFOs order its W beats), W beats taken, then B DECERR, in order.
  // Reads: one at a time, LEN + 1 beats of zero with DECERR.
  logic [SID_W-1:0] dw_id [FD];
  logic [N_W-1:0] dw_n;                      // AWs accepted, B not yet sent
  logic [N_W-1:0] dw_done;                   // of those, how many have all their W beats
  logic             dr_busy;
  logic [SID_W-1:0] dr_id_q;
  logic [7:0]       dr_left;
  assign d_awready = 32'(dw_n) < FD;
  assign d_wready  = 1'b1;
  assign d_bvalid  = dw_done != 0;
  assign d_bid     = dw_id[0];
  assign d_arready = !dr_busy;
  assign d_rvalid  = dr_busy;
  assign d_rid     = dr_id_q;
  assign d_rlast   = dr_left == 0;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      dw_n <= '0; dw_done <= '0; dr_busy <= 1'b0; dr_id_q <= '0; dr_left <= '0;
      for (int k = 0; k < FD; k++) dw_id[k] <= '0;
    end else begin
      logic [N_W-1:0] n, d;
      logic b_hs;
      n = dw_n; d = dw_done;
      b_hs = d_bvalid && t_bready[NS];
      if (b_hs) begin
        for (int k = 0; k < FD - 1; k++) dw_id[k] <= dw_id[k + 1];
        n = n - 1'b1; d = d - 1'b1;
      end
      if (aw_hs[NS]) dw_id[QI_W'(n)] <= {aw_win[NS], s_awid[aw_win[NS]]};
      dw_n <= n + N_W'(aw_hs[NS]);
      dw_done <= d + N_W'(w_last_hs[NS]);
      if (ar_hs[NS]) begin
        dr_busy <= 1'b1; dr_id_q <= {ar_win[NS], s_arid[ar_win[NS]]}; dr_left <= s_arlen[ar_win[NS]];
      end else if (dr_busy && t_rready[NS]) begin
        if (dr_left == 0) dr_busy <= 1'b0;
        else dr_left <= dr_left - 8'd1;
      end
    end
  end

`ifndef SYNTHESIS
  // Fairness (two masters): if a target grants one master while the other is an eligible requester there,
  // that target's next grant goes to the other master (round-robin, one burst per grant). An eligible request
  // cannot disappear (AXI keeps VALID), and its eligibility can only improve while it waits.
  if (NM == 2) begin : g_fair
    logic [NT-1:0] aw_owed, ar_owed;
    logic [MI_W-1:0] aw_who [NT], ar_who [NT];
    for (genvar t = 0; t < NT; t++) begin : g_t
      logic [NM-1:0] aw_req_t, ar_req_t;
      always_comb
        for (int m = 0; m < NM; m++) begin
          aw_req_t[m] = s_awvalid[m] && aw_t[m] == T_W'(t) && aw_ok[m] && 32'(wr_n[m]) < FD && 32'(wo_n[t]) < FD;
          ar_req_t[m] = s_arvalid[m] && ar_t[m] == T_W'(t) && ar_ok[m];
        end
      always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin aw_owed[t] <= 1'b0; ar_owed[t] <= 1'b0; aw_who[t] <= '0; ar_who[t] <= '0; end
        else begin
          if (aw_hs[t]) begin
            aw_owed[t] <= aw_req_t[!aw_win[t]];
            aw_who[t] <= MI_W'(!aw_win[t]);
          end
          if (ar_hs[t]) begin
            ar_owed[t] <= ar_req_t[!ar_win[t]];
            ar_who[t] <= MI_W'(!ar_win[t]);
          end
        end
      a_aw_fair: assert property (@(posedge clk) disable iff (!rst_n) (aw_hs[t] && aw_owed[t]) |-> aw_win[t] == aw_who[t])
        else $error("[ASSERT] xbar: target %0d granted AW to master %0d twice while master %0d waited", t, aw_win[t], aw_who[t]);
      a_ar_fair: assert property (@(posedge clk) disable iff (!rst_n) (ar_hs[t] && ar_owed[t]) |-> ar_win[t] == ar_who[t])
        else $error("[ASSERT] xbar: target %0d granted AR to master %0d twice while master %0d waited", t, ar_win[t], ar_who[t]);
    end
  end
  // the default slave's B for a burst comes after that burst's last W beat
  a_dec_b: assert property (@(posedge clk) disable iff (!rst_n) dw_done <= dw_n)
    else $error("[ASSERT] xbar: DECERR B count");
  // routing FIFOs never overflow
  for (genvar m = 0; m < NM; m++) begin : g_wrq
    a_wrq: assert property (@(posedge clk) disable iff (!rst_n) 32'(wr_n[m]) <= FD)
      else $error("[ASSERT] xbar: W route FIFO overflow");
  end
  // An R burst is never interleaved with another at a master (the grant holds until RLAST). AXI would allow
  // interleaving bursts with different IDs, so no protocol checker objects; it is this design's own rule,
  // because the DMA was verified only against a slave that never interleaves (docs/xbar.md 2.1).
  for (genvar m = 0; m < NM; m++) begin : g_rburst
    logic           mid;
    logic [T_W-1:0] src;
    always_ff @(posedge clk or negedge rst_n)
      if (!rst_n) begin
        mid <= 1'b0; src <= '0;
      end else if (s_rvalid[m] && s_rready[m]) begin
        mid <= !s_rlast[m]; src <= r_win[m];
      end
    a_r_burst: assert property (@(posedge clk) disable iff (!rst_n) (mid && s_rvalid[m]) |-> r_win[m] == src)
      else $error("[ASSERT] xbar: master %0d got an R beat from target %0d inside a burst from target %0d",
                  m, r_win[m], src);
  end
`endif
endmodule

`default_nettype wire
