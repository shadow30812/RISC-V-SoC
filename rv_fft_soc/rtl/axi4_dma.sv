// axi4_dma.sv -- two-channel AXI4 burst DMA (Project 5, docs/dma_design.md section 5).
//
//   MM2S  memory -> AXI4-Stream: reads LENGTH words from ADDR in INCR bursts
//         and emits them, TLAST on the transfer's last beat.
//   S2MM  AXI4-Stream -> memory: writes the beats it accepts from ADDR on,
//         and completes on TLAST or after LENGTH beats, whichever comes first.
//
// One clock (clk_cpu): no clock crossing. Registers through fft_amba's
// axi_lite_slave (base 0x8007_0000 in the SoC); the register map is in
// docs/dma_design.md section 5.2. The bank answers every request in the
// cycle it is made.
//
// AXI4 master (32-bit data, ID width 2): MM2S uses AR/R with ID 0, S2MM uses
// AW/W/B with ID 1. One ID per channel, so the responses of each channel
// come back in order (an AXI rule) and no reorder buffer is needed.
//
// MM2S is two decoupled halves:
//   issue side   splits the transfer into bursts of at most 2^BURST_LOG2
//                beats, shortened so that none crosses a 4 KB boundary, and
//                keeps up to MAX_OUTSTANDING of them in flight. Each burst's
//                record (start address, last-of-transfer) goes into a small
//                FIFO. With a transfer queued (NEXT registers, QUEUE_NEXT),
//                the issue side starts on it as soon as the current
//                transfer's last burst is issued: back-to-back frames.
//   stream side  R beats go straight to the stream (RREADY = TREADY), so
//                the stream's back-pressure throttles the bus and no data
//                buffer is needed.
// S2MM is two decoupled halves around a 2^BUF_LOG2-word FIFO (one RAMB18 at
// the default 512, two bursts of 256):
//   accept side  takes stream beats into the FIFO and records where each
//                transfer ends (TLAST or LENGTH) and how long it was;
//   write side   issues a burst (AW, then its W beats from the FIFO) only
//                when all of its beats are in the FIFO, so a started burst
//                always completes even if the stream stalls (AXI4 forbids
//                abandoning one). With the FIFO two bursts deep, the stream
//                keeps flowing while the previous burst is written.
//
// Errors and abort (docs/dma_design.md section 5.4):
//   * an SLVERR / DECERR beat: no further bursts; the failing burst still
//     completes. MM2S ends the stream with TLAST on that burst's last beat
//     and drains any later outstanding bursts without emitting them. ERR_ADDR
//     is the failing beat (MM2S) or the failing burst's first address (S2MM:
//     one B per burst). ERROR is set, the response code is latched, and the
//     queued transfer is discarded.
//   * ADDR not word-aligned or LENGTH = 0 at start: nothing moves, BAD_CONFIG
//     and ERROR are set.
//   * S2MM: LENGTH beats without TLAST: the transfer completes with OVERFLOW
//     and ERROR; the rest of that stream frame is accepted and dropped (and
//     counted in DROPPED) until its TLAST, so the producer never stalls on it.
//   * ABORT: no burst after the current one (an issued AXI burst always
//     completes); MM2S puts TLAST on the last outstanding burst. If the abort
//     comes too late for that (no burst outstanding, or the last beat already
//     on the stream: TLAST never changes under a presented beat), the stream
//     frame stays open, and firmware that aborts MM2S must also reset the
//     consumer. S2MM stops
//     accepting and discards buffered beats; ABORTED is set, NEXT discarded.
//
// MODE (stream routing, docs/dma_design.md section 5.6) changes only when
// both channels and both stream paths are idle; a refused write sets
// MODE_ERR (bit 1 of the MODE register).
// v2.1 (EN_TARGET = 1, docs/kf_integration.md section 7): MODE bit 2 TARGET picks
// the streams' other end, 0 the FFT, 1 kf_accel; it changes under the same rule as
// bit 0. With EN_TARGET = 0 (v2.0) bit 2 reads 0 and writes to it are ignored.

