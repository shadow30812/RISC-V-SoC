// SPI loopback on the legacy top (system.v): tb_regress.v wires MISO to MOSI.
// In each of the four SPI modes (CONTROL[0] = CPHA, CONTROL[1] = CPOL) send
// three bytes and read each one back; every byte must return unchanged.
//   x20  sum of the bytes received correctly
//   x21  number of bytes received wrongly (must be 0)
// The program polls STATUS until the transfer is over: busy = 0, TX FIFO empty,
// not full (STATUS[4:2] = 3'b010), then reads RX data.

        lui  x10, 0x80000        // x10 = 0x8000_0000: SPI data; +4 control / status
        addi x11, x0, 0          // mode
        addi x16, x0, 4          // number of modes
        addi x20, x0, 0
        addi x21, x0, 0
mode_loop:
        sw   x11, 4(x10)         // CONTROL: CPHA = x11[0], CPOL = x11[1]
        addi x12, x0, 0xA5
        jal  x1, xfer
        addi x12, x0, 0x3C
        jal  x1, xfer
        ori  x12, x11, 0x80      // a byte that differs per mode
        jal  x1, xfer
        addi x11, x11, 1
        blt  x11, x16, mode_loop
halt:   jal  x0, halt

// send x12, receive into x13
xfer:   sw   x12, 0(x10)
wait:   lw   x14, 4(x10)
        andi x14, x14, 0x1C      // full, empty, busy
        addi x15, x0, 0x08       // empty only: transfer complete
        bne  x14, x15, wait
        lw   x13, 0(x10)
        andi x13, x13, 0xFF
        bne  x13, x12, bad
        add  x20, x20, x13
        jalr x0, 0(x1)
bad:    addi x21, x21, 1
        jalr x0, 0(x1)
