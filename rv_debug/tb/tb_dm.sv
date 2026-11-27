// tb_dm.sv -- self-checking unit bench for the debug block through its JTAG pins (Phases 2-3).
//
// DUT: tb_dm_rbb (rv_debug_top + hart_stub + memory models) with a slow stub register port and a slow
// MMIO read, so the busy paths can be provoked. The bench is a pin-level JTAG driver; TCK and clk_cpu
// periods are changed between test groups, so the DMI crossing runs at TCK:clk ratios from 1:20 to 10:1.
//   T1  TAP: 4000 random TMS steps against an independent next-state table; Test-Logic-Reset from any state
//   T2  IR capture 00001, IDCODE, BYPASS, dtmcs
//   T3  DMI ordering and data integrity at five clock ratios (OpenOCD-style busy retry)
//   T4  sticky busy: a scan during an operation answers busy, ignores its own op, dmireset clears it
//   T5  dmihardreset and Test-Logic-Reset: the aborted request's late answer is never returned
//   T6  run control: halt, resume, resumeack, havereset / ackhavereset, ndmreset, dmactive = 0
//   T7  abstract commands: GPR/CSR access, every cmderr (1 busy, 2 unsupported, 3 exception, 4 halt/resume)
//   T8  system bus access: sizes, lanes, autoincrement, readondata, every sberror, sbbusyerror
`timescale 1ns/1ps
`default_nettype none

