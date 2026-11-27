// test-defines.v: stand-in for the ORPSoC file that Micron's MT48LC16M16A2 model (as distributed with
// OpenCores ORPSoC, third_party/micron_sdram/mt48lc16m16a2.v) includes. The model reads only two optional
// switches from it, INIT_CLEAR_MEM_BANKS (zero the arrays at time 0) and PRELOAD_RAM (load sram.vmem);
// both stay undefined here, so the model starts with unknown contents, as a real device does.
