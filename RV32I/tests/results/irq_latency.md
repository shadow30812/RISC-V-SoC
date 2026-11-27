# Interrupt latency (cycles; min / mean / max)

tests/irq_latency.py: external interrupt raised at random (about every 60 cycles while low), MMIO modes wait0 and rand4, seeds 1,2,3. Definitions in the script's docstring.

| config | workload | interrupts | take P→T | fetch T→F | entry P→H | assert A→H | MRET M→R | cold entry |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| zicsr | busy | 749 | 2 / 2.35 / 7 | 1 / 1 / 1 | 6 / 7.43 / 15 | 6 / 7.39 / 15 | 4 / 4.07 / 8 | 14 / 16 / 18 |
| zicsr | wfi | 796 | 2 / 2.98 / 7 | 1 / 1 / 1 | 6 / 8.02 / 11 | 6 / 7.99 / 11 | 4 / 4 / 4 | 18 / 19.83 / 22 |
| zicsr_m | busy | 2118 | 2 / 7.32 / 24 | 1 / 1 / 1 | 6 / 12.37 / 32 | 6 / 12.44 / 32 | 4 / 9.7 / 26 | 14 / 16 / 18 |
| zicsr_m | wfi | 796 | 2 / 2.98 / 7 | 1 / 1 / 1 | 6 / 8.02 / 11 | 6 / 7.99 / 11 | 4 / 4 / 4 | 18 / 19.83 / 22 |
| zicsr_mc | busy | 2246 | 2 / 7.0 / 23 | 1 / 1 / 1 | 6 / 12.03 / 29 | 6 / 12.09 / 29 | 4 / 9.49 / 26 | 14 / 16 / 18 |
| zicsr_mc | wfi | 796 | 2 / 2.98 / 7 | 1 / 1 / 1 | 6 / 8.02 / 11 | 6 / 7.99 / 11 | 4 / 4 / 4 | 18 / 19.83 / 22 |
