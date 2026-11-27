// frame_generator.sv -- loads a Python-generated vector set (run_reference.py)
// and hands frames to the stream driver.
//
// Files read from +vec=<dir>:
//   stim.hex       {sof[33], tlast[32], im[31:16], re[15:0]} per input beat
//   shifts.hex     OUT_SHIFT per frame
//   exp.hex        {tlast[32], im[31:16], re[15:0]} per expected output beat
//   exp_stats.hex  {peak_exp[31:24], sat_count[23:0]} per frame
// Counts come from plusargs written by the runner from meta.json:
//   +n_stim +n_exp +n_frames

module frame_generator #(
  parameter int MAX_BEATS  = 1 << 20,
  parameter int MAX_FRAMES = 1 << 14
) ();
  string vec;
  int    n_stim = 0, n_exp = 0, n_frames = 0;
  logic [33:0] stim      [MAX_BEATS];
  logic [3:0]  shifts    [MAX_FRAMES];
  logic [32:0] exp_beats [MAX_BEATS];
  logic [31:0] exp_stats [MAX_FRAMES];
  int          frame_first_beat [MAX_FRAMES];   // stim index of each frame's sof

  function automatic bit load();
    if (!$value$plusargs("vec=%s", vec)) begin
      $display("frame_generator: +vec=<dir> missing");
      return 1'b0;
    end
    void'($value$plusargs("n_stim=%d", n_stim));
    void'($value$plusargs("n_exp=%d", n_exp));
    void'($value$plusargs("n_frames=%d", n_frames));
    if (n_stim > MAX_BEATS || n_exp > MAX_BEATS || n_frames > MAX_FRAMES) begin
      $display("frame_generator: vector set too large");
      return 1'b0;
    end
    $readmemh({vec, "/stim.hex"}, stim, 0, n_stim - 1);
    $readmemh({vec, "/shifts.hex"}, shifts, 0, n_frames - 1);
    $readmemh({vec, "/exp.hex"}, exp_beats, 0, n_exp - 1);
    $readmemh({vec, "/exp_stats.hex"}, exp_stats, 0, n_frames - 1);
    begin
      int f = 0;
      for (int i = 0; i < n_stim; i++) begin
        if (stim[i][33]) begin
          frame_first_beat[f] = i;
          f++;
        end
      end
      if (f != n_frames) begin
        $display("frame_generator: %0d sof markers but %0d frames", f, n_frames);
        return 1'b0;
      end
    end
    return 1'b1;
  endfunction
endmodule : frame_generator
