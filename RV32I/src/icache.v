`timescale 1ns / 1ps

/*
 * L1 Instruction Cache, direct-mapped
 *
 * Capacity 2^CACHE_ADDR_BITS words (default 64 words = 256 bytes), in lines of
 * LINE_WORDS words (default 1). The defaults are the v1.1 / v2.0 cache, cycle
 * for cycle; the I-cache study (tests/icache_study.py) sweeps both.
 *
 * Refill of a line: the memory port (ram.v port A: synchronous, one word per
 * cycle, ready one cycle after the request) is asked for the LINE_WORDS words
 * on consecutive cycles, critical word first (the missed word, then the
 * following ones, wrapping round the line), so the refill takes LINE_WORDS + 1
 * cycles instead of LINE_WORDS * 2. Each word is usable from the cycle after
 * it arrives (early restart: `got`), so sequential code runs on while the
 * rest of the line streams in; the line becomes valid when it is complete.
 *
 * The refill address is latched when a miss starts (miss_addr), so a fetch
 * redirect during a refill (a trap or MRET in v2.0: it overrides the fetch
 * stall) cannot make the refill write the line of the new address with the
 * old address's words; with LINE_WORDS > 1 the line is also invalidated when
 * its refill starts, since a redirect to the line's old contents must not hit
 * on a half-overwritten line (with one word per line the tag and the word are
 * written in the same cycle, so the v1.1 behaviour needs no invalidation).
 *
 * v2.2: flush_all clears every valid bit (the debug unit's resume, after the
 * debugger may have written instruction RAM); tied to 0 without EN_DEBUG.
 */

module icache #(
    parameter PC_WIDTH        = 32,
    parameter CACHE_ADDR_BITS = 6,   // capacity 2^6 = 64 words
    parameter LINE_WORDS      = 1,   // words per line (power of two, <= capacity)
    parameter MEM_ADDR_WIDTH  = 10   // main-memory word address bits (ram.v ADDR_WIDTH)
) (
    // Control Signals
    input wire clk,
    input wire rst_n,

    // Core Pipeline Interface (From Fetch Stage)
    input  wire        req,
    input  wire [31:0] addr,
    output wire [31:0] rdata,
    output wire        hit,

    // Interface to Physical Main Memory (Port A)
    output reg         mem_req,
    output wire [MEM_ADDR_WIDTH-1:0] mem_addr,
    input  wire [31:0] mem_rdata,
    input  wire        mem_ready,

    input  wire        flush_all     // v2.2: invalidate every line
);
  localparam OFF_BITS    = (LINE_WORDS > 1) ? $clog2(LINE_WORDS) : 0;
  localparam LINE_BITS   = CACHE_ADDR_BITS - OFF_BITS;   // line index bits
  localparam CACHE_DEPTH = 1 << CACHE_ADDR_BITS;         // words
  localparam NUM_LINES   = 1 << LINE_BITS;
  localparam TAG_BITS    = PC_WIDTH - CACHE_ADDR_BITS - 2;
  localparam OW          = (OFF_BITS > 0) ? OFF_BITS : 1;  // width of the offset registers
  localparam [OW-1:0] LAST = LINE_WORDS - 1;

  reg                        valid_array                              [0:NUM_LINES-1];

  // Block RAM Arrays for Cache Storage
  (* ram_style = "distributed" *)reg  [               31:0] data_array                               [0:CACHE_DEPTH-1];
  (* ram_style = "distributed" *)reg  [       TAG_BITS-1:0] tag_array                                [0:NUM_LINES-1];

  // Address Breakdown: word index (data), line index (tag / valid), tag
  wire [CACHE_ADDR_BITS-1:0] index = addr[CACHE_ADDR_BITS+1:2];
  wire [      LINE_BITS-1:0] line = addr[CACHE_ADDR_BITS+1:OFF_BITS+2];
  wire [       TAG_BITS-1:0] tag = addr[31:CACHE_ADDR_BITS+2];


  // Tag & Hit Comparison
  wire                       valid_match = valid_array[line];
  wire                       tag_match = (tag_array[line] == tag);
  wire                       is_hit = req && valid_match && tag_match;

  // FSM States
  localparam STATE_IDLE  = 2'b00;
  localparam STATE_FETCH = 2'b01;
  localparam STATE_READY = 2'b10;

  reg [1:0] state;
  reg [31:2] miss_addr;  // word address of the missed word (the line being refilled)

  wire [LINE_BITS-1:0] miss_line = miss_addr[CACHE_ADDR_BITS+1:OFF_BITS+2];
  wire                 same_line = (addr[31:2] == miss_addr);

  // refill counters: words requested / received, offsets relative to the missed word
  reg  [OW-1:0]         issue_cnt, rcv_cnt;
  reg  [LINE_WORDS-1:0] got;  // words of the refilling line already written
  wire [OW-1:0]         miss_off  = (OFF_BITS > 0) ? miss_addr[OW+1:2] : {OW{1'b0}};
  wire [OW-1:0]         issue_off = miss_off + issue_cnt;
  wire [OW-1:0]         rcv_off   = miss_off + rcv_cnt;
  wire [OW-1:0]         addr_off  = (OFF_BITS > 0) ? addr[OW+1:2] : {OW{1'b0}};
  wire                  last_issue = (issue_cnt == LAST);
  wire                  last_rcv   = (rcv_cnt == LAST);

  // a word of the line being refilled is a hit once it has arrived (LINE_WORDS > 1)
  wire stream_hit = (LINE_WORDS > 1) && req && state == STATE_FETCH &&
                    addr[31:OFF_BITS+2] == miss_addr[31:OFF_BITS+2] && got[addr_off];

  assign hit      = is_hit || stream_hit || (req && state == STATE_READY && same_line);
  assign rdata    = data_array[index];

  // word address of the request: the miss address while idle (v1.1), else the next word to fetch
  wire [31:2] fetch_word;
  generate
    if (OFF_BITS > 0) begin : g_line_addr
      assign fetch_word = {miss_addr[31:OFF_BITS+2], issue_off[OFF_BITS-1:0]};
    end else begin : g_word_addr
      assign fetch_word = miss_addr;
    end
  endgenerate
  assign mem_addr = (state == STATE_IDLE) ? addr[MEM_ADDR_WIDTH+1:2] : fetch_word[MEM_ADDR_WIDTH+1:2];

  wire [CACHE_ADDR_BITS-1:0] rcv_index;
  generate
    if (OFF_BITS > 0) begin : g_line_index
      assign rcv_index = {miss_line, rcv_off[OFF_BITS-1:0]};
    end else begin : g_word_index
      assign rcv_index = miss_addr[CACHE_ADDR_BITS+1:2];
    end
  endgenerate

  integer i;
  always @(posedge clk) begin
    if (state == STATE_FETCH && mem_ready) begin
      data_array[rcv_index] <= mem_rdata;
      tag_array[miss_line]  <= miss_addr[31:CACHE_ADDR_BITS+2];
    end
  end

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state     <= STATE_IDLE;
      mem_req   <= 1'b0;
      miss_addr <= 30'h0;
      issue_cnt <= 0;
      rcv_cnt   <= 0;
      got       <= 0;
      for (i = 0; i < NUM_LINES; i = i + 1) valid_array[i] <= 1'b0;

    end else begin
      case (state)

        STATE_IDLE: begin
          if (req && !is_hit) begin
            // CACHE MISS: Fetch the line from Main Memory, the missed word first
            state     <= STATE_FETCH;
            mem_req   <= 1'b1;
            miss_addr <= addr[31:2];
            issue_cnt <= 0;
            rcv_cnt   <= 0;
            got       <= 0;
            if (LINE_WORDS > 1) valid_array[line] <= 1'b0;
          end else mem_req <= 1'b0;
        end

        STATE_FETCH: begin
          if (LINE_WORDS > 1) begin
            // one request per cycle until the whole line has been asked for
            if (mem_req) begin
              issue_cnt <= issue_cnt + 1'b1;
              if (last_issue) mem_req <= 1'b0;
            end
            if (mem_ready) begin
              got[rcv_off] <= 1'b1;
              rcv_cnt      <= rcv_cnt + 1'b1;
              if (last_rcv) begin
                valid_array[miss_line] <= 1'b1;
                state                  <= STATE_READY;
              end
            end
          end else if (mem_ready) begin
            valid_array[miss_line] <= 1'b1;
            mem_req                <= 1'b0;
            state                  <= STATE_READY;
          end
        end

        STATE_READY: state <= STATE_IDLE;
        default: state <= STATE_IDLE;

      endcase
      if (flush_all)
        for (i = 0; i < NUM_LINES; i = i + 1) valid_array[i] <= 1'b0;
    end
  end

endmodule
