// tb_sdram_ctrl: block-level UVM bench for sdram_ctrl_top (plan Phases 5-8).
//
//   AXI4 master agent ──> sdram_ctrl_top ──pins──> behavioural SDR device(s) (dv/tb/sdram_model.sv)
//   AXI4-Lite agent + RAL ─┘        │                └── SDRAM agent: monitor + timing checker
//   AXI4 monitor ──> contract scoreboard (axi_sb_pkg)     Project 5's AXI4 protocol checker on the link
//
// x16 by default; compiled with -d DQ32 it is the x32 build (two devices side by side, device 0 on
// DQ[15:0] / DQM[1:0]). INIT_WAIT is the real 100 us (12,500 cycles); it is not shortened.
// With -d MICRON the devices are Micron's own Verilog model (third_party/micron_sdram/mt48lc16m16a2.v),
// which prints "ERROR:" for every timing or command violation it sees: a second timing checker, written by
// the chip's maker. Its built-in times are the -7E grade's; for -6A the bench overrides them (data sheet
// Rev. W, AC timing table).
`timescale 1ns/1ps
module tb_sdram_ctrl;
    import uvm_pkg::*;
    import ctrl_pkg::*;

`ifdef DQ32
    localparam int DQ = 32;
`else
    localparam int DQ = 16;
`endif
    localparam int ID_W = 4;
`ifdef GRADE_7E
    localparam sdram_pkg::timing_t TIMING_RST = sdram_pkg::TIMING_7E_125;   // a -7E part is fitted
`else
    localparam sdram_pkg::timing_t TIMING_RST = sdram_pkg::TIMING_6A_125;
`endif
    localparam bit [31:0] BASE = 32'h9000_0000;

    logic clk = 0, rst_n = 0;
    always #4 clk = ~clk;                         // 125 MHz
    initial begin
        repeat (8) @(posedge clk);
        rst_n <= 1;
    end

    axi4_if bus (clk, rst_n);
    axil_if lbus (clk, rst_n);

    wire [ID_W-1:0] bid4, rid4;
    assign bus.bid = {4'b0, bid4};
    assign bus.rid = {4'b0, rid4};

    wire sclk, cke, cs_n, ras_n, cas_n, we_n;
    // The device clock. In this zero-delay simulation every controller output changes exactly at the clk
    // edge; on the board the pins change a clock-to-out time later. Micron's model checks setup and hold
    // ($setuphold: 1.5 ns / 0.8 ns), so its bench models that delay: the device sees clk delayed by
    // SIM_CLK_SKEW = 8 - 1.5 ns. A pin launched at clk edge E is then registered at the device edge
    // 1.5 ns before clk edge E+1, the same edge as without the delay (setup 6.5 ns, hold 1.5 ns); read
    // data, driven tAC = 5.4 ns after a device edge and held tOH = 3.0 ns past the next, reaches the
    // controller's capture edge with 4.1 ns setup and 1.5 ns hold. The SDRAM agent keeps sampling on the
    // controller's clock, as on every other bench (its cycle numbers, and the counter predictor's
    // alignment to them, stay the same). The behavioural model has no timing checks and keeps the
    // undelayed clock. Board timing proper is Phase 12's report.
`ifdef MICRON
    // (a transport delay: "assign #6.5" would be inertial and swallow the 4 ns clock pulses)
    localparam realtime SIM_CLK_SKEW = 6.5ns;
    logic dclk = 1'b0;
    always @(sclk) dclk <= #(SIM_CLK_SKEW) sclk;
`else
    wire dclk = sclk;
`endif
    wire [1:0] ba;
    wire [12:0] a;
    wire [DQ/8-1:0] dqm;
    wire [DQ-1:0] dq;

    sdram_ctrl_top #(.DQ_WIDTH(DQ), .ID_W(ID_W), .BASE(BASE), .TIMING_RST(TIMING_RST)) dut (
        .clk, .rst_n,
        .s_axi_awid(bus.awid[ID_W-1:0]), .s_axi_awaddr(bus.awaddr), .s_axi_awlen(bus.awlen), .s_axi_awsize(bus.awsize),
        .s_axi_awburst(bus.awburst), .s_axi_awvalid(bus.awvalid), .s_axi_awready(bus.awready),
        .s_axi_wdata(bus.wdata), .s_axi_wstrb(bus.wstrb), .s_axi_wlast(bus.wlast), .s_axi_wvalid(bus.wvalid),
        .s_axi_wready(bus.wready), .s_axi_bid(bid4), .s_axi_bresp(bus.bresp), .s_axi_bvalid(bus.bvalid),
        .s_axi_bready(bus.bready), .s_axi_arid(bus.arid[ID_W-1:0]), .s_axi_araddr(bus.araddr), .s_axi_arlen(bus.arlen),
        .s_axi_arsize(bus.arsize), .s_axi_arburst(bus.arburst), .s_axi_arvalid(bus.arvalid), .s_axi_arready(bus.arready),
        .s_axi_rid(rid4), .s_axi_rdata(bus.rdata), .s_axi_rresp(bus.rresp), .s_axi_rlast(bus.rlast),
        .s_axi_rvalid(bus.rvalid), .s_axi_rready(bus.rready),
        .s_axil_awaddr(lbus.awaddr[7:0]), .s_axil_awvalid(lbus.awvalid), .s_axil_awready(lbus.awready),
        .s_axil_wdata(lbus.wdata), .s_axil_wstrb(lbus.wstrb), .s_axil_wvalid(lbus.wvalid), .s_axil_wready(lbus.wready),
        .s_axil_bresp(lbus.bresp), .s_axil_bvalid(lbus.bvalid), .s_axil_bready(lbus.bready),
        .s_axil_araddr(lbus.araddr[7:0]), .s_axil_arvalid(lbus.arvalid), .s_axil_arready(lbus.arready),
        .s_axil_rdata(lbus.rdata), .s_axil_rresp(lbus.rresp), .s_axil_rvalid(lbus.rvalid), .s_axil_rready(lbus.rready),
        .sdram_clk(sclk), .sdram_cke(cke), .sdram_cs_n(cs_n), .sdram_ras_n(ras_n), .sdram_cas_n(cas_n),
        .sdram_we_n(we_n), .sdram_ba(ba), .sdram_a(a), .sdram_dqm(dqm), .sdram_dq(dq));

    // the device(s)
    for (genvar d = 0; d < DQ / 16; d++) begin : g_dev
