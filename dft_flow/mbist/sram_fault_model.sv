// sram_fault_model.sv -- a synchronous single-port RAM with one injectable fault (Project 9, spec 6.2).
// Behavioural, for simulation only. A "cell" is one bit: (address, bit). The bench sets the fault fields
// (ftype, a_addr / a_bit = aggressor or first address, v_addr / v_bit = victim or second address, fval) and
// pulses `clear` before each run. Read data appear one clock after the read, like the macros asic_flow cut out.
//
// ftype  fault                                   meaning
//   0    none
//   1    SAF       stuck-at                      cell (v) always holds fval
//   2    TF        transition                    cell (v) cannot make the transition to fval (fval=1: up)
//   3    AF-none   address reaches no cell       writes to a_addr are lost; a read of it returns 0
//   4    AF-alias  two addresses, one cell       a_addr reaches v_addr's word instead of its own
//   5    AF-multi  one address, two cells        a write to a_addr also writes v_addr's word; a read of a_addr
//                                                returns the AND of the two words (wired-AND)
//   6    CFin      inversion coupling            a transition of aggressor (a) in direction fval inverts victim (v)
//   7    CFid      idempotent coupling           a transition of (a) in direction fval[0] forces (v) to fval[1]
//   8    CFst      state coupling                while (a) holds fval[0], (v) is forced to fval[1]
//   9    SOF       stuck-open cell               a read of cell (v) returns the bit the previous read returned
module sram_fault_model #(
  parameter int WORDS = 64,
  parameter int DW    = 8,
  parameter int AW    = (WORDS > 1) ? $clog2(WORDS) : 1
) (
  input  logic          clk,
  input  logic          en,
  input  logic          we,
  input  logic [AW-1:0] addr,
  input  logic [DW-1:0] wdata,
  output logic [DW-1:0] rdata
);
  logic [DW-1:0] mem [WORDS];
  int ftype = 0;
  int a_addr = 0, a_bit = 0, v_addr = 0, v_bit = 0;
  logic [1:0] fval = 0;
  logic [DW-1:0] last_rd = '0;

  task automatic clear();                    // the start state of a run: zeros (the March tests write first)
    for (int i = 0; i < WORDS; i++) mem[i] = '0;
    last_rd = '0;
  endtask

  // apply the coupling / state faults after a word was written
  task automatic write_word(input int a, input logic [DW-1:0] d);
    logic [DW-1:0] old;
    old = mem[a];
    if (ftype == 2 && a == v_addr && old[v_bit] != fval[0] && d[v_bit] == fval[0])
      d[v_bit] = old[v_bit];                 // TF: the transition to fval does not happen
    if (ftype == 1 && a == v_addr) d[v_bit] = fval[0];
    mem[a] = d;
    if (a == a_addr && old[a_bit] != d[a_bit]) begin
      if (ftype == 6 && d[a_bit] == fval[0]) mem[v_addr][v_bit] = !mem[v_addr][v_bit];
      if (ftype == 7 && d[a_bit] == fval[0]) mem[v_addr][v_bit] = fval[1];
    end
    if (ftype == 8 && mem[a_addr][a_bit] == fval[0]) mem[v_addr][v_bit] = fval[1];
    if (ftype == 1) mem[v_addr][v_bit] = fval[0];
  endtask

  always @(posedge clk) begin
    if (en && we) begin
      case (ftype)
        3: if (int'(addr) != a_addr) write_word(int'(addr), wdata);
        4: write_word(int'(addr) == a_addr ? v_addr : int'(addr), wdata);
        5: begin
             write_word(int'(addr), wdata);
             if (int'(addr) == a_addr) write_word(v_addr, wdata);
           end
        default: write_word(int'(addr), wdata);
      endcase
    end else if (en) begin
      logic [DW-1:0] r;
      case (ftype)
        3: r = (int'(addr) == a_addr) ? '0 : mem[addr];
        4: r = mem[int'(addr) == a_addr ? v_addr : int'(addr)];
        5: r = (int'(addr) == a_addr) ? (mem[addr] & mem[v_addr]) : mem[addr];
        default: r = mem[addr];
      endcase
      if (ftype == 9 && int'(addr) == v_addr) r[v_bit] = last_rd[v_bit];
      rdata <= r;
      last_rd = r;
    end
  end
endmodule
