"""Minimal reader for the flat structural Verilog that Yosys (asic_flow/synth.tcl) and OpenROAD write.

Only what the DFT scripts need: module ports, cell instances with their named pin connections, assigns
between nets. Escaped identifiers (\\foo[3] ) are kept as written without the backslash and trailing space.
"""
import os
import pathlib
import re

_TOK = re.compile(r"\\\S+|[A-Za-z_][A-Za-z0-9_$]*|\[[^\]]*\]|'[^,;)\s]*|[0-9]+'[bBhHdD][0-9a-fA-FxXzZ_]+|\d+|\S")


# Sky130 paths: tools_env.sh sets SKY130_LIB (the liberty file); the cell Verilog models sit beside it
SKY130_LIB_DEFAULT = os.path.expanduser("~/eda/open_pdks/sky130/sky130A/libs.ref/sky130_fd_sc_hd/lib/"
                                         "sky130_fd_sc_hd__tt_025C_1v80.lib")


def sky130_lib():
    return os.environ.get("SKY130_LIB") or SKY130_LIB_DEFAULT


def sky130_cells():
    """The directory of the Sky130 HD cell Verilog models (primitives.v, sky130_fd_sc_hd.v)."""
    return os.environ.get("SKY130_VERILOG") or str(pathlib.Path(sky130_lib()).parents[1] / "verilog")


def _strip_comments(text):
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S)
    return re.sub(r"//[^\n]*", " ", text)


def _name(tok):
    return tok[1:] if tok.startswith("\\") else tok


class Netlist:
    def __init__(self, path, top=None):
        text = _strip_comments(open(path).read())
        mods = re.findall(r"\bmodule\s+(\\?\S+?)\s*\((.*?)\);(.*?)\bendmodule", text, flags=re.S)
        if not mods:
            raise ValueError(f"no module in {path}")
        pick = [m for m in mods if _name(m[0]) == top] if top else mods[-1:]
        if not pick:
            raise ValueError(f"module {top} not in {path}")
        self.top = _name(pick[0][0])
        body = pick[0][2]
        self.inputs, self.outputs, self.inouts = {}, {}, {}   # port -> (width, low index or None); inouts: power
        self.cells = {}                              # instance -> (cell type, {pin: net or [nets]})
        self.assigns = []                            # (lhs, rhs) single-bit after expansion when possible
        for stmt in body.split(";"):
            s = stmt.strip()
            if not s:
                continue
            m = re.match(r"(input|output|inout)\s+(?:wire\s+)?(\[\s*(\d+)\s*:\s*(\d+)\s*\])?\s*(.+)$", s, flags=re.S)
            if m:
                w = abs(int(m.group(3)) - int(m.group(4))) + 1 if m.group(2) else 1
                lo = min(int(m.group(3)), int(m.group(4))) if m.group(2) else None
                for n in m.group(5).split(","):
                    n = _name(n.strip())
                    d = {"input": self.inputs, "output": self.outputs, "inout": self.inouts}[m.group(1)]
                    d[n] = (w, lo)
                continue
            if s.startswith(("wire", "reg ")):
                continue
            m = re.match(r"assign\s+(.+?)\s*=\s*(.+)$", s, flags=re.S)
            if m:
                self.assigns.append((m.group(1).strip(), m.group(2).strip()))
                continue
            m = re.match(r"(\\?\S+)\s+(\\\S+|\S+)\s*\((.*)\)$", s, flags=re.S)
            if m and "." in m.group(3):
                pins = {}
                for pm in re.finditer(r"\.(\w+)\s*\(\s*(.*?)\s*\)\s*(?=,\s*\.|$)", m.group(3).strip(), flags=re.S):
                    pins[pm.group(1)] = pm.group(2).strip()
                self.cells[_name(m.group(2))] = (_name(m.group(1)), pins)

    def port_bits(self, direction):
        d = self.inputs if direction == "input" else self.outputs
        out = []
        for n, (w, lo) in d.items():
            out += [n] if lo is None else [f"{n}[{lo + i}]" for i in range(w)]
        return out


def tb_name(port):
    """A port name as a plain identifier for a test bench signal: kf_top's memory ports are escaped identifiers
    (\\sram9__u_core.ra), which cannot be used bare (findings T14)."""
    return port if re.match(r"^[A-Za-z_][\w$]*$", port) else "tbp_" + re.sub(r"\W", "_", port)


def port_ref(port):
    """A port name as written in a named port connection: escaped (with its terminating space) if needed."""
    return port if re.match(r"^[A-Za-z_][\w$]*$", port) else "\\" + port + " "


def norm_net(expr):
    """A single-bit net expression as a canonical string: 'foo[3]', '_123_', or a constant 1'b0 / 1'b1."""
    e = expr.strip()
    if e.startswith("\\"):
        e = e[1:]
    e = re.sub(r"\s+", "", e)
    return e
