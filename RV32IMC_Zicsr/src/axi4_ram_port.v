`timescale 1ns / 1ps

/*
 * AXI4 slave on the data RAM's DMA port (RV32I v2.1, EN_DMA_PORT)
 *
 * Gives a DMA engine burst access to the data RAM through the BRAM's second
 * port, so DMA traffic never competes with the CPU's D-cache (rv_fft_soc
 * docs/dma_design.md section 4.1). Point-to-point: one master, this slave.
 *
 *  - INCR bursts of 1-256 beats, 32-bit beats (AxSIZE = 2), WSTRB honoured.
 *    FIXED or WRAP bursts and other sizes complete with SLVERR on every beat
 *    and touch no memory.
 *  - Addresses are the CPU's data addresses, BASE_ADDR + 4 * index
 *    (0x0001_0000 + ...), so firmware passes ordinary pointers. A beat outside
 *    the data RAM, or misaligned, is not performed and makes the response
 *    SLVERR (for a write burst: one B response covering the burst).
 *  - A write burst whose WLAST is not on its last beat (early or missing)
 *    also ends in SLVERR; the beat count from AWLEN decides where it ends.
 *  - The read and write channels share the single RAM port: one burst at a
 *    time, round-robin between the directions when both wait. During a read
 *    burst one more AR is accepted into a registered "next" slot (unless an AW
 *    was waiting in the previous cycle), and it starts in the cycle after the
 *    current burst's last RAM read: chained read bursts stream with no gap.
 *    In IDLE, AWREADY / ARREADY depend combinationally on AWVALID / ARVALID
 *    (the arbitration); no ready depends on RREADY or BREADY.
 *    Outstanding reads (AR accepted, last R beat not yet accepted): up to 5
 *    bursts, when they are short: one beat each in the 2-entry FIFO and the
 *    RAM pipeline register, the burst being issued, and the one in the slot.
 *    One write burst at a time.
 *  - Read data is pipelined through a 2-entry output FIFO, so an unthrottled
 *    burst streams one beat per cycle and RREADY back-pressure loses nothing.
 *    Latency from the AR handshake to the first R beat: 3 cycles.
 *  - Every RAM write is also presented as a snoop (word index) so the D-cache
 *    can invalidate a copy of that word in the same cycle.
 *
 * Writes are posted beat by beat; B is sent after the last beat is written.
 */

module axi4_ram_port #(
    parameter ADDR_WIDTH = 12,             // RAM word address bits (12: 16 KB)
    parameter BASE_ADDR  = 32'h0001_0000,  // CPU address of data RAM word 0 (aligned to the RAM size)
    parameter ID_WIDTH   = 2
) (
    input wire clk,
    input wire rst_n,

    // AXI4 slave
    input  wire [ID_WIDTH-1:0] s_axi_awid,
    input  wire [31:0]         s_axi_awaddr,
    input  wire [ 7:0]         s_axi_awlen,
    input  wire [ 2:0]         s_axi_awsize,
    input  wire [ 1:0]         s_axi_awburst,
    input  wire                s_axi_awvalid,
    output wire                s_axi_awready,
    input  wire [31:0]         s_axi_wdata,
    input  wire [ 3:0]         s_axi_wstrb,
    input  wire                s_axi_wlast,
    input  wire                s_axi_wvalid,
    output wire                s_axi_wready,
    output reg  [ID_WIDTH-1:0] s_axi_bid,
    output reg  [ 1:0]         s_axi_bresp,
    output reg                 s_axi_bvalid,
    input  wire                s_axi_bready,
    input  wire [ID_WIDTH-1:0] s_axi_arid,
    input  wire [31:0]         s_axi_araddr,
    input  wire [ 7:0]         s_axi_arlen,
    input  wire [ 2:0]         s_axi_arsize,
    input  wire [ 1:0]         s_axi_arburst,
    input  wire                s_axi_arvalid,
    output wire                s_axi_arready,
    output wire [ID_WIDTH-1:0] s_axi_rid,
    output wire [31:0]         s_axi_rdata,
    output wire [ 1:0]         s_axi_rresp,
    output wire                s_axi_rlast,
    output wire                s_axi_rvalid,
    input  wire                s_axi_rready,

    // RAM port (ram.v port C: synchronous, read-first, 1-cycle read latency)
    output wire                  ram_en,
    output wire                  ram_we,
    output wire [ 3:0]           ram_be,
    output wire [ADDR_WIDTH-1:0] ram_addr,
    output wire [31:0]           ram_din,
    input  wire [31:0]           ram_dout,

    // D-cache snoop: a word this port writes in this cycle
    output wire                  snoop_valid,
    output wire [ADDR_WIDTH-1:0] snoop_addr
);

  localparam RESP_OKAY = 2'b00, RESP_SLVERR = 2'b10;
  localparam S_IDLE = 2'd0, S_WRITE = 2'd1, S_WRESP = 2'd2, S_READ = 2'd3;

  reg [1:0] state;
  reg       last_read;   // round-robin: the previous burst was a read

  // Address check of one beat: inside the data RAM and word aligned
  /* verilator lint_off UNUSEDSIGNAL */
  function in_ram;
    input [31:0] a;   // bits [ADDR_WIDTH+1:2] select the word, so they are not checked
    begin
      in_ram = (a[31:ADDR_WIDTH+2] == BASE_ADDR[31:ADDR_WIDTH+2]) && (a[1:0] == 2'b00);
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- arbitration (IDLE only; one burst at a time)
  wire grant_w = s_axi_awvalid && (!s_axi_arvalid || last_read);
  wire grant_r = s_axi_arvalid && !grant_w;
  reg  nx_valid;         // S_READ: the next read burst is waiting in the slot
  reg  aw_seen;          // AWVALID in the previous cycle: stop chaining reads
  wire r_chain = (state == S_READ) && !nx_valid && !aw_seen;
  assign s_axi_awready = (state == S_IDLE) && grant_w;
  assign s_axi_arready = ((state == S_IDLE) && grant_r) || r_chain;

  // ---- write burst
  reg [31:0] w_addr;
  reg [ 7:0] w_left;     // beats after the current one
  reg        w_ok;       // INCR and 32-bit beats
  reg        w_err;
  wire       w_beat   = (state == S_WRITE) && s_axi_wvalid;
  wire       w_last   = (w_left == 8'd0);
  wire       w_inram  = w_ok && in_ram(w_addr);
  assign s_axi_wready = (state == S_WRITE);

  // ---- read burst
  reg [31:0] r_addr;
  reg [ 8:0] r_issue;    // beats still to issue to the RAM
  reg        r_ok;
  reg [ID_WIDTH-1:0] r_id;
  // the read issued last cycle: its data is on ram_dout now
  reg        p_valid, p_inram, p_last;
  reg [ID_WIDTH-1:0] p_id;
  reg [31:0] nx_addr;
  reg [ 8:0] nx_issue;
  reg        nx_ok;
  reg [ID_WIDTH-1:0] nx_id;
  // 2-entry output FIFO {id, last, resp, data}
  reg [ID_WIDTH+34:0] fifo [0:1];
  reg        f_rd, f_wr;
  reg [ 1:0] f_cnt;
  wire       r_pop    = s_axi_rvalid && s_axi_rready;
  wire [1:0] f_after  = f_cnt + {1'b0, p_valid} - {1'b0, r_pop};
  wire       r_iss    = (state == S_READ) && (r_issue != 9'd0) && (f_after != 2'd2);
  wire       r_inram  = r_ok && in_ram(r_addr);
  // the current burst issues its last RAM read now (or has issued it): the slot takes over
  wire       r_switch = nx_valid && ((r_iss && r_issue == 9'd1) || r_issue == 9'd0);

  assign s_axi_rvalid = (f_cnt != 2'd0);
  assign {s_axi_rid, s_axi_rlast, s_axi_rresp, s_axi_rdata} = fifo[f_rd];

  // ---- RAM port and snoop
  assign ram_en      = (w_beat && w_inram) || (r_iss && r_inram);
  assign ram_we      = (state == S_WRITE);
  assign ram_be      = s_axi_wstrb;
  assign ram_addr    = (state == S_WRITE) ? w_addr[ADDR_WIDTH+1:2] : r_addr[ADDR_WIDTH+1:2];
  assign ram_din     = s_axi_wdata;
  assign snoop_valid = w_beat && w_inram && (s_axi_wstrb != 4'b0000);
  assign snoop_addr  = w_addr[ADDR_WIDTH+1:2];

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state <= S_IDLE;
      last_read <= 1'b0;
      w_addr <= 32'b0; w_left <= 8'b0; w_ok <= 1'b0; w_err <= 1'b0;
      s_axi_bid <= {ID_WIDTH{1'b0}}; s_axi_bresp <= RESP_OKAY; s_axi_bvalid <= 1'b0;
      r_addr <= 32'b0; r_issue <= 9'b0; r_ok <= 1'b0; r_id <= {ID_WIDTH{1'b0}};
      p_valid <= 1'b0; p_inram <= 1'b0; p_last <= 1'b0; p_id <= {ID_WIDTH{1'b0}};
      nx_valid <= 1'b0; aw_seen <= 1'b0; nx_addr <= 32'b0; nx_issue <= 9'b0; nx_ok <= 1'b0;
      nx_id <= {ID_WIDTH{1'b0}};
      f_rd <= 1'b0; f_wr <= 1'b0; f_cnt <= 2'b0;
      fifo[0] <= {ID_WIDTH+35{1'b0}}; fifo[1] <= {ID_WIDTH+35{1'b0}};
    end else begin
      // read pipeline: the beat issued last cycle enters the FIFO now
      p_valid <= r_iss;
      p_inram <= r_inram;
      p_last  <= (r_issue == 9'd1);
      p_id    <= r_id;
      if (p_valid) begin
        fifo[f_wr] <= {p_id, p_last, p_inram ? RESP_OKAY : RESP_SLVERR, p_inram ? ram_dout : 32'b0};
        f_wr <= ~f_wr;
      end
      if (r_pop) f_rd <= ~f_rd;
      f_cnt <= f_cnt + {1'b0, p_valid} - {1'b0, r_pop};
      aw_seen <= s_axi_awvalid;
      if (r_switch) begin
        r_addr   <= nx_addr;
        r_issue  <= nx_issue;
        r_ok     <= nx_ok;
        r_id     <= nx_id;
        nx_valid <= 1'b0;
      end else if (r_iss) begin
        r_addr  <= r_addr + 32'd4;
        r_issue <= r_issue - 9'd1;
      end
      if (r_chain && s_axi_arvalid) begin
        nx_valid <= 1'b1;
        nx_addr  <= s_axi_araddr;
        nx_issue <= {1'b0, s_axi_arlen} + 9'd1;
        nx_ok    <= (s_axi_arsize == 3'd2) && (s_axi_arburst == 2'b01);
        nx_id    <= s_axi_arid;
      end

      case (state)
        S_IDLE: begin
          if (s_axi_awvalid && s_axi_awready) begin
            state  <= S_WRITE;
            w_addr <= s_axi_awaddr;
            w_left <= s_axi_awlen;
            w_ok   <= (s_axi_awsize == 3'd2) && (s_axi_awburst == 2'b01);
            w_err  <= 1'b0;
            s_axi_bid <= s_axi_awid;
          end else if (s_axi_arvalid && s_axi_arready) begin
            state   <= S_READ;
            r_addr  <= s_axi_araddr;
            r_issue <= {1'b0, s_axi_arlen} + 9'd1;
            r_ok    <= (s_axi_arsize == 3'd2) && (s_axi_arburst == 2'b01);
            r_id    <= s_axi_arid;
          end
        end

        S_WRITE: begin
          if (w_beat) begin
            w_addr <= w_addr + 32'd4;
            w_left <= w_left - 8'd1;
            if (w_last) begin
              state        <= S_WRESP;
              s_axi_bvalid <= 1'b1;
              s_axi_bresp  <= (w_err || !w_inram || !s_axi_wlast) ? RESP_SLVERR : RESP_OKAY;
            end else if (!w_inram || s_axi_wlast) begin
              w_err <= 1'b1;
            end
          end
        end

        S_WRESP: begin
          if (s_axi_bready) begin
            s_axi_bvalid <= 1'b0;
            state        <= S_IDLE;
            last_read    <= 1'b0;
          end
        end

        S_READ: begin
          if (r_issue == 9'd0 && !nx_valid && !(r_chain && s_axi_arvalid) && !p_valid &&
              (f_cnt == 2'd0 || (f_cnt == 2'd1 && r_pop))) begin
            // done when every beat is issued, delivered and accepted, and no burst waits
            state     <= S_IDLE;
            last_read <= 1'b1;
          end
        end

        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
