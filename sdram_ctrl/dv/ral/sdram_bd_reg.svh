// sdram_bd_reg: base class of every generated sdram_ctrl RAL register (hand-written).
//
// Why: Vivado xsim's precompiled UVM 1.2 is built with UVM_HDL_NO_DPI, so the standard
// uvm_hdl_read/deposit back door cannot work, and its uvm_reg_backdoor read/write/read_func
// are not declared virtual, so a user back-door class is never called
// (docs/uvm_qualification.md, ral_back). uvm_reg's own backdoor_read_func() and
// backdoor_write() ARE virtual. scripts/gen_regs.py therefore re-bases every generated
// register on this class, which sends back-door accesses to an sdram_bd_access object.
//
// The environment gives every register an hdl path (add_hdl_path_slice) naming the
// RTL register it mirrors; UVM only tries the back door on registers that have one, and
// the path is the key the access object switches on (dv/tb/sdram_csr_bd_if.sv).
`ifndef SDRAM_BD_REG_SVH
`define SDRAM_BD_REG_SVH

virtual class sdram_bd_access extends uvm_object;
    function new(string name = "sdram_bd_access");
        super.new(name);
    endfunction
    // Read the register named by its hdl path; return 0 if the path is unknown.
    pure virtual function bit rd(string path, output uvm_reg_data_t value);
    // Deposit a value into the register named by its hdl path (force, #0, release); ok = 0 if unknown.
    pure virtual task wr(string path, uvm_reg_data_t value, output bit ok);
endclass

class sdram_bd_reg extends uvm_reg;
    sdram_bd_access bd;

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
        if (bd == null || !bd.rd(bd_path(), v)) return UVM_NOT_OK;
        rw.value[0] = v;
        return UVM_IS_OK;
    endfunction

    virtual task backdoor_write(uvm_reg_item rw);
        bit ok = 0;
        if (bd != null) bd.wr(bd_path(), rw.value[0], ok);
        rw.status = ok ? UVM_IS_OK : UVM_NOT_OK;
    endtask
endclass

`endif
