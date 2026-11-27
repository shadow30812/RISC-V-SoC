// sdram_agent_pkg: the SDRAM pin agent (passive monitor and the independent timing checker), written
// from the Micron 256Mb SDR data sheet; the pin driver exists only for the checker self-test.
`timescale 1ns/1ps
package sdram_agent_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import vip_common_pkg::*;
    `include "sdram_part.svh"
    `include "sdram_cmd.svh"
    `include "sdram_monitor.svh"
    `include "sdram_timing_checker.svh"
    `include "sdram_pin_driver.svh"
endpackage