`ifdef MICRON
`ifdef GRADE_7E
        mt48lc16m16a2 u_dev (
`else
        mt48lc16m16a2 #(.tRAS(42.0), .tRC(60.0), .tRCD(18.0), .tRFC(60.0), .tRP(18.0), .tRRD(12.0),
                        .tWRa(6.0), .tWRm(12.0)) u_dev (
`endif
            .Dq(dq[16 * d +: 16]), .Addr(a), .Ba(ba), .Clk(dclk), .Cke(cke), .Cs_n(cs_n), .Ras_n(ras_n),
            .Cas_n(cas_n), .We_n(we_n), .Dqm(dqm[2 * d +: 2]));
`else
        sdram_model u_dev (.clk(dclk), .cke, .cs_n, .ras_n, .cas_n, .we_n, .ba, .a, .dqm(dqm[2 * d +: 2]),
                           .dq(dq[16 * d +: 16]));
`endif
    end

    // the pins as the SDRAM agent sees them
    sdram_if pins (sclk);
    assign pins.cke = cke; assign pins.cs_n = cs_n; assign pins.ras_n = ras_n; assign pins.cas_n = cas_n;
    assign pins.we_n = we_n; assign pins.ba = ba; assign pins.a = a; assign pins.dqm = 4'(dqm);
    generate
        if (DQ == 16) begin : g_p16
            assign pins.dq = {16'hzzzz, dq};
        end else begin : g_p32
            assign pins.dq = dq;
        end
    endgenerate

    axi4_protocol_sva #(.ID_W(ID_W), .MAX_READS(16), .MAX_WRITES(16), .NAME("sdram_ctrl")) u_sva (
        .clk(clk), .rst_n(rst_n),
        .awid(bus.awid[ID_W-1:0]), .awaddr(bus.awaddr), .awlen(bus.awlen), .awsize(bus.awsize), .awburst(bus.awburst),
        .awvalid(bus.awvalid), .awready(bus.awready), .wdata(bus.wdata), .wstrb(bus.wstrb), .wlast(bus.wlast),
        .wvalid(bus.wvalid), .wready(bus.wready), .bid(bid4), .bresp(bus.bresp), .bvalid(bus.bvalid),
        .bready(bus.bready), .arid(bus.arid[ID_W-1:0]), .araddr(bus.araddr), .arlen(bus.arlen), .arsize(bus.arsize),
        .arburst(bus.arburst), .arvalid(bus.arvalid), .arready(bus.arready), .rid(rid4), .rdata(bus.rdata),
        .rresp(bus.rresp), .rlast(bus.rlast), .rvalid(bus.rvalid), .rready(bus.rready));

    // back door into the device models' storage (ctrl_pkg::dev_backdoor), for the placement check
`ifdef MICRON
    // Micron's model stores each bank in its own array, indexed {row, column}; a word never written reads X
    function automatic logic [15:0] micron_word(int dev, bit [23:0] key);
        logic [15:0] w = 'x;
        if (dev == 0)
            case (key[23:22])
                2'd0: w = g_dev[0].u_dev.Bank0[key[21:0]];
                2'd1: w = g_dev[0].u_dev.Bank1[key[21:0]];
                2'd2: w = g_dev[0].u_dev.Bank2[key[21:0]];
                default: w = g_dev[0].u_dev.Bank3[key[21:0]];
            endcase
`ifdef DQ32
        if (dev == 1)
            case (key[23:22])
                2'd0: w = g_dev[1].u_dev.Bank0[key[21:0]];
                2'd1: w = g_dev[1].u_dev.Bank1[key[21:0]];
                2'd2: w = g_dev[1].u_dev.Bank2[key[21:0]];
                default: w = g_dev[1].u_dev.Bank3[key[21:0]];
            endcase
