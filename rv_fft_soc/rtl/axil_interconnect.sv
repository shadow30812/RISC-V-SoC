// axil_interconnect.sv -- AXI4-Lite, one master to N_SLAVES slaves.
//
// Master side
//   AW, W and AR are accepted independently into holding registers (a master
//   may present AW and W in any order, and a read alongside a write). A
//   holding register is freed when its transaction's response has been
//   handshaken back to the master.
// Engine (one transaction to the slaves at a time)
//   IDLE  pick a held transaction (a complete write first, else a read),
//         decode its address: hit[i] = (addr & MASK[i]) == BASE[i]
//           no hit             -> DECERR (read data 0), the default slave
//           slave orphaned     -> SLVERR at once, not forwarded; orphan_event
//           otherwise          -> raise VALID on slave i, go to FWD
//   FWD   each VALID held until its own handshake; when all are done -> WAIT
//   WAIT  BREADY / RREADY to slave i; on the response -> RESP (unchanged)
//   RESP  BVALID / RVALID to the master until its handshake -> IDLE
// Watchdog
//   The cycles spent in FWD + WAIT are counted. On reaching WDT_CYCLES the
//   master gets SLVERR (read data 0), wdt_event pulses, and slave i becomes
//   orphaned: VALIDs it has not yet taken stay up until it does (a VALID is
//   never withdrawn), and the one response it still owes is accepted and
//   discarded when it comes. While orphaned, requests to it are answered
//   SLVERR without being forwarded; other slaves are unaffected.
//
// All master-side outputs and slave-side VALIDs are flops; slave-side
// BREADY / RREADY are decoded from flops. Address, data, strobe and prot are
// broadcast to every slave port (only the selected one sees VALID).

