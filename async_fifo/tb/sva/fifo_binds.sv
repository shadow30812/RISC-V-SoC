// fifo_binds.sv -- attaches the checkers to the RTL (simulation only).
//
// Kept in one file so a testbench opts in to all checking by compiling it;
// the RTL files themselves contain no verification code.

`default_nettype none

// FIFO core: pointer, flag, reset, occupancy and Gray properties
bind async_fifo async_fifo_sva #(
    .ADDR_WIDTH(ADDR_WIDTH),
    .EN_LEVEL  (EN_LEVEL)
) u_sva (.*);

// Every synchronizer: output = input delayed by exactly STAGES edges
bind cdc_sync cdc_sync_sva #(
    .WIDTH (WIDTH),
    .STAGES(STAGES)
) u_sva (.*);

// Every reset synchronizer: async assertion, release aligned to clk
bind rst_sync rst_sync_sva #(.STAGES(STAGES)) u_sva (.*);

// AXI4-Stream wrapper: protocol checker on both stream ports
bind axis_async_fifo axis_protocol_sva #(
    .W   (DATA_WIDTH),
    .NAME("axis_async_fifo.s_axis")
) u_sva_s (
    .clk   (wr_clk),
    .rst_n (wr_rst_n),
    .tvalid(s_axis_tvalid),
    .tready(s_axis_tready),
    .tdata (s_axis_tdata),
    .tlast (s_axis_tlast)
);
bind axis_async_fifo axis_protocol_sva #(
    .W   (DATA_WIDTH),
    .NAME("axis_async_fifo.m_axis")
) u_sva_m (
    .clk   (rd_clk),
    .rst_n (rd_rst_n),
    .tvalid(m_axis_tvalid),
    .tready(m_axis_tready),
    .tdata (m_axis_tdata),
    .tlast (m_axis_tlast)
);

`default_nettype wire