`default_nettype none

module axi4_dma #(
  parameter int BUF_LOG2 = 9,          // S2MM FIFO: 2^BUF_LOG2 words (>= 2 bursts of 256)
  parameter int OUT_LOG2 = 2,          // MM2S: up to 2^OUT_LOG2 outstanding bursts
  parameter int EN_TARGET = 0          // v2.1: MODE.TARGET (FFT or kf_accel)
) (
  input  wire logic        clk,
  input  wire logic        rst_n,
  // registers (AXI4-Lite slave, 8-bit offsets)
  input  wire logic [7:0]  s_axil_awaddr,
  input  wire logic [2:0]  s_axil_awprot,
  input  wire logic        s_axil_awvalid,
  output logic             s_axil_awready,
  input  wire logic [31:0] s_axil_wdata,
  input  wire logic [3:0]  s_axil_wstrb,
  input  wire logic        s_axil_wvalid,
  output logic             s_axil_wready,
  output logic [1:0]       s_axil_bresp,
  output logic             s_axil_bvalid,
  input  wire logic        s_axil_bready,
  input  wire logic [7:0]  s_axil_araddr,
  input  wire logic [2:0]  s_axil_arprot,
  input  wire logic        s_axil_arvalid,
  output logic             s_axil_arready,
  output logic [31:0]      s_axil_rdata,
  output logic [1:0]       s_axil_rresp,
  output logic             s_axil_rvalid,
  input  wire logic        s_axil_rready,
  // AXI4 master
  output logic [1:0]       m_axi_awid,
  output logic [31:0]      m_axi_awaddr,
  output logic [7:0]       m_axi_awlen,
  output logic [2:0]       m_axi_awsize,
  output logic [1:0]       m_axi_awburst,
  output logic             m_axi_awvalid,
  input  wire logic        m_axi_awready,
  output logic [31:0]      m_axi_wdata,
  output logic [3:0]       m_axi_wstrb,
  output logic             m_axi_wlast,
  output logic             m_axi_wvalid,
  input  wire logic        m_axi_wready,
  /* verilator lint_off UNUSEDSIGNAL */   // one ID per channel: responses arrive in order, IDs need no check
  input  wire logic [1:0]  m_axi_bid,
  /* verilator lint_on UNUSEDSIGNAL */
  input  wire logic [1:0]  m_axi_bresp,
  input  wire logic        m_axi_bvalid,
  output logic             m_axi_bready,
  output logic [1:0]       m_axi_arid,
  output logic [31:0]      m_axi_araddr,
  output logic [7:0]       m_axi_arlen,
  output logic [2:0]       m_axi_arsize,
  output logic [1:0]       m_axi_arburst,
  output logic             m_axi_arvalid,
  input  wire logic        m_axi_arready,
  /* verilator lint_off UNUSEDSIGNAL */
  input  wire logic [1:0]  m_axi_rid,
  /* verilator lint_on UNUSEDSIGNAL */
  input  wire logic [31:0] m_axi_rdata,
  input  wire logic [1:0]  m_axi_rresp,
  input  wire logic        m_axi_rlast,
  input  wire logic        m_axi_rvalid,
  output logic             m_axi_rready,
  // MM2S stream (master)
  output logic [31:0]      m_axis_tdata,
  output logic             m_axis_tlast,
  output logic             m_axis_tvalid,
  input  wire logic        m_axis_tready,
  // S2MM stream (slave)
  input  wire logic [31:0] s_axis_tdata,
  input  wire logic        s_axis_tlast,
  input  wire logic        s_axis_tvalid,
  output logic             s_axis_tready,
  // interrupts (levels) and stream routing
  output logic             irq_mm2s_done,
  output logic             irq_s2mm_done,
  output logic             irq_error,
  output logic             mode_dma,       // 0: programmed I/O owns the FFT streams, 1: the DMA
  output logic             mode_target,    // v2.1: 0 the DMA's streams go to the FFT, 1 to kf_accel
  input  wire logic        route_idle      // both stream routers between frames (docs/dma_design.md 5.6)
);
  localparam logic [1:0] OKAY = 2'b00;
  localparam logic [31:0] VERSION = 32'h0002_0000;
  localparam int NOUT = 1 << OUT_LOG2;
  localparam int BUFN = 1 << BUF_LOG2;

  // ================================================================ register bank
  logic        wr_req, wr_ack, wr_err, rd_req, rd_ack, rd_err;
  logic [7:0]  wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;
  logic [3:0]  wr_strb;

  axi_lite_slave #(.ADDR_W(8), .DATA_W(32)) u_regs (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(s_axil_awaddr), .s_axil_awprot(s_axil_awprot), .s_axil_awvalid(s_axil_awvalid),
      .s_axil_awready(s_axil_awready), .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb),
      .s_axil_wvalid(s_axil_wvalid), .s_axil_wready(s_axil_wready), .s_axil_bresp(s_axil_bresp),
      .s_axil_bvalid(s_axil_bvalid), .s_axil_bready(s_axil_bready), .s_axil_araddr(s_axil_araddr),
      .s_axil_arprot(s_axil_arprot), .s_axil_arvalid(s_axil_arvalid), .s_axil_arready(s_axil_arready),
      .s_axil_rdata(s_axil_rdata), .s_axil_rresp(s_axil_rresp), .s_axil_rvalid(s_axil_rvalid),
      .s_axil_rready(s_axil_rready),
      .wr_req(wr_req), .wr_addr(wr_addr), .wr_data(wr_data), .wr_strb(wr_strb), .wr_ack(wr_ack), .wr_err(wr_err),
      .rd_req(rd_req), .rd_addr(rd_addr), .rd_ack(rd_ack), .rd_data(rd_data), .rd_err(rd_err));

  // per-channel state (index 0 = MM2S, 1 = S2MM)
  logic        irq_en [2];
  logic [3:0]  blog2 [2];          // burst length log2, 0..8
  logic [1:0]  maxout_m1;          // MM2S only: outstanding bursts - 1
  logic [31:0] addr_r [2], len_r [2], naddr_r [2], nlen_r [2], actual_r [2], erraddr_r [2], busycyc [2];
  logic [31:0] completed [2];      // transfers completed (DONE events) since reset: firmware that
                                   // queues back-to-back transfers counts frames with it
  logic        busy [2], done [2], err [2], npend [2], aborted [2], overflow [2], badcfg [2];
  logic [1:0]  errcode [2];
  logic [31:0] dropped;            // S2MM: beats dropped after an overflow
  logic        mode_err;

  // a register offset inside a channel's block (0x00-0x24) or the shared block (0x80-0x88)
  function automatic logic known_reg(logic [7:0] a);
    if (a[1:0] != 2'b00) return 1'b0;
    if (a[7]) return a == 8'h80 || a == 8'h84 || a == 8'h88;
    return a[5:0] <= 6'h24;
  endfunction

  wire       wr_ok   = wr_req && (wr_strb == 4'hF) && known_reg(wr_addr);
  wire       wr_chan = wr_ok && !wr_addr[7];
  wire       wr_c    = wr_addr[6];          // channel of a channel-block write
  wire [5:0] wr_off  = wr_addr[5:0];
  assign wr_ack = wr_req;
  assign wr_err = !wr_ok;

  logic start_p [2], abort_p [2];
  logic [3:0] bl_eff [2];          // BURST_LOG2 a start uses: the value written with START, if any
  always_comb begin
    for (int c = 0; c < 2; c++) begin
      start_p[c] = wr_chan && (wr_c == c[0]) && wr_off == 6'h00 && wr_data[0];
      abort_p[c] = wr_chan && (wr_c == c[0]) && wr_off == 6'h00 && wr_data[1];
      bl_eff[c]  = (wr_chan && (wr_c == c[0]) && wr_off == 6'h00) ?
                   ((wr_data[7:4] > 4'd8) ? 4'd8 : wr_data[7:4]) : blog2[c];
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */   // channel numbers are 0 / 1; address helpers use only some bits
  function automatic logic [31:0] status_word(input int c);
    return {23'b0, badcfg[c], overflow[c], aborted[c], errcode[c], npend[c], err[c], done[c], busy[c]};
  endfunction
  function automatic logic [31:0] control_word(input int c);
    return {22'b0, (c == 0) ? maxout_m1 : 2'b00, blog2[c], 1'b0, irq_en[c], 2'b00};
  endfunction
  always_comb begin
    int c;
    c = rd_addr[6] ? 1 : 0;
    rd_data = 32'h0;
    rd_err  = !known_reg(rd_addr);
    if (rd_addr[7]) begin
      case (rd_addr)
        8'h80:   rd_data = {29'b0, mode_target, mode_err, mode_dma};
        8'h84:   rd_data = VERSION;
        8'h88:   rd_data = dropped;
        default: ;
      endcase
    end else begin
      case (rd_addr[5:0])
        6'h00: rd_data = control_word(c);
        6'h04: rd_data = status_word(c);
        6'h08: rd_data = addr_r[c];
        6'h0C: rd_data = len_r[c];
        6'h10: rd_data = naddr_r[c];
        6'h14: rd_data = nlen_r[c];
        6'h18: rd_data = actual_r[c];
        6'h1C: rd_data = erraddr_r[c];
        6'h20: rd_data = busycyc[c];
        6'h24: rd_data = completed[c];
        default: ;
      endcase
    end
  end
  assign rd_ack = rd_req;

  assign irq_mm2s_done = done[0] && irq_en[0];
  assign irq_s2mm_done = done[1] && irq_en[1];
  assign irq_error     = (err[0] && irq_en[0]) || (err[1] && irq_en[1]);

  // beats of a burst at address a with `left` beats to go: <= 2^bl, <= left, not across 4 KB
  function automatic logic [8:0] burst_beats(logic [31:0] a, logic [31:0] left, logic [3:0] bl);
    logic [10:0] to_4k;
    logic [8:0]  maxb;
    logic [31:0] b;
    to_4k = 11'((13'h1000 - {1'b0, a[11:0]}) >> 2);
    maxb  = 9'(1 << ((bl > 4'd8) ? 4'd8 : bl));
    b = (left < 32'(maxb)) ? left : 32'(maxb);
    if (b > 32'(to_4k)) b = 32'(to_4k);
    return b[8:0];
  endfunction

  function automatic logic cfg_ok(logic [31:0] a, logic [31:0] l);
    return a[1:0] == 2'b00 && l != 32'd0 && l <= 32'd65535;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ================================================================ MM2S
  // issue side
  logic        mi_active;            // the current transfer still has bursts to issue
  logic [31:0] mi_addr, mi_left;
  logic        mi_stop;              // abort or error: no further bursts
  logic [3:0]  mi_bl;
  logic [2:0]  mi_out;               // bursts accepted on AR whose last beat is not yet taken
  logic        ar_last_r;            // the AR on the bus is the last burst of its transfer
  // burst records, in issue order: {first address, last of transfer}
  logic [31:0] mq_addr [NOUT];
  logic        mq_last [NOUT];
  logic [OUT_LOG2-1:0] mq_wr, mq_rd;
  // stream side
  logic [8:0]  ms_beat;              // beat index inside the burst being streamed
  logic        ms_drain;             // after an error: sink the later bursts
  logic        ms_burst_err;         // the burst being streamed had an error beat
  logic        m_stop_err;           // the stop was caused by an error response (not ABORT)
  logic        ms_stop_vis;          // mi_stop as the stream side sees it: frozen while a beat waits
                                     // for TREADY, so TLAST never changes under a held beat

  wire [8:0] mi_beats  = burst_beats(mi_addr, mi_left, mi_bl);
  wire       ar_hs     = m_axi_arvalid && m_axi_arready;
  wire       r_hs      = m_axi_rvalid && m_axi_rready;
  wire       r_err_now = m_axi_rresp != OKAY;
  wire       mi_load   = mi_active && !mi_stop && !m_axi_arvalid && (mi_out < 3'({1'b0, maxout_m1} + 3'd1));
  // after a stop, the burst being streamed is the last one if nothing else is in flight
  wire       ms_final  = ms_stop_vis && !m_axi_arvalid && (mi_out == 3'd1);
  wire       ms_tlast  = m_axi_rlast && (mq_last[mq_rd] || ms_burst_err || r_err_now || ms_final);
  wire       ms_end    = r_hs && m_axi_rlast && !ms_drain && ms_tlast;   // a frame ends on the stream
  wire       m_go_cur  = start_p[0] && !busy[0];
  wire       m_go_next = !m_go_cur && npend[0] && !mi_active && !mi_stop && !abort_p[0];
  wire [31:0] m_ga     = m_go_cur ? addr_r[0] : naddr_r[0];
  wire [31:0] m_gl     = m_go_cur ? len_r[0] : nlen_r[0];
  wire       m_start   = (m_go_cur || m_go_next) && cfg_ok(m_ga, m_gl);
  wire       m_bad     = (m_go_cur || m_go_next) && !cfg_ok(m_ga, m_gl);
  wire       m_idle    = busy[0] && !mi_active && !m_axi_arvalid && mi_out == 3'd0 && !ar_hs &&
                         !m_go_next && !m_go_cur;

  assign m_axi_arid    = 2'd0;
  assign m_axi_arsize  = 3'd2;
  assign m_axi_arburst = 2'b01;
  assign m_axis_tdata  = m_axi_rdata;
  assign m_axis_tlast  = ms_tlast && m_axis_tvalid;     // TLAST only with TVALID (portfolio rule)
  assign m_axis_tvalid = m_axi_rvalid && !ms_drain;
  assign m_axi_rready  = ms_drain || m_axis_tready;

  // ================================================================ S2MM
  // FIFO: first-word fall-through, RAM plus an output register
  logic [31:0] sf_mem [BUFN];
  logic [BUF_LOG2-1:0] sf_wp, sf_rp;
  logic [BUF_LOG2:0]   sf_cnt;       // entries, the output register included
  logic [31:0] sf_dout;
  logic        sf_dv;                // the output register holds the head
  wire         sf_pop     = m_axi_wvalid && m_axi_wready;
  wire         sf_ram_has = (sf_cnt - (BUF_LOG2+1)'(sf_dv)) != '0;
  wire         sf_ram_rd  = sf_ram_has && (!sf_dv || sf_pop);
  // accept side
  logic        sa_active;
  logic [31:0] sa_left, sa_cnt;      // beats to LENGTH, beats accepted
  logic        sa_drop;              // after an overflow: drop until TLAST
  logic        sa_stop;
  // transfer records (2 deep): started {address}, ended {length, overflow}
  logic [31:0] st_addr [2];
  logic        st_wr, st_rd;
  logic [1:0]  st_cnt;
  logic [31:0] en_len [2];
  logic        en_ovf [2];
  logic        en_wr, en_rd;
  logic [1:0]  en_cnt;
  // write side
  typedef enum logic [1:0] {W_IDLE, W_AW, W_DATA, W_RESP} wstate_t;
  wstate_t     ws;
  logic [31:0] ws_addr, ws_done;     // head transfer: next burst address, beats issued
  logic [8:0]  ws_left;              // beats left in the current burst
  logic [31:0] ws_baddr;             // the current burst's first address
  logic        ws_last_burst;        // the current burst completes the head transfer
  logic        ws_started;           // the head transfer's address is loaded
  logic [3:0]  ws_bl;
  logic        ws_stop;              // abort / error: no burst after the current one
  logic        s_stop_err;           // the stop was caused by an error response (not ABORT)

  wire        sa_hs      = s_axis_tvalid && s_axis_tready;
  wire        sa_end     = sa_hs && !sa_drop && (s_axis_tlast || sa_left == 32'd1);
  wire        sf_push    = sa_hs && !sa_drop;
  assign s_axis_tready   = sa_drop || (sa_active && !sa_stop && (sf_cnt != (BUF_LOG2+1)'(BUFN)));
  wire        head_known = en_cnt != 2'd0;
  wire [31:0] head_rem   = en_len[en_rd] - ws_done;
  wire [8:0]  ws_beats   = burst_beats(ws_addr, head_known ? head_rem : 32'hFFFF_FFFF, ws_bl);
  wire        ws_go      = (ws == W_IDLE) && ws_started && !ws_stop && (ws_beats != 9'd0) &&
                           (32'(sf_cnt) >= 32'(ws_beats));
  wire        b_hs       = m_axi_bvalid && m_axi_bready;
  wire        st_pop     = b_hs && (m_axi_bresp == OKAY) && ws_last_burst;
  wire        s_go_cur   = start_p[1] && !busy[1];
  wire        s_go_next  = !s_go_cur && npend[1] && !sa_stop && !ws_stop && !abort_p[1] &&
                           (!sa_active || sa_end) && st_cnt != 2'd2;
  wire [31:0] s_ga       = s_go_cur ? addr_r[1] : naddr_r[1];
  wire [31:0] s_gl       = s_go_cur ? len_r[1] : nlen_r[1];
  wire        s_start    = (s_go_cur || s_go_next) && cfg_ok(s_ga, s_gl);
  wire        s_bad      = (s_go_cur || s_go_next) && !cfg_ok(s_ga, s_gl);
  wire        s_idle     = busy[1] && ws == W_IDLE && !ws_go && (st_cnt == 2'd0 || ws_stop) &&
                           (!sa_active || sa_stop) && !s_go_cur && !s_go_next;

  assign m_axi_awid    = 2'd1;
  assign m_axi_awsize  = 3'd2;
  assign m_axi_awburst = 2'b01;
  assign m_axi_wdata   = sf_dout;
  assign m_axi_wstrb   = 4'hF;
  assign m_axi_wvalid  = (ws == W_DATA) && sf_dv;
  assign m_axi_wlast   = (ws_left == 9'd1);
  assign m_axi_bready  = (ws == W_RESP);

  // ================================================================ sequential
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int c = 0; c < 2; c++) begin
        irq_en[c] <= 1'b0; blog2[c] <= 4'd4;
        addr_r[c] <= '0; len_r[c] <= '0; naddr_r[c] <= '0; nlen_r[c] <= '0;
        actual_r[c] <= '0; erraddr_r[c] <= '0; busycyc[c] <= '0; completed[c] <= '0;
        busy[c] <= 1'b0; done[c] <= 1'b0; err[c] <= 1'b0; npend[c] <= 1'b0; aborted[c] <= 1'b0;
        overflow[c] <= 1'b0; badcfg[c] <= 1'b0; errcode[c] <= 2'b00;
      end
      maxout_m1 <= 2'd3; dropped <= '0; mode_dma <= 1'b0; mode_err <= 1'b0; mode_target <= 1'b0;
      mi_active <= 1'b0; mi_addr <= '0; mi_left <= '0; mi_stop <= 1'b0; mi_bl <= 4'd4; mi_out <= '0;
      ar_last_r <= 1'b0; mq_wr <= '0; mq_rd <= '0;
      ms_beat <= '0; ms_drain <= 1'b0; ms_burst_err <= 1'b0; m_stop_err <= 1'b0; s_stop_err <= 1'b0;
      ms_stop_vis <= 1'b0;
      m_axi_arvalid <= 1'b0; m_axi_araddr <= '0; m_axi_arlen <= '0;
      sf_wp <= '0; sf_rp <= '0; sf_cnt <= '0; sf_dv <= 1'b0; sf_dout <= '0;
      sa_active <= 1'b0; sa_left <= '0; sa_cnt <= '0; sa_drop <= 1'b0; sa_stop <= 1'b0;
      st_wr <= 1'b0; st_rd <= 1'b0; st_cnt <= '0; en_wr <= 1'b0; en_rd <= 1'b0; en_cnt <= '0;
      ws <= W_IDLE; ws_addr <= '0; ws_done <= '0; ws_left <= '0; ws_baddr <= '0; ws_last_burst <= 1'b0;
      ws_started <= 1'b0; ws_bl <= 4'd4; ws_stop <= 1'b0;
      m_axi_awvalid <= 1'b0; m_axi_awaddr <= '0; m_axi_awlen <= '0;
    end else begin
      // ---------------- register writes
      if (wr_chan) begin
        case (wr_off)
          6'h00: begin
            irq_en[wr_c] <= wr_data[2];
            blog2[wr_c]  <= (wr_data[7:4] > 4'd8) ? 4'd8 : wr_data[7:4];
            if (!wr_c) maxout_m1 <= wr_data[9:8];
            if (wr_data[3]) npend[wr_c] <= 1'b1;
          end
          6'h04: begin   // write 1 to clear
            if (wr_data[1]) done[wr_c] <= 1'b0;
            if (wr_data[2]) err[wr_c] <= 1'b0;
            if (wr_data[6]) aborted[wr_c] <= 1'b0;
            if (wr_data[7]) overflow[wr_c] <= 1'b0;
            if (wr_data[8]) badcfg[wr_c] <= 1'b0;
          end
          6'h08: if (!busy[wr_c]) addr_r[wr_c] <= wr_data;
          6'h0C: if (!busy[wr_c]) len_r[wr_c] <= wr_data;
          6'h10: naddr_r[wr_c] <= wr_data;
          6'h14: nlen_r[wr_c] <= wr_data;
          default: ;
        endcase
      end
      if (wr_ok && wr_addr == 8'h80) begin
        if (wr_data[1]) mode_err <= 1'b0;
        if (wr_data[0] != mode_dma || (EN_TARGET != 0 && wr_data[2] != mode_target)) begin
          if (route_idle && !busy[0] && !busy[1]) begin
            mode_dma <= wr_data[0];
            if (EN_TARGET != 0) mode_target <= wr_data[2];
          end else mode_err <= 1'b1;
        end
      end
      for (int c = 0; c < 2; c++) if (busy[c]) busycyc[c] <= busycyc[c] + 32'd1;

      // ---------------- MM2S
      if (m_go_next) npend[0] <= 1'b0;
      if (m_bad) begin badcfg[0] <= 1'b1; err[0] <= 1'b1; end
      if (m_start) begin
        busy[0] <= 1'b1;
        addr_r[0] <= m_ga; len_r[0] <= m_gl;
        mi_active <= 1'b1; mi_addr <= m_ga; mi_left <= m_gl; mi_bl <= bl_eff[0];
      end
      if (abort_p[0] && busy[0]) begin
        mi_stop <= 1'b1;
        mi_active <= 1'b0;
        npend[0] <= 1'b0;
      end
      // issue: one AR register, loaded when free, held until accepted
      if (ar_hs) begin
        m_axi_arvalid <= 1'b0;
        mq_addr[mq_wr] <= m_axi_araddr;
        mq_last[mq_wr] <= ar_last_r;
        mq_wr <= mq_wr + 1'b1;
      end
      // no new burst in the cycle an error beat or an abort arrives (mi_stop is only set at this edge)
      if (mi_load && !abort_p[0] && !(r_hs && r_err_now)) begin
        m_axi_arvalid <= 1'b1;
        m_axi_araddr  <= mi_addr;
        m_axi_arlen   <= 8'(mi_beats - 9'd1);
        ar_last_r     <= (mi_left == 32'(mi_beats));
        mi_addr <= mi_addr + {21'b0, mi_beats, 2'b00};
        mi_left <= mi_left - 32'(mi_beats);
        if (mi_left == 32'(mi_beats) && !m_start) mi_active <= 1'b0;
      end
      // stream side
      if (r_hs) begin
        if (r_err_now && !ms_burst_err && !ms_drain && !mi_stop) begin
          erraddr_r[0] <= mq_addr[mq_rd] + {21'b0, ms_beat, 2'b00};
          errcode[0] <= m_axi_rresp;
        end
        if (r_err_now && !ms_drain) begin
          ms_burst_err <= 1'b1;
          m_stop_err <= 1'b1;
          mi_stop <= 1'b1;
          mi_active <= 1'b0;
        end
        ms_beat <= ms_beat + 9'd1;
        if (m_axi_rlast) begin
          mq_rd <= mq_rd + 1'b1;
          ms_beat <= '0;
          ms_burst_err <= 1'b0;
        end
      end
      if (ms_end) begin
        if (ms_burst_err || r_err_now) begin
          err[0] <= 1'b1;
          npend[0] <= 1'b0;
          if (mi_out > 3'd1 || m_axi_arvalid) ms_drain <= 1'b1;
        end else if (mq_last[mq_rd]) begin
          done[0] <= 1'b1;
          completed[0] <= completed[0] + 32'd1;
        end
      end
      mi_out <= mi_out + 3'(ar_hs) - 3'(r_hs && m_axi_rlast);
      if (!(m_axis_tvalid && !m_axis_tready)) ms_stop_vis <= mi_stop;
      if (m_idle && !m_start) begin
        busy[0] <= 1'b0;
        ms_drain <= 1'b0;
        if (mi_stop) begin
          mi_stop <= 1'b0;
          m_stop_err <= 1'b0;
          if (!m_stop_err) aborted[0] <= 1'b1;
        end
      end

      // ---------------- S2MM: accept side
      if (s_go_next) npend[1] <= 1'b0;
      if (s_bad) begin badcfg[1] <= 1'b1; err[1] <= 1'b1; end
      if (sa_end && !s_start) sa_active <= 1'b0;
      if (s_start) begin
        busy[1] <= 1'b1;
        addr_r[1] <= s_ga; len_r[1] <= s_gl;
        if (!busy[1]) ws_bl <= bl_eff[1];
        sa_active <= 1'b1; sa_left <= s_gl; sa_cnt <= '0;
        st_addr[st_wr] <= s_ga; st_wr <= ~st_wr;
      end
      if (abort_p[1] && busy[1]) begin
        sa_stop <= 1'b1;
        ws_stop <= 1'b1;
        npend[1] <= 1'b0;
      end
      if (sa_hs) begin
        if (sa_drop) begin
          dropped <= dropped + 32'd1;
          if (s_axis_tlast) sa_drop <= 1'b0;
        end else if (!s_start || !sa_end) begin
          sa_cnt  <= sa_cnt + 32'd1;
          sa_left <= sa_left - 32'd1;
        end
        if (sa_end) begin
          en_len[en_wr] <= sa_cnt + 32'd1;
          en_ovf[en_wr] <= !s_axis_tlast;
          en_wr <= ~en_wr;
          if (!s_axis_tlast) sa_drop <= 1'b1;
        end
      end
      // FIFO
      if (sf_push) begin
        sf_mem[sf_wp] <= s_axis_tdata;
        sf_wp <= sf_wp + 1'b1;
      end
      if (sf_ram_rd) begin
        sf_dout <= sf_mem[sf_rp];
        sf_rp <= sf_rp + 1'b1;
      end
      sf_dv  <= sf_ram_rd || (sf_dv && !sf_pop);
      sf_cnt <= sf_cnt + (BUF_LOG2+1)'(sf_push) - (BUF_LOG2+1)'(sf_pop);
      // write side
      case (ws)
        W_IDLE: begin
          if (!ws_started && st_cnt != 2'd0 && !ws_stop) begin
            ws_addr <= st_addr[st_rd];
            ws_done <= '0;
            ws_started <= 1'b1;
          end else if (ws_go) begin
            ws <= W_AW;
            m_axi_awvalid <= 1'b1;
            m_axi_awaddr  <= ws_addr;
            m_axi_awlen   <= 8'(ws_beats - 9'd1);
            ws_baddr <= ws_addr;
            ws_left  <= ws_beats;
            ws_last_burst <= head_known && (head_rem == 32'(ws_beats));
            ws_addr <= ws_addr + {21'b0, ws_beats, 2'b00};
            ws_done <= ws_done + 32'(ws_beats);
          end
        end
        W_AW: if (m_axi_awready) begin
          m_axi_awvalid <= 1'b0;
          ws <= W_DATA;
        end
        W_DATA: if (sf_pop) begin
          ws_left <= ws_left - 9'd1;
          if (ws_left == 9'd1) ws <= W_RESP;
        end
        W_RESP: if (m_axi_bvalid) begin
          ws <= W_IDLE;
          if (m_axi_bresp != OKAY) begin
            if (!s_stop_err) begin
              erraddr_r[1] <= ws_baddr;
              errcode[1] <= m_axi_bresp;
            end
            err[1] <= 1'b1;
            ws_stop <= 1'b1;
            sa_stop <= 1'b1;
            s_stop_err <= 1'b1;
            npend[1] <= 1'b0;
          end else if (ws_last_burst) begin
            // the head transfer is complete in memory
            actual_r[1] <= en_len[en_rd];
            if (en_ovf[en_rd]) begin overflow[1] <= 1'b1; err[1] <= 1'b1; end
            done[1] <= 1'b1;
            completed[1] <= completed[1] + 32'd1;
            en_rd <= ~en_rd;
            st_rd <= ~st_rd;
            ws_started <= 1'b0;
          end
        end
        default: ws <= W_IDLE;
      endcase
      st_cnt <= st_cnt + 2'(s_start) - 2'(st_pop);
      en_cnt <= en_cnt + 2'(sa_end) - 2'(st_pop);
      if (s_idle) begin
        if (ws_stop && !s_stop_err) aborted[1] <= 1'b1;
        s_stop_err <= 1'b0;
        busy[1] <= 1'b0;
        ws_stop <= 1'b0;
        sa_stop <= 1'b0;
        sa_active <= 1'b0;
        ws_started <= 1'b0;
        // discard whatever an abort or error left behind
        st_cnt <= '0; en_cnt <= '0; st_rd <= st_wr; en_rd <= en_wr;
        sf_rp <= sf_wp; sf_cnt <= '0; sf_dv <= 1'b0;
      end
    end
  end

`ifndef SYNTHESIS
  // design assertions (the AXI4 rules are checked at the port by axi4_protocol_sva)
  a_fifo_bound: assert property (@(posedge clk) disable iff (!rst_n) sf_cnt <= (BUF_LOG2+1)'(BUFN))
    else $display("[ASSERT] axi4_dma: S2MM FIFO count %0d", sf_cnt);
  a_wdata_ready: assert property (@(posedge clk) disable iff (!rst_n) (ws == W_DATA && !sf_dv) |-> (sf_cnt != 0))
    else $display("[ASSERT] axi4_dma: S2MM burst started without its data buffered");
  a_out_bound: assert property (@(posedge clk) disable iff (!rst_n) mi_out <= 3'(NOUT))
    else $display("[ASSERT] axi4_dma: %0d MM2S bursts outstanding", mi_out);
`endif
endmodule

`default_nettype wire
