// axil_timer.sv -- cycle counter, bus-error capture, FIFO high-water marks
// and the test-signature register (docs/memory_map.md section 8).
//
// Front end: fft_amba's axi_lite_slave (ADDR_W = 6); the bank answers every
// request in the cycle it is made (ack = req), so B / R are valid two cycles
// after the request handshakes.
//
//   0x00 CYCLE_LO  R    low word of the 64-bit counter; latches the high word
//   0x04 CYCLE_HI  R    high word latched by the last CYCLE_LO read
//   0x08 BUS_ERR   R/W1C [0] SLVERR [1] DECERR [2] WDT_TIMEOUT [3] ORPHAN
//                        [4] OVERFLOW; [8] ERR_WRITE (RO: direction of ERR_ADDR)
//   0x0C ERR_ADDR  R    address of the first error while [1:0] were clear
//   0x10 ERR_COUNT R/W  error responses (saturating); a write clears it
//   0x14 TX_HWM    R/W  highest tx_level seen; a write clears it
//   0x18 RX_HWM    R/W  highest rx_level seen; a write clears it
//   0x1C TEST      R/W  test signature (test_we / test_value to the bench)
//   0x20 CONSOLE   W    [7:0] to the bench console; reads 0
//   0x24 VERSION   R    0x5301_0000
//   0x28 WDT_LIMIT R    WDT_LIMIT parameter
//   else                SLVERR; also a write of a read-only register, or any
//                       write with WSTRB != 4'hF (no side effect)
// A sticky bit set by an event in the same cycle as its W1C write stays set.

