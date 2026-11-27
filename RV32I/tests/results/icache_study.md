# I-cache study (CoreMark, simulation)

tests/icache_study.py, CoreMark -O2, 10 iterations, Verilator. Direct-mapped; a refill of an L-word line takes L + 1 cycles (critical word first, early restart). Speedup is against the v2.0 cache (256 B, 1 word per line) of the same configuration.

## zicsr_m

CoreMark/MHz (I-cache CPI) by capacity and line size:

| capacity | 1 word/line | 2 words/line | 4 words/line | 8 words/line |
| --- | --- | --- | --- | --- | 
| 256 B | 1.5722 (0.8458) | 1.8866 (0.4703) | 2.0742 (0.303) | 2.0832 (0.2941) |
| 512 B | 1.8641 (0.4868) | 2.0966 (0.2768) | 2.2215 (0.1865) | 2.2408 (0.1729) |
| 1024 B | 2.2675 (0.1511) | 2.368 (0.0853) | 2.4133 (0.0577) | 2.4119 (0.0583) |
| 2048 B | 2.3456 (0.0994) | 2.4189 (0.0541) | 2.4533 (0.0338) | 2.4706 (0.0237) |
| 4096 B | 2.3886 (0.0724) | 2.4432 (0.0396) | 2.4701 (0.0241) | 2.4825 (0.0169) |

## zicsr_mc

CoreMark/MHz (I-cache CPI) by capacity and line size:

| capacity | 1 word/line | 2 words/line | 4 words/line | 8 words/line |
| --- | --- | --- | --- | --- | 
| 256 B | 1.8102 (0.554) | 2.0588 (0.321) | 2.1682 (0.2334) | 2.1903 (0.2182) |
| 512 B | 2.0976 (0.286) | 2.2486 (0.1735) | 2.3149 (0.1284) | 2.3437 (0.1099) |
| 1024 B | 2.3498 (0.1052) | 2.3936 (0.078) | 2.4119 (0.0669) | 2.4214 (0.0611) |
| 2048 B | 2.3964 (0.0764) | 2.4217 (0.0611) | 2.4324 (0.0547) | 2.4366 (0.0522) |
| 4096 B | 2.4391 (0.0507) | 2.4442 (0.0476) | 2.4463 (0.0463) | 2.4475 (0.0456) |

Every point: CoreMark CRC-validated yes, CPI identity holds; default point = published CoreMark cycles: zicsr_m identical, zicsr_mc identical
