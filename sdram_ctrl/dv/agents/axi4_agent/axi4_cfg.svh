// axi4_cfg: configuration of one AXI4 agent, set by the environment through uvm_config_db.
//
// Delays are drawn from weighted classes so that coverage can name them ("none", "short",
// "long"): each class weight is a vip_rng.pick() weight, and each class has a cycle range.
class axi4_cfg extends uvm_object;
    uvm_active_passive_enum active = UVM_ACTIVE;
    bit          is_master = 1;          // active agents: master driver (1) or reactive slave (0)
    int unsigned id_bits = 4;            // IDs used by the master: 0 .. 2**id_bits - 1
    int unsigned max_outstanding = 8;    // master: requests in flight (reads + writes)
    // valid / ready delay classes: none, short (1-3), long (4-20) cycles
    int unsigned valid_delay_w[3] = '{8, 3, 1};
    int unsigned ready_delay_w[3] = '{8, 3, 1};
    int unsigned w_before_aw_pct = 10;   // master: chance that W is presented before its AW
    // reactive slave
    int unsigned slave_lat_min = 1;
    int unsigned slave_lat_max = 12;
    bit          slave_r_ooo = 1;        // reactive slave: may return different IDs out of order
    int unsigned slave_slverr_pct = 0;   // reactive slave: per cent of legal bursts answered SLVERR
    bit [31:0]   slave_base = 32'h0;     // reactive slave: address window (for DECERR outside it)
    bit [31:0]   slave_size = 32'h1000_0000;
    // coverage: whether this port can see DECERR (only through an interconnect's default slave, or a
    // reactive slave answering outside its window)
    bit          allow_decerr = 0;
    // coverage: the most beats per burst and requests in flight the port's master can produce (bins beyond
    // them are excluded with this reason, e.g. a bridge that only makes single-beat bursts one at a time)
    int unsigned cov_max_beats = 256;
    int unsigned cov_max_out = 1 << 30;
    string       cov_limit_why = "";
    // seeds
    longint unsigned seed = 1;

    `uvm_object_utils(axi4_cfg)
    function new(string name = "axi4_cfg");
        super.new(name);
    endfunction

    function int unsigned delay(vip_rng rng, int unsigned w[3]);
        case (rng.pick('{w[0], w[1], w[2]}))
            0: return 0;
            1: return rng.range(1, 3);
            default: return rng.range(4, 20);
        endcase
    endfunction
endclass
