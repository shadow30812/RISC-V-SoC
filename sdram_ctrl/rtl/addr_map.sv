// addr_map: byte offset in the device -> bank, row, column (docs/design.md 6; ADDR_MAP.MAP).
//
// b is the offset in DQ-width units (half-words on x16, words on x32); the column is b[8:0] in every
// mapping (a row holds 512 columns):
//   0 row-bank-column   bank = b[10:9]             row = b[23:11]
//   1 bank-row-column   bank = b[23:22]            row = b[21:9]
//   2 bank XOR          bank = b[10:9] ^ b[12:11]  row = b[23:11]
//   3 reserved, behaves as 0
`default_nettype none

module addr_map #(
    parameter int DQ_WIDTH = 16
) (
    input  wire logic [25:0] off,       // byte offset from BASE (x16 uses [24:0])
    input  wire logic [1:0]  map,
    output logic [1:0]       bank,
    output logic [12:0]      row,
    output logic [8:0]       col
);
    logic [23:0] b;
    assign b = (DQ_WIDTH == 16) ? off[24:1] : off[25:2];

    always_comb begin
        col = b[8:0];
        case (map)
            2'd1: begin bank = b[23:22]; row = b[21:9]; end
            2'd2: begin bank = b[10:9] ^ b[12:11]; row = b[23:11]; end
            default: begin bank = b[10:9]; row = b[23:11]; end
        endcase
    end

    wire unused_off = (DQ_WIDTH == 16) ? off[25] ^ off[0] : off[1] ^ off[0];
endmodule

`default_nettype wire
