// sdram_csr_bd: the RAL back door into sdram_csr, bound into it (docs/uvm_architecture.md, RAL).
//
// xsim's UVM is built without the DPI back door (uvm_hdl_*), so the RAL reaches the CSR flops through
// this module instead (dv/ral/sdram_bd_reg.svh explains the class side). Each register's hdl path is
// its RDL name (CONTROL, STATUS, ... , CTR0 .. CTR15 for the counter shadows); the access object reads
// the same values the bus would and deposits a value with force, #0, release on the flops the field
// lives in (they keep it until the next bus write). Upward names (sdram_csr.<signal>) reach the CSR
// instance this module is bound into.
`timescale 1ns/1ps
module sdram_csr_bd;
    import uvm_pkg::*;
    import sdram_ctrl_ral_pkg::*;

    logic [31:0] stage;                  // force needs a static right-hand side

    class csr_bd_access extends sdram_bd_access;
        function new(string name = "csr_bd_access");
            super.new(name);
        endfunction

        static function string leaf(string path);
            for (int i = path.len() - 1; i >= 0; i--) if (path[i] == ".") return path.substr(i + 1, path.len() - 1);
            return path;
        endfunction

        virtual function bit rd(string path, output uvm_reg_data_t value);
            string p = leaf(path);
            value = 0;
            if (p.len() > 3 && p.substr(0, 2) == "CTR") begin
                int i = p.substr(3, p.len() - 1).atoi();
                value = sdram_csr.ctr[i];
                return 1;
            end
            case (p)
                "CONTROL":    value = sdram_csr.reg_control;
                "STATUS":     value = sdram_csr.reg_status;
                "VERSION":    value = sdram_csr.VERSION;
                "CAPABILITY": value = sdram_csr.CAPABILITY;
                "MODE":       value = sdram_csr.reg_mode;
                "TIMING0":    value = sdram_csr.reg_t0;
                "TIMING1":    value = sdram_csr.reg_t1;
                "TIMING2":    value = sdram_csr.reg_t2;
                "POLICY":     value = sdram_csr.reg_policy;
                "ADDR_MAP":   value = sdram_csr.reg_map;
                default: return 0;
            endcase
            return 1;
        endfunction

        virtual task wr(string path, uvm_reg_data_t value, output bit ok);
            string p = leaf(path);
            ok = 1;
            stage = 32'(value);
            case (p)
                "CONTROL": begin
                    force sdram_csr.r_enable = stage[0]; force sdram_csr.r_sched = stage[1];
                    force sdram_csr.r_page = stage[3:2];
                    #0 release sdram_csr.r_enable; release sdram_csr.r_sched; release sdram_csr.r_page;
                end
                "STATUS": begin
                    force sdram_csr.e_slverr = stage[8]; force sdram_csr.e_burst = stage[9];
                    force sdram_csr.e_range = stage[10]; force sdram_csr.e_locked = stage[11];
                    #0 release sdram_csr.e_slverr; release sdram_csr.e_burst; release sdram_csr.e_range;
                    release sdram_csr.e_locked;
                end
                "MODE": begin
                    force sdram_csr.r_cl = stage[1:0]; force sdram_csr.r_bl = stage[5:4];
                    #0 release sdram_csr.r_cl; release sdram_csr.r_bl;
                end
                "TIMING0": begin
                    force sdram_csr.r_trcd = stage[3:0]; force sdram_csr.r_trp = stage[7:4];
                    force sdram_csr.r_tras = stage[12:8]; force sdram_csr.r_trc = stage[20:16];
                    force sdram_csr.r_trrd = stage[27:24];
                    #0 release sdram_csr.r_trcd; release sdram_csr.r_trp; release sdram_csr.r_tras;
                    release sdram_csr.r_trc; release sdram_csr.r_trrd;
                end
                "TIMING1": begin
                    force sdram_csr.r_twr = stage[3:0]; force sdram_csr.r_tmrd = stage[7:4];
                    force sdram_csr.r_trfc = stage[13:8];
                    #0 release sdram_csr.r_twr; release sdram_csr.r_tmrd; release sdram_csr.r_trfc;
                end
                "TIMING2": begin
                    force sdram_csr.r_trefi = stage[15:0];
                    #0 release sdram_csr.r_trefi;
                end
                "POLICY": begin
                    force sdram_csr.r_age = stage[9:0]; force sdram_csr.r_wmhi = stage[14:10];
                    force sdram_csr.r_wmlo = stage[19:15]; force sdram_csr.r_ptmo = stage[27:20];
                    force sdram_csr.r_postpone = stage[31:28];
                    #0 release sdram_csr.r_age; release sdram_csr.r_wmhi; release sdram_csr.r_wmlo;
                    release sdram_csr.r_ptmo; release sdram_csr.r_postpone;
                end
                "ADDR_MAP": begin
                    force sdram_csr.r_map = stage[1:0];
                    #0 release sdram_csr.r_map;
                end
                default: ok = 0;             // read-only registers have no back-door write
            endcase
        endtask
    endclass

    csr_bd_access acc;
    initial begin
        acc = new();
        uvm_config_db #(sdram_bd_access)::set(null, "*", "csr_bd", acc);
    end
endmodule

bind sdram_csr sdram_csr_bd u_csr_bd ();
