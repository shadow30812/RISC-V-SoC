// march_pkg.sv -- March test algorithms as tables (Project 9, docs/spec.md 6.2)
//
// A March test is a list of elements. Each element visits every address in one order (up, or down) and at
// each address performs a short list of operations: read and expect a value (r0 / r1), or write a value
// (w0 / w1). "0" and "1" are relative to the data background: 0 is the background word, 1 its inverse. The
// controller (mbist_ctrl.sv) runs any table, so the three algorithms below are the same hardware.
//
//   MATS+     {any(w0); up(r0,w1); down(r1,w0)}                                         5n
//   March C-  {any(w0); up(r0,w1); up(r1,w0); down(r0,w1); down(r1,w0); any(r0)}       10n
//   March B   {any(w0); up(r0,w1,r1,w0,r0,w1); up(r1,w0,w1); down(r1,w0,w1,w0);
//              down(r0,w1,w0)}                                                          17n
// ("any" order is run as up.)
package march_pkg;
  localparam int MAX_EL  = 6;     // elements per algorithm
  localparam int MAX_OPS = 6;     // operations per element

  // one operation: {is_write, value}
  typedef logic [1:0] op_t;
  localparam op_t R0 = 2'b00, R1 = 2'b01, W0 = 2'b10, W1 = 2'b11;

  typedef struct packed {
    logic            down;        // address order
    logic [2:0]      nops;        // 1..MAX_OPS
    op_t [MAX_OPS-1:0] ops;       // ops[0] first
  } elem_t;

  typedef struct packed {
    logic [2:0]      nel;         // 1..MAX_EL
    elem_t [MAX_EL-1:0] el;       // el[0] first
  } alg_t;

  function automatic elem_t e(input logic down, input int n, input op_t o0, input op_t o1 = R0, input op_t o2 = R0,
                              input op_t o3 = R0, input op_t o4 = R0, input op_t o5 = R0);
    e.down = down;
    e.nops = 3'(n);
    e.ops  = {o5, o4, o3, o2, o1, o0};
  endfunction

  localparam int ALG_MATS_PLUS = 0, ALG_MARCH_CM = 1, ALG_MARCH_B = 2;

  function automatic alg_t algorithm(input int which);
    alg_t a;
    a = '0;
    case (which)
      ALG_MATS_PLUS: begin
        a.nel   = 3;
        a.el[0] = e(0, 1, W0);
        a.el[1] = e(0, 2, R0, W1);
        a.el[2] = e(1, 2, R1, W0);
      end
      ALG_MARCH_CM: begin
        a.nel   = 6;
        a.el[0] = e(0, 1, W0);
        a.el[1] = e(0, 2, R0, W1);
        a.el[2] = e(0, 2, R1, W0);
        a.el[3] = e(1, 2, R0, W1);
        a.el[4] = e(1, 2, R1, W0);
        a.el[5] = e(0, 1, R0);
      end
      default: begin   // March B
        a.nel   = 5;
        a.el[0] = e(0, 1, W0);
        a.el[1] = e(0, 6, R0, W1, R1, W0, R0, W1);
        a.el[2] = e(0, 3, R1, W0, W1);
        a.el[3] = e(1, 4, R1, W0, W1, W0);
        a.el[4] = e(1, 3, R0, W1, W0);
      end
    endcase
    return a;
  endfunction
endpackage
