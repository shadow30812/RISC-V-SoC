/* rvsoc32.lds -- riscv-tests/debug programs on rv_fft_soc v2.3: the debugger's memory view (rv_debug spec 8.2).
   Code in instruction RAM at 0 (16 KB); everything loaded or stored, stack included, in data RAM at 0x0001_0000. */
OUTPUT_ARCH( "riscv" )
SECTIONS
{
  . = 0x00000000;
  .text : { *(.text.entry) *(.text) *(.text.*) }
  . = 0x00010000;
  .rodata : { *(.rodata .rodata.*) }
  .data : { *(.data .data.*) }
  .sdata : {
    __global_pointer$ = . + 0x800;
    *(.srodata.cst16) *(.srodata.cst8) *(.srodata.cst4) *(.srodata.cst2) *(.srodata*)
    *(.sdata .sdata.* .gnu.linkonce.s.*)
  }
  __bss_start = .;
  .sbss : { *(.sbss .sbss.* .gnu.linkonce.sb.*) *(.scommon) }
  .bss : { *(.bss .bss.*) }
  __bss_end = .;
  __malloc_start = .;
  . = . + 512;
  _end = .;
  ASSERT(_end <= 0x00014000, "data does not fit in the 16 KB data RAM")
}