`endif
        return w;
    endfunction
`endif

    class tb_dev_backdoor extends ctrl_pkg::dev_backdoor;
        virtual function bit peek(int dev, bit [23:0] key, output bit [15:0] v);
`ifdef MICRON
            // per byte: a byte written next to one never written is still known (the check compares bytes;
            // an unknown byte reads 0 and fails the comparison if the scoreboard expects a value there)
            logic [15:0] w = micron_word(dev, key);
            foreach (w[i]) v[i] = (w[i] === 1'b1);
            return !$isunknown(w[7:0]) || !$isunknown(w[15:8]);
`else
            v = 0;
            if (dev == 0) begin
                if (!g_dev[0].u_dev.mem.exists(key)) return 0;
                v = g_dev[0].u_dev.mem[key];
                return 1;
            end
`ifdef DQ32
            if (dev == 1) begin
                if (!g_dev[1].u_dev.mem.exists(key)) return 0;
                v = g_dev[1].u_dev.mem[key];
                return 1;
            end
`endif
            return 0;
`endif
        endfunction
    endclass
    initial begin
        tb_dev_backdoor b = new();
        ctrl_pkg::dev_bd = b;
    end

    // white-box taps for functional coverage (ctrl_probe_if)
    ctrl_probe_if probe (clk);
    assign probe.fire_col = dut.u_sched.fire_col;
    assign probe.col_wr = dut.u_sched.sel_q;
    assign probe.col_bank = dut.u_sched.sel_bank;
    assign probe.ev_hit = dut.u_sched.ev_hit;
    assign probe.ev_empty = dut.u_sched.ev_empty;
    assign probe.ev_conflict = dut.u_sched.ev_conflict;
    assign probe.ev_age = dut.u_sched.ev_age;
    assign probe.ev_raw = dut.u_sched.ev_raw;
    // a column command served out of arrival order (the scheduler's simulation-only tap)
    assign probe.reorder = dut.u_sched.tap_reorder;
    assign probe.drain = dut.u_sched.drain;
    assign probe.rq_full = dut.u_sched.rq_full;
    assign probe.wq_full = dut.u_sched.wq_full;
    assign probe.rq_n = dut.u_sched.tap_rq_n;
    assign probe.wq_n = 6'(dut.u_sched.wq_n);
    assign probe.bank_open = dut.bank_open;
    assign probe.ref_issue = dut.u_backend.rf_taken && dut.u_backend.rf_cmd == sdram_pkg::CMD_REF;
    assign probe.ref_owed = dut.ref_owed;
    assign probe.ref_forcing = dut.ref_forcing;
    assign probe.sched_frfcfs = dut.pol.frfcfs;
    assign probe.page = dut.pol.page;
    assign probe.amap = dut.pol.amap;
    assign probe.bl_code = dut.mode_active.bl_code;
    assign probe.cl = dut.mode_active.cl;

    // counter predictor alignment (ctrl_pkg::ctrl_perf_pred): the edges at which SNAPSHOT and CLEAR act
    // on the counters, in the pin agent's cycle numbers, and the pin / AXI cycle-counter offset
    always @(posedge clk) begin
        if (dut.u_csr.snapshot_pulse) begin
            ctrl_pkg::snap_pins.push_back(pins.cycle);
            $display("CTRPULSE snapshot at pin cycle %0d (%0t)", pins.cycle, $time);
        end
        if (dut.u_csr.clear_pulse) begin
            ctrl_pkg::clear_pins.push_back(pins.cycle);
            $display("CTRPULSE clear at pin cycle %0d (%0t)", pins.cycle, $time);
        end
        if (!rst_n) ctrl_pkg::pin_minus_bus = longint'(pins.cycle) + 1;   // bus.cycle is 0 at the first edge after reset
    end

    initial begin
        uvm_config_db #(virtual axi4_if)::set(null, "uvm_test_top.env.agt*", "vif", bus);
        uvm_config_db #(virtual ctrl_probe_if)::set(null, "uvm_test_top.env.cov", "vif", probe);
        uvm_config_db #(virtual axil_if)::set(null, "uvm_test_top.env.lagt*", "vif", lbus);
        uvm_config_db #(virtual sdram_if)::set(null, "uvm_test_top.env.smon", "vif", pins);
        uvm_config_db #(int)::set(null, "uvm_test_top.env*", "dq_width", DQ);
        uvm_config_db #(real)::set(null, "uvm_test_top.env*", "tck", 8.0);
        // interface.md 4: (REF_POSTPONE + 1) x TREFI plus the time to close open rows
        uvm_config_db #(longint unsigned)::set(null, "uvm_test_top.env*", "max_ref_gap", 64'(9 * 976 + 200));
        uvm_config_db #(int)::set(null, "uvm_test_top", "dq_width", DQ);
        uvm_config_db #(bit [31:0])::set(null, "uvm_test_top", "base", BASE);
        run_test();
    end

    final $display("SVASTATS fail_count=%0d", sva_pkg::fail_count);
endmodule
