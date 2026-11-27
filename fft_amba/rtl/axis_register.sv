// axis_register.sv -- two-entry AXI4-Stream register slice (skid buffer).
//
// Breaks every combinational path between the two sides: s_ready, m_valid
// and m_data are all driven straight from flops, and full throughput (one
// beat per cycle) is kept under arbitrary m_ready patterns.
//
//   main entry  -> drives m_valid/m_data
//   skid entry  -> catches the beat accepted in the cycle m_ready fell
//   s_ready = !skid_valid (and low during clr, so no beat is accepted and
//             then dropped by the clear)
//
// clr (soft clear) drops the skid entry.  With KEEP_PRESENTED = 1 (default,
// used where m_* is an external AXI4-Stream port) it never drops a beat
// already presented on m_*: AXI4-Stream forbids withdrawing TVALID before
// the handshake, so that beat completes normally.  With KEEP_PRESENTED = 0
// (m_* feeds internal logic that is cleared at the same time) clr empties
// both entries.  rst_n always clears both.

`default_nettype none

module axis_register #(
  parameter int W              = 33,
  parameter bit KEEP_PRESENTED = 1'b1
) (
  input  wire logic          clk,
  input  wire logic          rst_n,
  input  wire logic          clr,
  input  wire logic          s_valid,
  output logic               s_ready,
  input  wire logic [W-1:0]  s_data,
  output logic               m_valid,
  input  wire logic          m_ready,
  output logic [W-1:0]       m_data
);
  logic         skid_valid;
  logic [W-1:0] skid_data;

  assign s_ready = !skid_valid && !clr;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      m_valid    <= 1'b0;
      skid_valid <= 1'b0;
    end else if (clr) begin
      skid_valid <= 1'b0;
      if (m_ready || !KEEP_PRESENTED) m_valid <= 1'b0;
    end else begin
      if (!m_valid || m_ready) begin
        // main entry is free (or being consumed): refill it
        if (skid_valid) begin
          m_valid    <= 1'b1;
          skid_valid <= 1'b0;
        end else begin
          m_valid    <= s_valid;
        end
      end else if (s_valid && s_ready) begin
        // main is stalled: park the incoming beat
        skid_valid <= 1'b1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!clr && (!m_valid || m_ready)) begin
      m_data <= skid_valid ? skid_data : s_data;
    end
    if (!clr && m_valid && !m_ready && s_valid && s_ready) begin
      skid_data <= s_data;
    end
  end
endmodule : axis_register

`default_nettype wire
