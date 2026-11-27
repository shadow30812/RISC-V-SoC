"""W-versus-accuracy curve of the numerics study (docs/numerics.md figure 1).

    python3 numerics_plot.py        # results/numerics.json -> docs/img/numerics_w.png

Top: the worst RMSE increase over float64 across the 11 systems (log scale; a configuration
with a divergence is drawn at the top edge). Bottom: the worst NEES deficit against the floor
of findings.md N11 (float64's own fraction where it is below 95 %), in steps per 10,000.
"""

import json
import pathlib

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

ROOT = pathlib.Path(__file__).resolve().parents[1]


def main():
    r = json.loads((ROOT / "results" / "numerics.json").read_text())
    f, ps, systems = r["float64"], r["per_system"], r["systems"]
    top = 1e4
    fig, (a1, a2) = plt.subplots(2, 1, figsize=(7.5, 7), sharex=True)
    for sc, form, style in (("bfp", "standard", "o-"), ("bfp", "joseph", "s--"),
                            ("static", "standard", "^-"), ("static", "joseph", "v--")):
        rows = sorted((t for t in r["table"] if t["scaling"] == sc and t["form"] == form
                       and t["rounding"] == "even" and t["symmetry"] == "upper"), key=lambda t: t["w"])
        ws = [t["w"] for t in rows]
        rm = [top if t["divergences"] else max(t["rmse_incr_max_pct"], 1e-4) for t in rows]
        de = [top if t["divergences"] else
              max(0.0, max(min(0.95, f[s]["nees_inside_frac"]) - ps[s][t["name"]]["nees_inside_frac"]
                           for s in systems)) * 1e4 + 0.5 for t in rows]
        a1.semilogy(ws, rm, style, label=f"{sc}, {form}")
        a2.semilogy(ws, de, style, label=f"{sc}, {form}")
    a1.axhline(1.0, color="k", lw=0.8)
    a1.text(31.8, 1.15, "rule: 1 %", ha="right", fontsize=8)
    a1.set_ylabel("worst RMSE increase over float64 (%)")
    a1.set_ylim(5e-5, top * 2)
    a2.axhline(r["nees_frac_standard_error"] * 1e4 + 0.5, color="k", lw=0.8)
    a2.text(31.8, r["nees_frac_standard_error"] * 1e4 * 1.15, "1 standard error", ha="right", fontsize=8)
    a2.set_ylabel("worst NEES deficit (steps / 10,000, +0.5)")
    a2.set_ylim(0.3, top * 2)
    a2.set_xlabel("W (mantissa bits)")
    c = r["closest"] or r["chosen"]
    for ax in (a1, a2):
        ax.axvline(c["w"], color="tab:green", lw=6, alpha=0.2)
        ax.grid(True, which="both", alpha=0.3)
    a1.set_title(f"kf_accel numerics: {r['seeds']} seeds x {r['steps']} steps, {len(systems)} systems "
                 f"(divergence drawn at the top)", fontsize=9)
    a1.legend(fontsize=8, loc="upper right")
    cd = max(0.0, max(min(0.95, f[s]["nees_inside_frac"]) - ps[s][c["name"]]["nees_inside_frac"]
                      for s in systems)) * 1e4 + 0.5
    a2.annotate(f"built: {c['name']}", (c["w"], cd), (c["w"] + 2.5, 2.0), fontsize=8,
                arrowprops=dict(arrowstyle="->"))
    fig.tight_layout()
    out = ROOT / "docs" / "img" / "numerics_w.png"
    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out, dpi=130)
    print(out)


if __name__ == "__main__":
    main()
