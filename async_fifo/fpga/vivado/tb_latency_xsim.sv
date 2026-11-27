// tb_latency_xsim.sv -- latency and capacity of async_fifo vs xpm_fifo_async
// under the same stimulus and the same definitions (Vivado xsim; used by
// scripts/compare_xpm.py). IMPL = 0: async_fifo, 1: xpm_fifo_wrap.
//
// Measured (same definitions as tb_async_fifo's latency bench):
//   w2r      rclk edges after the accepting wclk edge until the edge after which
//            rempty is low, for a word written into an empty FIFO
//   release  wclk edges after one accepted read from a full FIFO until the edge
//            after which wfull is low
//   capacity writes accepted from empty, with no reads, before wfull
// Also a data check on every word read. Prints one RESULT line.

`timescale 1ns / 1ps
`default_nettype none

module tb_latency_xsim #(
    parameter int unsigned IMPL       = 0,
    parameter int unsigned DATA_WIDTH = 32,
    parameter int unsigned ADDR_WIDTH = 4,
    parameter int unsigned WPER_PS    = 10000,
    parameter int unsigned RPER_PS    = 13000,
    parameter int unsigned WORDS      = 50
);
  localparam int unsigned DEPTH = 1 << ADDR_WIDTH;

  logic wclk = 0, rclk = 0, wrst_n = 0, winc = 0, rinc = 0;
  logic [DATA_WIDTH-1:0] wdata = '0, rdata;
  logic wfull, rempty, wbusy, rbusy;

  always #(WPER_PS * 0.5ps) wclk = ~wclk;
  initial begin
    #(RPER_PS * 0.37ps);  // arbitrary phase
    forever #(RPER_PS * 0.5ps) rclk = ~rclk;
  end

  generate
    if (IMPL == 0) begin : g_dut
      logic rrst_n;
      assign rrst_n = wrst_n;
      async_fifo #(.DATA_WIDTH(DATA_WIDTH), .ADDR_WIDTH(ADDR_WIDTH), .SYNC_STAGES(2)) dut (
          .wclk(wclk), .wrst_n(wrst_n), .winc(winc), .wdata(wdata), .wfull(wfull), .wr_level(),
          .rclk(rclk), .rrst_n(rrst_n), .rinc(rinc), .rdata(rdata), .rempty(rempty), .rd_level());
      assign wbusy = 1'b0;
      assign rbusy = 1'b0;
    end else begin : g_dut
      xpm_fifo_wrap #(.DATA_WIDTH(DATA_WIDTH), .DEPTH(DEPTH), .SYNC_STAGES(2)) dut (
          .wclk(wclk), .wrst_n(wrst_n), .winc(winc), .wdata(wdata), .wfull(wfull), .wbusy(wbusy),
          .rclk(rclk), .rinc(rinc), .rdata(rdata), .rempty(rempty), .rbusy(rbusy));
    end
  endgenerate

  int unsigned w2r_min = 999, w2r_max = 0, rel_min = 999, rel_max = 0, capacity = 0, errors = 0;
  real w2r_sum = 0, rel_sum = 0;
  logic [DATA_WIDTH-1:0] expq[$];

  // drive 1 ps after the edge
  task automatic wr_pulse(input logic [DATA_WIDTH-1:0] d);
    @(posedge wclk); #1ps; winc = 1; wdata = d;
    @(posedge wclk); #1ps; winc = 0;
  endtask

  task automatic rd_one();
    logic [DATA_WIDTH-1:0] e;
    @(posedge rclk); #1ps; rinc = 1;
    @(posedge rclk);
    e = expq.pop_front();
    if (rdata !== e) errors++;
    #1ps; rinc = 0;
  endtask

  initial begin
    int unsigned n;
    realtime t0;
    repeat (20) @(posedge wclk);
    #1ps wrst_n = 1;
    // wait out XPM's reset-busy (no-op for async_fifo)
    repeat (40) @(posedge wclk);
    wait (!wbusy && !rbusy);
    repeat (10) @(posedge rclk);

    // write -> visible
    for (int k = 0; k < WORDS; k++) begin
      logic [DATA_WIDTH-1:0] d;
      d = DATA_WIDTH'($urandom);
      expq.push_back(d);
      @(posedge wclk); #1ps; winc = 1; wdata = d;
      @(posedge wclk); t0 = $realtime; #1ps; winc = 0;
      n = 0;
      do begin @(posedge rclk); if ($realtime > t0) n++; end while (rempty);
      n = n - 1;
      if (n < w2r_min) w2r_min = n;
      if (n > w2r_max) w2r_max = n;
      w2r_sum += n;
      rd_one();
      repeat (12) @(posedge wclk);
    end

    // capacity and full-flag release
    for (int k = 0; k < WORDS; k++) begin
      int unsigned c;
      c = 0;
      // one write attempt per wclk edge until the writer sees full; a write is
      // accepted at an edge where wfull (sampled at that edge) is low
      @(posedge wclk);
      #1ps winc = 1;
      wdata = DATA_WIDTH'($urandom);
      forever begin
        @(posedge wclk);
        if (wfull) break;
        expq.push_back(wdata);
        c++;
        #1ps wdata = DATA_WIDTH'($urandom);
      end
      #1ps winc = 0;
      capacity = c;
      repeat (6) @(posedge rclk);
      rd_one();
      t0 = $realtime;
      n = 0;
      do begin @(posedge wclk); if ($realtime > t0) n++; end while (wfull);
      n = n - 1;
      if (n < rel_min) rel_min = n;
      if (n > rel_max) rel_max = n;
      rel_sum += n;
      while (expq.size() != 0) begin
        @(posedge rclk);
        if (!rempty) rd_one();
      end
      repeat (12) @(posedge wclk);
    end

    $display("RESULT impl=%0d w2r_min=%0d w2r_max=%0d w2r_mean=%0.3f release_min=%0d release_max=%0d release_mean=%0.3f capacity=%0d errors=%0d",
             IMPL, w2r_min, w2r_max, w2r_sum / WORDS, rel_min, rel_max, rel_sum / WORDS, capacity, errors);
    $finish;
  end
endmodule

`default_nettype wire
