// sdram_pin_driver: drives the SDRAM command pins from a list of commands, one per given cycle
// (NOP in between). Used only by the timing checker's self-test, which needs exact, deliberately
// legal and illegal command streams without a controller.
class sdram_pin_cmd extends uvm_object;
    longint unsigned cycle;      // device clock edge at which the command is registered
    sd_kind_e kind;
    bit [1:0] bank;
    bit [12:0] a;                // row (ACT), column with A10 (READ / WRITE), op-code (LMR)
    bit cke = 1;
    bit force_x;                 // drive X on RAS# (CMD_X test)
    `uvm_object_utils(sdram_pin_cmd)
    function new(string name = "sdram_pin_cmd");
        super.new(name);
    endfunction
endclass

class sdram_pin_driver extends uvm_component;
    virtual sdram_if vif;
    `uvm_component_utils(sdram_pin_driver)
    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction
    function void build_phase(uvm_phase phase);
        if (!uvm_config_db #(virtual sdram_if)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "sdram vif")
    endfunction

    task idle();
        vif.cke <= 1; vif.cs_n <= 0; {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b111; vif.ba <= 0; vif.a <= 0;
        vif.dqm <= 0; vif.drv_dq_oe <= 0;
    endtask

    // Drive the list; each command is set up half a cycle before the edge that registers it. The
    // monitor stamps a command with vif.cycle as sampled at that edge (edges seen before it), so the
    // command for cycle n is driven at the falling edge where vif.cycle == n. Commands need at least
    // two cycles between them (the stream is restored to NOP in between).
    task play(sdram_pin_cmd q[$]);
        foreach (q[i]) begin
            do @(negedge vif.clk); while (vif.cycle < q[i].cycle);
            vif.cke <= q[i].cke; vif.cs_n <= 0; vif.ba <= q[i].bank; vif.a <= q[i].a;
            case (q[i].kind)
                SD_ACT:   {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b011;
                SD_READ:  {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b101;
                SD_WRITE: {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b100;
                SD_BST:   {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b110;
                SD_PRE:   begin {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b010; vif.a[10] <= 0; end
                SD_PREA:  begin {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b010; vif.a[10] <= 1; end
                SD_REF:   {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b001;
                SD_SELF:  begin {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b001; vif.cke <= 0; end
                SD_LMR:   {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b000;
                default:  {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b111;
            endcase
            if (q[i].force_x) vif.ras_n <= 1'bx;
            vif.drv_dq_oe <= (q[i].kind == SD_WRITE);
            vif.drv_dq <= 32'h1234_5678;
            @(negedge vif.clk);
            {vif.ras_n, vif.cas_n, vif.we_n} <= 3'b111; vif.cke <= 1;
        end
        idle();
    endtask
endclass
