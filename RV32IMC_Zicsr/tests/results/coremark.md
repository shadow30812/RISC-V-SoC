# CoreMark on the RV32I core (simulation)

sw/coremark/coremark_run.py, 10 iterations, RAM_ADDR_WIDTH 12, simulator verilator. CRC-validated by CoreMark's own checks; not an EEMBC-valid score (a simulation cannot run the required 10 s).

| config | -march | opt | CoreMark/MHz | CPI | .text bytes | RAM_ADDR_WIDTH | validated |
| --- | --- | --- | --- | --- | --- | --- | --- |
| rv32i | rv32i | -O2 | 0.8464 | 1.6379 | 12748 | 12 | yes |
| rv32i | rv32i | -O3 | 0.8381 | 1.6443 | 19348 | 13 | yes |
| rv32i | rv32i | -Os | 0.7061 | 1.7322 | 8844 | 12 | yes |
| rv32im | rv32im | -O2 | 1.5734 | 2.2054 | 11700 | 12 | yes |
| rv32im | rv32im | -O3 | 1.5627 | 2.19 | 18320 | 13 | yes |
| rv32im | rv32im | -Os | 1.3739 | 2.0301 | 7752 | 12 | yes |
| zicsr | rv32i_zicsr | -O2 | 0.8458 | 1.639 | 13296 | 12 | yes |
| zicsr | rv32i_zicsr | -O3 | 0.8381 | 1.6442 | 19892 | 13 | yes |
| zicsr | rv32i_zicsr | -Os | 0.7074 | 1.729 | 9308 | 12 | yes |
| zicsr_m | rv32im_zicsr | -O2 | 1.5722 | 2.207 | 12248 | 12 | yes |
| zicsr_m | rv32im_zicsr | -O3 | 1.5629 | 2.1897 | 18864 | 13 | yes |
| zicsr_m | rv32im_zicsr | -Os | 1.3786 | 2.0232 | 8212 | 12 | yes |
| zicsr_mc | rv32imc_zicsr | -O2 | 1.8102 | 1.9168 | 8622 | 12 | yes |
| zicsr_mc | rv32imc_zicsr | -O3 | 1.8086 | 1.8922 | 13714 | 12 | yes |
| zicsr_mc | rv32imc_zicsr | -Os | 1.7534 | 1.5908 | 5542 | 12 | yes |

## CPI stack (cycles per instruction by cause, timed region; tb MARK counters)

| config | opt | CPI | icache | dcache | mmio | hazard | mispredict | div | trap | wfi | other |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | 
| rv32i | -O2 | 1.6379 | 0.3394 | 0.0695 | 0.0 | 0.1574 | 0.0717 | 0.0 | 0.0 | 0.0 | 0.0 |
| rv32i | -O3 | 1.6443 | 0.348 | 0.069 | 0.0 | 0.1556 | 0.0717 | 0.0 | 0.0 | 0.0 | 0.0 |
| rv32i | -Os | 1.7322 | 0.4447 | 0.0717 | 0.0 | 0.1476 | 0.0682 | 0.0 | 0.0 | 0.0 | 0.0 |
| rv32im | -O2 | 2.2054 | 0.8458 | 0.169 | 0.0 | 0.1751 | 0.0154 | 0.0 | 0.0 | 0.0 | 0.0 |
| rv32im | -O3 | 2.19 | 0.8585 | 0.1649 | 0.0 | 0.1502 | 0.0164 | 0.0 | 0.0 | 0.0 | 0.0 |
| rv32im | -Os | 2.0301 | 0.7017 | 0.1553 | 0.0 | 0.1504 | 0.0228 | 0.0 | 0.0 | 0.0 | 0.0 |
| zicsr | -O2 | 1.639 | 0.3394 | 0.0706 | 0.0 | 0.1574 | 0.0717 | 0.0 | 0.0 | 0.0 | 0.0 |
| zicsr | -O3 | 1.6442 | 0.3479 | 0.0689 | 0.0 | 0.1556 | 0.0717 | 0.0 | 0.0 | 0.0 | 0.0 |
| zicsr | -Os | 1.729 | 0.4451 | 0.068 | 0.0 | 0.1478 | 0.0682 | 0.0 | 0.0 | 0.0 | 0.0 |
| zicsr_m | -O2 | 2.207 | 0.8458 | 0.1707 | 0.0 | 0.1751 | 0.0154 | 0.0 | 0.0 | 0.0 | 0.0 |
| zicsr_m | -O3 | 2.1897 | 0.8584 | 0.1647 | 0.0 | 0.1502 | 0.0164 | 0.0 | 0.0 | 0.0 | 0.0 |
| zicsr_m | -Os | 2.0232 | 0.7036 | 0.1464 | 0.0 | 0.1504 | 0.0228 | 0.0 | 0.0 | 0.0 | 0.0 |
| zicsr_mc | -O2 | 1.9168 | 0.554 | 0.1709 | 0.0 | 0.1765 | 0.0154 | 0.0 | 0.0 | 0.0 | 0.0 |
| zicsr_mc | -O3 | 1.8922 | 0.5669 | 0.1653 | 0.0 | 0.1454 | 0.0145 | 0.0 | 0.0 | 0.0 | 0.0 |
| zicsr_mc | -Os | 1.5908 | 0.2644 | 0.148 | 0.0 | 0.1549 | 0.0235 | 0.0 | 0.0 | 0.0 | 0.0 |

Cross-check against iverilog (same bench, same build): rv32i -O2 identical, rv32i -Os identical, rv32im -O2 identical, rv32im -Os identical, zicsr_m -O2 identical, zicsr_m -Os identical

Validation-seed runs: rv32i ok, rv32im ok, zicsr ok, zicsr_m ok, zicsr_mc ok
