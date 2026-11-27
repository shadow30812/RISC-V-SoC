/* Harvard image for the RV32I core (riscv-tests and C firmware).
 *
 * Instruction RAM: .text at address 0 (the reset PC).
 * Data RAM: everything the program loads or stores, including .rodata
 * (loads cannot reach instruction RAM). Data RAM is word-indexed by
 * address[RAM_ADDR_WIDTH+1:2], so DATA_BASE, a multiple of every supported
 * RAM size (RAM_ADDR_WIDTH <= 14), is data RAM index 0. The distinct VMA keeps
 * code and data addresses apart in listings and traces.
 *
 * The images are loaded by $readmemh (sw/elf2hex.py), so .data needs no copy
 * loop. RAM_BYTES (one RAM's size) comes from the build (--defsym); the stack
 * grows down from the top of data RAM.
 */
OUTPUT_ARCH("riscv")
ENTRY(_start)
DATA_BASE = 0x00010000;
RAM_BYTES = DEFINED(RAM_BYTES) ? RAM_BYTES : 4096;
STACK_MIN = DEFINED(STACK_MIN) ? STACK_MIN : 512;

SECTIONS
{
  . = 0x00000000;
  .text : { *(.text.init) *(.text .text.*) }
  _etext = .;

  . = DATA_BASE;
  .data : {
    *(.rodata .rodata.* .srodata .srodata.*)
    *(.data .data.*)
    . = ALIGN(4);
    __global_pointer$ = . + 0x800;
    *(.sdata .sdata.*)
  }
  .bss (NOLOAD) : {
    . = ALIGN(4);
    __bss_start = .;
    *(.sbss .sbss.* .bss .bss.* COMMON)
    . = ALIGN(4);
    __bss_end = .;
  }
  _end = .;
  __stack_top = DATA_BASE + RAM_BYTES;

  /DISCARD/ : { *(.riscv.attributes) *(.comment) *(.note.*) *(.eh_frame*) }

  ASSERT(_etext <= RAM_BYTES, "code does not fit in instruction RAM (raise RAM_ADDR_WIDTH)")
  ASSERT(_end + STACK_MIN <= __stack_top, "data + bss + STACK_MIN do not fit in data RAM (raise RAM_ADDR_WIDTH)")
}
