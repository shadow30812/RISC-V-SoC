// axi4_protocol_sva.sv -- AXI4 (full) protocol checker (Project 5, Phase 2).
//
// Extends Project 2's AXI4-Lite checker (deps/fft_amba/tb/assertions/
// axil_protocol_sva.sv) to bursts. Bind it to either side of a link; it only
// observes. Failures go through sva_pkg::report like every checker of the
// portfolio, so a run counts them instead of stopping.
//
// Checks (posedge clk, disabled while rst_n is low):
//   Handshake stability on all five channels: xVALID stays high until xREADY
//     and the whole payload (AW/AR: id, addr, len, size, burst; W: data,
//     strb, last; B: id, resp; R: id, data, resp, last) is stable meanwhile.
//   No X/Z on any VALID after reset (vacuous in 2-state simulators).
//   Address channel rules, at the AW / AR handshake:
//     AxSIZE no wider than the data bus; AxBURST not the reserved 2'b11;
//     WRAP: length 2, 4, 8 or 16 beats and an address aligned to the size;
//     INCR: the burst does not cross a 4 KB boundary.
//   Write data: W beats are matched to AW in order (AXI4 has no WID, and W
//     may run ahead of AW). Each write burst's beat count, delimited by
//     WLAST, must equal AWLEN + 1; a burst longer than 256 beats without
//     WLAST is flagged when it reaches beat 257.
//   Write response: BVALID only for a write whose AW and last W beat have
//     both been accepted, with BID equal to that write's AWID (the oldest
//     completed write with that ID).
//   Read data: per ID, R beats belong to the oldest outstanding AR with that
//     ID; RLAST exactly on its last beat; RVALID never for an ID with no
//     outstanding AR. Bursts of different IDs may interleave.
//   Outstanding bounds: accepted but unfinished reads <= MAX_READS, writes
//     <= MAX_WRITES.
// Counters (bursts, beats, responses, 4 KB-limited bursts) are exposed for
// the testbench's STATS line.

