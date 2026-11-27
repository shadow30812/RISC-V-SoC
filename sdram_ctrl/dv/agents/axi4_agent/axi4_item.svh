// axi4_item: one AXI4 burst, written from the AXI4 specification (ARM IHI 0022).
//
// The same object travels the whole way: a sequence fills the request fields, the master
// driver fills the response fields and fires `done`, and the monitor builds its own
// objects from the pins (it never sees the driver's). Requests are chosen procedurally
// from vip_rng (constraints are not used for distributions: docs/uvm_qualification.md).
typedef enum bit { AXI_READ, AXI_WRITE } axi_dir_e;
typedef enum bit [1:0] { AXI_FIXED = 2'd0, AXI_INCR = 2'd1, AXI_WRAP = 2'd2, AXI_RSVD = 2'd3 } axi_burst_e;
typedef enum bit [1:0] { AXI_OKAY = 2'd0, AXI_EXOKAY = 2'd1, AXI_SLVERR = 2'd2, AXI_DECERR = 2'd3 } axi_resp_e;

class axi4_item extends uvm_sequence_item;
    // request
    axi_dir_e    dir;
    bit [7:0]    id;
    bit [31:0]   addr;
    bit [7:0]    len;          // beats - 1
    bit [2:0]    size = 3'd2;
    axi_burst_e  burst = AXI_INCR;
    bit [31:0]   data[];       // write data (len + 1 words), or read data as returned
    bit [3:0]    strb[];       // write strobes
    // response
    axi_resp_e   resp[];       // per R beat; one entry (B) for writes
    // timestamps (axi4_if.cycle)
    longint unsigned t_req;    // AW or AR handshake
    longint unsigned t_w_first, t_w_last;
    longint unsigned t_first;  // first R beat (reads) / B (writes)
    longint unsigned t_last;   // last R beat (reads) / B (writes)
    int          w_seen;       // W beats observed so far (monitor objects)
    int unsigned outstanding;  // monitor: requests of this agent in flight when this one was accepted
    int unsigned req_wait;     // monitor: cycles AxVALID was high before AxREADY
    bit          complete;
    string       src = "";     // which sequence or stream made it (coverage, debug)
    uvm_event    done;         // fired by the master driver when the response is complete

    `uvm_object_utils(axi4_item)

    function new(string name = "axi4_item");
        super.new(name);
        done = new("done");
    endfunction

    function int beats();
        return int'(len) + 1;
    endfunction

    function bit [31:0] beat_addr(int i);
        return addr + 32'(i * 4);
    endfunction

    function axi_resp_e worst_resp();
        axi_resp_e w = AXI_OKAY;
        foreach (resp[i]) if (resp[i] > w) w = resp[i];
        return w;
    endfunction

    function string convert2string();
        return $sformatf("%s id %0d addr %08h len %0d size %0d burst %s resp %s t_req %0d t_last %0d",
                         dir == AXI_READ ? "RD" : "WR", id, addr, len, size, burst.name(), worst_resp().name(),
                         t_req, t_last);
    endfunction

    function void do_copy(uvm_object rhs);
        axi4_item r;
        super.do_copy(rhs);
        $cast(r, rhs);
        dir = r.dir; id = r.id; addr = r.addr; len = r.len; size = r.size; burst = r.burst;
        data = r.data; strb = r.strb; resp = r.resp; src = r.src;
        t_req = r.t_req; t_first = r.t_first; t_last = r.t_last;
    endfunction
endclass
