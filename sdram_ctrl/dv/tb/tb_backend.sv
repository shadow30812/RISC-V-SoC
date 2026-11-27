// tb_backend: Phase 4 bench for the back end alone (sdram_backend: timing engine, init, refresh,
// pipeline, write streamer, read capture) against the behavioural device, with the UVM SDRAM agent's
// monitor and timing checker watching the pins. A directed stub stands in for the scheduler: it waits
// until each command is allowed (the back end's own act_ok / rw_ok / ... outputs) and issues it.
//
// Plusargs: +bl=<1|2|4|8> +cl=<2|3> (+grade=-7E needed for CL 2 at 8 ns), +idle_gap=<cycles>.
// Pass: every read returns what was written (bytes with DQM masked keep the earlier value), the timing
// checker reports 0 violations, INIT_DONE rises, refreshes happen while idle, no [ASSERT].
`timescale 1ns/1ps
module tb_backend;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import sdram_pkg::*;
    import sdram_agent_pkg::*;

    localparam int DQ = 16;
    localparam int WB_AW = 6;
    logic clk = 0, rst_n = 0;
    always #4 clk = ~clk;

    timing_t tm;
    mode_t mode;
    int bl_arg, cl_arg, idle_gap;
    string grade;

    initial begin
        if (!$value$plusargs("bl=%d", bl_arg)) bl_arg = 2;
        if (!$value$plusargs("cl=%d", cl_arg)) cl_arg = 3;
        if (!$value$plusargs("idle_gap=%d", idle_gap)) idle_gap = 3000;
        if (!$value$plusargs("grade=%s", grade)) grade = "-6A";
        tm = TIMING_6A_125;
        if (grade == "-7E") begin tm.trcd = 2; tm.trp = 2; tm.tras = 5; tm.trc = 8; tm.trrd = 2; tm.twr = 2; tm.trfc = 9; end
        mode.cl = 2'(cl_arg);
        mode.bl_code = (bl_arg == 1) ? 2'd0 : (bl_arg == 2) ? 2'd1 : (bl_arg == 4) ? 2'd2 : 2'd3;
        repeat (5) @(posedge clk);
        rst_n <= 1;
    end

    // scheduler stub
    bit busy;
    logic s_valid = 0, s_ap = 0, s_ready, sched_hold;
    cmd_e s_cmd = CMD_NOP;
    logic [1:0] s_ba = 0;
    logic [12:0] s_row = 0;
    logic [8:0] s_col = 0;
    logic [WB_AW:0] s_wptr = 0;
    logic [DQ-1:0] s_bmask = '1;
    logic [8:0] s_tag = 0;
    logic [3:0] bank_open, act_ok, rw_ok, pre_ok, ap_rd_ok, ap_wr_ok;
    logic [12:0] bank_row [4];
    logic [13:0] open_age [4];
    logic [7:0] idle_age [4];
    logic rd_ok, wr_ok, rd_valid, init_done, reload_pending, ref_forcing, ev_cmd, ev_ap, ev_all, ev_init;
    logic [1:0] ev_data;
    cmd_e ev_cmd_kind;
    logic [4:0] ref_max_owed;
    logic [8:0] rd_tag;
    logic [2:0] rd_beat;
    logic [DQ-1:0] rd_data;
    logic [WB_AW-1:0] wb_raddr;
    logic [35:0] wb_rdata;
    logic [35:0] wbuf [1 << WB_AW];
    always @(posedge clk) wb_rdata <= wbuf[wb_raddr];

    sdram_if pins (clk);
    wire [15:0] dq16;
    wire [DQ/8-1:0] dqm;
    wire sclk, cke, cs_n, ras_n, cas_n, we_n;
    wire [1:0] ba;
    wire [12:0] a;

    sdram_backend #(.DQ_WIDTH(DQ), .INIT_WAIT(12500), .WB_AW(WB_AW), .TAG_W(9)) dut (
        .clk, .rst_n, .tm, .mode, .mode_active(), .ref_postpone(4'd8), .reload_req(1'b0), .idle(!busy),
        .s_valid, .s_cmd, .s_ba, .s_row, .s_col, .s_ap, .s_wptr, .s_bmask, .s_tag, .s_ready, .sched_hold,
        .bank_open, .bank_row, .act_ok, .rw_ok, .pre_ok, .ap_rd_ok, .ap_wr_ok, .open_age, .idle_age, .rd_ok, .wr_ok,
        .wb_raddr, .wb_rdata, .rd_valid, .rd_tag, .rd_beat, .rd_data,
        .init_done, .reload_pending, .ref_forcing, .ref_max_owed, .ref_owed(), .ev_cmd, .ev_cmd_kind, .ev_ap, .ev_all, .ev_init,
        .ev_data,
        .sdram_clk(sclk), .sdram_cke(cke), .sdram_cs_n(cs_n), .sdram_ras_n(ras_n), .sdram_cas_n(cas_n),
        .sdram_we_n(we_n), .sdram_ba(ba), .sdram_a(a), .sdram_dqm(dqm), .sdram_dq(dq16));

    sdram_model u_dev (.clk(sclk), .cke, .cs_n, .ras_n, .cas_n, .we_n, .ba, .a, .dqm, .dq(dq16));

    assign pins.cke = cke; assign pins.cs_n = cs_n; assign pins.ras_n = ras_n; assign pins.cas_n = cas_n;
    assign pins.we_n = we_n; assign pins.ba = ba; assign pins.a = a; assign pins.dqm = {2'b00, dqm};
    assign pins.dq = {16'hzzzz, dq16};       // the monitor samples only the low DQ bits for x16

    // ------------------------------------------------------------------ reference and read checking
    logic [15:0] ref_mem [bit [23:0]];         // what the device must hold
    int n_checked, n_bad;
    struct { logic [1:0] b; logic [12:0] r; logic [8:0] c; } rd_req [512];
    logic [15:0] rd_exp [512][8];               // expected beats, captured when the READ is issued
    bit          rd_known [512][8];

    always @(posedge clk) if (rd_valid) begin
        logic [8:0] col;
        logic [23:0] k;
        col = (rd_req[rd_tag].c & ~9'(bl_arg - 1)) | 9'((rd_req[rd_tag].c + rd_beat) & (bl_arg - 1));
        k = {rd_req[rd_tag].b, rd_req[rd_tag].r, col};
        if (rd_known[rd_tag][rd_beat]) begin
            n_checked++;
            if (rd_data !== rd_exp[rd_tag][rd_beat]) begin
                n_bad++;
                if (n_bad <= 10) $display("[FAIL] read bank %0d row %0d col %0d beat %0d: got %h expected %h",
                                          rd_req[rd_tag].b, rd_req[rd_tag].r, col, rd_beat, rd_data,
                                          rd_exp[rd_tag][rd_beat]);
            end
        end
    end

    // issue one scheduler command once it is legal; returns the cycle it was taken
    task automatic issue(cmd_e c, int b, int r, int col = 0, bit ap = 0, int tag = 0);
        bit taken;
        forever begin
            @(negedge clk);
            if (sched_hold) continue;
            case (c)
                CMD_ACT: if (!act_ok[b]) continue;
                CMD_PRE: if (!pre_ok[b]) continue;
                CMD_RD:  if (!(rw_ok[b] && rd_ok && (!ap || ap_rd_ok[b]))) continue;
                CMD_WR:  if (!(rw_ok[b] && wr_ok && (!ap || ap_wr_ok[b]))) continue;
                default: ;
            endcase
            s_valid = 1; s_cmd = c; s_ba = 2'(b); s_row = 13'(r); s_col = 9'(col); s_ap = ap; s_tag = 9'(tag);
            @(posedge clk);
            // s_ready as the DUT sees it at this edge (registers have not updated yet); drop the request
            // with a nonblocking assignment so the DUT's flops sample the request first
            taken = s_ready;
            s_valid <= 0;
            if (taken) break;
        end
        @(negedge clk);                        // callers change the stub's inputs only away from the edge
    endtask

    // write one column burst: data in the stub's write buffer at word 0 (x16: 2 beats per word)
    int tagc = 0;
    task automatic wr_burst(int b, int r, int col, bit ap = 0, logic [15:0] dmask = '1);
        logic [8:0] c0 = 9'(col) & ~9'(bl_arg - 1);
        for (int k = 0; k < bl_arg; k++) begin
            logic [15:0] v = 16'($urandom);
            logic [23:0] key = {2'(b), 13'(r), 9'(c0 + k)};
            if (k % 2 == 0) wbuf[k / 2][15:0] = v; else wbuf[k / 2][31:16] = v;
            wbuf[k / 2][35:32] = 4'hF;
            // bytes whose mask bit is clear keep their value
            if (ref_mem.exists(key) || (dmask[2 * k] && dmask[2 * k + 1]))
                ref_mem[key] = {dmask[2 * k + 1] ? v[15:8] : (ref_mem.exists(key) ? ref_mem[key][15:8] : 8'hxx),
                                dmask[2 * k] ? v[7:0] : (ref_mem.exists(key) ? ref_mem[key][7:0] : 8'hxx)};
        end
        s_wptr = 0;
        s_bmask = dmask;
        issue(CMD_WR, b, r, c0, ap);
        s_bmask = '1;
        wait_cycles(bl_arg + 2);               // the streamer reads the buffer for BL cycles
    endtask

    task automatic rd_burst(int b, int r, int col, bit ap = 0);
        int t = tagc++ % 512;
        rd_req[t] = '{b: 2'(b), r: 13'(r), c: 9'(col)};
        for (int k = 0; k < bl_arg; k++) begin
            logic [8:0] cc = (9'(col) & ~9'(bl_arg - 1)) | 9'((col + k) & (bl_arg - 1));
            logic [23:0] key = {2'(b), 13'(r), cc};
            rd_known[t][k] = ref_mem.exists(key);
            if (rd_known[t][k]) rd_exp[t][k] = ref_mem[key];
        end
        issue(CMD_RD, b, r, col, ap, t);
    endtask

    task automatic wait_cycles(int n);
        repeat (n) @(posedge clk);
    endtask

    int n_refs;
    always @(posedge clk) if (ev_cmd && ev_cmd_kind == CMD_REF && !ev_init) n_refs++;

    // the test (inside the module: it starts the directed traffic by hierarchical reference)
    class backend_test extends uvm_test;
        sdram_agent_pkg::sdram_monitor mon;
        sdram_agent_pkg::sdram_timing_checker chk;
        `uvm_component_utils(backend_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        function void build_phase(uvm_phase phase);
            sdram_agent_pkg::sdram_part p = sdram_agent_pkg::sdram_part::type_id::create("part");
            string g;
            if ($value$plusargs("grade=%s", g)) p.set_grade(g);
            uvm_config_db #(sdram_agent_pkg::sdram_part)::set(this, "*", "part", p);
            mon = sdram_agent_pkg::sdram_monitor::type_id::create("mon", this);
            chk = sdram_agent_pkg::sdram_timing_checker::type_id::create("chk", this);
        endfunction
        function void connect_phase(uvm_phase phase);
            mon.ap.connect(chk.analysis_export);
        endfunction
        task run_phase(uvm_phase phase);
            phase.raise_objection(this);
            wait (tb_backend.init_done);
            tb_backend.traffic();
            repeat (200) @(posedge tb_backend.clk);
            phase.drop_objection(this);
        endtask
        function void report_phase(uvm_phase phase);
            $display("BACKENDSTATS checked=%0d bad=%0d refs=%0d violations=%0d init_done=%0d", tb_backend.n_checked,
                     tb_backend.n_bad, tb_backend.n_refs, chk.total(), tb_backend.init_done);
        endfunction
    endclass

    initial begin
        uvm_config_db #(virtual sdram_if)::set(null, "uvm_test_top.*", "vif", pins);
        uvm_config_db #(real)::set(null, "uvm_test_top.*", "tck", 8.0);
        uvm_config_db #(longint unsigned)::set(null, "uvm_test_top.*", "max_ref_gap", 64'(9 * 976 + 200));
        uvm_config_db #(int)::set(null, "uvm_test_top.*", "dq_width", 16);
        run_test("backend_test");
    end

    // directed traffic, started by the test once INIT_DONE is seen
    task automatic traffic();
        busy = 1;
        // every bank: ACT, write, read back, precharge
        for (int b = 0; b < 4; b++) begin
            issue(CMD_ACT, b, 100 + b);
            wr_burst(b, 100 + b, 8 * b);
            rd_burst(b, 100 + b, 8 * b);
            issue(CMD_PRE, b, 0);
        end
        // a row in each bank open together; interleaved writes and back-to-back reads
        for (int b = 0; b < 4; b++) issue(CMD_ACT, b, 200 + b);
        for (int i = 0; i < 16; i++) wr_burst(i % 4, 200 + i % 4, 16 * i);
        for (int i = 0; i < 16; i++) rd_burst(i % 4, 200 + i % 4, 16 * i);
        // partial write (DQM): a full write, then only the even bytes, then read back
        wr_burst(1, 201, 0);
        wr_burst(1, 201, 0, 0, 16'h5555);
        rd_burst(1, 201, 0);
        // read, then write right after (turnaround), then read again
        rd_burst(2, 202, 32);
        wr_burst(2, 202, 32);
        rd_burst(2, 202, 32);
        for (int b = 0; b < 4; b++) issue(CMD_PRE, b, 0);
        // auto-precharge: ACT, write with AP, ACT again, read with AP
        for (int b = 0; b < 4; b++) begin
            issue(CMD_ACT, b, 300 + b);
            wait_cycles(8);                     // let tRAS pass so A10 is allowed with any BL
            wr_burst(b, 300 + b, 0, 1);
            issue(CMD_ACT, b, 300 + b);
            wait_cycles(8);
            rd_burst(b, 300 + b, 0, 1);
        end
        wait_cycles(40);
        busy = 0;
        // idle long enough for several refreshes, then use the memory again
        wait_cycles(idle_gap);
        busy = 1;
        issue(CMD_ACT, 3, 400);
        wr_burst(3, 400, 64);
        rd_burst(3, 400, 64);
        wait_cycles(40);
        busy = 0;
    endtask
endmodule