module axi4_protocol_sva #(
  parameter int    ADDR_W     = 32,
  parameter int    DATA_W     = 32,
  parameter int    ID_W       = 2,
  parameter int    MAX_READS  = 16,
  parameter int    MAX_WRITES = 16,
  parameter string NAME       = "axi4"
) (
  input logic                clk,
  input logic                rst_n,
  input logic [ID_W-1:0]     awid,
  input logic [ADDR_W-1:0]   awaddr,
  input logic [7:0]          awlen,
  input logic [2:0]          awsize,
  input logic [1:0]          awburst,
  input logic                awvalid,
  input logic                awready,
  input logic [DATA_W-1:0]   wdata,
  input logic [DATA_W/8-1:0] wstrb,
  input logic                wlast,
  input logic                wvalid,
  input logic                wready,
  input logic [ID_W-1:0]     bid,
  input logic [1:0]          bresp,
  input logic                bvalid,
  input logic                bready,
  input logic [ID_W-1:0]     arid,
  input logic [ADDR_W-1:0]   araddr,
  input logic [7:0]          arlen,
  input logic [2:0]          arsize,
  input logic [1:0]          arburst,
  input logic                arvalid,
  input logic                arready,
  input logic [ID_W-1:0]     rid,
  input logic [DATA_W-1:0]   rdata,
  input logic [1:0]          rresp,
  input logic                rlast,
  input logic                rvalid,
  input logic                rready
);
  localparam int NID = 1 << ID_W;
  localparam int MAX_SIZE = $clog2(DATA_W / 8);

  // ---------------- handshake stability ----------------
  a_aw_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (awvalid && !awready) |=> (awvalid && $stable({awid, awaddr, awlen, awsize, awburst})))
    else sva_pkg::report(NAME, "AW: valid dropped or payload changed before AWREADY");
  a_w_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (wvalid && !wready) |=> (wvalid && $stable({wdata, wstrb, wlast})))
    else sva_pkg::report(NAME, "W: valid dropped or payload changed before WREADY");
  a_b_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (bvalid && !bready) |=> (bvalid && $stable({bid, bresp})))
    else sva_pkg::report(NAME, "B: valid dropped or payload changed before BREADY");
  a_ar_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (arvalid && !arready) |=> (arvalid && $stable({arid, araddr, arlen, arsize, arburst})))
    else sva_pkg::report(NAME, "AR: valid dropped or payload changed before ARREADY");
  a_r_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (rvalid && !rready) |=> (rvalid && $stable({rid, rdata, rresp, rlast})))
    else sva_pkg::report(NAME, "R: valid dropped or payload changed before RREADY");

  a_known: assert property (@(posedge clk) disable iff (!rst_n)
      !$isunknown({awvalid, wvalid, bvalid, arvalid, rvalid}))
    else sva_pkg::report(NAME, "VALID is X/Z after reset");

  // ---------------- address-channel rules ----------------
  function automatic string addr_rule(logic [ADDR_W-1:0] a, logic [7:0] len, logic [2:0] size,
                                      logic [1:0] burst);
    longint unsigned bytes = (longint'(len) + 1) << size;
    if (size > MAX_SIZE) return $sformatf("size %0d wider than the %0d-bit bus", size, DATA_W);
    if (burst == 2'b11) return "reserved burst type 2'b11";
    if (burst == 2'b10) begin
      if (!(len == 1 || len == 3 || len == 7 || len == 15)) return $sformatf("WRAP length %0d beats", len + 1);
      if ((a & ((1 << size) - 1)) != 0) return "WRAP address not aligned to the size";
    end
    if (burst == 2'b01 && ((longint'(a) & 12'hFFF) + bytes) > 4096)
      return $sformatf("INCR burst at %h of %0d bytes crosses a 4 KB boundary", a, bytes);
    return "";
  endfunction

  // ---------------- burst and response accounting ----------------
  int unsigned n_aw, n_ar, n_w_beats, n_r_beats, n_b, n_w_bursts, n_r_bursts, n_4k_limited;
  int  aw_len_q[$];          // AWLEN + 1 of accepted AWs not yet matched with W data
  int  aw_id_q[$];
  int  w_len_q[$];           // beat counts of completed W bursts not yet matched with an AW
  int  w_beats;              // beats of the W burst in progress
  int  done_id_q[$];         // writes with AW and all W accepted, waiting for B (their AWIDs)
  int  writes_open;          // accepted AW, B not yet accepted
  int  ar_left [NID][$];     // per ID: beats left of each outstanding AR, oldest first
  int  reads_open;

  function automatic void match_writes();
    while (aw_len_q.size() > 0 && w_len_q.size() > 0) begin
      int al = aw_len_q.pop_front();
      int wl = w_len_q.pop_front();
      int id = aw_id_q.pop_front();
      if (al != wl) sva_pkg::report(NAME, $sformatf("write burst: AWLEN+1 = %0d but WLAST after %0d beats", al, wl));
      done_id_q.push_back(id);
    end
  endfunction

  always @(posedge clk) begin
    if (!rst_n) begin
      aw_len_q.delete(); aw_id_q.delete(); w_len_q.delete(); done_id_q.delete();
      for (int i = 0; i < NID; i++) ar_left[i].delete();
      w_beats <= 0; writes_open <= 0; reads_open <= 0;
    end else begin
      // responses first: a response in the cycle its request is accepted is illegal
      // B
      if (bvalid) begin
        int k = -1;
        foreach (done_id_q[i]) if (k < 0 && done_id_q[i] == int'(bid)) k = i;
        if (k < 0)
          sva_pkg::report(NAME, $sformatf("BVALID (BID %0d) without a write whose AW and last W were accepted", bid));
        else if (bready) begin
          done_id_q.delete(k);
          n_b++;
        end
      end
      // R
      if (rvalid) begin
        if (ar_left[rid].size() == 0)
          sva_pkg::report(NAME, $sformatf("RVALID (RID %0d) without an outstanding AR with that ID", rid));
        else if (rready) begin
          int left = ar_left[rid][0] - 1;
          n_r_beats++;
          if (rlast != (left == 0))
            sva_pkg::report(NAME, $sformatf("R (RID %0d): RLAST %0d with %0d beats left", rid, rlast, left));
          if (rlast || left == 0) begin
            void'(ar_left[rid].pop_front());
            n_r_bursts++;
          end else ar_left[rid][0] = left;
        end
      end
      // AW
      if (awvalid && awready) begin
        string e = addr_rule(awaddr, awlen, awsize, awburst);
        if (e != "") sva_pkg::report(NAME, {"AW: ", e});
        if (awburst == 2'b01 && (((longint'(awaddr) & 12'hFFF) + ((longint'(awlen) + 1) << awsize)) == 4096))
          n_4k_limited++;
        aw_len_q.push_back(int'(awlen) + 1);
        aw_id_q.push_back(int'(awid));
        n_aw++;
      end
      // W
      if (wvalid && wready) begin
        n_w_beats++;
        if (wlast) begin
          w_len_q.push_back(w_beats + 1);
          w_beats <= 0;
          n_w_bursts++;
        end else begin
          if (w_beats + 1 == 256)
            sva_pkg::report(NAME, "W: 256 beats without WLAST");
          w_beats <= w_beats + 1;
        end
      end
      match_writes();
      writes_open <= writes_open + int'(awvalid && awready) - int'(bvalid && bready);
      // AR
      if (arvalid && arready) begin
        string e = addr_rule(araddr, arlen, arsize, arburst);
        if (e != "") sva_pkg::report(NAME, {"AR: ", e});
        if (arburst == 2'b01 && (((longint'(araddr) & 12'hFFF) + ((longint'(arlen) + 1) << arsize)) == 4096))
          n_4k_limited++;
        ar_left[arid].push_back(int'(arlen) + 1);
        n_ar++;
      end
      reads_open <= reads_open + int'(arvalid && arready) - int'(rvalid && rready && rlast);
      if (reads_open > MAX_READS) sva_pkg::report(NAME, $sformatf("%0d reads outstanding (max %0d)", reads_open, MAX_READS));
      if (writes_open > MAX_WRITES) sva_pkg::report(NAME, $sformatf("%0d writes outstanding (max %0d)", writes_open, MAX_WRITES));
    end
  end
endmodule : axi4_protocol_sva
