"""Independent re-check of a command log from mc_model (self-test of the model, not of the RTL).

check(cmds, T, bl) walks the (cycle, cmd, bank, row, col) list with its own bank state and returns
a list of violations of the SDR rules listed in mc_model's docstring. It shares no code with the
model's issue logic, so a model bug that breaks a timing rule shows up here.
"""


def check(cmds, T, bl):
    bad = []
    nb = T["banks"]
    open_row = [None] * nb
    last = {k: [-10 ** 9] * nb for k in ("ACT", "PRE", "RD", "WR", "APRE")}
    last_act_any = -10 ** 9
    last_rd = last_wr = last_ref = -10 ** 9
    cl, ta = T["CL"], T.get("TA", 1)
    prev = -1
    for (t, c, b, row, col) in cmds:
        if t <= prev:
            bad.append((t, c, "two commands in one cycle"))
        prev = t
        if t < last_ref + T["tRFC"]:
            bad.append((t, c, "command during tRFC"))
        if c == "ACT":
            if open_row[b] is not None:
                bad.append((t, c, "ACT to an open bank"))
            if t < last["PRE"][b] + T["tRP"] or t < last["APRE"][b] + T["tRP"]:
                bad.append((t, c, "tRP"))
            if t < last["ACT"][b] + T["tRC"]:
                bad.append((t, c, "tRC"))
            if t < last_act_any + T["tRRD"]:
                bad.append((t, c, "tRRD"))
            open_row[b] = row
            last["ACT"][b] = t
            last_act_any = t
        elif c in ("RD", "RDA", "WR", "WRA"):
            if open_row[b] != row:
                bad.append((t, c, "column command to a closed bank or another row"))
            if t < last["ACT"][b] + T["tRCD"]:
                bad.append((t, c, "tRCD"))
            if c.startswith("RD"):
                if t < last_rd + bl:
                    bad.append((t, c, "RD truncates a read burst"))
                if t < last_wr + bl:
                    bad.append((t, c, "RD before the last write data (tCDL)"))
                last_rd = t
                last["RD"][b] = t
                pre_at = t + bl
            else:
                if t < last_wr + bl:
                    bad.append((t, c, "WR truncates a write burst"))
                if t < last_rd + cl + bl + ta:
                    bad.append((t, c, "WR before the read data has left DQ (+turnaround)"))
                last_wr = t
                last["WR"][b] = t
                pre_at = t + bl - 1 + T["tWR"]
            if c.endswith("A"):
                last["APRE"][b] = max(pre_at, last["ACT"][b] + T["tRAS"])
                open_row[b] = None
        elif c in ("PRE", "PREA"):
            banks = range(nb) if c == "PREA" else [b]
            for k in banks:
                if open_row[k] is None:
                    continue
                if t < last["ACT"][k] + T["tRAS"]:
                    bad.append((t, c, f"tRAS bank {k}"))
                if t < last["RD"][k] + bl:
                    bad.append((t, c, f"PRE truncates a read, bank {k}"))
                if t < last["WR"][k] + bl - 1 + T["tWR"]:
                    bad.append((t, c, f"tWR bank {k}"))
                open_row[k] = None
                last["PRE"][k] = t
        elif c == "REF":
            if any(r is not None for r in open_row):
                bad.append((t, c, "REF with an open bank"))
            if any(t < max(last["PRE"][k], last["APRE"][k]) + T["tRP"] for k in range(nb)):
                bad.append((t, c, "REF before tRP"))
            last_ref = t
        for k in range(nb):
            if open_row[k] is not None and t - last["ACT"][k] > T["tRAS_max"]:
                bad.append((t, c, f"tRAS max bank {k}"))
    return bad
