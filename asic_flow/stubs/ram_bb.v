// ram_bb.v -- black-box view of RV32IMC_Zicsr/src/ram.v for the ASIC flow: the same
// module name, parameters and ports with no body, read with read_slang
// --empty-blackboxes so that the 16 KB instruction RAM and 16 KB data RAM stay
// one instance, which synth.tcl then cuts out of the block as SRAM macros.
// Keep the port list in step with ram.v.
module ram #(
    parameter ADDR_WIDTH = 10,
    parameter DATA_WIDTH = 32,
    parameter INIT_HEX = "imem.hex",
    parameter DINIT_HEX = "none",
    parameter EN_DMA_PORT = 0
) (
    input  wire clk,
    input  wire ena,
    input  wire [ADDR_WIDTH-1:0] addra,
    output wire [DATA_WIDTH-1:0] douta,
    output wire readya,
    input  wire enb,
    input  wire web,
    input  wire [DATA_WIDTH/8-1:0] beb,
    input  wire [ADDR_WIDTH-1:0] addrb,
    input  wire [DATA_WIDTH-1:0] dinb,
    output wire [DATA_WIDTH-1:0] doutb,
    output wire readyb,
    input  wire enc,
    input  wire wec,
    input  wire [DATA_WIDTH/8-1:0] bec,
    input  wire [ADDR_WIDTH-1:0] addrc,
    input  wire [DATA_WIDTH-1:0] dinc,
    output wire [DATA_WIDTH-1:0] doutc
);
endmodule
