// sdram_csr: the control and status registers (rdl/sdram_ctrl.rdl; generated docs: docs/registers.md).
//
// Written by hand from the RDL (plan rule 4); the UVM RAL model generated from the same RDL checks it
// with the built-in hw_reset, bit_bash and access sequences. Built on Project 2's axi_lite_slave.sv
// (fft_amba), which turns the five AXI4-Lite channels into one write and one read request at a time;
// this bank answers in the same cycle. Word registers; WSTRB selects bytes. Addresses with no register
// read 0 and ignore writes (OKAY).
//
// Reset values depend on the build (docs/policy_study.md 5.1): x16 FCFS / bank XOR, x32 FR-FCFS /
// row-bank-column; both BL 2, CL 3; TIMING from TIMING_RST, by default the -6A part at 125 MHz
// (sdram_pkg::TIMING_6A_125). Initialisation runs before firmware can write TIMING, so TIMING_RST must be
// legal for the part actually fitted (a -7E part needs tRFC 66 ns = 9 cycles; the -6A value 8 is too short).
`default_nettype none

module sdram_csr
    import sdram_pkg::*;
#(
    parameter int DQ_WIDTH = 16,
    parameter int RQ_DEPTH = 16,
    parameter int WQ_DEPTH = 16,
    parameter timing_t TIMING_RST = TIMING_6A_125
) (
    input  wire logic         clk,
    input  wire logic         rst_n,
    // AXI4-Lite slave
    input  wire logic [7:0]   s_axil_awaddr,
    input  wire logic         s_axil_awvalid,
    output logic              s_axil_awready,
    input  wire logic [31:0]  s_axil_wdata,
    input  wire logic [3:0]   s_axil_wstrb,
    input  wire logic         s_axil_wvalid,
    output logic              s_axil_wready,
    output logic [1:0]        s_axil_bresp,
    output logic              s_axil_bvalid,
    input  wire logic         s_axil_bready,
    input  wire logic [7:0]   s_axil_araddr,
    input  wire logic         s_axil_arvalid,
    output logic              s_axil_arready,
    output logic [31:0]       s_axil_rdata,
    output logic [1:0]        s_axil_rresp,
    output logic              s_axil_rvalid,
    input  wire logic         s_axil_rready,
    // to the controller
    output logic              enable,
    output policy_t           pol,
    output mode_t             mode,
    output timing_t           tm,
    output logic              reload_pulse,
    output logic              snapshot_pulse,
    output logic              clear_pulse,
    // from the controller
    input  wire logic         init_done,
    input  wire logic         busy,
    input  wire logic         reload_pending,
    input  wire logic         set_err_slverr,
    input  wire logic         set_err_burst,
    input  wire logic         set_err_range,
    input  wire logic [31:0]  ctr [16]
);
    localparam logic SCHED_RST = (DQ_WIDTH == 32);
    localparam logic [1:0] MAP_RST = (DQ_WIDTH == 32) ? 2'd0 : 2'd2;
    localparam logic [31:0] VERSION = 32'h0001_0000;
    localparam logic [31:0] CAPABILITY = {3'b000, 1'b0, 4'($clog2(WQ_DEPTH)), 4'($clog2(RQ_DEPTH)), 4'd9, 4'd13,
                                          4'd2, 8'(DQ_WIDTH)};

    logic        wr_req, rd_req, wr_ack, rd_ack;
    logic [7:0]  wr_addr, rd_addr;
    logic [31:0] wr_data, rd_data;
    logic [3:0]  wr_strb;

    axi_lite_slave #(.ADDR_W(8), .DATA_W(32)) u_slv (
        .clk, .rst_n,
        .s_axil_awaddr, .s_axil_awprot(3'b000), .s_axil_awvalid, .s_axil_awready,
        .s_axil_wdata, .s_axil_wstrb, .s_axil_wvalid, .s_axil_wready,
        .s_axil_bresp, .s_axil_bvalid, .s_axil_bready,
        .s_axil_araddr, .s_axil_arprot(3'b000), .s_axil_arvalid, .s_axil_arready,
        .s_axil_rdata, .s_axil_rresp, .s_axil_rvalid, .s_axil_rready,
        .wr_req, .wr_addr, .wr_data, .wr_strb, .wr_ack, .wr_err(1'b0),
        .rd_req, .rd_addr, .rd_ack, .rd_data, .rd_err(1'b0));

    assign wr_ack = wr_req;
    assign rd_ack = rd_req;

    // register storage (fields as in the RDL)
    logic        r_enable, r_sched;
    logic [1:0]  r_page;
    logic        e_slverr, e_burst, e_range, e_locked;
    logic [1:0]  r_cl, r_bl;
    logic [3:0]  r_trcd, r_trp, r_trrd, r_twr, r_tmrd;
    logic [4:0]  r_tras, r_trc;
    logic [5:0]  r_trfc;
    logic [15:0] r_trefi;
    logic [9:0]  r_age;
    logic [4:0]  r_wmhi, r_wmlo;
    logic [7:0]  r_ptmo;
    logic [3:0]  r_postpone;
    logic [1:0]  r_map;

    function automatic logic [31:0] merge(logic [31:0] old, logic [31:0] d, logic [3:0] be);
        for (int b = 0; b < 4; b++) if (be[b]) old[8 * b +: 8] = d[8 * b +: 8];
        return old;
    endfunction

    logic [31:0] reg_control, reg_status, reg_mode, reg_t0, reg_t1, reg_t2, reg_policy, reg_map;
    assign reg_control = {21'b0, 3'b000, 4'b0, r_page, r_sched, r_enable};      // pulses read 0
    assign reg_status  = {20'b0, e_locked, e_range, e_burst, e_slverr, 5'b0, reload_pending, busy, init_done};
    assign reg_mode    = {26'b0, r_bl, 2'b00, r_cl};
    assign reg_t0      = {4'b0, r_trrd, 3'b0, r_trc, 3'b0, r_tras, r_trp, r_trcd};
    assign reg_t1      = {18'b0, r_trfc, r_tmrd, r_twr};
    assign reg_t2      = {16'b0, r_trefi};
    assign reg_policy  = {r_postpone, r_ptmo, r_wmlo, r_wmhi, r_age};
    assign reg_map     = {30'b0, r_map};

    always_comb begin
        case (rd_addr)
            8'h00: rd_data = reg_control;
            8'h04: rd_data = reg_status;
            8'h08: rd_data = VERSION;
            8'h0C: rd_data = CAPABILITY;
            8'h10: rd_data = reg_mode;
            8'h14: rd_data = reg_t0;
            8'h18: rd_data = reg_t1;
            8'h1C: rd_data = reg_t2;
            8'h20: rd_data = reg_policy;
            8'h24: rd_data = reg_map;
            default: rd_data = (rd_addr[7:6] == 2'b01) ? ctr[rd_addr[5:2]] : 32'h0;
        endcase
    end

    wire wr = wr_req && wr_ack;
    // the register value after this write: old bytes where WSTRB is 0 (STATUS: the 1s written, W1C)
    logic [31:0] wv;
    always_comb begin
        case (wr_addr)
            8'h00: wv = merge(reg_control, wr_data, wr_strb);
            8'h04: wv = merge(32'h0, wr_data, wr_strb);
            8'h10: wv = merge(reg_mode, wr_data, wr_strb);
            8'h14: wv = merge(reg_t0, wr_data, wr_strb);
            8'h18: wv = merge(reg_t1, wr_data, wr_strb);
            8'h1C: wv = merge(reg_t2, wr_data, wr_strb);
            8'h20: wv = merge(reg_policy, wr_data, wr_strb);
            8'h24: wv = merge(reg_map, wr_data, wr_strb);
            default: wv = 32'h0;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            r_enable <= 1'b1; r_sched <= SCHED_RST; r_page <= 2'd0;
            e_slverr <= 1'b0; e_burst <= 1'b0; e_range <= 1'b0; e_locked <= 1'b0;
            r_cl <= 2'd3; r_bl <= 2'd1;
            {r_trcd, r_trp, r_tras, r_trc, r_trrd, r_twr, r_tmrd, r_trfc, r_trefi} <= TIMING_RST;
            r_age <= 10'd256; r_wmhi <= 5'd12; r_wmlo <= 5'd4; r_ptmo <= 8'd16; r_postpone <= 4'd8;
            r_map <= MAP_RST;
            reload_pulse <= 1'b0; snapshot_pulse <= 1'b0; clear_pulse <= 1'b0;
        end else begin
            reload_pulse <= 1'b0; snapshot_pulse <= 1'b0; clear_pulse <= 1'b0;
            // sticky error flags: set by hardware, cleared by writing 1
            if (set_err_slverr) e_slverr <= 1'b1;
            if (set_err_burst) e_burst <= 1'b1;
            if (set_err_range) e_range <= 1'b1;
            if (wr) begin
                case (wr_addr)
                    8'h00: begin
                        r_enable <= wv[0]; r_sched <= wv[1]; r_page <= wv[3:2];
                        reload_pulse <= wv[8]; snapshot_pulse <= wv[9]; clear_pulse <= wv[10];
                    end
                    8'h04: begin
                        if (wv[8]) e_slverr <= set_err_slverr;
                        if (wv[9]) e_burst <= set_err_burst;
                        if (wv[10]) e_range <= set_err_range;
                        if (wv[11]) e_locked <= 1'b0;
                    end
                    8'h10: begin r_cl <= wv[1:0]; r_bl <= wv[5:4]; end
                    8'h14: begin
                        r_trcd <= wv[3:0]; r_trp <= wv[7:4]; r_tras <= wv[12:8]; r_trc <= wv[20:16]; r_trrd <= wv[27:24];
                    end
                    8'h18: begin r_twr <= wv[3:0]; r_tmrd <= wv[7:4]; r_trfc <= wv[13:8]; end
                    8'h1C: begin r_trefi <= wv[15:0]; end
                    8'h20: begin
                        r_age <= wv[9:0]; r_wmhi <= wv[14:10]; r_wmlo <= wv[19:15]; r_ptmo <= wv[27:20]; r_postpone <= wv[31:28];
                    end
                    8'h24: begin
                        if (busy) e_locked <= 1'b1;        // ignored while busy (docs/design.md 6)
                        else r_map <= wv[1:0];
                    end
                    default: ;
                endcase
            end
        end
    end

    assign enable = r_enable;
    assign mode = '{cl: r_cl, bl_code: r_bl};
    assign tm = '{trcd: r_trcd, trp: r_trp, tras: r_tras, trc: r_trc, trrd: r_trrd, twr: r_twr, tmrd: r_tmrd,
                  trfc: r_trfc, trefi: r_trefi};
    assign pol = '{frfcfs: r_sched, page: (r_page == 2'd3) ? 2'd0 : r_page, age_max: r_age, wm_hi: r_wmhi,
                   wm_lo: r_wmlo, page_timeout: r_ptmo, ref_postpone: r_postpone,
                   amap: (r_map == 2'd3) ? 2'd0 : r_map};
endmodule

`default_nettype wire