`default_nettype none

module axil_interconnect #(
  parameter int                          N_SLAVES   = 5,
  parameter logic [N_SLAVES-1:0][31:0]   BASE       = '0,
  parameter logic [N_SLAVES-1:0][31:0]   MASK       = '0,
  parameter int                          WDT_CYCLES = 4096
) (
  input  wire logic                       clk,
  input  wire logic                       rst_n,
  // slave port (from the single master)
  input  wire logic [31:0]                s_axil_awaddr,
  input  wire logic [ 2:0]                s_axil_awprot,
  input  wire logic                       s_axil_awvalid,
  output logic                            s_axil_awready,
  input  wire logic [31:0]                s_axil_wdata,
  input  wire logic [ 3:0]                s_axil_wstrb,
  input  wire logic                       s_axil_wvalid,
  output logic                            s_axil_wready,
  output logic      [ 1:0]                s_axil_bresp,
  output logic                            s_axil_bvalid,
  input  wire logic                       s_axil_bready,
  input  wire logic [31:0]                s_axil_araddr,
  input  wire logic [ 2:0]                s_axil_arprot,
  input  wire logic                       s_axil_arvalid,
  output logic                            s_axil_arready,
  output logic      [31:0]                s_axil_rdata,
  output logic      [ 1:0]                s_axil_rresp,
  output logic                            s_axil_rvalid,
  input  wire logic                       s_axil_rready,
  // master ports (to the slaves)
  output logic      [N_SLAVES-1:0][31:0]  m_axil_awaddr,
  output logic      [N_SLAVES-1:0][ 2:0]  m_axil_awprot,
  output logic      [N_SLAVES-1:0]        m_axil_awvalid,
  input  wire logic [N_SLAVES-1:0]        m_axil_awready,
  output logic      [N_SLAVES-1:0][31:0]  m_axil_wdata,
  output logic      [N_SLAVES-1:0][ 3:0]  m_axil_wstrb,
  output logic      [N_SLAVES-1:0]        m_axil_wvalid,
  input  wire logic [N_SLAVES-1:0]        m_axil_wready,
  input  wire logic [N_SLAVES-1:0][ 1:0]  m_axil_bresp,
  input  wire logic [N_SLAVES-1:0]        m_axil_bvalid,
  output logic      [N_SLAVES-1:0]        m_axil_bready,
  output logic      [N_SLAVES-1:0][31:0]  m_axil_araddr,
  output logic      [N_SLAVES-1:0][ 2:0]  m_axil_arprot,
  output logic      [N_SLAVES-1:0]        m_axil_arvalid,
  input  wire logic [N_SLAVES-1:0]        m_axil_arready,
  input  wire logic [N_SLAVES-1:0][31:0]  m_axil_rdata,
  input  wire logic [N_SLAVES-1:0][ 1:0]  m_axil_rresp,
  input  wire logic [N_SLAVES-1:0]        m_axil_rvalid,
  output logic      [N_SLAVES-1:0]        m_axil_rready,
  // events, for axil_timer (one-cycle pulses)
  output logic                            wdt_event,
  output logic                            orphan_event,
  output logic      [$clog2(N_SLAVES+1)-1:0] evt_slave
);
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10, DECERR = 2'b11;
  localparam int SW = $clog2(N_SLAVES + 1);
  localparam int CW = $clog2(WDT_CYCLES + 1);

  // ------------------------------------------------- elaboration checks
  generate
    if (N_SLAVES < 1) begin : g_bad_n
      $fatal(1, "axil_interconnect: N_SLAVES must be >= 1");
    end
    if (WDT_CYCLES < 2) begin : g_bad_wdt
      $fatal(1, "axil_interconnect: WDT_CYCLES must be >= 2");
    end
    for (genvar i = 0; i < N_SLAVES; i++) begin : g_chk
      if ((BASE[i] & ~MASK[i]) != 32'h0) begin : g_align
        $fatal(1, "axil_interconnect: BASE[%0d] has bits outside MASK[%0d]", i, i);
      end
      for (genvar j = i + 1; j < N_SLAVES; j++) begin : g_ovl
        if ((BASE[i] & MASK[i] & MASK[j]) == (BASE[j] & MASK[i] & MASK[j])) begin : g_overlap
          $fatal(1, "axil_interconnect: regions %0d and %0d overlap", i, j);
        end
      end
    end
  endgenerate

  // -------------------------------------------- master-side holding regs
  logic        aw_full, w_full, ar_full;
  logic [31:0] aw_addr, w_data, ar_addr;
  logic [ 2:0] aw_prot, ar_prot;
  logic [ 3:0] w_strb;

  assign s_axil_awready = !aw_full;
  assign s_axil_wready  = !w_full;
  assign s_axil_arready = !ar_full;

  // ------------------------------------------------------------- engine
  typedef enum logic [1:0] {
    E_IDLE = 2'd0,
    E_FWD  = 2'd1,
    E_WAIT = 2'd2,
    E_RESP = 2'd3
  } estate_t;

  estate_t              est;
  logic                 cur_write;   // transaction in the engine is a write
  logic [SW-1:0]        sel;         // its slave
  logic [CW-1:0]        wdt;
  logic [N_SLAVES-1:0]  orphan_b, orphan_r;  // owes a discarded B / R

  // decode of the transaction the engine would take next
  wire        take_write = aw_full && w_full;
  wire [31:0] dec_addr   = take_write ? aw_addr : ar_addr;
  logic [N_SLAVES-1:0] hit;
  logic [SW-1:0]       hit_idx;
  always_comb begin
    hit_idx = '0;
    for (int i = 0; i < N_SLAVES; i++) begin
      hit[i] = (dec_addr & MASK[i]) == BASE[i];
      if (hit[i]) hit_idx = SW'(i);
    end
  end
  wire hit_any     = |hit;
  wire hit_orphan  = |(hit & (orphan_b | orphan_r));

  // the selected slave's response
  wire       sel_bvalid = m_axil_bvalid[sel];
  wire       sel_rvalid = m_axil_rvalid[sel];
  wire       resp_now   = (est == E_WAIT) && (cur_write ? sel_bvalid : sel_rvalid);
  // every request channel of the transaction finished: never raised, done, or handshaking now
  wire       reqs_done  = cur_write ? ((!m_axil_awvalid[sel] || m_axil_awready[sel]) &&
                                       (!m_axil_wvalid[sel]  || m_axil_wready[sel]))
                                    : (!m_axil_arvalid[sel] || m_axil_arready[sel]);
  wire       timeout    = (est == E_FWD || est == E_WAIT) && !resp_now && (wdt == CW'(WDT_CYCLES - 1));

  // broadcast payload
  always_comb begin
    for (int i = 0; i < N_SLAVES; i++) begin
      m_axil_awaddr[i] = aw_addr;
      m_axil_awprot[i] = aw_prot;
      m_axil_wdata[i]  = w_data;
      m_axil_wstrb[i]  = w_strb;
      m_axil_araddr[i] = ar_addr;
      m_axil_arprot[i] = ar_prot;
      // READY toward a slave: the engine waiting on it, or a discarded response
      m_axil_bready[i] = orphan_b[i] || (est == E_WAIT && cur_write && sel == SW'(i));
      m_axil_rready[i] = orphan_r[i] || (est == E_WAIT && !cur_write && sel == SW'(i));
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      aw_full        <= 1'b0;
      w_full         <= 1'b0;
      ar_full        <= 1'b0;
      aw_addr        <= '0;
      aw_prot        <= '0;
      w_data         <= '0;
      w_strb         <= '0;
      ar_addr        <= '0;
      ar_prot        <= '0;
      est            <= E_IDLE;
      cur_write      <= 1'b0;
      sel            <= '0;
      wdt            <= '0;
      orphan_b       <= '0;
      orphan_r       <= '0;
      m_axil_awvalid <= '0;
      m_axil_wvalid  <= '0;
      m_axil_arvalid <= '0;
      s_axil_bvalid  <= 1'b0;
      s_axil_bresp   <= OKAY;
      s_axil_rvalid  <= 1'b0;
      s_axil_rresp   <= OKAY;
      s_axil_rdata   <= '0;
      wdt_event      <= 1'b0;
      orphan_event   <= 1'b0;
      evt_slave      <= '0;
    end else begin
      wdt_event    <= 1'b0;
      orphan_event <= 1'b0;

      // master-side request capture
      if (s_axil_awvalid && s_axil_awready) begin
        aw_full <= 1'b1;
        aw_addr <= s_axil_awaddr;
        aw_prot <= s_axil_awprot;
      end
      if (s_axil_wvalid && s_axil_wready) begin
        w_full <= 1'b1;
        w_data <= s_axil_wdata;
        w_strb <= s_axil_wstrb;
      end
      if (s_axil_arvalid && s_axil_arready) begin
        ar_full <= 1'b1;
        ar_addr <= s_axil_araddr;
        ar_prot <= s_axil_arprot;
      end

      // slave-side request handshakes: a VALID drops only on its handshake,
      // whether or not the engine still waits for that slave (orphans)
      for (int i = 0; i < N_SLAVES; i++) begin
        if (m_axil_awvalid[i] && m_axil_awready[i]) m_axil_awvalid[i] <= 1'b0;
        if (m_axil_wvalid[i] && m_axil_wready[i]) m_axil_wvalid[i] <= 1'b0;
        if (m_axil_arvalid[i] && m_axil_arready[i]) m_axil_arvalid[i] <= 1'b0;
        // discarded late responses end the orphan state
        if (orphan_b[i] && m_axil_bvalid[i]) orphan_b[i] <= 1'b0;
        if (orphan_r[i] && m_axil_rvalid[i]) orphan_r[i] <= 1'b0;
      end

      unique case (est)
        E_IDLE: begin
          if (take_write || ar_full) begin
            cur_write <= take_write;
            wdt       <= '0;
            if (!hit_any) begin                     // default slave
              est <= E_RESP;
              if (take_write) begin
                s_axil_bvalid <= 1'b1;
                s_axil_bresp  <= DECERR;
              end else begin
                s_axil_rvalid <= 1'b1;
                s_axil_rresp  <= DECERR;
                s_axil_rdata  <= '0;
              end
            end else if (hit_orphan) begin          // still owes a timed-out response
              est          <= E_RESP;
              orphan_event <= 1'b1;
              evt_slave    <= hit_idx;
              if (take_write) begin
                s_axil_bvalid <= 1'b1;
                s_axil_bresp  <= SLVERR;
              end else begin
                s_axil_rvalid <= 1'b1;
                s_axil_rresp  <= SLVERR;
                s_axil_rdata  <= '0;
              end
            end else begin                          // forward
              est <= E_FWD;
              sel <= hit_idx;
              if (take_write) begin
                m_axil_awvalid[hit_idx] <= 1'b1;
                m_axil_wvalid[hit_idx]  <= 1'b1;
              end else begin
                m_axil_arvalid[hit_idx] <= 1'b1;
              end
            end
          end
        end

        E_FWD, E_WAIT: begin
          if (resp_now) begin
            est <= E_RESP;
            if (cur_write) begin
              s_axil_bvalid <= 1'b1;
              s_axil_bresp  <= m_axil_bresp[sel];
            end else begin
              s_axil_rvalid <= 1'b1;
              s_axil_rresp  <= m_axil_rresp[sel];
              s_axil_rdata  <= m_axil_rdata[sel];
            end
          end else if (timeout) begin
            est       <= E_RESP;
            wdt_event <= 1'b1;
            evt_slave <= sel;
            if (cur_write) begin
              orphan_b[sel] <= 1'b1;
              s_axil_bvalid <= 1'b1;
              s_axil_bresp  <= SLVERR;
            end else begin
              orphan_r[sel] <= 1'b1;
              s_axil_rvalid <= 1'b1;
              s_axil_rresp  <= SLVERR;
              s_axil_rdata  <= '0;
            end
          end else begin
            wdt <= wdt + 1'b1;
            if (est == E_FWD && reqs_done) est <= E_WAIT;
          end
        end

        E_RESP: begin
          if (cur_write && s_axil_bvalid && s_axil_bready) begin
            s_axil_bvalid <= 1'b0;
            aw_full       <= 1'b0;
            w_full        <= 1'b0;
            est           <= E_IDLE;
          end else if (!cur_write && s_axil_rvalid && s_axil_rready) begin
            s_axil_rvalid <= 1'b0;
            ar_full       <= 1'b0;
            est           <= E_IDLE;
          end
        end

        default: est <= E_IDLE;
      endcase
    end
  end

endmodule

`default_nettype wire