module tb_dm;
  localparam logic [6:0] DATA0 = 7'h04, DMCONTROL = 7'h10, DMSTATUS = 7'h11, HARTINFO = 7'h12,
                         ABSTRACTCS = 7'h16, COMMAND = 7'h17, ABSTRACTAUTO = 7'h18, PROGBUF0 = 7'h20,
                         SBCS = 7'h38, SBADDRESS0 = 7'h39, SBDATA0 = 7'h3C, HALTSUM0 = 7'h40;

  logic clk = 0, tck = 0, tms = 1, tdi = 0, trst_n = 1, ext_rst_n = 0;
  wire logic tdo, ndmreset_o, halted_o;
  real tclk = 10.0, ttck = 100.0;

  tb_dm_rbb #(.HART_REG_LAT(200), .MMIO_LAT(20000)) u (
      .clk(clk), .ext_rst_n(ext_rst_n), .tck(tck), .tms(tms), .tdi(tdi), .trst_n(trst_n), .tdo(tdo),
      .ndmreset_o(ndmreset_o), .halted_o(halted_o));

  initial forever begin #(tclk / 2.0); clk = ~clk; end

  int checks = 0, failures = 0, busy_seen = 0, scans = 0;
  task automatic check(input string what, input logic [63:0] got, input logic [63:0] want);
    checks++;
    if (got !== want) begin
      failures++;
      $display("[FAIL] %s: got 0x%0h want 0x%0h (t=%0t)", what, got, want, $time);
    end
  endtask

  // ------------------------------------------------------------------ JTAG pin driver
  task automatic tick(input logic m, input logic d, output logic o);
    tms = m; tdi = d;
    #(ttck / 2.0);
    o = tdo;                 // TDO changed on the falling edge; sample before the rising edge
    tck = 1;
    #(ttck / 2.0);
    tck = 0;
  endtask
  task automatic tick0(input logic m);
    logic o;
    tick(m, 1'b0, o);
  endtask
  task automatic tlr_to_idle();
    repeat (6) tick0(1'b1);
    tick0(1'b0);
  endtask
  task automatic ir_scan(input logic [4:0] v, output logic [4:0] cap);
    logic o;
    tick0(1); tick0(1); tick0(0); tick0(0);          // Select-DR, Select-IR, Capture-IR, Shift-IR
    for (int i = 0; i < 5; i++) begin tick(i == 4, v[i], o); cap[i] = o; end
    tick0(1); tick0(0);                              // Update-IR, Run-Test/Idle
  endtask
  task automatic dr_scan(input int n, input logic [63:0] din, output logic [63:0] dout, input int idle);
    logic o;
    dout = '0;
    tick0(1); tick0(0); tick0(0);                    // Select-DR, Capture-DR, Shift-DR
    for (int i = 0; i < n; i++) begin tick(i == n - 1, din[i], o); dout[i] = o; end
    tick0(1); tick0(0);                              // Update-DR, Run-Test/Idle
    repeat (idle) tick0(0);
    scans++;
  endtask

  logic [4:0] cur_ir = 5'h01;
  task automatic set_ir(input logic [4:0] v);
    logic [4:0] c;
    if (cur_ir != v) begin ir_scan(v, c); cur_ir = v; end
  endtask

  int idle_cnt = 2;
  task automatic dmireset();
    logic [63:0] o;
    set_ir(5'h10);
    dr_scan(32, 64'h1_0000, o, 0);
    set_ir(5'h11);
  endtask
  // One DMI operation the way OpenOCD's dmi_op_timeout does it: send it (repeat while the scan reports
  // busy: then the op was ignored), then NOP scans until the result is not busy.
  task automatic dmi(input logic [1:0] op, input logic [6:0] a, input logic [31:0] d, output logic [31:0] q);
    logic [63:0] o;
    set_ir(5'h11);
    forever begin
      dr_scan(41, {23'b0, a, d, op}, o, idle_cnt);
      if (o[1:0] != 2'd3) break;
      busy_seen++; dmireset(); idle_cnt++;
    end
    forever begin
      dr_scan(41, 64'b0, o, idle_cnt);
      if (o[1:0] != 2'd3) break;
      busy_seen++; dmireset(); idle_cnt++;
    end
    q = o[33:2];
  endtask
  task automatic wr(input logic [6:0] a, input logic [31:0] d);
    logic [31:0] q;
    dmi(2'd2, a, d, q);
  endtask
  task automatic rd(input logic [6:0] a, output logic [31:0] q);
    dmi(2'd1, a, 32'b0, q);
  endtask
  function automatic logic [31:0] cmd_reg(input logic write, input logic [15:0] regno);
    cmd_reg = {8'd0, 1'b0, 3'd2, 1'b0, 1'b0, 1'b1, write, regno};
  endfunction
  task automatic wait_abs(output logic [31:0] acs);
    do rd(ABSTRACTCS, acs); while (acs[12]);
  endtask
  task automatic wait_sb(output logic [31:0] cs);
    do rd(SBCS, cs); while (cs[21]);
  endtask

  // ------------------------------------------------------------------ TAP reference (independent table)
  // next[state][tms], states in IEEE order: TLR RTI SDR CDR SHDR E1DR PDR E2DR UDR SIR CIR SHIR E1IR PIR E2IR UIR
  int nxt [16][2] = '{'{1, 0}, '{1, 2}, '{3, 9}, '{4, 5}, '{4, 5}, '{6, 8}, '{6, 7}, '{4, 8}, '{1, 2},
                      '{10, 0}, '{11, 12}, '{11, 12}, '{13, 15}, '{13, 14}, '{11, 15}, '{1, 2}};

  logic [31:0] q, acs, cs, st;
  logic [63:0] o;
  logic [4:0] cap;
  int model;

  initial begin
    // ---------------- reset
    #(200); ext_rst_n = 1; #(200);
    tlr_to_idle();

    // ---------------- T1: TAP state machine
    model = 1;                                     // Run-Test/Idle
    for (int i = 0; i < 4000; i++) begin
      logic m;
      m = 1'($urandom_range(0, 1));
      tick0(m);
      model = nxt[model][m];
      check($sformatf("T1 tap state step %0d", i), u.dut.u_dtm.u_tap.state, model);
    end
    for (int s = 0; s < 16; s++) begin            // TLR from every state with 5 x TMS = 1
      // walk to state s by a random path until the model is there, then 5 ones
      int guard = 0;
      while (model != s && guard < 64) begin
        logic m;
        m = 1'($urandom_range(0, 1));
        tick0(m); model = nxt[model][m]; guard++;
      end
      repeat (5) begin tick0(1); model = nxt[model][1]; end
      check($sformatf("T1 TLR from state %0d", s), u.dut.u_dtm.u_tap.state, 0);
    end
    tick0(0); model = 1;
    cur_ir = 5'h01;                                // Test-Logic-Reset selected IDCODE

    // ---------------- T2: IR capture, IDCODE, BYPASS, dtmcs
    ir_scan(5'h01, cap); cur_ir = 5'h01;
    check("T2 IR capture", cap, 5'b00001);
    dr_scan(32, 0, o, 0);
    check("T2 IDCODE", o[31:0], 32'h1000_8001);
    set_ir(5'h1f);
    dr_scan(8, 64'hA5, o, 0);
    check("T2 BYPASS is one bit (shifted by 1)", o[7:0], 8'h4A);
    set_ir(5'h00);
    dr_scan(1, 0, o, 0);
    check("T2 IR 0x00 is BYPASS", o[0], 0);
    set_ir(5'h10);
    dr_scan(32, 0, o, 0);
    check("T2 dtmcs", o[31:0], 32'h0000_2071);

    // ---------------- activate the DM
    wr(DMCONTROL, 32'h1);
    rd(DMCONTROL, q);
    check("dmactive", q, 32'h1);

    // ---------------- T3: ordering and integrity across clock ratios
    begin
      real ratios [5][2] = '{'{100.0, 5.0}, '{100.0, 30.0}, '{50.0, 50.0}, '{20.0, 60.0}, '{10.0, 100.0}};
      for (int r = 0; r < 5; r++) begin
        logic [31:0] v;
        ttck = ratios[r][0]; tclk = ratios[r][1];
        idle_cnt = 2;
        for (int i = 0; i < 60; i++) begin
          v = $urandom;
          wr(DATA0, v);
          rd(DATA0, q);
          check($sformatf("T3 data0 ratio %0d op %0d", r, i), q, v);
          v = $urandom;
          wr(SBADDRESS0, v);
          rd(SBADDRESS0, q);
          check($sformatf("T3 sbaddress0 ratio %0d op %0d", r, i), q, v);
        end
        $display("T3 ratio tck %0.0f ns : clk %0.0f ns -> final idle %0d, busy so far %0d",
                 ttck, tclk, idle_cnt, busy_seen);
      end
    end
    ttck = 20.0; tclk = 100.0;                     // TCK 5x faster than clk: busy is easy to provoke

    // ---------------- T4: sticky busy
    set_ir(5'h11);
    wr(DATA0, 32'h1111_1111);
    dr_scan(41, {23'b0, DATA0, 32'h2222_2222, 2'd2}, o, 0);    // write 2222 (accepted: nothing pending)
    dr_scan(41, {23'b0, DATA0, 32'h3333_3333, 2'd2}, o, 0);    // at once: busy, and 3333 is ignored
    check("T4 scan during an op answers busy", o[1:0], 2'd3);
    set_ir(5'h10);
    dr_scan(32, 0, o, 0);
    check("T4 dtmcs.dmistat sticky", o[11:10], 2'd3);
    #(5000);
    set_ir(5'h11);
    dr_scan(41, 0, o, 0);
    check("T4 still busy until dmireset", o[1:0], 2'd3);
    dmireset();
    dr_scan(41, 0, o, 4);
    check("T4 after dmireset: success", o[1:0], 2'd0);
    rd(DATA0, q);
    check("T4 the op sent while busy was ignored", q, 32'h2222_2222);
    // a NOP scan (OpenOCD's polling scan) that sees busy makes busy sticky too: once the answer is there,
    // the next scan still answers busy until dmireset
    dr_scan(41, {23'b0, DATA0, 32'h4444_4444, 2'd2}, o, 0);
    dr_scan(41, 64'b0, o, 0);
    check("T4 NOP scan during an op answers busy", o[1:0], 2'd3);
    #(5000);
    dr_scan(41, 64'b0, o, 0);
    check("T4 busy seen by a NOP scan is sticky", o[1:0], 2'd3);
    dmireset();
    rd(DATA0, q);
    check("T4 the write before the NOP scans completed", q, 32'h4444_4444);

    // ---------------- T5: dmihardreset / Test-Logic-Reset discard the late answer
    wr(DATA0, 32'hAAAA_AAAA);
    wr(SBADDRESS0, 32'h5555_5554);
    set_ir(5'h11);
    dr_scan(41, {23'b0, DATA0, 32'h0, 2'd1}, o, 0);           // read data0 (answer AAAA in flight)
    set_ir(5'h10);
    dr_scan(32, 64'h2_0000, o, 0);                            // dmihardreset at once
    set_ir(5'h11);
    rd(SBADDRESS0, q);
    check("T5 dmihardreset: next read gets its own answer", q, 32'h5555_5554);
    dr_scan(41, {23'b0, DATA0, 32'h0, 2'd1}, o, 0);           // again, aborted by Test-Logic-Reset
    tlr_to_idle(); cur_ir = 5'h01;
    rd(SBADDRESS0, q);
    check("T5 Test-Logic-Reset: next read gets its own answer", q, 32'h5555_5554);
    trst_n = 0; #(50); trst_n = 1;                            // trst_n acts like Test-Logic-Reset
    cur_ir = 5'h01; tick0(0);
    rd(DATA0, q);
    check("T5 trst_n keeps DM state", q, 32'hAAAA_AAAA);
    ttck = 100.0; tclk = 10.0;
    idle_cnt = 2;

    // ---------------- T6: run control
    rd(DMSTATUS, st);
    check("T6 version 2, authenticated", {st[7], st[3:0]}, 5'b1_0010);
    check("T6 havereset after power-on", st[19:18], 2'b11);
    check("T6 running", {st[11:10], st[9:8]}, 4'b1100);
    wr(DMCONTROL, 32'h1000_0001);                            // ackhavereset
    rd(DMSTATUS, st);
    check("T6 ackhavereset", st[19:18], 2'b00);
    wr(DMCONTROL, 32'hFFFF_FFC1 & ~32'h4000_0000 & ~32'h1000_0000 & ~32'h2000_0000);   // haltreq, hartsel all ones
    rd(DMCONTROL, q);
    check("T6 hartsel has no implemented bits; haltreq reads 0", q, 32'h1);
    rd(DMSTATUS, st);
    check("T6 halted", {st[11:10], st[9:8]}, 4'b0011);
    check("T6 hart 0 exists", st[15:14], 2'b00);
    rd(HALTSUM0, q);
    check("T6 haltsum0", q, 32'h1);
    wr(DMCONTROL, 32'h0000_0001);                            // drop haltreq
    wr(DMCONTROL, 32'h4000_0001);                            // resumereq
    rd(DMSTATUS, st);
    check("T6 resumed, resumeack", {st[17:16], st[11:10], st[9:8]}, 6'b11_1100);
    wr(DMCONTROL, 32'hC000_0001);                            // haltreq + resumereq: resume ignored
    rd(DMSTATUS, st);
    check("T6 haltreq wins over resumereq (resumereq ignored, resumeack kept)", {st[17:16], st[9:8]}, 4'b1111);
    wr(DMCONTROL, 32'h0000_0003);                            // ndmreset
    rd(DMSTATUS, st);
    check("T6 ndmreset: unavailable", {st[13:12], st[11:8]}, 6'b11_0000);
    check("T6 ndmreset reads back", u.ndmreset_o, 1);
    wr(DMCONTROL, 32'h0000_0001);
    rd(DMSTATUS, st);
    check("T6 out of reset: running, havereset", {st[19:18], st[13:12], st[11:10]}, 6'b11_00_11);
    wr(DMCONTROL, 32'h8000_0003);                            // reset-halt the OpenOCD way
    wr(DMCONTROL, 32'h8000_0001);
    rd(DMSTATUS, st);
    check("T6 reset halt", st[9:8], 2'b11);
    wr(DMCONTROL, 32'h1000_0001);
    wr(DMCONTROL, 32'h0000_0003);                            // ndmreset, then dmactive = 0 clears it
    wr(DMCONTROL, 32'h0000_0000);
    check("T6 dmactive = 0 clears ndmreset", u.ndmreset_o, 0);
    rd(DMSTATUS, q);
    check("T6 inactive DM reads 0", q, 0);
    wr(DMCONTROL, 32'h1);

    // ---------------- T7: abstract commands
    wr(COMMAND, cmd_reg(0, 16'h1005));                       // hart running: cmderr 4
    wait_abs(acs);
    check("T7 transfer while running: cmderr 4", acs[10:8], 3'd4);
    wr(COMMAND, cmd_reg(0, 16'h1006));                       // ignored while cmderr != 0
    rd(ABSTRACTCS, acs);
    check("T7 cmderr sticky, command ignored", {acs[12], acs[10:8]}, 4'b0_100);
    wr(ABSTRACTCS, 32'h0000_0700);
    rd(ABSTRACTCS, acs);
    check("T7 cmderr W1C; progbufsize 0, datacount 1", acs, 32'h0000_0001);
    wr(COMMAND, {8'd0, 1'b0, 3'd2, 4'b0, 16'h1005});         // transfer = 0 succeeds while running
    wait_abs(acs);
    check("T7 transfer = 0", acs[10:8], 3'd0);
    wr(DMCONTROL, 32'h8000_0001);
    wr(COMMAND, cmd_reg(0, 16'h1005));
    wait_abs(acs);
    rd(DATA0, q);
    check("T7 read x5", {acs[10:8], q}, {3'd0, 32'h0505_0505});
    wr(DATA0, 32'hFEED_0005);
    wr(COMMAND, cmd_reg(1, 16'h1005));
    wait_abs(acs);
    wr(DATA0, 0);
    wr(COMMAND, cmd_reg(0, 16'h1005));
    wait_abs(acs);
    rd(DATA0, q);
    check("T7 write/read x5", q, 32'hFEED_0005);
    wr(DATA0, 32'h1234);
    wr(COMMAND, cmd_reg(1, 16'h1000));
    wr(COMMAND, cmd_reg(0, 16'h1000));
    wait_abs(acs);
    rd(DATA0, q);
    check("T7 x0 reads 0", {acs[10:8], q}, 35'd0);
    wr(COMMAND, cmd_reg(0, 16'h0301));
    wait_abs(acs);
    rd(DATA0, q);
    check("T7 misa", q, 32'h4000_1104);
    wr(COMMAND, {8'd0, 1'b0, 3'd3, 4'b0010, 16'h1008});      // aarsize 3 (OpenOCD's XLEN probe)
    wait_abs(acs);
    check("T7 aarsize 3: cmderr 2", acs[10:8], 3'd2);
    wr(ABSTRACTCS, 32'h700);
    wr(COMMAND, {8'd0, 1'b0, 3'd2, 4'b0110, 16'h1008});      // postexec
    wait_abs(acs);
    check("T7 postexec: cmderr 2", acs[10:8], 3'd2);
    wr(ABSTRACTCS, 32'h700);
    wr(COMMAND, {8'd1, 24'h0});                              // Quick Access
    wait_abs(acs);
    check("T7 cmdtype 1: cmderr 2", acs[10:8], 3'd2);
    wr(ABSTRACTCS, 32'h700);
    wr(COMMAND, cmd_reg(0, 16'h07C0));                       // a CSR that does not exist
    wait_abs(acs);
    check("T7 missing CSR: cmderr 3 (not 2)", acs[10:8], 3'd3);
    wr(ABSTRACTCS, 32'h700);
    wr(COMMAND, cmd_reg(0, 16'h1020));                       // an FPR
    wait_abs(acs);
    check("T7 FPR: cmderr 3", acs[10:8], 3'd3);
    wr(ABSTRACTCS, 32'h700);
    // busy: the stub answers after 200 cycles; at TCK 5x faster than clk a DMI op takes ~10 clk cycles
    ttck = 20.0; tclk = 100.0;
    wr(COMMAND, cmd_reg(0, 16'h1001));
    wr(DATA0, 32'h9999);                                     // data0 write while busy
    wait_abs(acs);
    check("T7 data0 write while busy: cmderr 1", acs[10:8], 3'd1);
    rd(DATA0, q);
    check("T7 ... and ignored", q, 32'h0101_0101);
    wr(ABSTRACTCS, 32'h700);
    wr(COMMAND, cmd_reg(0, 16'h1002));
    wr(COMMAND, cmd_reg(0, 16'h1003));                       // command while busy
    wait_abs(acs);
    rd(DATA0, q);
    check("T7 command while busy: cmderr 1, first result kept", {acs[10:8], q}, {3'd1, 32'h0202_0202});
    wr(ABSTRACTCS, 32'h700);
    wr(COMMAND, cmd_reg(0, 16'h1004));
    rd(DATA0, q);                                            // data0 read while busy
    wait_abs(acs);
    check("T7 data0 read while busy: cmderr 1", acs[10:8], 3'd1);
    wr(ABSTRACTCS, 32'h700);
    ttck = 100.0; tclk = 10.0;
    rd(HARTINFO, q);
    check("T7 hartinfo", q, 0);
    rd(ABSTRACTAUTO, q);
    check("T7 abstractauto 0", q, 0);
    rd(PROGBUF0, q);
    check("T7 progbuf0 0", q, 0);

    // ---------------- T8: system bus access
    idle_cnt = 2;
    rd(SBCS, cs);
    check("T8 sbcs reset", cs, {3'd1, 6'b0, 1'b0, 1'b0, 1'b0, 3'd2, 1'b0, 1'b0, 3'd0, 7'd32, 5'b00111});
    wr(SBCS, {12'b0, 3'd2, 17'b0});
    wr(SBADDRESS0, 32'h0001_0100);
    wr(SBDATA0, 32'h1122_3344);
    wait_sb(cs);
    wr(SBCS, {11'b0, 1'b1, 3'd2, 17'b0});                    // readonaddr
    wr(SBADDRESS0, 32'h0001_0100);
    wait_sb(cs);
    rd(SBDATA0, q);
    check("T8 word write/read", {cs[14:12], q}, {3'd0, 32'h1122_3344});
    wr(SBCS, {12'b0, 3'd0, 17'b0});                          // bytes
    wr(SBADDRESS0, 32'h0001_0101); wr(SBDATA0, 32'hAB);
    wr(SBADDRESS0, 32'h0001_0103); wr(SBDATA0, 32'hCD);
    wr(SBCS, {11'b0, 1'b1, 3'd0, 17'b0});
    wr(SBADDRESS0, 32'h0001_0103);
    wait_sb(cs);
    rd(SBDATA0, q);
    check("T8 byte read zero-extended", q, 32'hCD);
    wr(SBCS, {12'b0, 3'd1, 17'b0});                          // halfword
    wr(SBADDRESS0, 32'h0001_0100); wr(SBDATA0, 32'hFFFF_7788);
    wr(SBCS, {11'b0, 1'b1, 3'd2, 17'b0});
    wr(SBADDRESS0, 32'h0001_0100);
    wait_sb(cs);
    rd(SBDATA0, q);
    check("T8 byte and halfword lanes", q, 32'hCD22_7788);
    // autoincrement write burst, then readondata read burst
    wr(SBCS, {12'b0, 3'd2, 1'b1, 16'b0});
    wr(SBADDRESS0, 32'h0001_0200);
    for (int i = 0; i < 8; i++) wr(SBDATA0, 32'hC0DE_0000 + 32'(i));
    rd(SBADDRESS0, q);
    check("T8 autoincrement", q, 32'h0001_0220);
    wr(SBCS, {11'b0, 1'b1, 3'd2, 1'b1, 1'b1, 15'b0});        // readonaddr, autoincrement, readondata
    wr(SBADDRESS0, 32'h0001_0200);
    for (int i = 0; i < 8; i++) begin
      rd(SBDATA0, q);
      check($sformatf("T8 readondata burst %0d", i), q, 32'hC0DE_0000 + 32'(i));
    end
    wait_sb(cs);
    check("T8 burst left no error", {cs[22], cs[14:12]}, 4'b0);
    // instruction RAM through the unified view
    wr(SBCS, {12'b0, 3'd2, 17'b0});
    wr(SBADDRESS0, 32'h0000_0040); wr(SBDATA0, 32'h0010_0073);
    wr(SBCS, {11'b0, 1'b1, 3'd1, 17'b0});
    wr(SBADDRESS0, 32'h0000_0042);
    wait_sb(cs);
    rd(SBDATA0, q);
    check("T8 imem halfword", q, 32'h0010);
    // errors
    wr(SBCS, {11'b0, 1'b1, 3'd2, 17'b0});
    wr(SBADDRESS0, 32'h0001_0102);
    rd(SBCS, cs);
    check("T8 misaligned: sberror 3", cs[14:12], 3'd3);
    wr(SBADDRESS0, 32'h0001_0100);
    rd(SBCS, cs);
    check("T8 no access while sberror != 0", cs[21], 0);
    wr(SBCS, {11'b0, 1'b1, 3'd2, 2'b0, 3'b111, 12'b0});      // clear
    wr(SBCS, {11'b0, 1'b1, 3'd3, 17'b0});                    // 64-bit
    wr(SBADDRESS0, 32'h0001_0100);
    rd(SBCS, cs);
    check("T8 64-bit: sberror 4", cs[14:12], 3'd4);
    wr(SBCS, {11'b0, 1'b1, 3'd2, 2'b0, 3'b111, 12'b0});
    wr(SBADDRESS0, 32'h2000_0000);
    wait_sb(cs);
    check("T8 unmapped: sberror 2", cs[14:12], 3'd2);
    wr(SBCS, {11'b0, 1'b1, 3'd2, 2'b0, 3'b111, 12'b0});
    wr(SBADDRESS0, 32'h8000_00FC);
    wait_sb(cs);
    check("T8 SLVERR: sberror 7", cs[14:12], 3'd7);
    wr(SBCS, {11'b0, 1'b1, 3'd2, 2'b0, 3'b111, 12'b0});
    wr(SBADDRESS0, 32'h8000_1000);
    wait_sb(cs);
    check("T8 DECERR: sberror 2", cs[14:12], 3'd2);
    wr(SBCS, {11'b0, 1'b1, 3'd0, 2'b0, 3'b111, 12'b0});
    wr(SBADDRESS0, 32'h8000_0004);
    wait_sb(cs);
    check("T8 MMIO byte: sberror 7", cs[14:12], 3'd7);
    wr(SBCS, {11'b0, 1'b1, 3'd2, 2'b0, 3'b111, 12'b0});
    wr(SBADDRESS0, 32'h8000_0004);
    wait_sb(cs);
    rd(SBDATA0, q);
    check("T8 MMIO word read", {cs[14:12], q}, {3'd0, 32'h8000_0001});
    // sbbusyerror: the MMIO slave answers reads 20000 cycles late
    wr(SBADDRESS0, 32'h8000_0008);
    rd(SBDATA0, q);
    rd(SBCS, cs);
    check("T8 read of sbdata0 while busy: sbbusyerror", {cs[22], cs[21]}, 2'b11);
    wr(SBADDRESS0, 32'h8000_000C);
    wait_sb(cs);
    rd(SBDATA0, q);
    check("T8 the write while busy changed nothing", q, 32'h8000_0002);
    rd(SBADDRESS0, q);
    check("T8 sbaddress0 unchanged", q, 32'h8000_0008);
    wr(SBCS, {9'b0, 1'b1, 1'b0, 1'b1, 3'd2, 17'b0});         // clear sbbusyerror
    rd(SBCS, cs);
    check("T8 sbbusyerror W1C", cs[22], 0);

    $display("STATS checks=%0d check_failures=%0d dmi_busy_retries=%0d dmi_scans=%0d", checks, failures,
             busy_seen, scans);
    $display("RESULT: %s", failures == 0 ? "PASS" : "FAIL");
    $finish;
  end

  initial begin #(400ms); $display("[FAIL] watchdog"); $display("RESULT: FAIL"); $finish; end
endmodule

`default_nettype wire
