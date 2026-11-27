Implemented clocks 125.0 / 200.0 MHz (run d_125_200); Vivado power 0.482 W total (0.321 dynamic, 0.161 static, vectorless, confidence Medium); P_accel = 0.482 W, P_sw = 0.315 W.

| N | Accelerated frame | Frames/s | Software frame | Speedup | Energy accel | Energy software | Energy ratio |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 64 | 15.456 us (1932 cyc) | 64699.8 | 3624.3 us (453043 cyc) | 234.5x | 7.45 uJ | 1141.7 uJ | 153.2x |
| 256 | 58.768 us (7346 cyc) | 17016.1 | 21666.5 us (2708315 cyc) | 368.7x | 28.326 uJ | 6825.0 uJ | 240.9x |
| 1024 | 233.912 us (29239 cyc) | 4275.1 | 115347.8 us (14418476 cyc) | 493.1x | 112.746 uJ | 36334.6 uJ | 322.3x |
