// axil_mem_slave.sv -- behavioural AXI4-Lite slave for the unit benches.
//
// Behaviour by address offset bits [3:2]:
//   0, 1  word memory (unwritten words read hash(IDX, addr)), OKAY
//   2     "late": OKAY response after LATE_CYCLES (beyond the interconnect
//         watchdog); writes are not stored
//   3     SLVERR response, no effect, read data 0xBAD0_0000 | IDX
// READY on AW / W / AR is random (P_READY %), the response latency random in
// 0..max_lat (set by the bench through max_lat_i). One write (AW + W) and one
// read are held at a time, as fft_amba's axi_lite_slave does.
// Exposes handshake counters and the late-response state for the scoreboard.

`default_nettype none

module axil_mem_slave #(
  parameter int IDX         = 0,
  parameter int LATE_CYCLES = 100
) (
  input  wire logic        clk,
  input  wire logic        rst_n,
  input  wire logic [31:0] awaddr,
  input  wire logic [ 2:0] awprot,
  input  wire logic        awvalid,
  output logic             awready,
  input  wire logic [31:0] wdata,
  input  wire logic [ 3:0] wstrb,
  input  wire logic        wvalid,
  output logic             wready,
  output logic      [ 1:0] bresp,
  output logic             bvalid,
  input  wire logic        bready,
  input  wire logic [31:0] araddr,
  input  wire logic [ 2:0] arprot,
  input  wire logic        arvalid,
  output logic             arready,
  output logic      [31:0] rdata,
  output logic      [ 1:0] rresp,
  output logic             rvalid,
  input  wire logic        rready,
  // bench control / observation
  input  wire int          p_ready_i,
  input  wire int          max_lat_i,
  output int unsigned      aw_hs,
  output int unsigned      w_hs,
  output int unsigned      ar_hs,
  output int unsigned      b_hs,
  output int unsigned      r_hs,
  output logic             late_pending,  // a late response is owed
  output int               late_left,     // cycles until it is presented
  output logic             late_done      // pulse: the late response was handshaken
);
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10;

  function automatic logic [31:0] hash_word(logic [31:0] a);
    return (a * 32'h9E37_79B1) ^ (32'h5A5A_0F0F + 32'(IDX) * 32'h0101_0101);
  endfunction

  logic [31:0] mem[logic [31:0]];
  logic        aw_held, w_held;
  logic [31:0] aw_q, w_q, ar_q;
  int          b_wait, r_wait;
  logic        b_late, r_late;

  wire unused = &{1'b0, awprot, arprot, wstrb};

  function automatic int lat_for(logic [31:0] a);
    if (a[3:2] == 2'd2) return LATE_CYCLES;
    return int'($urandom % (max_lat_i + 1));
  endfunction

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      awready <= 1'b0; wready <= 1'b0; arready <= 1'b0;
      bvalid <= 1'b0; rvalid <= 1'b0; bresp <= OKAY; rresp <= OKAY; rdata <= '0;
      aw_held <= 1'b0; w_held <= 1'b0; b_wait <= -1; r_wait <= -1; b_late <= 1'b0; r_late <= 1'b0;
      aw_hs <= 0; w_hs <= 0; ar_hs <= 0; b_hs <= 0; r_hs <= 0;
      late_done <= 1'b0;
    end else begin
      late_done <= 1'b0;
      if (awvalid && awready) begin aw_hs <= aw_hs + 1; aw_held <= 1'b1; aw_q <= awaddr; end
      if (wvalid && wready) begin w_hs <= w_hs + 1; w_held <= 1'b1; w_q <= wdata; end
      if (arvalid && arready) begin
        ar_hs <= ar_hs + 1; ar_q <= araddr; r_wait <= lat_for(araddr); r_late <= (araddr[3:2] == 2'd2);
      end
      if (aw_held && w_held && !bvalid && b_wait < 0) begin
        b_wait <= lat_for(aw_q);
        b_late <= (aw_q[3:2] == 2'd2);
      end
      if (b_wait == 0) begin
        bvalid <= 1'b1;
        bresp  <= (aw_q[3:2] == 2'd3) ? SLVERR : OKAY;
        if (!aw_q[3]) mem[aw_q] <= w_q;  // offsets 0x0 and 0x4 are memory
        aw_held <= 1'b0; w_held <= 1'b0; b_wait <= -1;
      end else if (b_wait > 0) b_wait <= b_wait - 1;
      if (bvalid && bready) begin
        bvalid <= 1'b0; b_hs <= b_hs + 1;
        if (b_late) begin late_done <= 1'b1; b_late <= 1'b0; end
      end
      if (r_wait == 0) begin
        rvalid <= 1'b1;
        if (ar_q[3:2] == 2'd3) begin rresp <= SLVERR; rdata <= 32'hBAD0_0000 | 32'(IDX); end
        else begin rresp <= OKAY; rdata <= mem.exists(ar_q) ? mem[ar_q] : hash_word(ar_q); end
        r_wait <= -1;
      end else if (r_wait > 0) r_wait <= r_wait - 1;
      if (rvalid && rready) begin
        rvalid <= 1'b0; r_hs <= r_hs + 1;
        if (r_late) begin late_done <= 1'b1; r_late <= 1'b0; end
      end
      awready <= !(aw_held || (awvalid && awready)) && (int'($urandom % 100) < p_ready_i);
      wready  <= !(w_held || (wvalid && wready)) && (int'($urandom % 100) < p_ready_i);
      arready <= (r_wait < 0) && !rvalid && !(arvalid && arready) && (int'($urandom % 100) < p_ready_i);
    end
  end

  assign late_pending = (b_late && (b_wait >= 0 || bvalid)) || (r_late && (r_wait >= 0 || rvalid)) ||
                        (aw_held && w_held && b_wait < 0 && !bvalid && aw_q[3:2] == 2'd2);
  assign late_left    = b_late ? (bvalid ? 0 : b_wait) : (r_late ? (rvalid ? 0 : r_wait) : 0);
endmodule

`default_nettype wire
