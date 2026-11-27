// LUI / AUIPC; AUIPC results forwarded to the next instructions
lui   x1, 0x12345       // pc 0x00
auipc x2, 0             // pc 0x04
auipc x3, 1             // pc 0x08
auipc x4, 0xFFFFF       // pc 0x0C (rs1 field = x31: must not create a dependency)
lui   x5, 0xFFFFF       // pc 0x10
addi  x5, x5, -1        // pc 0x14
auipc x6, 0             // pc 0x18
addi  x6, x6, 8         // pc 0x1C
auipc x7, 0x80000       // pc 0x20
add   x8, x2, x3        // pc 0x24
auipc x9, 0             // pc 0x28
addi  x10, x9, 1        // pc 0x2C
lui   x11, 0            // pc 0x30
ecall                   // pc 0x34
