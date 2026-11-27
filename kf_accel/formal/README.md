# kf_accel formal checks

| Check | What | Result |
| --- | --- | --- |
| `round_sat.sby` | `kf_writeback` (round half-even / truncate, shift, saturate) equals an independently written specification for every 16-bit accumulator, shift −12…20, rounding mode and sticky bit, at W = 6 | pass (k-induction) |

Run from this directory: `sby -f round_sat.sby` (oss-cad-suite).
