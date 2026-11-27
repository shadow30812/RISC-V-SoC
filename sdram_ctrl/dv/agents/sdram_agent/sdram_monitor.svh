// sdram_monitor: decodes the SDRAM pins at every rising edge of the device clock
// (Micron 256Mb SDR data sheet, Table 14 truth table) and publishes commands and data beats.
//
// It keeps its own copy of the mode register from the LOAD MODE REGISTER commands it sees
// (burst length M[2:0], CAS latency M[6:4], p. 47-50), so it knows when data is on DQ:
//   WRITE at edge n: data beats at edges n .. n + BL - 1 (data registered with the command)
//   READ  at edge n: data beats at edges n + CL .. n + CL + BL - 1 ("available by edge n + m")
// A later READ, WRITE, PRECHARGE or BURST TERMINATE cuts the expected beats short (the checker
// flags that as truncation). Pins that must be valid but are X or Z set x_seen on the item.
class sdram_monitor extends uvm_monitor;
    virtual sdram_if vif;
    uvm_analysis_port #(sdram_cmd) ap;
    int dq_width = 16;
    int bl = 0, cl = 0;                 // from the last LMR; 0 until one is seen
    // expected data beats, one entry per beat, in edge order
    typedef struct { longint unsigned at; bit [1:0] bank; bit [8:0] col; int beat; } beat_t;
    typedef beat_t beat_q_t[$];
    beat_q_t pend_wr, pend_rd;
    int unsigned n_cmds, n_beats;

    `uvm_component_utils(sdram_monitor)
    function new(string name, uvm_component parent);
        super.new(name, parent);
        ap = new("ap", this);
    endfunction

    function void build_phase(uvm_phase phase);
        if (!uvm_config_db #(virtual sdram_if)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "sdram vif")
        void'(uvm_config_db #(int)::get(this, "", "dq_width", dq_width));
    endfunction

    function bit has_x(logic [31:0] v, int w);
        for (int i = 0; i < w; i++) if (v[i] !== 1'b0 && v[i] !== 1'b1) return 1;
        return 0;
    endfunction

    // column of beat k of a burst starting at col, wrapping inside its block (p. 48, sequential type)
    function bit [8:0] beat_col(bit [8:0] col, int k);
        int unsigned blk = (bl == 0) ? 1 : bl;
        return (col & ~9'(blk - 1)) | 9'((col + k) & (blk - 1));
    endfunction

    function sdram_cmd mk(sd_kind_e k);
        sdram_cmd c = sdram_cmd::type_id::create("c");
        c.kind = k; c.cycle = vif.cycle; c.bank = vif.ba; c.a = vif.a; c.dqm = vif.dqm;
        return c;
    endfunction

    task run_phase(uvm_phase phase);
        forever begin
            @(posedge vif.clk);
            sample();
        end
    endtask

    // drop expected beats at or after an edge (a burst cut short by a later command)
    function void cut(ref beat_q_t q, input longint unsigned from, input int bank = -1);
        beat_q_t keep;
        foreach (q[i]) if (q[i].at < from || (bank >= 0 && q[i].bank != bank)) keep.push_back(q[i]);
        q = keep;
    endfunction

    function void expect_beats(ref beat_q_t q, input longint unsigned first, input bit [1:0] bank, input bit [8:0] col);
        for (int k = 0; k < bl; k++) begin
            beat_t e;
            e.at = first + k; e.bank = bank; e.col = beat_col(col, k); e.beat = k;
            q.push_back(e);
        end
    endfunction

    function void sample();
        sdram_cmd c;
        logic [2:0] rcw;
        bit decoded = 0;
        // 1. decode the command on this edge (it may cut bursts and add beats starting on this edge)
        if (vif.cs_n !== 1'b1) begin
            rcw = {vif.ras_n, vif.cas_n, vif.we_n};
            if (vif.cs_n !== 1'b0 || has_x({29'b0, rcw}, 3) || (vif.cke !== 1'b1 && vif.cke !== 1'b0)) begin
                c = mk(SD_ILLEGAL); c.x_seen = 1;
                decoded = 1;
            end else if (rcw != 3'b111) begin
                decoded = 1;
                case (rcw)
                    3'b011: begin c = mk(SD_ACT); c.row = vif.a; end
                    3'b101: begin c = mk(SD_READ); c.col = vif.a[8:0]; c.ap = vif.a[10]; end
                    3'b100: begin c = mk(SD_WRITE); c.col = vif.a[8:0]; c.ap = vif.a[10]; end
                    3'b110: c = mk(SD_BST);
                    3'b010: c = mk(vif.a[10] ? SD_PREA : SD_PRE);
                    3'b001: c = mk(vif.cke ? SD_REF : SD_SELF);
                    default: c = mk(SD_LMR);
                endcase
                if (c.kind inside {SD_ACT, SD_READ, SD_WRITE, SD_PRE, SD_LMR} &&
                    (has_x({19'b0, vif.a}, 13) || has_x({30'b0, vif.ba}, 2)))
                    c.x_seen = 1;
                // bursts cut short (p. 52-62): READ / WRITE / BURST TERMINATE end a write burst at this edge
                // and a read burst CL edges later; WRITE ends a read's beats from this edge (bus turnaround);
                // PRECHARGE does the same to bursts of its bank(s)
                case (c.kind)
                    SD_READ:  begin cut(pend_wr, vif.cycle); cut(pend_rd, vif.cycle + cl); end
                    SD_WRITE: begin cut(pend_wr, vif.cycle); cut(pend_rd, vif.cycle); end
                    SD_BST:   begin cut(pend_wr, vif.cycle); cut(pend_rd, vif.cycle + cl); end
                    SD_PRE:   begin cut(pend_wr, vif.cycle, c.bank); cut(pend_rd, vif.cycle + cl, c.bank); end
                    SD_PREA:  begin cut(pend_wr, vif.cycle); cut(pend_rd, vif.cycle + cl); end
                    SD_LMR: begin
                        case (vif.a[2:0]) 3'd0: bl = 1; 3'd1: bl = 2; 3'd2: bl = 4; 3'd3: bl = 8; default: bl = 512; endcase
                        cl = vif.a[6:4];
                    end
                    default: ;
                endcase
                if (c.kind == SD_WRITE) expect_beats(pend_wr, vif.cycle, c.bank, c.col);
                if (c.kind == SD_READ) expect_beats(pend_rd, vif.cycle + cl, c.bank, c.col);
            end
        end
        if (decoded) begin
            ap.write(c);
            n_cmds++;
        end
        // 2. data beats due on this edge
        if (pend_wr.size() > 0 && pend_wr[0].at == vif.cycle) begin
            sdram_cmd d = mk(SD_WDATA);
            d.bank = pend_wr[0].bank; d.col = pend_wr[0].col; d.beat = pend_wr[0].beat; d.data = vif.dq;
            for (int b = 0; b < dq_width / 8; b++)
                if (!vif.dqm[b] && has_x(32'(vif.dq >> (8 * b)), 8)) begin d.x_seen = 1; d.x_lanes[b] = 1; end
            void'(pend_wr.pop_front());
            ap.write(d);
            n_beats++;
        end
        if (pend_rd.size() > 0 && pend_rd[0].at == vif.cycle) begin
            sdram_cmd d = mk(SD_RDATA);
            d.bank = pend_rd[0].bank; d.col = pend_rd[0].col; d.beat = pend_rd[0].beat; d.data = vif.dq;
            for (int b = 0; b < dq_width / 8; b++)
                if (has_x(32'(vif.dq >> (8 * b)), 8)) d.x_lanes[b] = 1;
            d.x_seen = d.x_lanes != 0;
            void'(pend_rd.pop_front());
            ap.write(d);
            n_beats++;
        end
    endfunction
endclass
