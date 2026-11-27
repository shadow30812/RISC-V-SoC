// mbist_ctrl.sv -- memory built-in self-test controller (Project 9, docs/spec.md 6.2)
//
// Runs a March algorithm (march_pkg.sv: MATS+, March C- or March B, chosen by `alg`) on one synchronous
// single-port RAM of WORDS x DW bits, for each selected data background (bg_sel bit 0: solid, every bit 0;
// bit 1: checkerboard, alternating bits, inverted on odd addresses). One operation per clock; a read's data
// arrives one clock later (the SRAM's latency) and is compared then. The first mismatch is kept: its address,
// element, background and the clock count. `done` rises when the last compare has been made.
//
// Test time: (operations of the algorithm) x WORDS x (backgrounds) + 1 clocks, e.g. 10 x WORDS + 1 for
// March C- on one background.
module mbist_ctrl import march_pkg::*; #(
  parameter int WORDS = 256,
  parameter int DW    = 32,
  parameter int AW    = (WORDS > 1) ? $clog2(WORDS) : 1
) (
  input  logic          clk,
  input  logic          rst_n,
  input  logic          start,
  input  logic [1:0]    alg,         // 0 MATS+, 1 March C-, 2 March B
  input  logic [1:0]    bg_sel,      // bit 0 solid, bit 1 checkerboard (both 0: solid)
  // RAM port
  output logic          mem_en,
  output logic          mem_we,
  output logic [AW-1:0] mem_addr,
  output logic [DW-1:0] mem_wdata,
  input  logic [DW-1:0] mem_rdata,
  // result
  output logic          busy,
  output logic          done,
  output logic          fail,
  output logic [AW-1:0] fail_addr,
  output logic [2:0]    fail_elem,
  output logic          fail_bg,
  output logic [31:0]   cycles
);
  localparam logic [DW-1:0] CHK = {(DW + 1) / 2{2'b01}};   // ...0101

  alg_t                 tbl;
  logic                 run, chk_bg;
  logic [2:0]           el, opi;
  logic [AW-1:0]        addr;
  logic                 cmp_v;
  logic [DW-1:0]        cmp_exp;
  logic [AW-1:0]        cmp_addr;
  logic [2:0]           cmp_el;
  logic                 cmp_bg;

  elem_t cur;
  op_t   op;
  assign cur = tbl.el[el];
  assign op  = cur.ops[opi];

  function automatic logic [DW-1:0] bgw(input logic chk, input logic [AW-1:0] a);
    return chk ? (CHK ^ {DW{a[0]}}) : '0;
  endfunction

  wire last_op   = (opi == cur.nops - 3'd1);
  wire last_addr = cur.down ? (addr == '0) : (addr == AW'(WORDS - 1));
  wire last_el   = (el == tbl.nel - 3'd1);

  assign mem_en    = run;
  assign mem_we    = run && op[1];
  assign mem_addr  = addr;
  assign mem_wdata = bgw(chk_bg, addr) ^ {DW{op[0]}};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tbl <= '0; run <= 1'b0; chk_bg <= 1'b0; el <= '0; opi <= '0; addr <= '0;
      cmp_v <= 1'b0; cmp_exp <= '0; cmp_addr <= '0; cmp_el <= '0; cmp_bg <= 1'b0;
      busy <= 1'b0; done <= 1'b0; fail <= 1'b0; fail_addr <= '0; fail_elem <= '0; fail_bg <= 1'b0;
      cycles <= '0;
    end else begin
      // compare the read issued last cycle
      cmp_v <= run && !op[1];
      cmp_exp <= bgw(chk_bg, addr) ^ {DW{op[0]}};
      cmp_addr <= addr; cmp_el <= el; cmp_bg <= chk_bg;
      if (cmp_v && mem_rdata != cmp_exp && !fail) begin
        fail <= 1'b1; fail_addr <= cmp_addr; fail_elem <= cmp_el; fail_bg <= cmp_bg;
      end
      if (busy) cycles <= cycles + 32'd1;
      if (start && !busy) begin
        tbl <= algorithm(int'(alg));
        run <= 1'b1; busy <= 1'b1; done <= 1'b0; fail <= 1'b0; cycles <= '0;
        chk_bg <= !bg_sel[0] && bg_sel[1];          // checkerboard only: start with it
        el <= '0; opi <= '0;
        addr <= algorithm(int'(alg)).el[0].down ? AW'(WORDS - 1) : '0;
      end else if (run) begin
        if (!last_op) opi <= opi + 3'd1;
        else begin
          opi <= '0;
          if (!last_addr) addr <= cur.down ? addr - AW'(1) : addr + AW'(1);
          else if (!last_el) begin
            el <= el + 3'd1;
            addr <= tbl.el[el + 3'd1].down ? AW'(WORDS - 1) : '0;
          end else if (!chk_bg && bg_sel[1] && bg_sel[0]) begin   // solid done, now checkerboard
            chk_bg <= 1'b1; el <= '0;
            addr <= tbl.el[0].down ? AW'(WORDS - 1) : '0;
          end else run <= 1'b0;
        end
      end else if (busy && !cmp_v) begin
        busy <= 1'b0; done <= 1'b1;
      end
    end
  end
endmodule
