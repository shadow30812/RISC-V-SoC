#!/usr/bin/env python3
"""Single-tone spectral metrics measured on RTL output (Phase 9).

For each N, coherent complex tones (random bin k0 and phase) at several
amplitudes are run through the RTL (tb_fft, bit-exact checked); the dumped
16-bit output spectrum y gives
  SFDR  = |y[k0]|^2 / max_{k != k0} |y[k]|^2           (dBc)
  SINAD = |y[k0]|^2 / sum_{k != k0} |y[k]|^2           (dB)
  ENOB  = (SINAD - 1.76) / 6.02
(these include the Q1.15 quantisation of the stimulus tone) and the
processor-only SINAD/ENOB against the float FFT of the same quantised input.
OUT_SHIFT is chosen with the firmware auto-scaling rule
(s = clamp(PEAK_EXP - 15, 0, S_MAX), PEAK_EXP from the model) so that each
tone uses the full 16-bit port.  Metrics are averaged (in dB) over FRAMES
tones.  When no output bin other than k0 is non-zero, SFDR/SINAD are not
finite; the reported value is then a lower bound: every spur rounded to 0,
so its magnitude was below 0.5*sqrt(2) output LSB, giving
SFDR >= 20 log10(|y[k0]| / 0.707).
Outputs results/spectral_metrics.json.
"""
from __future__ import annotations

import json
import pathlib
import shutil
import sys

import numpy as np

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fftlib  # noqa: E402
from fftlib import ROOT  # noqa: E402

sys.path.insert(0, str(ROOT / "python"))
import run_reference  # noqa: E402
from analyze_error import processor_sinad, tone_metrics  # noqa: E402

FRAMES = 8


def main() -> int:
    rows = []
    for log2n in range(6, 11):
        params = {"LOG2_N": log2n, "W_INT": 22, "TW_W": 16, "ROUND_MODE": 2, "SCHEDULE": 0,
                  "NATURAL_ORDER": 1}
        exe = fftlib.build("tb_fft", params, 8)
        cfg = fftlib.cfg_from_params(params)
        for amp_db in (0.0 - 0.915, -20.0, -40.0):   # 0.9 FS, -20 dBFS, -40 dBFS
            amp = 10 ** (amp_db / 20)
            from fft_reference import fft_fixed_core, output_scaler
            probe = run_reference.build(cfg, "tone", 1, 1000 + log2n, "fixed:0", amp)
            pr, pi_ = fft_fixed_core(probe["frames_in"][0].real.astype(np.int64),
                                     probe["frames_in"][0].imag.astype(np.int64), cfg)
            peak = output_scaler(pr, pi_, cfg.s_max, cfg).peak_exp
            s = int(min(max(peak - (cfg.out_width - 1), 0), cfg.s_max))
            wd = ROOT / "sim" / "work_spec" / f"n{cfg.n}_a{int(-amp_db)}"
            if wd.exists():
                shutil.rmtree(wd)
            wd.mkdir(parents=True)
            v = run_reference.build(cfg, "tone", FRAMES, 1000 + log2n, f"fixed:{s}", amp)
            m = run_reference.write_set(wd / "vec", v)
            fftlib.run_sim(exe, ["+vec=vec", f"+n_stim={m['n_stim']}", f"+n_exp={m['n_exp']}",
                                 f"+n_frames={m['n_frames']}", f"+exp_sat={m['exp_sat_total']}",
                                 "+json=r.json", "+out=rtl_out.hex"], wd)
            r = json.loads((wd / "r.json").read_text())
            yr, yi, _ = fftlib.read_hex_beats(wd / "rtl_out.hex", 16)
            y = (yr + 1j * yi).reshape(-1, cfg.n)
            ref = np.load(wd / "vec" / "ref.npz")["ref_float"]
            scale = float(1 << (cfg.n_scaled + s))
            lb = []
            acc = {"sfdr_dbc": [], "sinad_db": [], "enob": [], "proc_sinad_db": [], "proc_enob": []}
            for f in range(FRAMES):
                k0 = v["frame_infos"][f]["k0"]
                tm = tone_metrics(y[f], k0)
                if not np.isfinite(tm["sfdr_dbc"]):
                    bound = 20 * np.log10(abs(y[f][k0]) / 0.7071)
                    tm = {"sfdr_dbc": bound, "sinad_db": bound, "enob": (bound - 1.76) / 6.02}
                    lb.append(True)
                else:
                    lb.append(False)
                pm = processor_sinad(y[f] * scale, ref[f], k0)
                for k in ("sfdr_dbc", "sinad_db", "enob"):
                    acc[k].append(tm[k])
                for k in ("proc_sinad_db", "proc_enob"):
                    acc[k].append(pm[k])
            row = {"n": cfg.n, "amp_dbfs": round(amp_db, 3), "out_shift": s, "rtl_result": r["result"]}
            row.update({k: float(np.mean(v_)) for k, v_ in acc.items()})
            row["sfdr_dbc_min"] = float(np.min(acc["sfdr_dbc"]))
            row["sfdr_is_lower_bound_frames"] = int(sum(lb))
            rows.append(row)
            print(row, flush=True)
            shutil.rmtree(wd)
    (ROOT / "results" / "spectral_metrics.json").write_text(json.dumps(rows, indent=1) + "\n")
    return 0 if all(r["rtl_result"] == "PASS" for r in rows) else 1


if __name__ == "__main__":
    sys.exit(main())
