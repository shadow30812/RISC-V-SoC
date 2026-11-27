// AXI4 sequences shared by every environment. All choices come from vip_rng.
//
//   axi4_base_seq      helpers: make a burst, send it, optionally wait for its response
//   axi4_rand_seq      random reads and writes over a window, mixed lengths and strobes
//   axi4_stream_seq    a sequential DMA-like stream (fixed burst length, consecutive addresses)
//   axi4_word_seq      single-beat CPU-like accesses, uniform or local
//   axi4_err_seq       bursts the contract answers with SLVERR (base / span = the whole slave)
class axi4_base_seq extends uvm_sequence #(axi4_item);
    vip_rng rng;
    longint unsigned seed = 1;
    bit [31:0] base = 0;
    bit [31:0] span = 32'h1000;          // bytes
    int unsigned n = 100;
    bit wait_each = 0;
    int unsigned id_bits = 4;
    string name_tag = "seq";

    `uvm_object_utils(axi4_base_seq)
    function new(string name = "axi4_base_seq");
        super.new(name);
    endfunction

    function void init_rng();
        if (rng == null) rng = new(vip_rng::seed_for(seed, get_full_name()));
    endfunction

    // A burst that stays inside [base, base + span) and inside one 4 KB page (an AXI rule).
    function axi4_item make(axi_dir_e dir, int unsigned beats, bit [31:0] addr);
        axi4_item t = axi4_item::type_id::create("t");
        t.dir = dir;
        t.id = rng.range(0, (1 << id_bits) - 1);
        t.addr = addr;
        t.len = beats - 1;
        t.src = name_tag;
        if (dir == AXI_WRITE) begin
            t.data = new[beats];
            t.strb = new[beats];
            foreach (t.data[i]) begin
                t.data[i] = rng.next32();
                case (rng.pick('{16, 2, 1}))
                    0: t.strb[i] = 4'hF;
                    1: t.strb[i] = rng.range(1, 14);
                    default: t.strb[i] = 4'h0;
                endcase
            end
        end
        return t;
    endfunction

    // Clip a burst so it neither leaves the window nor crosses a 4 KB boundary.
    function int unsigned clip(bit [31:0] addr, int unsigned beats);
        int unsigned to_page = (4096 - (addr & 12'hFFF)) / 4;
        int unsigned to_end = (base + span - addr) / 4;
        if (beats > to_page) beats = to_page;
        if (beats > to_end) beats = to_end;
        return beats == 0 ? 1 : beats;
    endfunction

    function int unsigned rand_len();
        case (rng.pick('{3, 4, 4, 3, 1}))
            0: return 1;
            1: return rng.range(2, 15);
            2: return 16;
            3: return rng.range(17, 255);
            default: return 256;
        endcase
    endfunction

    task send(axi4_item t);
        start_item(t);
        finish_item(t);
        if (wait_each) t.done.wait_trigger();
    endtask
endclass

class axi4_rand_seq extends axi4_base_seq;
    int unsigned write_pct = 50;
    `uvm_object_utils(axi4_rand_seq)
    function new(string name = "axi4_rand_seq");
        super.new(name);
    endfunction
    task body();
        init_rng();
        repeat (n) begin
            axi_dir_e d = rng.chance(write_pct, 100) ? AXI_WRITE : AXI_READ;
            bit [31:0] a = base + 4 * rng.range(0, span / 4 - 1);
            send(make(d, clip(a, rand_len()), a));
        end
    endtask
endclass

class axi4_stream_seq extends axi4_base_seq;
    axi_dir_e dir = AXI_READ;
    int unsigned beats = 16;
    `uvm_object_utils(axi4_stream_seq)
    function new(string name = "axi4_stream_seq");
        super.new(name);
    endfunction
    task body();
        bit [31:0] a = base;
        init_rng();
        repeat (n) begin
            int unsigned b = clip(a, beats);
            send(make(dir, b, a));
            a += 4 * b;
            if (a >= base + span) a = base;
        end
    endtask
endclass

class axi4_word_seq extends axi4_base_seq;
    int unsigned write_pct = 30;
    int unsigned local_pct = 0;
    `uvm_object_utils(axi4_word_seq)
    function new(string name = "axi4_word_seq");
        super.new(name);
    endfunction
    task body();
        bit [31:0] hot = base;
        init_rng();
        wait_each = 1;                   // a CPU waits for each access
        repeat (n) begin
            bit [31:0] a;
            if (rng.chance(local_pct, 100)) a = hot + 4 * rng.range(0, 255);
            else begin
                a = base + 4 * rng.range(0, span / 4 - 1);
                hot = a & ~32'h3FF;
            end
            if (a >= base + span) a = base;
            send(make(rng.chance(write_pct, 100) ? AXI_WRITE : AXI_READ, 1, a));
        end
    endtask
endclass

// Illegal bursts the contract answers with SLVERR (interface.md 2): FIXED, WRAP (with the
// lengths and alignment AXI allows for WRAP, so the protocol checker stays quiet), narrow
// size, and bursts that start or end outside the RAM.
class axi4_err_seq extends axi4_base_seq;
    `uvm_object_utils(axi4_err_seq)
    function new(string name = "axi4_err_seq");
        super.new(name);
    endfunction
    task body();
        init_rng();
        repeat (n) begin
            axi_dir_e d = rng.chance(1, 2) ? AXI_WRITE : AXI_READ;
            axi4_item t;
            case (rng.range(0, 4))
                0: begin t = make(d, rng.range(1, 8), base + 4 * rng.range(0, 255)); t.burst = AXI_FIXED; end
                1: begin
                    int unsigned bl = 2 << rng.range(0, 3);     // 2, 4, 8, 16
                    t = make(d, bl, (base + 4 * rng.range(0, 255)) & ~(32'(4 * bl) - 1));
                    t.burst = AXI_WRAP;
                end
                2: begin t = make(d, rng.range(1, 4), base + 4 * rng.range(0, 255)); t.size = 3'd1; end
                3: t = make(d, rng.range(1, 16), base - 4096 + 4 * rng.range(0, 1000));        // below the RAM
                // wholly past the end, inside one 4 KB page (a burst that straddles the end is the RAM
                // port's per-beat SLVERR case, outside sdram_ctrl's contract; one that crosses 4 KB is illegal)
                default: t = make(d, rng.range(1, 16), base + span + 4 * rng.range(0, 100));
            endcase
            t.src = "err";
            send(t);
        end
    endtask
endclass
