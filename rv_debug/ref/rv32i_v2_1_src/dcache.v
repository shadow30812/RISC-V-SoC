`timescale 1ns / 1ps

/*
 * L1 Data Cache with 64-entry Direct-Mapped architecture
 *
 * Write-through, write-allocate, one-word lines, valid bits in flip-flops.
 *
 * v2.1 coherency with a DMA engine on the RAM's other port (rv_fft_soc
 * docs/dma_design.md sections 4.2-4.3):
 *  - snoop: every DMA write presents its RAM word index; if the line at that
 *    index holds that word, its valid bit clears in the same cycle. Lines are
 *    one word, so one compare per beat is exact. The compare uses the tag
 *    bits that select a RAM word, so an alias of the word (another CPU
 *    address that maps to the same RAM word) is invalidated too. A fill of
 *    that word completing in the same cycle does not set its valid bit (its
 *    data was read before the DMA write).
 *  - flush_all: clears every valid bit (FENCE i,r in the software-coherency
 *    build). Both inputs are tied off when the core has no DMA port.
 */

module dcache #(
    parameter PC_WIDTH        = 32,
    parameter CACHE_ADDR_BITS = 6,   // 64 entries (2^6)
    parameter MEM_ADDR_WIDTH  = 10   // main-memory word address bits (ram.v ADDR_WIDTH)
) (
    // Control Signals
    input wire clk,
    input wire rst_n,

    // Core Pipeline Interface (From MEM)
    input wire req,
    input wire wr_en,
    input wire  [31:0] addr,
    input wire  [31:0] wdata,
    input wire  [ 3:0] be,       // byte enables of a store (wr_en)
    output wire [31:0] rdata,
    output wire hit,     // High when data is ready

    // Port B Interface
    output reg mem_req,
    output reg mem_wr_en,
    output wire [MEM_ADDR_WIDTH-1:0] mem_addr,
    output wire [31:0] mem_wdata,
    output wire [3:0] mem_be,
    input wire [31:0] mem_rdata,
    input wire mem_ready,

    // Coherency (v2.1)
    input wire snoop_valid,
    input wire [MEM_ADDR_WIDTH-1:0] snoop_addr,  // RAM word index written by the DMA
    input wire flush_all
);

  // Architectural Constants
  localparam CACHE_DEPTH = 1 << CACHE_ADDR_BITS;
  localparam TAG_BITS = PC_WIDTH - CACHE_ADDR_BITS - 2;  // -2 for alignment bits (00)

  // Physical Cache Arrays
  (* ram_style = "distributed" *) reg [31:0] data_array[0:CACHE_DEPTH-1];
  (* ram_style = "distributed" *) reg [TAG_BITS-1:0] tag_array[0:CACHE_DEPTH-1];
  reg valid_array[0:CACHE_DEPTH-1];

  // Address Decoding
  wire [CACHE_ADDR_BITS-1:0] index = addr[CACHE_ADDR_BITS+1:2];
  wire [TAG_BITS-1:0] tag = addr[31:CACHE_ADDR_BITS+2];

  // Combinational Logic: Read & Hit/Miss
  wire valid_match = valid_array[index];
  wire tag_match = (tag_array[index] == tag);
  wire is_hit = req && valid_match && tag_match;

  // Snoop: does the line at the snooped index hold the snooped RAM word?
  localparam RAM_TAG_BITS = MEM_ADDR_WIDTH - CACHE_ADDR_BITS;  // tag bits inside the RAM index
  wire [CACHE_ADDR_BITS-1:0] sidx = snoop_addr[CACHE_ADDR_BITS-1:0];
  wire [RAM_TAG_BITS-1:0] stag_line = tag_array[sidx][RAM_TAG_BITS-1:0];
  wire snoop_hit = snoop_valid && (stag_line == snoop_addr[MEM_ADDR_WIDTH-1:CACHE_ADDR_BITS]);
  // a DMA write to the word the fill in progress is fetching (its data may predate it)
  wire snoop_fill = snoop_valid && (sidx == index) &&
                    (tag[RAM_TAG_BITS-1:0] == snoop_addr[MEM_ADDR_WIDTH-1:CACHE_ADDR_BITS]);
  reg  fill_poison;   // such a write happened in an earlier cycle of this fill

  // FSM States for Cache
  localparam STATE_IDLE  = 2'b00;
  localparam STATE_FETCH = 2'b01;
  localparam STATE_READY = 2'b10;

  reg [1:0] state;
  reg       issued;  // FETCH: request has reached RAM, so mem_ready now belongs to it

  // Address/data for main memory are latched together with mem_req, so a
  // write-through issued on a hit uses this store's address and data, not
  // those of the next instruction occupying MEM one cycle later
  reg [MEM_ADDR_WIDTH-1:0] mem_addr_r;
  reg [31:0] mem_wdata_r;
  reg [ 3:0] mem_be_r;

  // Store merge: enabled bytes from wdata, the others from the old word
  function [31:0] merge;
    input [31:0] old_word;
    input [31:0] new_word;
    input [3:0] en;
    integer b;
    begin
      for (b = 0; b < 4; b = b + 1)
        merge[8*b+:8] = en[b] ? new_word[8*b+:8] : old_word[8*b+:8];
    end
  endfunction

  // Memory wrapper sees a hit either instantly (is_hit), or
  // when the Main Memory fetch is complete (STATE_READY).
  assign hit = is_hit || (req && state == STATE_READY);
  assign rdata = data_array[index];
  assign mem_addr = mem_addr_r;
  assign mem_wdata = mem_wdata_r;
  assign mem_be = mem_be_r;

  // Sequential Logic: Cache Update
  integer i;
  always @(posedge clk) begin
    if (state == STATE_IDLE && req && wr_en && is_hit) begin
      // CACHE HIT: Update self & Write-Through
      data_array[index] <= merge(data_array[index], wdata, be);

    end else if (state == STATE_FETCH && issued && mem_ready) begin
      // RAM port B is read-first: on a write miss mem_rdata is the old word
      tag_array[index]  <= tag;
      data_array[index] <= (wr_en) ? merge(mem_rdata, wdata, be) : mem_rdata;
    end
  end

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state       <= STATE_IDLE;
      mem_req     <= 1'b0;
      mem_wr_en   <= 1'b0;
      issued      <= 1'b0;
      mem_addr_r  <= {MEM_ADDR_WIDTH{1'b0}};
      mem_wdata_r <= 32'b0;
      mem_be_r    <= 4'b0;
      fill_poison <= 1'b0;
      for (i = 0; i < CACHE_DEPTH; i = i + 1) valid_array[i] <= 1'b0;

    end else begin
      case (state)

        STATE_IDLE: begin
          issued <= 1'b0;
          fill_poison <= 1'b0;
          if (req && !is_hit) begin
            // CACHE MISS: Read or Write from/to Main Memory
            state       <= STATE_FETCH;
            mem_req     <= 1'b1;
            mem_wr_en   <= wr_en;
            mem_addr_r  <= addr[MEM_ADDR_WIDTH+1:2];
            mem_wdata_r <= wdata;
            mem_be_r    <= be;

          end else if (req && wr_en && is_hit) begin
            // WRITE HIT: write-through with this store's address and data
            mem_req     <= 1'b1;
            mem_wr_en   <= 1'b1;
            mem_addr_r  <= addr[MEM_ADDR_WIDTH+1:2];
            mem_wdata_r <= wdata;
            mem_be_r    <= be;

          end else begin
            // De-assert En next cycle
            mem_req   <= 1'b0;
            mem_wr_en <= 1'b0;
          end
        end

        STATE_FETCH: begin
          // First FETCH cycle only issues; a mem_ready seen then is left over
          // from an earlier access (e.g. a write-through) and is ignored
          if (snoop_fill) fill_poison <= 1'b1;
          if (!issued) issued <= 1'b1;
          else if (mem_ready) begin
            // Allocate cache line from physical memory (not if a DMA wrote the word meanwhile)
            valid_array[index] <= !(snoop_fill || fill_poison);
            mem_req            <= 1'b0;
            mem_wr_en          <= 1'b0;
            state              <= STATE_READY;
          end
        end

        STATE_READY: begin
          // Hold the hit signal high for 1 clock cycle so the stalled
          // pipeline registers can latch the data, then return to IDLE
          state <= STATE_IDLE;
        end

        default: state <= STATE_IDLE;
      endcase

      // Coherency: clearing a valid bit wins over the FSM's update above
      if (flush_all) begin
        for (i = 0; i < CACHE_DEPTH; i = i + 1) valid_array[i] <= 1'b0;
      end else if (snoop_hit && !(state == STATE_FETCH && issued && mem_ready && sidx == index)) begin
        valid_array[sidx] <= 1'b0;
      end
    end
  end

endmodule
