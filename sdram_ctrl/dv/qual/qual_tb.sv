// Project 7, Phase 0: xsim UVM 1.2 qualification test.
//
// Before any verification IP is written, this test proves that the simulator
// supports every UVM and SystemVerilog feature the sdram_ctrl environment will
// rely on (plan section 4.1). Each feature is exercised and checked, and the
// test prints one line per feature:
//     QUAL <feature> PASS|FAIL|GAP <detail>
// GAP means the simulator runs the construct but does not behave as the LRM or the
// UVM reference implementation describes; the line names the workaround the
// environment uses instead. scripts/run_qual.py runs the test and writes
// docs/uvm_qualification.md from these lines.
//
// Features checked:
//   factory      type override of a sequence item (base -> derived), and an
//                instance override of the driver
//   config_db    virtual interface and an integer knob passed from tb_top / test
//   rand_dist    `dist` weights, alone in a class and beside other constraints
//   rand_solve   `solve ... before` changes the distribution as the LRM says
//   randcase     procedural weighted choice (it draws from the same built-in stream that
//                rng_quality.sv tests, so the environment uses vip_rng.pick() instead)
//   seed         same -sv_seed gives the same stream (checked by run_qual.py)
//   covergroup   class covergroup with a cross; per-run coverage and bin counts read back
//                with get_coverage() and get_coverage(covered, total)
//   xcrg         coverage database export (checked by run_qual.py)
//   ral_front    RAL front-door write and read through an adapter and the bus agent
//   ral_back     RAL back-door read and write. Xilinx's precompiled UVM is built with
//                UVM_HDL_NO_DPI and its uvm_reg_backdoor methods are not virtual, so
//                registers derive from bd_reg (overrides uvm_reg's virtual back-door
//                hooks) and reach an interface bound into the DUT (reads by upward
//                reference, writes by force/release deposit)
//   ral_mirror   explicit predictor keeps the mirror right; mirror(UVM_CHECK) passes
//   ral_builtin  uvm_reg_hw_reset_seq and uvm_reg_access_seq run clean
//   vseq         virtual sequence on a virtual sequencer drives the agent
//   callback     uvm_callback registered on the driver is called once per item
`timescale 1ns/1ps

interface qual_if (input logic clk);
    logic        rst_n;
    logic        req;
    logic        we;
    logic [3:0]  addr;
    logic [31:0] wdata;
    logic        ack;
    logic [31:0] rdata;
endinterface

// Bound inside qual_dut (bind below). Reads use upward name references to the
// DUT's state; a write deposits a value with force then release: for a variable,
// release keeps the forced value until the design next assigns it, which is the
// back-door write semantics UVM expects (LRM 10.6.2).
interface qual_bd_if;
    function automatic logic [7:0] ctrl();   return qual_dut.ctrl;  endfunction
    function automatic logic [15:0] count(); return qual_dut.count; endfunction
    logic [7:0] dep_ctrl;   // static: a force right-hand side may not be an automatic variable
    task automatic deposit_ctrl(logic [7:0] v);
        dep_ctrl = v;
        force qual_dut.ctrl = dep_ctrl;
        #0 release qual_dut.ctrl;
    endtask
endinterface

package qual_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"

    // ------------------------------------------------------------------ item
    class bus_item extends uvm_sequence_item;
        rand bit        we;
        rand bit [3:0]  addr;
        rand bit [31:0] wdata;
        bit      [31:0] rdata;
        rand bit [1:0]  kind;      // used by the solve...before check
        rand bit [7:0]  len;

        constraint c_addr { addr inside {4'h0, 4'h4}; }
        constraint c_we   { we dist {1 := 3, 0 := 1}; }
        constraint c_len  { (kind == 0) -> len == 0; }

        `uvm_object_utils_begin(bus_item)
            `uvm_field_int(we, UVM_ALL_ON)
            `uvm_field_int(addr, UVM_ALL_ON)
            `uvm_field_int(wdata, UVM_ALL_ON)
            `uvm_field_int(rdata, UVM_ALL_ON)
        `uvm_object_utils_end
        function new(string name = "bus_item"); super.new(name); endfunction
        virtual function string kind_name(); return "base"; endfunction
    endclass

    // Factory override target: same item, restricted to writes of small data.
    class bus_item_small extends bus_item;
        constraint c_small { wdata < 256; }
        `uvm_object_utils(bus_item_small)
        function new(string name = "bus_item_small"); super.new(name); endfunction
        virtual function string kind_name(); return "small"; endfunction
    endclass

    class dist_alone;
        rand bit we;
        constraint c { we dist {1 := 3, 0 := 1}; }
    endclass

    // Two classes that differ only in `solve kind before len`.
    class solve_free;
        rand bit [1:0] kind;
        rand bit [7:0] len;
        constraint c { (kind == 0) -> len == 0; }
    endclass
    class solve_ordered;
        rand bit [1:0] kind;
        rand bit [7:0] len;
        constraint c { (kind == 0) -> len == 0; solve kind before len; }
    endclass

    // ------------------------------------------------------------- callback
    class drv_cb extends uvm_callback;
        int calls;
        `uvm_object_utils(drv_cb)
        function new(string name = "drv_cb"); super.new(name); endfunction
        virtual function void pre_drive(bus_item t); calls++; endfunction
    endclass

    // --------------------------------------------------------------- driver
    typedef class bus_driver;
    typedef uvm_callbacks #(bus_driver, drv_cb) bus_drv_cbs_t;

    class bus_driver extends uvm_driver #(bus_item);
        virtual qual_if vif;
        int driven;
        `uvm_component_utils(bus_driver)
        `uvm_register_cb(bus_driver, drv_cb)
        function new(string name, uvm_component parent); super.new(name, parent); endfunction
        function void build_phase(uvm_phase phase);
            if (!uvm_config_db #(virtual qual_if)::get(this, "", "vif", vif))
                `uvm_fatal("NOVIF", "no virtual interface in config_db")
        endfunction
        virtual function string drv_kind(); return "base"; endfunction
        task run_phase(uvm_phase phase);
            vif.req <= 0;
            @(posedge vif.rst_n);
            forever begin
                seq_item_port.get_next_item(req);
                `uvm_do_callbacks(bus_driver, drv_cb, pre_drive(req))
                @(posedge vif.clk);
                vif.req <= 1; vif.we <= req.we; vif.addr <= req.addr; vif.wdata <= req.wdata;
                do @(posedge vif.clk); while (!vif.ack);
                req.rdata = vif.rdata;
                vif.req <= 0;
                driven++;
                seq_item_port.item_done();
            end
        endtask
    endclass

    class bus_driver_alt extends bus_driver;   // instance-override target
        `uvm_component_utils(bus_driver_alt)
        function new(string name, uvm_component parent); super.new(name, parent); endfunction
        virtual function string drv_kind(); return "alt"; endfunction
    endclass

    // -------------------------------------------------------------- monitor
    class bus_monitor extends uvm_monitor;
        virtual qual_if vif;
        uvm_analysis_port #(bus_item) ap;
        `uvm_component_utils(bus_monitor)
        function new(string name, uvm_component parent); super.new(name, parent); ap = new("ap", this); endfunction
        function void build_phase(uvm_phase phase);
            void'(uvm_config_db #(virtual qual_if)::get(this, "", "vif", vif));
        endfunction
        task run_phase(uvm_phase phase);
            forever begin
                @(posedge vif.clk);
                if (vif.ack) begin
                    bus_item t = bus_item::type_id::create("mon");
                    t.we = vif.we; t.addr = vif.addr; t.wdata = vif.wdata; t.rdata = vif.rdata;
                    ap.write(t);
                end
            end
        endtask
    endclass

    // ------------------------------------------------------------- coverage
    class bus_cov extends uvm_subscriber #(bus_item);
        bus_item t;
        covergroup cg;
            cp_we   : coverpoint t.we;
            cp_addr : coverpoint t.addr { bins ctrl = {4'h0}; bins count = {4'h4}; }
            cp_data : coverpoint t.wdata[7:0] { bins zero = {0}; bins low = {[1:127]}; bins high = {[128:255]}; }
            x_we_addr : cross cp_we, cp_addr;
        endgroup
        `uvm_component_utils(bus_cov)
        function new(string name, uvm_component parent); super.new(name, parent); cg = new(); endfunction
        function void write(bus_item t); this.t = t; cg.sample(); endfunction
    endclass

    // ---------------------------------------------------------------- agent
    class bus_agent extends uvm_agent;
        uvm_sequencer #(bus_item) sqr;
        bus_driver drv;
        bus_monitor mon;
        `uvm_component_utils(bus_agent)
        function new(string name, uvm_component parent); super.new(name, parent); endfunction
        function void build_phase(uvm_phase phase);
            sqr = uvm_sequencer#(bus_item)::type_id::create("sqr", this);
            drv = bus_driver::type_id::create("drv", this);
            mon = bus_monitor::type_id::create("mon", this);
        endfunction
        function void connect_phase(uvm_phase phase);
            drv.seq_item_port.connect(sqr.seq_item_export);
        endfunction
    endclass

    // ------------------------------------------------------------------ RAL
    class reg_ctrl extends bd_reg;
        rand uvm_reg_field val;
        `uvm_object_utils(reg_ctrl)
        function new(string name = "reg_ctrl"); super.new(name, 32, UVM_NO_COVERAGE); endfunction
        virtual function void build();
            val = uvm_reg_field::type_id::create("val");
            val.configure(this, 8, 0, "RW", 0, 8'h00, 1, 1, 1);
        endfunction
    endclass

    class reg_count extends bd_reg;
        uvm_reg_field val;
        `uvm_object_utils(reg_count)
        function new(string name = "reg_count"); super.new(name, 32, UVM_NO_COVERAGE); endfunction
        virtual function void build();
            val = uvm_reg_field::type_id::create("val");
            val.configure(this, 16, 0, "RO", 1, 16'h0000, 1, 0, 1);   // volatile: hardware changes it
        endfunction
    endclass

    // Back-door workaround. In Xilinx's precompiled UVM 1.2 (a) uvm_hdl_* is compiled
    // off (UVM_HDL_NO_DPI) and (b) uvm_reg_backdoor::read/write/read_func are not
    // declared virtual, so a user uvm_reg_backdoor subclass is never called. uvm_reg's
    // own backdoor_read_func() and backdoor_write() ARE virtual, so registers derive
    // from bd_reg, which sends back-door accesses to a bd_access object keyed by the
    // register's hdl path. The hdl path is still declared (add_hdl_path_slice), because
    // UVM only attempts back-door access on registers that have one.
    virtual class bd_access extends uvm_object;
        function new(string name = "bd_access"); super.new(name); endfunction
        pure virtual function bit rd(string path, output uvm_reg_data_t v);
        pure virtual task wr(string path, uvm_reg_data_t v);
    endclass

    class bd_reg extends uvm_reg;
        bd_access acc;
        function new(string name, int unsigned n_bits, int has_coverage);
            super.new(name, n_bits, has_coverage);
        endfunction
        function string bd_path();
            uvm_hdl_path_concat paths[$];
            get_full_hdl_path(paths);
            return paths.size() ? paths[0].slices[0].path : "";
        endfunction
        virtual function uvm_status_e backdoor_read_func(uvm_reg_item rw);
            uvm_reg_data_t v;
            if (acc == null || !acc.rd(bd_path(), v)) return UVM_NOT_OK;
            rw.value[0] = v;
            return UVM_IS_OK;
        endfunction
        virtual task backdoor_write(uvm_reg_item rw);
            if (acc == null) begin rw.status = UVM_NOT_OK; return; end
            acc.wr(bd_path(), rw.value[0]);
            rw.status = UVM_IS_OK;
        endtask
    endclass

    class qual_bd_acc extends bd_access;
        virtual qual_bd_if vif;
        function new(string name = "qual_bd_acc"); super.new(name); endfunction
        virtual function bit rd(string path, output uvm_reg_data_t v);
            case (path)
                "qual_top.u_dut.ctrl":  v = vif.ctrl();
                "qual_top.u_dut.count": v = vif.count();
                default: return 0;
            endcase
            return 1;
        endfunction
        virtual task wr(string path, uvm_reg_data_t v);
            if (path == "qual_top.u_dut.ctrl") vif.deposit_ctrl(v[7:0]);
        endtask
    endclass

    class qual_regs extends uvm_reg_block;
        rand reg_ctrl ctrl;
        reg_count count;
        `uvm_object_utils(qual_regs)
        function new(string name = "qual_regs"); super.new(name, UVM_NO_COVERAGE); endfunction
        virtual function void build();
            default_map = create_map("map", 0, 4, UVM_LITTLE_ENDIAN);
            ctrl = reg_ctrl::type_id::create("ctrl");
            ctrl.configure(this); ctrl.build(); ctrl.add_hdl_path_slice("ctrl", 0, 8);
            count = reg_count::type_id::create("count");
            count.configure(this); count.build(); count.add_hdl_path_slice("count", 0, 16);
            default_map.add_reg(ctrl, 'h0, "RW");
            default_map.add_reg(count, 'h4, "RO");
            add_hdl_path("qual_top.u_dut");
            lock_model();
        endfunction
    endclass

    class bus_adapter extends uvm_reg_adapter;
        `uvm_object_utils(bus_adapter)
        function new(string name = "bus_adapter"); super.new(name); provides_responses = 0; endfunction
        virtual function uvm_sequence_item reg2bus(const ref uvm_reg_bus_op rw);
            bus_item t = bus_item::type_id::create("ral");
            t.we = (rw.kind == UVM_WRITE); t.addr = rw.addr[3:0]; t.wdata = rw.data;
            return t;
        endfunction
        virtual function void bus2reg(uvm_sequence_item bus_item_in, ref uvm_reg_bus_op rw);
            bus_item t;
            if (!$cast(t, bus_item_in)) `uvm_fatal("CAST", "not a bus_item")
            rw.kind = t.we ? UVM_WRITE : UVM_READ;
            rw.addr = t.addr; rw.data = t.we ? t.wdata : t.rdata; rw.status = UVM_IS_OK;
        endfunction
    endclass

    // ------------------------------------------------------- virtual sequencer
    class qual_vsqr extends uvm_sequencer;
        uvm_sequencer #(bus_item) bus_sqr;
        qual_regs regs;
        `uvm_component_utils(qual_vsqr)
        function new(string name, uvm_component parent); super.new(name, parent); endfunction
    endclass

    class rand_writes_seq extends uvm_sequence #(bus_item);
        int n = 20;
        int small_seen, base_seen;
        `uvm_object_utils(rand_writes_seq)
        function new(string name = "rand_writes_seq"); super.new(name); endfunction
        task body();
            repeat (n) begin
                bus_item t = bus_item::type_id::create("t");
                start_item(t);
                if (!t.randomize() with { we == 1; addr == 4'h0; }) `uvm_error("RAND", "randomize failed")
                if (t.kind_name() == "small") small_seen++; else base_seen++;
                finish_item(t);
            end
        endtask
    endclass

    class qual_vseq extends uvm_sequence;
        `uvm_object_utils(qual_vseq)
        `uvm_declare_p_sequencer(qual_vsqr)
        rand_writes_seq ws;
        function new(string name = "qual_vseq"); super.new(name); endfunction
        task body();
            ws = rand_writes_seq::type_id::create("ws");
            ws.start(p_sequencer.bus_sqr, this);
        endtask
    endclass

    // ------------------------------------------------------------------ env
    class qual_env extends uvm_env;
        bus_agent agt;
        bus_cov cov;
        qual_vsqr vsqr;
        qual_regs regs;
        bus_adapter adapter;
        uvm_reg_predictor #(bus_item) predictor;
        `uvm_component_utils(qual_env)
        function new(string name, uvm_component parent); super.new(name, parent); endfunction
        function void build_phase(uvm_phase phase);
            agt = bus_agent::type_id::create("agt", this);
            cov = bus_cov::type_id::create("cov", this);
            vsqr = qual_vsqr::type_id::create("vsqr", this);
            predictor = uvm_reg_predictor#(bus_item)::type_id::create("predictor", this);
            regs = qual_regs::type_id::create("regs");
            regs.build();
            begin
                qual_bd_acc acc = new();
                if (!uvm_config_db #(virtual qual_bd_if)::get(this, "", "bd_vif", acc.vif))
                    `uvm_fatal("NOBD", "no back-door interface in config_db")
                regs.ctrl.acc = acc;
                regs.count.acc = acc;
            end
            adapter = bus_adapter::type_id::create("adapter");
        endfunction
        function void connect_phase(uvm_phase phase);
            agt.mon.ap.connect(cov.analysis_export);
            regs.default_map.set_sequencer(agt.sqr, adapter);
            regs.default_map.set_auto_predict(0);
            predictor.map = regs.default_map;
            predictor.adapter = adapter;
            agt.mon.ap.connect(predictor.bus_in);
            vsqr.bus_sqr = agt.sqr;
            vsqr.regs = regs;
        endfunction
    endclass

    // ----------------------------------------------------------------- test
    class qual_test extends uvm_test;
        qual_env env;
        drv_cb cb;
        int fails, gaps;
        int cov_b, tot_b;
        `uvm_component_utils(qual_test)
        function new(string name, uvm_component parent); super.new(name, parent); endfunction

        function void result(string feature, bit ok, string detail);
            $display("QUAL %-12s %s %s", feature, ok ? "PASS" : "FAIL", detail);
            if (!ok) fails++;
        endfunction

        function void build_phase(uvm_phase phase);
            // factory: type override for every bus_item, instance override for the driver
            bus_item::type_id::set_type_override(bus_item_small::get_type());
            bus_driver::type_id::set_inst_override(bus_driver_alt::get_type(), "env.agt.drv", this);
            uvm_config_db #(int)::set(this, "env.*", "n_items", 20);
            env = qual_env::type_id::create("env", this);
        endfunction

        function void connect_phase(uvm_phase phase);
            cb = drv_cb::type_id::create("cb");
            bus_drv_cbs_t::add(env.agt.drv, cb);
        endfunction

        task check_random();
            int hist_alone, hist_item, ofree, oord, rc[3];
            dist_alone a = new();
            solve_free f = new();
            solve_ordered o = new();
            bus_item t = new("plain");
            for (int i = 0; i < 4000; i++) begin
                if (!a.randomize() || !t.randomize()) result("rand_dist", 0, "randomize failed");
                hist_alone += a.we;
                hist_item += t.we;
            end
            // dist {1 := 3, 0 := 1}: 75% writes. Accept 2900-3100 of 4000 (about +-4.6 sigma).
            result("rand_dist", hist_alone > 2900 && hist_alone < 3100,
                   $sformatf("alone in a class: we=1 in %0d of 4000 draws (expected 3000)", hist_alone));
            if (hist_item > 2900 && hist_item < 3100)
                result("rand_dist", 1, $sformatf("beside other constraints: we=1 in %0d of 4000 (expected 3000)", hist_item));
            else
                gap("rand_dist", $sformatf("beside other constraints: we=1 in %0d of 4000 (expected 3000); distribution-critical choices use vip_rng (dv/common/vip_rng.sv), constraints keep legality only", hist_item));
            // LRM 18.5.10: without solve-before every solution is equally likely, so
            // kind==0 (1 solution of 769) is rare; with `solve kind before len`, kind is
            // chosen first and kind==0 comes up in about 25% of draws.
            for (int i = 0; i < 4000; i++) begin
                void'(f.randomize()); void'(o.randomize());
                if (f.kind == 0) ofree++;
                if (o.kind == 0) oord++;
            end
            if (ofree < 40 && oord > 850 && oord < 1150)
                result("rand_solve", 1, $sformatf("kind==0: %0d/4000 without solve-before, %0d/4000 with it", ofree, oord));
            else
                gap("rand_solve", $sformatf("kind==0: %0d/4000 without solve-before (LRM: about 5), %0d/4000 with it (LRM: about 1000); the solver is not uniform over solutions, so the VIP never relies on solution-space weighting", ofree, oord));
            for (int i = 0; i < 4000; i++)
                randcase
                    6: rc[0]++;
                    3: rc[1]++;
                    1: rc[2]++;
                endcase
            result("randcase", rc[0] > 2250 && rc[0] < 2550 && rc[1] > 1050 && rc[1] < 1350 && rc[2] > 300 && rc[2] < 500,
                   $sformatf("weights 6:3:1 gave %0d:%0d:%0d of 4000 (expected 2400:1200:400); same built-in stream as rng_urange", rc[0], rc[1], rc[2]));
            $display("QUAL_STREAM %0d %0d %0d %0d %0d", hist_alone, hist_item, ofree, oord, rc[0]);
        endtask

        function void gap(string feature, string detail);
            $display("QUAL %-12s GAP %s", feature, detail);
            gaps++;
        endfunction

        task run_phase(uvm_phase phase);
            uvm_status_e st;
            uvm_reg_data_t v, v2;
            qual_vseq vs;
            int n_items;
            virtual qual_if vif;
            uvm_reg_hw_reset_seq rst_seq;
            uvm_reg_access_seq acc_seq;
            phase.raise_objection(this);

            check_random();

            void'(uvm_config_db #(virtual qual_if)::get(this, "env.agt.drv", "vif", vif));
            result("config_db", vif != null && uvm_config_db #(int)::get(env.agt, "", "n_items", n_items) && n_items == 20,
                   $sformatf("vif %s, n_items=%0d", vif != null ? "found" : "missing", n_items));
            result("factory", env.agt.drv.drv_kind() == "alt",
                   $sformatf("driver instance is '%s' (instance override)", env.agt.drv.drv_kind()));

            @(posedge vif.rst_n);

            // RAL built-in sequences first, while the DUT is still at its reset values
            rst_seq = uvm_reg_hw_reset_seq::type_id::create("rst_seq");
            rst_seq.model = env.regs;
            rst_seq.start(null);
            acc_seq = uvm_reg_access_seq::type_id::create("acc_seq");
            acc_seq.model = env.regs;
            acc_seq.start(null);

            // virtual sequence + factory type override seen by the sequence
            vs = qual_vseq::type_id::create("vs");
            vs.start(env.vsqr);
            result("factory", vs.ws.small_seen == 20 && vs.ws.base_seen == 0,
                   $sformatf("%0d of 20 created items are bus_item_small (type override)", vs.ws.small_seen));
            result("vseq", env.agt.drv.driven >= 20, $sformatf("driver completed %0d items", env.agt.drv.driven));
            result("callback", cb.calls == env.agt.drv.driven,
                   $sformatf("pre_drive called %0d times for %0d items", cb.calls, env.agt.drv.driven));

            // RAL front door
            env.regs.ctrl.write(st, 8'hA5, UVM_FRONTDOOR);
            env.regs.ctrl.read(st, v, UVM_FRONTDOOR);
            result("ral_front", st == UVM_IS_OK && v == 8'hA5, $sformatf("wrote A5, read %0h", v));

            // RAL back door: read what the front door wrote, then deposit and read through the bus
            env.regs.ctrl.read(st, v, UVM_BACKDOOR);
            env.regs.ctrl.write(st, 8'h3C, UVM_BACKDOOR);
            env.regs.ctrl.read(st, v2, UVM_FRONTDOOR);
            result("ral_back", st == UVM_IS_OK && v == 8'hA5 && v2 == 8'h3C,
                   $sformatf("back-door read %0h; back-door write 3C then front-door read %0h", v, v2));

            // mirror: predictor followed the bus; mirror(UVM_CHECK) compares with hardware
            env.regs.ctrl.mirror(st, UVM_CHECK, UVM_FRONTDOOR);
            result("ral_mirror", st == UVM_IS_OK && env.regs.ctrl.get_mirrored_value() == 8'h3C,
                   $sformatf("mirrored ctrl = %0h", env.regs.ctrl.get_mirrored_value()));

            // covergroup: 20 writes to CTRL plus the RAL traffic. COUNT is read
            // (hw_reset_seq, mirror) but never written (read-only; access_seq skips it),
            // so the cross bin <we=1, count> stays empty: exactly 3 of 4 bins.
            // cov_b / tot_b are class members: with automatic locals as the
            // arguments, xsim 2026.1 crashes (dv/qual/cov_auto_crash.sv).
            begin
                void'(env.cov.cg.x_we_addr.get_coverage(cov_b, tot_b));
                result("covergroup", cov_b == 3 && tot_b == 4,
                       $sformatf("bus_cov.cg = %0.1f%%; cross we x addr: %0d of %0d bins hit (get_coverage(covered, total))",
                                 env.cov.cg.get_coverage(), cov_b, tot_b));
            end

            phase.drop_objection(this);
        endtask

        function void report_phase(uvm_phase phase);
            uvm_report_server rs = uvm_report_server::get_server();
            int errs = rs.get_severity_count(UVM_ERROR) + rs.get_severity_count(UVM_FATAL);
            result("ral_builtin", errs == 0, $sformatf("%0d UVM_ERROR/FATAL in the run (hw_reset_seq + access_seq included)", errs));
            $display("QUAL SUMMARY %s %0d feature checks failed, %0d gaps recorded", fails == 0 ? "PASS" : "FAIL", fails, gaps);
        endfunction
    endclass
endpackage

bind qual_dut qual_bd_if bd ();

module qual_top;
    import uvm_pkg::*;
    import qual_pkg::*;
    logic clk = 0;
    always #5 clk = ~clk;
    qual_if bus (clk);
    qual_dut u_dut (.clk(clk), .rst_n(bus.rst_n), .req(bus.req), .we(bus.we), .addr(bus.addr),
                    .wdata(bus.wdata), .ack(bus.ack), .rdata(bus.rdata));
    initial begin
        bus.rst_n = 0;
        repeat (5) @(posedge clk);
        bus.rst_n = 1;
    end
    initial begin
        uvm_config_db #(virtual qual_if)::set(null, "uvm_test_top.env.agt.*", "vif", bus);
        uvm_config_db #(virtual qual_bd_if)::set(null, "uvm_test_top.env", "bd_vif", u_dut.bd);
        run_test("qual_test");
    end
endmodule
