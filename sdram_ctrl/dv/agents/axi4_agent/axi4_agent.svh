// axi4_agent: monitor and coverage always; a master driver or a reactive slave driver when active.
class axi4_agent extends uvm_agent;
    axi4_cfg cfg;
    uvm_sequencer #(axi4_item) sqr;
    axi4_master_driver mdrv;
    axi4_slave_driver sdrv;
    axi4_monitor mon;
    axi4_cov cov;

    `uvm_component_utils(axi4_agent)
    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        if (!uvm_config_db #(axi4_cfg)::get(this, "", "cfg", cfg)) `uvm_fatal("NOCFG", "axi4 cfg")
        uvm_config_db #(axi4_cfg)::set(this, "*", "cfg", cfg);
        mon = axi4_monitor::type_id::create("mon", this);
        cov = axi4_cov::type_id::create("cov", this);
        if (cfg.active == UVM_ACTIVE) begin
            if (cfg.is_master) begin
                sqr = uvm_sequencer#(axi4_item)::type_id::create("sqr", this);
                mdrv = axi4_master_driver::type_id::create("mdrv", this);
            end else
                sdrv = axi4_slave_driver::type_id::create("sdrv", this);
        end
    endfunction

    function void connect_phase(uvm_phase phase);
        mon.ap_done.connect(cov.analysis_export);
        if (mdrv != null) mdrv.seq_item_port.connect(sqr.seq_item_export);
    endfunction
endclass
