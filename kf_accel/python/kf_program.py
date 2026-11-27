"""The Kalman filter step as a list of matrix-engine operations.

One list of operations is the single description of the filter that every
model runs: the float64 interpreter (kf_float.py), the bit-exact fixed-point
interpreter (kf_fixed.py) and, from Phase 2 on, the microassembler that
emits the same list as microcode for the RTL. So the schedule cannot drift
between the models (docs/design.md section 4.2, "Control").

Operations (all operands are named matrices; vectors are n x 1, scalars 1 x 1):

    ("gemm", dst, a, ta, b, tb, add, neg, sym)
        dst = add + (-1)^neg * op(a) @ op(b), op = transpose if ta / tb.
        add may be None. sym = True means dst is symmetric in exact
        arithmetic: with the "upper" symmetry option only its upper triangle
        is computed and the lower one mirrors it.
    ("recip", dst, src)   dst = 1 / src (scalar); src <= 0 is a divergence.
    ("symm", dst)         dst = (dst + dst^T) / 2 (only with symmetry "symmetrize").
    ("input", name)       the next stream word(s) are written into name (u, then z_i).
    ("output", name)      name is emitted on the output stream (x).

Every gemm computes a whole dot product per output element in one wide
accumulator, so a gemm rounds once, at writeback.
"""

FORMS = ("standard", "joseph")
SYMMETRY = ("none", "symmetrize", "upper")


def step_program(n, m, p, form="standard", symmetry="upper"):
    """one filter step: predict, then m sequential scalar updates"""
    assert form in FORMS and symmetry in SYMMETRY
    sym = symmetry == "upper"
    prog = [("input", "u"),
            # predict
            ("gemm", "tx", "A", False, "x", False, None, False, False),
            ("gemm", "x", "B", False, "u", False, "tx", False, False),
            ("gemm", "AP", "A", False, "P", False, None, False, False),
            ("gemm", "P", "AP", False, "A", True, "Q", False, sym)]
    if symmetry == "symmetrize":
        prog.append(("symm", "P"))
    for i in range(m):
        h, r, z = f"h{i}", f"r{i}", f"z{i}"
        prog += [("input", z),
                 ("gemm", "ph", "P", False, h, True, None, False, False),   # P h^T
                 ("gemm", "s", h, False, "ph", False, r, False, False),    # h P h^T + r
                 ("recip", "rinv", "s"),
                 ("gemm", "k", "ph", False, "rinv", False, None, False, False),
                 ("gemm", "inn", h, False, "x", False, z, True, False),    # z - h x
                 ("gemm", "x", "k", False, "inn", False, "x", False, False)]
        if form == "standard":
            # P - k (h P) = P - k (P h^T)^T, since P is symmetric
            prog.append(("gemm", "P", "k", False, "ph", True, "P", True, sym))
        else:
            prog += [("gemm", "L", "k", False, h, False, "I", True, False),  # I - k h
                     ("gemm", "T", "L", False, "P", False, None, False, False),
                     ("gemm", "kr", "k", False, r, False, None, False, False),
                     ("gemm", "P", "T", False, "L", True, None, False, sym),
                     ("gemm", "P", "kr", False, "k", True, "P", False, sym)]
        if symmetry == "symmetrize":
            prog.append(("symm", "P"))
    prog.append(("output", "x"))
    return prog


def shapes(n, m, p):
    """the dimension of every named matrix the program uses"""
    sh = {"A": (n, n), "B": (n, p), "Q": (n, n), "I": (n, n), "x": (n, 1), "u": (p, 1),
          "P": (n, n), "tx": (n, 1), "AP": (n, n), "ph": (n, 1), "s": (1, 1), "rinv": (1, 1),
          "k": (n, 1), "inn": (1, 1), "L": (n, n), "T": (n, n), "kr": (n, 1)}
    for i in range(m):
        sh[f"h{i}"], sh[f"r{i}"], sh[f"z{i}"] = (1, n), (1, 1), (1, 1)
    return sh


def op_dims(op, sh):
    """(rows, cols, inner) of a gemm"""
    _, dst, a, ta, b, tb = op[:6]
    ra, ca = sh[a][::-1] if ta else sh[a]
    rb, cb = sh[b][::-1] if tb else sh[b]
    assert ca == rb, op
    return ra, cb, ca


def cost_rtl(prog, n, m, p, lanes, w=18, g=2, sh=None):
    """cycles per step of rtl/kf_core.sv with streams that never stall (CYCLES_LAST_STEP).

    Per operation: 1 fetch cycle, then
      GEMM   one issue cycle per (row block, column, k), 7 drain cycles (scratchpad read,
             A/B, M, P, two combine stages, staging), one writeback-pass cycle per
             staged (row block, column), and one cycle for the pass's second stage
      RECIP  read, start, W + G + 2 divider cycles, pass setup, one pass cycle, the second stage
      IN     one cycle per element; OUT four per element (read, load, convert, send)
      HALT   the fetch only (CYCLES_LAST_STEP stops when HALT is decoded)
    Phase 4 measured these against the block test (docs/findings.md N14). sh: the matrix shapes
    when the program is not a filter step (gen_core_random.py); n, m, p are then unused.
    """
    sh = sh or shapes(n, m, p)
    cyc = 0
    for o in prog:
        cyc += 1
        if o[0] == "gemm":
            r, c, k = op_dims(o, sh)
            pairs = sum(c - (i0 if o[8] else 0) for i0 in range(0, r, lanes))
            cyc += pairs * k + 7 + pairs + 1
        elif o[0] == "recip":
            cyc += 2 + (w + g + 2) + 2 + 1
        elif o[0] == "input":
            cyc += sh[o[1]][0] * sh[o[1]][1]
        elif o[0] == "output":
            cyc += 4 * sh[o[1]][0] * sh[o[1]][1]
    return cyc + 1          # HALT: its fetch


def cost(prog, n, m, p, lanes=1, fill=4, recip_cycles=None, w=18, bfp=False):
    """MACs, reciprocals and an estimated cycle count per step (docs/design.md section 3.4).

    A gemm producing an r x c result with inner dimension k takes
    ceil(r / lanes) * c * k cycles (lane j computes output row j, the other
    operand is broadcast) plus `fill` pipeline cycles. With the upper-triangle
    option a symmetric result computes only the elements i <= j. Block floating
    point adds a second writeback pass over the result (one element per lane
    per cycle). The reciprocal is a restoring divider: W + G + 2 = W + 4 cycles
    from start to done (rtl/kf_arith.sv kf_recip, docs/findings.md N9).
    """
    sh = shapes(n, m, p)
    sym_upper = any(o[0] == "gemm" and o[8] for o in prog)
    macs = cycles = recips = 0
    for o in prog:
        if o[0] == "gemm":
            r, c, k = op_dims(o, sh)
            if o[8]:
                # upper triangle: row i has c - i outputs
                macs += k * sum(c - i for i in range(r))
                rows = [c - i for i in range(r)]
                cycles += sum(max(rows[j:j + lanes]) for j in range(0, r, lanes)) * k + fill
            else:
                macs += r * c * k
                cycles += -(-r // lanes) * c * k + fill
            if bfp:
                cycles += -(-(r * c) // lanes)
        elif o[0] == "recip":
            recips += 1
            cycles += recip_cycles if recip_cycles is not None else w + 4
        elif o[0] == "symm":
            cycles += -(-(n * n) // lanes) + fill
    return {"macs": macs, "recips": recips, "cycles": cycles, "lanes": lanes, "upper": sym_upper}
