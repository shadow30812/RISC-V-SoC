// axi4_pkg: the AXI4 verification IP (agent, sequences), written from the AXI4 specification.
`timescale 1ns/1ps
package axi4_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import vip_common_pkg::*;
    `include "axi4_item.svh"
    `include "axi4_cfg.svh"
    `include "axi4_master_driver.svh"
    `include "axi4_slave_driver.svh"
    `include "axi4_monitor.svh"
    `include "axi4_cov.svh"
    `include "axi4_agent.svh"
    `include "axi4_seq_lib.svh"
endpackage
