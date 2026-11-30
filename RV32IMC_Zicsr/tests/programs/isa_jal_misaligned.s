// JAL to pc + 2 halts with cause 0 and does not write rd
addi x1, x0, 1           // 0x00
jal  x2, 0x06            // 0x04: offset 2
addi x3, x0, 1
