// fifo_if.sv -- write-side and read-side interfaces of the async FIFO harness
// (simulation only). Widths are the harness maxima; the testbench connects
// the DUT to the low DATA_WIDTH / ADDR_WIDTH+1 bits.

`default_nettype none

interface fifo_wr_if;
  logic        wclk;
  logic        wrst_n;
  logic        winc;
  logic [127:0] wdata;
  logic        wfull;
  logic [31:0] wr_level;
endinterface : fifo_wr_if

interface fifo_rd_if;
  logic        rclk;
  logic        rrst_n;
  logic        rinc;
  logic [127:0] rdata;
  logic        rempty;
  logic [31:0] rd_level;
endinterface : fifo_rd_if

`default_nettype wire
