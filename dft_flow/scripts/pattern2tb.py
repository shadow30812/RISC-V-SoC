#!/usr/bin/env python3
"""ATPG patterns -> a scan test bench for the stitched netlist on the Sky130 cell models (Project 9, spec 7).

The bench does what a tester does, cycle by cycle, on the post-route netlist (final.v of a pnr_scan_<N> run):
  flush   first, the shift test (spec 7): scan_enable = 1 for 2 Lmax + 4 clocks with a 0011... sequence on each
          scan-in (offset per chain); each scan-out must show its scan-in delayed by exactly that chain's length,
          inverted if the chain's wiring inverts (SCAN_FLUSH line);
  shift   scan_enable = 1 for Lmax clocks: each chain loads the next pattern's flip-flop values while it unloads
          the previous pattern's captured values, which are compared with the expected ones;
  capture scan_enable = 0, the primary inputs get the pattern's values, the primary outputs are compared, and
          one clock captures the logic's response into the flip-flops.
All clock ports get the same test clock (spec 3); reset ports are held inactive and test_mode = 1. The test clock
idles high and each cycle pulses it falling, then rising, 5 ns apart, with inputs changed and outputs sampled 5 ns
away from both edges. Falling first: a falling-edge flip-flop (dbg's `tdo` register) then captures from the same state
as the rising-edge ones, as the capture model assumes. That holds while no rising-edge flip-flop reads a falling-edge
one: checked here (the bench refuses a design where a cell reads a falling-edge flip-flop's Q; on dbg it drives
only the tdo pin). With the clock idling low, scan-in changed
at the falling edge and the falling-edge chain shifted with no delay (findings T11). The expected
values come from cellsim.py (the liberty-function model, which matches Atalanta's responses bit for bit). Inverters
on chain wires are accounted for. Optional: --fault inst/pin/sa adds a force on that cell pin (fault injection).

    python3 pattern2tb.py <final.v> <top> <chains.json> <patterns.test> <bench.map.json> <synth netlist.v> <outdir>
           [--count K] [--fault inst/pin/sa] [--resets name=level,...]
Writes <outdir>/tb_scan.sv and its memory files; prints the iverilog command.
"""
import argparse
import json
import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import cellsim  # noqa: E402
from netlist import Netlist, port_ref, tb_name, sky130_cells  # noqa: E402

CELLS = sky130_cells()


def bits_of(v, P):
    return [(v >> k) & 1 for k in range(P)]


