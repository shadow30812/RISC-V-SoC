# Projects 3a / 4: rv32i_core v2.0 zicsr_mc (precise traps, M, C; default caches: the CoreMark 1.810 build)
set files     [lmap f {rv32i_core fetch decode execute memory writeback hazard regfile icache dcache csr muldiv rvc_expand axi4_ram_port} {string cat RV32IMC_Zicsr/src/$f.v}]
lappend files asic_flow/stubs/ram_bb.v   ;# ram.v as a black box (see the stub)
set top       rv32i_core
set generics  {-G RAM_ADDR_WIDTH=12 -G TRAP_MODE="precise" -G EN_M=1 -G EN_C=1 -G INIT_HEX="none"}
set slang_opts {--empty-blackboxes}
set macro_sel ""
# the main memory module, cut out whole: 16 KB instruction RAM (read-only port A)
# and 16 KB data RAM (read/write port B with byte enables; DMA port C unused, EN_DMA_PORT = 0)
set macro_modules {{ram 2 4096 32 262144}}   ;# module, macros, words, width, total bits
set abc_period_ns 15.0
set clocks    {{clk clk 15.0}}
set core_util 40
