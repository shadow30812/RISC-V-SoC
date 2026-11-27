// axi_lite_driver.sv -- AXI4-Lite master BFM.
//
// write()/read() perform one transaction each.  To exercise the slave's
// channel independence every write randomly chooses one of three orders --
// AW before W, W before AW, or both together -- with random gaps, and
// BREADY/RREADY are asserted after a random delay.  Concurrent callers are
// serialised by an internal lock.  Drive at negedge, sample at negedge+1.

module axi_lite_driver #(
  parameter int ADDR_W = 8
) (
  input  logic               clk,
  output logic [ADDR_W-1:0]  awaddr,
  output logic [2:0]         awprot,
  output logic               awvalid,
  input  logic               awready,
  output logic [31:0]        wdata,
  output logic [3:0]         wstrb,
  output logic               wvalid,
  input  logic               wready,
  input  logic [1:0]         bresp,
  input  logic               bvalid,
  output logic               bready,
  output logic [ADDR_W-1:0]  araddr,
  output logic [2:0]         arprot,
  output logic               arvalid,
  input  logic               arready,
  input  logic [31:0]        rdata,
  input  logic [1:0]         rresp,
  input  logic               rvalid,
  output logic               rready
);
  longint unsigned rs = 7;
  int unsigned     max_gap = 3;          // random gaps 0..max_gap cycles
  bit              busy = 1'b0;
  bit              no_lock = 1'b0;     // allow a concurrent read and write
  int unsigned     n_wr = 0, n_rd = 0;

  initial begin
    awaddr = '0; awprot = '0; awvalid = 1'b0;
    wdata = '0; wstrb = '0; wvalid = 1'b0; bready = 1'b0;
    araddr = '0; arprot = '0; arvalid = 1'b0; rready = 1'b0;
  end

  function automatic void configure(longint unsigned seed, int unsigned gap);
    rs = tb_pkg::rng_seed(seed, 303);
    max_gap = gap;
  endfunction

  task automatic lock();
    if (no_lock) return;
    while (busy) @(negedge clk);
    busy = 1'b1;
  endtask

  task automatic gap();
    int unsigned g;
    g = tb_pkg::rng_range(rs, 0, max_gap);
    repeat (g) @(negedge clk);
  endtask

  task automatic do_aw(input logic [ADDR_W-1:0] a);
    awaddr = a; awprot = 3'b000; awvalid = 1'b1;
    #1;
    while (!awready) begin @(negedge clk); #1; end
    @(negedge clk);
    awvalid = 1'b0;
  endtask

  task automatic do_w(input logic [31:0] d, input logic [3:0] s);
    wdata = d; wstrb = s; wvalid = 1'b1;
    #1;
    while (!wready) begin @(negedge clk); #1; end
    @(negedge clk);
    wvalid = 1'b0;
  endtask

  task automatic write(input logic [ADDR_W-1:0] a, input logic [31:0] d,
                       input logic [3:0] s, output logic [1:0] resp);
    int unsigned order;
    lock();
    @(negedge clk);
    order = tb_pkg::rng_range(rs, 0, 2);
    case (order)
      0: begin gap(); do_aw(a); gap(); do_w(d, s); end
      1: begin gap(); do_w(d, s); gap(); do_aw(a); end
      default: begin
        gap();
        fork
          do_aw(a);
          do_w(d, s);
        join
      end
    endcase
    gap();
    bready = 1'b1;
    #1;
    while (!bvalid) begin @(negedge clk); #1; end
    resp = bresp;
    @(negedge clk);
    bready = 1'b0;
    n_wr++;
    busy = 1'b0;
  endtask

  task automatic read(input logic [ADDR_W-1:0] a, output logic [31:0] d,
                      output logic [1:0] resp);
    lock();
    @(negedge clk);
    gap();
    araddr = a; arprot = 3'b000; arvalid = 1'b1;
    #1;
    while (!arready) begin @(negedge clk); #1; end
    @(negedge clk);
    arvalid = 1'b0;
    gap();
    rready = 1'b1;
    #1;
    while (!rvalid) begin @(negedge clk); #1; end
    d = rdata;
    resp = rresp;
    @(negedge clk);
    rready = 1'b0;
    n_rd++;
    busy = 1'b0;
  endtask
endmodule : axi_lite_driver
