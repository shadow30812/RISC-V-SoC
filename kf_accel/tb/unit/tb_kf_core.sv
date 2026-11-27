// tb_kf_core.sv -- kf_accel Phase 4 block test: kf_core against python/kf_fixed.py.
//
// Replays a command file from python/gen_core_vectors.py (+vec=<file>): host writes that load the
// program, the descriptors, the exponents and the initial matrices; then per step the input words,
// a start, and the expected output words, matrices, exponents and counters. The model ran the
// microcode decoded from the same words, so a pass means the RTL executed the model's program
// bit for bit. s_tvalid and m_tready are randomly throttled (+stall=<percent>, default 30).
// Prints STATS with the cycles of the last step, which Phase 5 compares with kf_program.cost.
// H <hash> (the long runs, python/gen_core_long.py): read every valid descriptor's exponent and
// elements through the host port, in id order, row-major, and compare their FNV-1a hash (over
// 32-bit words) with the model's: the whole state after every step for one command line.
`default_nettype none

module tb_kf_core #(parameter int W = 18, parameter int LANES = 4, parameter int DEPTH = 256);
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic rst_n = 1'b0;

  logic start, busy, done, sat_clear, diverged, bad_program, bad_input;
  logic [2:0] flags_clear;
  logic signed [7:0] out_exp;
  logic [31:0] step_count, sat_count, cycles_last, div_cause;
  logic h_req, h_we, h_ack, h_err;
  logic [11:0] h_addr;
  logic [31:0] h_wdata, h_rdata;
  logic [31:0] s_tdata, m_tdata;
  logic s_tvalid, s_tlast, s_tready, m_tvalid, m_tlast, m_tready;

  kf_core #(.W(W), .LANES(LANES), .DEPTH(DEPTH)) dut (
    .clk, .rst_n, .start, .busy, .done, .out_exp, .step_count, .sat_count, .sat_clear, .cycles_last,
    .diverged, .div_cause, .bad_program, .bad_input, .flags_clear,
    .h_req, .h_we, .h_addr, .h_wdata, .h_ack, .h_err, .h_rdata,
    .s_tdata, .s_tvalid, .s_tlast, .s_tready, .m_tdata, .m_tvalid, .m_tlast, .m_tready);

  int errors, n_reads, n_out, n_steps, n_cyc, n_dir, n_hash, stall;
  logic [32:0] inq [$];      // {last, data}
  logic [32:0] outq [$];
  int unsigned rng = 32'h1234_5678;
  function automatic int unsigned rnd();
    rng = rng * 1103515245 + 12345;
    return rng >> 8;
  endfunction

  // s_axis driver: back-to-back words when not stalling; a presented word is held until accepted
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s_tvalid <= 1'b0; s_tlast <= 1'b0;
    end else if (!s_tvalid || s_tready) begin
      if (inq.size() > 0 && (rnd() % 100 >= stall)) begin
        logic [32:0] wv;
        wv = inq.pop_front();
        s_tdata <= wv[31:0]; s_tlast <= wv[32]; s_tvalid <= 1'b1;
      end else begin s_tvalid <= 1'b0; s_tlast <= 1'b0; end
    end
  end

  // m_axis monitor
  always_ff @(posedge clk) begin
    if (!rst_n) m_tready <= 1'b0;
    else m_tready <= (rnd() % 100 >= stall);
    if (rst_n && m_tvalid && m_tready) begin
      logic [32:0] e;
      n_out++;
      if (outq.size() == 0) begin
        errors++;
        if (errors <= 20) $display("[FAIL] unexpected output word %h", m_tdata);
      end else begin
        e = outq.pop_front();
        if (m_tdata !== e[31:0] || m_tlast !== e[32]) begin
          errors++;
          if (errors <= 20) $display("[FAIL] step %0d output %h last %0d, model %h last %0d", n_steps, m_tdata, m_tlast,
                                     e[31:0], e[32]);
        end
      end
    end
  end

  task automatic host(input logic we, input logic [11:0] a, input logic [31:0] d, output logic [31:0] q);
    @(negedge clk);
    h_req = 1'b1; h_we = we; h_addr = a; h_wdata = d;
    @(negedge clk);
    h_req = 1'b0;
    while (!h_ack) @(negedge clk);
    q = h_rdata;
  endtask

  task automatic check(input string what, input logic [31:0] got, input logic [31:0] exp);
    n_dir++;
    if (got !== exp) begin
      errors++;
      if (errors <= 20) $display("[FAIL] step %0d: %s = %h, expected %h", n_steps, what, got, exp);
    end
  endtask

  function automatic logic [31:0] fnv(input logic [31:0] h, input logic [31:0] w);
    return (h ^ w) * 32'd16777619;
  endfunction

  task automatic state_hash(output logic [31:0] h);
    logic [31:0] dq, q;
    h = 32'h811c9dc5;
    for (int id = 0; id < 32; id++) begin
      host(1'b0, 12'h040 + 12'(id), '0, dq);
      if (dq[12]) begin
        host(1'b0, 12'h060 + 12'(id), '0, q);
        h = fnv(h, q);
        for (int i = 0; i <= int'(dq[21:19]); i++)
          for (int k = 0; k <= int'(dq[18:16]); k++) begin
            host(1'b0, 12'h800 + 12'(id * 64 + i * 8 + k), '0, q);
            h = fnv(h, q);
          end
      end
    end
  endtask

  string fvec, line, cmd;
  initial begin
    int fd, r, t;
    logic [31:0] a, d, q, d2;
    int i1, i2;
    if (!$value$plusargs("vec=%s", fvec)) fvec = "build/vectors/core_cartpole_l4.txt";
    if (!$value$plusargs("stall=%d", stall)) stall = 30;
    start = 0; sat_clear = 0; flags_clear = '0; out_exp = '0; h_req = 0; h_we = 0; h_addr = '0; h_wdata = '0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    fd = $fopen(fvec, "r");
    if (fd == 0) begin $display("[FAIL] cannot open %s", fvec); errors++; end
    while (fd != 0 && $fgets(line, fd)) begin
      if (line.len() < 1 || line[0] == "#") continue;
      cmd = line.substr(0, 0);
      case (cmd)
        "K": begin
          @(negedge clk); sat_clear = 1; flags_clear = '1;
          @(negedge clk); sat_clear = 0; flags_clear = '0;
        end
        "X": begin r = $sscanf(line, "X %d", i1); out_exp = 8'(i1); end
        "W": begin r = $sscanf(line, "W %h %h", a, d); host(1'b1, a[11:0], d, q); end
        "R": begin
          r = $sscanf(line, "R %h %h", a, d);
          host(1'b0, a[11:0], '0, q);
          n_reads++;
          if (q !== d) begin
            errors++;
            if (errors <= 20) $display("[FAIL] step %0d read %h: %h, model %h", n_steps, a, q, d);
          end
        end
        "U": begin r = $sscanf(line, "U %h %d", d, i1); inq.push_back({i1[0], d}); end
        "O": begin r = $sscanf(line, "O %h %d", d, i1); outq.push_back({i1[0], d}); end
        "S": begin
          @(negedge clk); start = 1;
          @(negedge clk); start = 0;
          t = 0;
          while (!done) begin @(negedge clk); t++; if (t > 200000) begin $display("[FAIL] step timeout"); $finish; end end
          n_steps++;
          // the last output beats may still be in flight
          t = 0;
          while (outq.size() != 0 && t < 1000) begin @(negedge clk); t++; end
          if (outq.size() != 0) begin errors++; $display("[FAIL] step %0d: %0d output words missing", n_steps, outq.size()); outq.delete(); end
          if (bad_program || bad_input) begin
            errors++;
            if (errors <= 20) $display("[FAIL] step %0d: bad_program %0d bad_input %0d", n_steps, bad_program, bad_input);
          end
        end
        "C": begin
          r = $sscanf(line, "C %h %d", d, i1);
          if (sat_count !== d || diverged !== i1[0]) begin
            errors++;
            if (errors <= 20) $display("[FAIL] step %0d: sat_count %0d diverged %0d, model %0d %0d", n_steps, sat_count,
                                       diverged, d, i1);
          end
        end
        "Y": begin
          r = $sscanf(line, "Y %d", i1);
          if (stall == 0) begin
            n_cyc++;
            if (cycles_last != 32'(i1)) begin
              errors++;
              if (errors <= 20) $display("[FAIL] step %0d: %0d cycles, cost_rtl %0d", n_steps, cycles_last, i1);
            end
          end
        end
        "H": begin
          r = $sscanf(line, "H %h", d);
          state_hash(q);
          n_hash++;
          if (q !== d) begin
            errors++;
            if (errors <= 20) $display("[FAIL] step %0d: state hash %h, model %h", n_steps, q, d);
          end
        end
        // directed checks (python/gen_core_directed.py)
        "N": begin r = $sscanf(line, "N %d", i1); check("step_count", step_count, 32'(i1)); end
        "P": begin r = $sscanf(line, "P %d", i1); check("bad_program", 32'(bad_program), 32'(i1)); end
        "B": begin r = $sscanf(line, "B %d", i1); check("bad_input", 32'(bad_input), 32'(i1)); end
        "D": begin r = $sscanf(line, "D %h", d); check("div_cause", div_cause, d); end
        "E": begin
          r = $sscanf(line, "E %h %d", a, i1);
          host(1'b0, a[11:0], '0, q);
          check("h_err", 32'(h_err), 32'(i1));
        end
        "Z": begin
          // start a step, and while it runs: write UCODE[0] and DESC[0] (ignored), read a matrix (0)
          r = $sscanf(line, "Z %h", a);
          @(negedge clk); start = 1;
          @(negedge clk); start = 0;
          host(1'b1, 12'h080, 32'hFFFF_FFFF, q);
          host(1'b1, 12'h040, 32'h0, q);
          host(1'b0, a[11:0], '0, q);
          check("matrix read while busy", q, 32'h0);
          check("busy during the step", 32'(busy), 32'h1);
          t = 0;
          while (!done) begin @(negedge clk); t++; if (t > 200000) begin $display("[FAIL] step timeout"); $finish; end end
          n_steps++;
          t = 0;
          while (outq.size() != 0 && t < 1000) begin @(negedge clk); t++; end
        end
        "G": begin   // start and wait, no checks of the flags (a step expected to be rejected or to flag)
          @(negedge clk); start = 1;
          @(negedge clk); start = 0;
          t = 0;
          while (!done) begin @(negedge clk); t++; if (t > 200000) begin $display("[FAIL] step timeout"); $finish; end end
          t = 0;
          while (outq.size() != 0 && t < 1000) begin @(negedge clk); t++; end
          if (outq.size() != 0) begin errors++; $display("[FAIL] %0d output words missing", outq.size()); outq.delete(); end
          n_steps++;
        end
        default: begin $display("[FAIL] bad command: %s", line); errors++; end
      endcase
    end
    if (fd != 0) $fclose(fd);
    $display("STATS steps=%0d reads=%0d outputs=%0d cycle_checks=%0d directed=%0d hashes=%0d cycles_last_step=%0d check_failures=%0d",
             n_steps, n_reads, n_out, n_cyc, n_dir, n_hash, cycles_last, errors);
    $display("RESULT: %s", errors == 0 ? "PASS" : "FAIL");
    $finish;
  end
endmodule

`default_nettype wire
