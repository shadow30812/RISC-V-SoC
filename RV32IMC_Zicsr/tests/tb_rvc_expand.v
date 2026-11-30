`timescale 1ns / 1ps

// Exhaustive dump of src/rvc_expand.v: one line "<c> <inst> <illegal>" (hex)
// for every 16-bit value with bits 1:0 != 11 (49152 lines), for
// tests/rvc_expand_check.py to compare against iss.expand_c and GNU objdump.
module tb_rvc_expand;
  reg  [15:0] c;
  wire [31:0] inst;
  wire        illegal;
  integer k, fd;
  reg [1023:0] out_file;

  rvc_expand dut (.c(c), .inst(inst), .illegal(illegal));

  initial begin
    if (!$value$plusargs("out=%s", out_file)) begin
      $display("usage: +out=<file>");
      $finish;
    end
    fd = $fopen(out_file, "w");
    for (k = 0; k < 65536; k = k + 1) begin
      c = k;
      #1;
      if (c[1:0] != 2'b11) $fdisplay(fd, "%h %h %0d", c, inst, illegal);
    end
    $fclose(fd);
    $finish;
  end
endmodule
