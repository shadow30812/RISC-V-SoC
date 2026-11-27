"""Microassembler: the filter program as kf_accel microcode (docs/microcode.md).

    python3 uasm.py [--lanes 4] [--out ../microcode]     assemble every study system, both forms,
                                                          check encode -> decode, write the images

assemble(n, m, p, form, lanes) takes kf_program.step_program (the operation list the
fixed-point model runs) and returns the microcode words, the 32 descriptors, the
matrix-name -> id map and a listing. decode(words, names) turns the words back into the
operation list. The block test runs kf_fixed.py on the decoded list, so the RTL and the
model execute the same program (plan section 4.3).

The checks of microcode.md section 4 are applied here; the RTL decoder repeats them.
"""

import argparse
import json
import pathlib

import kf_program

OPS = {"halt": 0, "gemm": 1, "recip": 2, "input": 3, "output": 4}
UCODE_WORDS = 64
N_IDS = 32


class AsmError(Exception):
    pass


def _ceil(a, b):
    return -(-a // b)


def layout(prog, sh, lanes):
    """matrix ids (in order of first use) and their per-bank base addresses"""
    names = []
    for o in prog:
        for x in (o[1:3] if o[0] in ("recip",) else
                  (o[1], o[2], o[4], o[6]) if o[0] == "gemm" else (o[1],)):
            if x is not None and x not in names:
                names.append(x)
    if len(names) > N_IDS:
        raise AsmError(f"{len(names)} matrices, at most {N_IDS}")
    base, addr = {}, 0
    for x in names:
        r, c = sh[x]
        base[x] = addr
        addr += _ceil(r, lanes) * c
    return names, base, addr


def desc_word(rows, cols, base, upper, chkdiag, static):
    if base >= 1 << 10:
        raise AsmError(f"base address {base} does not fit 10 bits")
    return (base << 22) | ((rows - 1) << 19) | ((cols - 1) << 16) | (upper << 15) | (chkdiag << 14) \
        | (static << 13) | (1 << 12)


def encode_op(o, ids, last=False):
    """one operation of the kf_program list -> (instruction word, listing text); the rules of
    microcode.md section 4 are checked by the caller (assemble, or gen_core_random's generator)"""
    if o[0] == "gemm":
        _, dst, a, ta, b, tb, add, neg, sym = o
        w = (OPS["gemm"] << 28) | (ids[dst] << 23) | (ids[a] << 18) | (int(ta) << 17) | (ids[b] << 12) \
            | (int(tb) << 11) | ((ids[add] if add is not None else 0) << 6) | ((add is not None) << 5) \
            | (int(neg) << 4) | (int(sym) << 3)
        txt = f"GEMM  {dst} = " + (f"{add} {'-' if neg else '+'} " if add else ("-" if neg else "")) \
            + f"{a} . {b}{'^T' if tb else ''}" + ("   sym" if sym else "")
    elif o[0] == "recip":
        w = (OPS["recip"] << 28) | (ids[o[1]] << 23) | (ids[o[2]] << 18)
        txt = f"RECIP {o[1]} = 1 / {o[2]}"
    elif o[0] == "input":
        w = (OPS["input"] << 28) | (ids[o[1]] << 23) | (int(last) << 22)
        txt = f"IN    {o[1]}" + ("   last" if last else "")
    elif o[0] == "output":
        w = (OPS["output"] << 28) | (ids[o[1]] << 18)
        txt = f"OUT   {o[1]}"
    else:
        raise AsmError(f"{o}: no microcode for this operation")
    return w, txt


def assemble(n, m, p, form="standard", lanes=4, scaling="bfp", prog=None, depth=None):
    """prog: another operation list than the filter step (scripts/program_mutation.py);
    depth: the build's bank depth, to apply rule 8 (otherwise only reported as bank_depth)"""
    prog = prog if prog is not None else kf_program.step_program(n, m, p, form, "upper")
    sh = kf_program.shapes(n, m, p)
    names, base, used = layout(prog, sh, lanes)
    if depth is not None and used > depth:
        raise AsmError(f"{used} words per bank, the build has {depth} (rule 8)")
    ids = {x: i for i, x in enumerate(names)}
    upper = {o[1] for o in prog if o[0] == "gemm" and o[8]}
    inputs = {o[1] for o in prog if o[0] == "input"}
    desc = [0] * N_IDS
    for x in names:
        r, c = sh[x]
        static = scaling == "static" or x in inputs
        desc[ids[x]] = desc_word(r, c, base[x], x in upper, x == "P", static)
    words, listing = [], []
    for o in prog:
        if o[0] == "gemm":
            _, dst, a, ta, b, tb, add, neg, sym = o
            r, c, k = kf_program.op_dims(o, sh)
            # microcode.md section 4
            if ta:
                raise AsmError(f"{o}: ta is not supported in v1.0")
            if sh[dst] != (r, c) or (add is not None and sh[add] != (r, c)):
                raise AsmError(f"{o}: dimensions")
            # the addend of a sym op is read only at i <= j, so either storage serves (Q is full)
            if sym and (dst not in upper or r != c):
                raise AsmError(f"{o}: sym needs an upper-stored square dst")
            if dst in upper and not sym:
                raise AsmError(f"{o}: an UPPER matrix is written by sym operations only (rule 6)")
            if dst in (a, b):
                raise AsmError(f"{o}: dst may be updated in place only as the addend")
        # bit 22 of IN: the step's last input, which must carry TLAST (architecture.md section 6.2)
        w, txt = encode_op(o, ids, last=o is [x for x in prog if x[0] == "input"][-1])
        words.append(w)
        listing.append(f"{len(words) - 1:2d}  {w:08x}  {txt}")
    words.append(OPS["halt"] << 28)
    listing.append(f"{len(words) - 1:2d}  {words[-1]:08x}  HALT")
    if len(words) > UCODE_WORDS:
        raise AsmError(f"{len(words)} words, at most {UCODE_WORDS}")
    return {"words": words, "desc": desc, "names": names, "ids": ids, "bank_depth": used,
            "prog": prog, "listing": listing, "n": n, "m": m, "p": p, "form": form, "lanes": lanes,
            "scaling": scaling}


def decode(words, names):
    """microcode words -> the operation list of kf_program (up to HALT)"""
    prog = []
    for w in words:
        op = w >> 28
        f = lambda hi, lo: (w >> lo) & ((1 << (hi - lo + 1)) - 1)
        if op == OPS["halt"]:
            return prog
        if op == OPS["gemm"]:
            prog.append(("gemm", names[f(27, 23)], names[f(22, 18)], bool(f(17, 17)), names[f(16, 12)],
                         bool(f(11, 11)), names[f(10, 6)] if f(5, 5) else None, bool(f(4, 4)), bool(f(3, 3))))
        elif op == OPS["recip"]:
            prog.append(("recip", names[f(27, 23)], names[f(22, 18)]))
        elif op == OPS["input"]:
            prog.append(("input", names[f(27, 23)]))
        elif op == OPS["output"]:
            prog.append(("output", names[f(22, 18)]))
        else:
            raise AsmError(f"word {w:08x}: illegal op {op}")
    raise AsmError("no HALT")


def main():
    import kf_systems
    ap = argparse.ArgumentParser()
    ap.add_argument("--lanes", type=int, default=4)
    ap.add_argument("--out", default=str(pathlib.Path(__file__).resolve().parent.parent / "microcode"))
    a = ap.parse_args()
    out = pathlib.Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    fails = 0
    seen = set()
    for s in kf_systems.all_systems() + kf_systems.probe_systems():
        key = (s["n"], s["m"], s["p"])
        for form in kf_program.FORMS:
            for lanes in (1, 2, 4, 8):
                r = assemble(*key, form, lanes)
                ok = decode(r["words"], r["names"]) == r["prog"]
                fails += not ok
                if (key, form, lanes) in seen:
                    continue
                seen.add((key, form, lanes))
                if lanes == a.lanes:
                    print(f"{'ok  ' if ok else 'FAIL'} n={key[0]} m={key[1]} p={key[2]} {form:8s} "
                          f"{len(r['words']):2d} words, {len(r['names']):2d} matrices, {r['bank_depth']:4d} words per bank "
                          f"at {lanes} lanes")
                    stem = out / f"kf_{form}_n{key[0]}m{key[1]}p{key[2]}_l{lanes}"
                    stem.with_suffix(".hex").write_text(
                        "\n".join(f"{w:08x}" for w in r["words"] + [0] * (UCODE_WORDS - len(r["words"]))) + "\n")
                    stem.with_suffix(".desc.hex").write_text("\n".join(f"{w:08x}" for w in r["desc"]) + "\n")
                    stem.with_suffix(".lst").write_text("\n".join(r["listing"]) + "\n")
                    stem.with_suffix(".json").write_text(json.dumps(
                        {k: r[k] for k in ("n", "m", "p", "form", "lanes", "scaling", "names", "bank_depth")}
                        | {"prog": decode(r["words"], r["names"])}, indent=1) + "\n")
    print("encode -> decode: " + ("all identical" if not fails else f"{fails} FAILED"))
    return 1 if fails else 0


if __name__ == "__main__":
    raise SystemExit(main())