def main():
    ap = argparse.ArgumentParser()
    for n in ("final", "top", "chains", "test", "map", "synth", "outdir"):
        ap.add_argument(n)
    ap.add_argument("--count", type=int, default=0)
    ap.add_argument("--fault", default="")
    ap.add_argument("--faults-file", default="", help="one inst/pin/sa per line; the bench picks one with +fault=<k>")
    ap.add_argument("--resets", default="", help="reset ports and their inactive level, e.g. wrst_n=1,rrst_n=1")
    ap.add_argument("--clocks", default="", help="clock ports (comma separated)")
    a = ap.parse_args()
    out = pathlib.Path(a.outdir)
    out.mkdir(parents=True, exist_ok=True)

    # expected values from the capture model of the synthesized netlist (instance names survive scan and P&R)
    circ = cellsim.Circuit(a.synth, a.top)
    pi_v, iq_v, rows, _, _, P = cellsim.read_patterns(a.test, a.map, circ)
    if a.count:
        P = min(P, a.count)
    M = (1 << P) - 1
    pi_v = {k: v & M for k, v in pi_v.items()}
    iq_v = {k: v & M for k, v in iq_v.items()}
    circ.load(pi_v, iq_v, M)

    ch = json.load(open(a.chains))
    chains = ch["chains"]
    L = max(len(c["cells"]) for c in chains)
    nl = Netlist(a.final, a.top)
    # falling-first clocking is right only if no cell reads a falling-edge flip-flop's Q (see the docstring)
    loads = {}
    for inst, (ct, pins) in nl.cells.items():
        for pn, net in pins.items():
            if pn not in ("X", "Y", "Q", "Q_N") and net:
                loads.setdefault(net, []).append(inst)
    for inst, (ct, pins) in nl.cells.items():
        if "CLK_N" in pins:
            readers = [r for r in loads.get(pins.get("Q"), []) + loads.get(pins.get("Q_N"), []) if r != inst]
            if readers:
                sys.exit(f"falling-edge flip-flop {inst} is read by {readers[:5]}: the falling-first test clock does "
                         "not match the capture model for this design")
    clocks = [c for c in a.clocks.split(",") if c]
    resets = dict(kv.split("=") for kv in a.resets.split(",") if kv)
    scan_ports = {c["scan_in"] for c in chains} | set(ch["scan_enable"]) | {"test_mode"}
    pis = [p for p in nl.port_bits("input") if p not in scan_ports and p not in clocks and p not in resets]
    pos = [p for p in nl.port_bits("output") if not p.startswith("scan_out")]
    # an output that is only a buffered copy of a clock port (kf: the memories' sramN__clk) shows the test clock's
    # idle level, not a logic response, so it is not compared (findings T15); the count is reported
    drv = {}
    for inst, (ct, pins) in nl.cells.items():
        for pn in ("X", "Y"):
            if isinstance(pins.get(pn), str):
                drv[pins[pn].strip()] = (ct, pins.get("A"))
    for lhs, rhs in nl.assigns:
        drv[lhs] = ("assign", rhs)

    def from_clock(n, depth=0):
        n = n.strip()
        if n in clocks:
            return True
        ct, src = drv.get(n, (None, None))
        if depth > 50 or src is None or not isinstance(src, str):
            return False
        if ct == "assign" or re.match(r"sky130_fd_sc_hd__(clk)?buf", ct):
            return from_clock(src, depth + 1)
        return False
    clock_outs = [p for p in pos if from_clock(p)]
    pos = [p for p in pos if p not in clock_outs]

    # per pattern: load stream and expected unload stream per chain, PI vector, expected PO vector
    def load_stream(c, p):
        n = len(c["cells"]); s = []
        for t in range(L):
            k = L - 1 - t                                     # the cell this bit ends in
            if k < n:
                cell = c["cells"][k]
                s.append(((iq_v[cell["inst"]] >> p) & 1) ^ cell["inv"])
            else:
                s.append(0)                                   # padding of a shorter chain
        return s

    def unload_stream(c, p):
        n = len(c["cells"]); s, m = [], []
        for t in range(L):
            k = n - 1 - t
            if k >= 0:
                cell = c["cells"][k]
                s.append(((circ.good_next[cell["inst"]] >> p) & 1) ^ c["out_inv"] ^ cell["inv"]); m.append(1)
            else:
                s.append(0); m.append(0)
        return s, m

    W = len(chains)
    with open(out / "load.mem", "w") as f_ld, open(out / "unl.mem", "w") as f_ul, open(out / "msk.mem", "w") as f_mk:
        for p in range(P):
            streams = [load_stream(c, p) for c in chains]
            unl = [unload_stream(c, p) for c in chains]
            for t in range(L):                                # one word per shift cycle: bit c = chain c
                f_ld.write("".join(str(streams[c][t]) for c in reversed(range(W))) + "\n")
                f_ul.write("".join(str(unl[c][0][t]) for c in reversed(range(W))) + "\n")
                f_mk.write("".join(str(unl[c][1][t]) for c in reversed(range(W))) + "\n")
    good = circ.good
    with open(out / "pi.mem", "w") as f_pi, open(out / "po.mem", "w") as f_po:
        for p in range(P):
            f_pi.write("".join(str((pi_v.get(x, 0) >> p) & 1) for x in reversed(pis)) + "\n")
            f_po.write("".join(str((good.get(x, 0) >> p) & 1) for x in reversed(pos)) + "\n")

    def sv(n):                                                # port bit -> SystemVerilog reference
        m = re.match(r"(.+)\[(\d+)\]$", n)
        return f"{tb_name(m.group(1))}[{m.group(2)}]" if m else tb_name(n)

    decl, conn = [], []
    for p, (w, lo) in nl.inputs.items():
        decl.append(f"  reg {'' if lo is None else f'[{lo + w - 1}:{lo}] '}{tb_name(p)};")
        conn.append(f".{port_ref(p)}({tb_name(p)})")
    for p, (w, lo) in nl.outputs.items():
        decl.append(f"  wire {'' if lo is None else f'[{lo + w - 1}:{lo}] '}{tb_name(p)};")
        conn.append(f".{port_ref(p)}({tb_name(p)})")
    names = [tb_name(p) for p in list(nl.inputs) + list(nl.outputs)]
    if len(set(names)) != len(names):
        sys.exit("two ports map to the same test bench name")
    se = ch["scan_enable"]
    force = ""
    flist = [a.fault] if a.fault else []
    if a.faults_file:
        flist += [l.split()[0] for l in open(a.faults_file) if l.strip()]
    if flist:                                                 # +fault=<k> selects one (k = 1..n; 0 = none)
        force = "    if (!$value$plusargs(\"fault=%d\", fault_id)) fault_id = 0;\n    case (fault_id)\n"
        for k, f in enumerate(flist, 1):
            if f.startswith("none/"):
                continue                                      # injected another way (inject_check.py rewiring)
            inst, pin, sa = re.match(r"(.+)/(\w+)/(\d)", f).groups()
            esc = inst if re.match(r"^[A-Za-z_][\w$]*$", inst) else "\\" + inst + " "
            force += f"      {k}: force dut.{esc}.{pin} = 1'b{sa};\n"
        force += "      default: ;\n    endcase\n"
    tb = f"""`timescale 1ns/1ps
// generated by dft_flow/scripts/pattern2tb.py: {P} patterns, {W} chains, longest {L}
module tb_scan;
{chr(10).join(decl)}
  {a.top} dut ({', '.join(conn)});
  reg [{W - 1}:0] ld [0:{P * L - 1}];
  reg [{W - 1}:0] ul [0:{P * L - 1}];
  reg [{W - 1}:0] mk [0:{P * L - 1}];
  reg [{max(len(pis), 1) - 1}:0] piv [0:{P - 1}];
  reg [{max(len(pos), 1) - 1}:0] pov [0:{P - 1}];
  wire [{W - 1}:0] so = {{{', '.join(sv(c['scan_out']) for c in reversed(chains))}}};
  wire [{max(len(pos), 1) - 1}:0] po_now = {{{', '.join(sv(x) for x in reversed(pos)) or "1'b0"}}};
  integer p, t, unl_err, po_err, first_p, fault_id, c, fl_err;
  integer clen [0:{W - 1}];
  reg [{W - 1}:0] cinv;
  reg tclk;
  reg [{W - 1}:0] fl_si;
  initial begin
    $readmemb("load.mem", ld); $readmemb("unl.mem", ul); $readmemb("msk.mem", mk);
    $readmemb("pi.mem", piv); $readmemb("po.mem", pov);
    unl_err = 0; po_err = 0; first_p = -1; tclk = 1;
{"".join(f"    {r} = 1'b{v};{chr(10)}" for r, v in resets.items())}    test_mode_set;
{force}{"".join(f"    clen[{i}] = {len(c['cells'])};{chr(10)}" for i, c in enumerate(chains))}    cinv = {W}'b{"".join(str(int(c['out_inv'])) for c in reversed(chains))};
    fl_err = 0;
    {' = '.join(se)} = 1'b1;
    for (t = 0; t < {2 * L + 4}; t = t + 1) begin             // flush: si_c(t) = bit 1 of (t + c)
      for (c = 0; c < {W}; c = c + 1) fl_si[c] = ((t + c) >> 1) & 1;
      {{{', '.join(sv(c['scan_in']) for c in reversed(chains))}}} = fl_si;
      #5;
      for (c = 0; c < {W}; c = c + 1)
        if (t >= clen[c] && so[c] !== ((((t - clen[c] + c) >> 1) & 1) ^ cinv[c])) fl_err = fl_err + 1;
      #5 tclk = 0; #5 tclk = 1; #5;
    end
    $display("SCAN_FLUSH chains={W} lengths={'/'.join(str(len(c['cells'])) for c in chains)} cycles={2 * L + 4} mismatches=%0d", fl_err);
    for (p = 0; p <= {P}; p = p + 1) begin
      {' = '.join(se)} = 1'b1;
      for (t = 0; t < {L}; t = t + 1) begin
        if (p < {P}) {{{', '.join(sv(c['scan_in']) for c in reversed(chains))}}} = ld[p * {L} + t];
        #5;
        if (p > 0 && ((so ^ ul[(p - 1) * {L} + t]) & mk[(p - 1) * {L} + t]) != 0) begin
          unl_err = unl_err + 1; if (first_p < 0) first_p = p - 1;
        end
        #5 tclk = 0; #5 tclk = 1; #5;
      end
      if (p < {P}) begin
        {' = '.join(se)} = 1'b0;
        {{{', '.join(sv(x) for x in reversed(pis)) or 'tclk'}}} = piv[p];
        #5;
        if (po_now !== pov[p]) begin po_err = po_err + 1; if (first_p < 0) first_p = p; end
        #5 tclk = 0; #5 tclk = 1; #5;
      end
    end
    $display("SCAN_REPLAY patterns=%0d chains={W} longest={L} unload_mismatch_cycles=%0d po_mismatch_patterns=%0d first_failing_pattern=%0d clock_outputs_not_compared={len(clock_outs)}",
             {P}, unl_err, po_err, first_p);
    $finish;
  end
  task test_mode_set; begin {"test_mode = 1'b1;" if "test_mode" in nl.inputs else ""} end endtask
{chr(10).join(f"  always @* {c} = tclk;" for c in clocks)}
endmodule
"""
    (out / "tb_scan.sv").write_text(tb)
    q = lambda x: "'" + str(pathlib.Path(x).resolve()) + "'"
    cmd = (f"iverilog -g2012 -DFUNCTIONAL -DUNIT_DELAY= -o {q(out / 'sim.vvp')} {CELLS}/primitives.v "
           f"{CELLS}/sky130_fd_sc_hd.v {q(a.final)} {q(out / 'tb_scan.sv')} && cd {q(out)} && nice -n 19 vvp -n sim.vvp \"$@\"")
    (out / "run.sh").write_text("#!/bin/bash\n" + cmd + "\n")
    print(f"{P} patterns, {W} chains (longest {L}), {len(pis)} PIs, {len(pos)} POs -> {out}/tb_scan.sv")


if __name__ == "__main__":
    main()