`default_nettype none

module axil_timer #(
  parameter int          LEVEL_W   = 16,
  parameter logic [31:0] WDT_LIMIT = 32'd4096,
  parameter logic [31:0] VERSION   = 32'h5301_0000
) (
  input  wire logic               clk,
  input  wire logic               rst_n,
  // AXI4-Lite slave
  input  wire logic [ 5:0]        s_axil_awaddr,
  input  wire logic [ 2:0]        s_axil_awprot,
  input  wire logic               s_axil_awvalid,
  output logic                    s_axil_awready,
  input  wire logic [31:0]        s_axil_wdata,
  input  wire logic [ 3:0]        s_axil_wstrb,
  input  wire logic               s_axil_wvalid,
  output logic                    s_axil_wready,
  output logic      [ 1:0]        s_axil_bresp,
  output logic                    s_axil_bvalid,
  input  wire logic               s_axil_bready,
  input  wire logic [ 5:0]        s_axil_araddr,
  input  wire logic [ 2:0]        s_axil_arprot,
  input  wire logic               s_axil_arvalid,
  output logic                    s_axil_arready,
  output logic      [31:0]        s_axil_rdata,
  output logic      [ 1:0]        s_axil_rresp,
  output logic                    s_axil_rvalid,
  input  wire logic               s_axil_rready,
  // bus-error event from mmio2axil
  input  wire logic               err_valid,
  input  wire logic [ 1:0]        err_resp,
  input  wire logic [31:0]        err_addr,
  input  wire logic               err_write,
  // events from axil_interconnect
  input  wire logic               wdt_event,
  input  wire logic               orphan_event,
  // FIFO levels local to this clock domain (TX wr_level, RX rd_level)
  input  wire logic [LEVEL_W-1:0] tx_level,
  input  wire logic [LEVEL_W-1:0] rx_level,
  // to the testbench (unconnected on FPGA)
  output logic                    test_we,
  output logic      [31:0]        test_value,
  output logic                    console_we,
  output logic      [ 7:0]        console_char
);
  localparam logic [1:0] DECERR = 2'b11;

  logic [5:0]  wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;
  logic [3:0]  wr_strb;
  logic        wr_req, rd_req, wr_err, rd_err;

  axi_lite_slave #(.ADDR_W(6), .DATA_W(32)) u_axil (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(s_axil_awaddr), .s_axil_awprot(s_axil_awprot), .s_axil_awvalid(s_axil_awvalid),
      .s_axil_awready(s_axil_awready), .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb),
      .s_axil_wvalid(s_axil_wvalid), .s_axil_wready(s_axil_wready), .s_axil_bresp(s_axil_bresp),
      .s_axil_bvalid(s_axil_bvalid), .s_axil_bready(s_axil_bready), .s_axil_araddr(s_axil_araddr),
      .s_axil_arprot(s_axil_arprot), .s_axil_arvalid(s_axil_arvalid), .s_axil_arready(s_axil_arready),
      .s_axil_rdata(s_axil_rdata), .s_axil_rresp(s_axil_rresp), .s_axil_rvalid(s_axil_rvalid),
      .s_axil_rready(s_axil_rready),
      .wr_req(wr_req), .wr_addr(wr_addr), .wr_data(wr_data), .wr_strb(wr_strb), .wr_ack(wr_req), .wr_err(wr_err),
      .rd_req(rd_req), .rd_addr(rd_addr), .rd_ack(rd_req), .rd_data(rd_data), .rd_err(rd_err));

  // ------------------------------------------------------------ registers
  logic [63:0]        cycle;
  logic [31:0]        cycle_hi_latch;
  logic [4:0]         bus_err;      // [0] SLVERR [1] DECERR [2] WDT [3] ORPHAN [4] OVERFLOW
  logic               err_dir;
  logic [31:0]        err_addr_q, err_count, test_q;
  logic [LEVEL_W-1:0] tx_hwm, rx_hwm;

  wire [3:0] wsel = wr_addr[5:2];
  wire [3:0] rsel = rd_addr[5:2];

  // write decode: which registers accept writes, and when a write errors
  wire w_ok_reg = (wsel == 4'h2) || (wsel == 4'h4) || (wsel == 4'h5) || (wsel == 4'h6) ||
                  (wsel == 4'h7) || (wsel == 4'h8);
  assign wr_err = !w_ok_reg || (wr_strb != 4'hF);
  wire   wr_do  = wr_req && !wr_err;

  assign rd_err = (rsel > 4'hA);
  always_comb begin
    unique case (rsel)
      4'h0:    rd_data = cycle[31:0];
      4'h1:    rd_data = cycle_hi_latch;
      4'h2:    rd_data = {23'h0, err_dir, 3'h0, bus_err};
      4'h3:    rd_data = err_addr_q;
      4'h4:    rd_data = err_count;
      4'h5:    rd_data = 32'(tx_hwm);
      4'h6:    rd_data = 32'(rx_hwm);
      4'h7:    rd_data = test_q;
      4'h8:    rd_data = 32'h0;          // CONSOLE is write-only, reads 0
      4'h9:    rd_data = VERSION;
      4'hA:    rd_data = WDT_LIMIT;
      default: rd_data = 32'h0;
    endcase
  end

  // error events (bridge responses plus interconnect watchdog / orphan)
  wire        err_slverr = err_valid && (err_resp != DECERR);
  wire        err_decerr = err_valid && (err_resp == DECERR);
  wire [4:0]  set_bits   = {err_valid && (bus_err[1:0] != 2'b00), orphan_event, wdt_event, err_decerr, err_slverr};
  wire [4:0]  clr_bits   = (wr_do && wsel == 4'h2) ? wr_data[4:0] : 5'h0;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cycle          <= '0;
      cycle_hi_latch <= '0;
      bus_err        <= '0;
      err_dir        <= 1'b0;
      err_addr_q     <= '0;
      err_count      <= '0;
      tx_hwm         <= '0;
      rx_hwm         <= '0;
      test_q         <= '0;
      test_we        <= 1'b0;
      test_value     <= '0;
      console_we     <= 1'b0;
      console_char   <= '0;
    end else begin
      cycle      <= cycle + 64'd1;
      test_we    <= 1'b0;
      console_we <= 1'b0;

      if (rd_req && rsel == 4'h0) cycle_hi_latch <= cycle[63:32];

      // sticky flags: a set event wins over a clearing write in the same cycle
      bus_err <= (bus_err & ~clr_bits) | set_bits;
      if (err_valid && bus_err[1:0] == 2'b00) begin
        err_addr_q <= err_addr;
        err_dir    <= err_write;
      end
      if (wr_do && wsel == 4'h4) err_count <= '0;
      else if (err_valid && err_count != 32'hFFFF_FFFF) err_count <= err_count + 32'd1;

      if (wr_do && wsel == 4'h5) tx_hwm <= '0;
      else if (tx_level > tx_hwm) tx_hwm <= tx_level;
      if (wr_do && wsel == 4'h6) rx_hwm <= '0;
      else if (rx_level > rx_hwm) rx_hwm <= rx_level;

      if (wr_do && wsel == 4'h7) begin
        test_q     <= wr_data;
        test_we    <= 1'b1;
        test_value <= wr_data;
      end
      if (wr_do && wsel == 4'h8) begin
        console_we   <= 1'b1;
        console_char <= wr_data[7:0];
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{wr_addr[1:0], rd_addr[1:0]};  // word registers
  /* verilator lint_on UNUSEDSIGNAL */
endmodule

`default_nettype wire
