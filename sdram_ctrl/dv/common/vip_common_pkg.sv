// vip_common_pkg: what every sdram_ctrl verification component shares: the random source
// (vip_rng, docs/uvm_qualification.md) and the mergeable coverage bins (cov_bins).
`timescale 1ns/1ps
package vip_common_pkg;
    `include "vip_rng.sv"
    `include "cov_bins.svh"
endpackage
