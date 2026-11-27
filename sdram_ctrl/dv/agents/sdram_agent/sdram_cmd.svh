// sdram_cmd: one decoded command or data beat seen on the pins (data sheet Table 14).
typedef enum { SD_NOP, SD_DESEL, SD_ACT, SD_READ, SD_WRITE, SD_BST, SD_PRE, SD_PREA, SD_REF, SD_SELF, SD_LMR,
               SD_RDATA, SD_WDATA, SD_ILLEGAL } sd_kind_e;

class sdram_cmd extends uvm_sequence_item;
    sd_kind_e    kind;
    longint unsigned cycle;      // device clock edge
    bit [1:0]    bank;
    bit [12:0]   row;            // ACT
    bit [8:0]    col;            // READ / WRITE
    bit          ap;             // READ / WRITE with auto-precharge (A10)
    bit [12:0]   a;              // raw address pins (LMR op-code)
    bit [3:0]    dqm;
    bit [31:0]   data;           // data beats
    int          beat;           // data beats: index within the burst
    bit          x_seen;         // X or Z on pins that had to be valid
    bit [3:0]    x_lanes;        // data beats: byte lanes with X or Z
    `uvm_object_utils(sdram_cmd)
    function new(string name = "sdram_cmd");
        super.new(name);
    endfunction
    function string convert2string();
        return $sformatf("@%0d %s ba %0d row %0d col %0d ap %0b a %h dqm %h data %h", cycle, kind.name(), bank, row, col,
                         ap, a, dqm, data);
    endfunction
endclass
