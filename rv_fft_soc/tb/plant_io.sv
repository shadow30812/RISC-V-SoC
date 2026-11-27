// plant_io.sv -- the cart-pole plant on the SoC's bus, simulation only (docs/kf_integration.md section 5).
//
// Instantiated by soc_top as slave [11] (0x8009_0000) only when SOC_PLANT_IO is defined, which only the
// testbench does. Never synthesized: it integrates in `real`.
//
//   0x00 CONTROL  W  write 1: integrate one sample period with the actuator value, then sample the sensors
//   0x04 STEPS    R  sample periods integrated since reset
//   0x08 Z0       R  cart position measurement, a sensor word (LSB 2^EZ0, 18-bit saturated, sign-extended)
//   0x0C Z1       R  pole angle measurement, likewise with LSB 2^EZ1
//   0x10 U        RW force on the cart, a signed word with LSB 2^EU (held over the period: zero-order hold)
//   0x14 STATUS   R  bit 0 FALLEN: |theta| exceeded THETA_LIMIT after some step
//   anything else: SLVERR
//
// Dynamics: PyControls' pendulum_dynamics (modules/physics_engine.py) with PENDULUM_PARAMS, fixed-step RK4
// (rk4_fixed_step) over DT, then the process noise w_k is added. Sensors: z = (x, theta) + v_k, rounded
// half to even to the sensor LSB and saturated to 18 bits.
//
// +plant_noise=<file> (sw/gen_kf.py): line 1 "EZ0 EZ1 EU STEPS", then 4 hex doubles (x0), then per sample
// 6 hex doubles: v0 v1 (the sensor noise read at that sample) and w0..w3 (the process noise added after it).
// Without the file the plant starts at x0 = (0, 0, 0.1, 0) with no noise.
// +plant_log=<file>: one line per CONTROL write: k, x_k (4), the sensor words read at k, the force word,
// all doubles as hex, so scripts/kf_check_loop.py can recompute the run exactly.

`default_nettype none

module plant_io (
  input  wire logic        clk,
  input  wire logic        rst_n,
  input  wire logic [15:0] s_axil_awaddr,
  input  wire logic [2:0]  s_axil_awprot,
  input  wire logic        s_axil_awvalid,
  output logic             s_axil_awready,
  input  wire logic [31:0] s_axil_wdata,
  input  wire logic [3:0]  s_axil_wstrb,
  input  wire logic        s_axil_wvalid,
  output logic             s_axil_wready,
  output logic [1:0]       s_axil_bresp,
  output logic             s_axil_bvalid,
  input  wire logic        s_axil_bready,
  input  wire logic [15:0] s_axil_araddr,
  input  wire logic [2:0]  s_axil_arprot,
  input  wire logic        s_axil_arvalid,
  output logic             s_axil_arready,
  output logic [31:0]      s_axil_rdata,
  output logic [1:0]       s_axil_rresp,
  output logic             s_axil_rvalid,
  input  wire logic        s_axil_rready
);
  // PyControls PENDULUM_PARAMS and the sample period of the study (kf_accel/python/kf_systems.py cartpole)
  localparam real M = 1.0, MP = 0.1, L = 0.5, B = 0.05, G = 9.81, DT = 0.01, THETA_LIMIT = 0.5;

  logic        wr_req, wr_ack, wr_err, rd_req, rd_ack, rd_err;
  logic [15:0] wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;
  logic [3:0]  wr_strb;
  axi_lite_slave #(.ADDR_W(16), .DATA_W(32)) u_axil (
    .clk, .rst_n,
    .s_axil_awaddr, .s_axil_awprot, .s_axil_awvalid, .s_axil_awready, .s_axil_wdata, .s_axil_wstrb,
    .s_axil_wvalid, .s_axil_wready, .s_axil_bresp, .s_axil_bvalid, .s_axil_bready, .s_axil_araddr,
    .s_axil_arprot, .s_axil_arvalid, .s_axil_arready, .s_axil_rdata, .s_axil_rresp, .s_axil_rvalid,
    .s_axil_rready,
    .wr_req, .wr_addr, .wr_data, .wr_strb, .wr_ack, .wr_err, .rd_req, .rd_addr, .rd_ack, .rd_data, .rd_err);

  // ---------------------------------------------------------------- the model (simulation only)
  real    x[4];
  real    noise[$];                   // v0 v1 w0 w1 w2 w3 per sample
  int     ez0, ez1, eu, n_noise;
  int     steps;
  logic signed [31:0] u_word, z0_word, z1_word;
  logic   fallen;
  int     flog;

  function automatic void deriv(input real s[4], input real f, output real d[4]);
    real st, ct, den;
    st = $sin(s[2]);
    ct = $cos(s[2]);
    den = M + MP * (1.0 - ct ** 2);
    d[0] = s[1];
    d[1] = (f + MP * L * s[3] ** 2 * st - MP * G * st * ct) / den;
    d[2] = s[3];
    d[3] = ((M + MP) * G * st - ct * (f + MP * L * s[3] ** 2 * st) - (M + MP) * B * s[3] / (MP * L)) / (L * den);
  endfunction

  // the same operation order as PyControls' rk4_fixed_step: x + (dt / 6) (k1 + 2 k2 + 2 k3 + k4)
  function automatic void rk4(inout real s[4], input real f);
    real k1[4], k2[4], k3[4], k4[4], t[4];
    deriv(s, f, k1);
    for (int i = 0; i < 4; i++) t[i] = s[i] + 0.5 * DT * k1[i];
    deriv(t, f, k2);
    for (int i = 0; i < 4; i++) t[i] = s[i] + 0.5 * DT * k2[i];
    deriv(t, f, k3);
    for (int i = 0; i < 4; i++) t[i] = s[i] + DT * k3[i];
    deriv(t, f, k4);
    for (int i = 0; i < 4; i++) s[i] = s[i] + (DT / 6.0) * (k1[i] + 2.0 * k2[i] + 2.0 * k3[i] + k4[i]);
  endfunction

  // value / 2^e rounded half to even, saturated to 18 bits (an ADC with LSB 2^e)
  function automatic logic signed [31:0] sensor(input real v, input int e);
    real r, fl, d;
    longint q;
    r  = v * (2.0 ** (-e));
    fl = $floor(r);
    d  = r - fl;
    q  = longint'(fl);
    if (d > 0.5 || (d == 0.5 && (q % 2 != 0))) q = q + 1;
    if (q > 131071) q = 131071;
    if (q < -131072) q = -131072;
    return 32'(q);
  endfunction

  function automatic real nz(input int k, input int j);
    return (6 * k + j < n_noise) ? noise[6 * k + j] : 0.0;
  endfunction


  initial begin
    string fn;
    int fd, r, ns;
    logic [63:0] hv;
    x = '{0.0, 0.0, 0.1, 0.0};
    ez0 = -16; ez1 = -16; eu = -12; n_noise = 0; flog = 0;
    if ($value$plusargs("plant_noise=%s", fn)) begin
      fd = $fopen(fn, "r");
      if (fd == 0) $fatal(1, "plant_io: cannot open %s", fn);
      r = $fscanf(fd, "%d %d %d %d", ez0, ez1, eu, ns);
      for (int i = 0; i < 4; i++) begin r = $fscanf(fd, "%h", hv); x[i] = $bitstoreal(hv); end
      while ($fscanf(fd, "%h", hv) == 1) noise.push_back($bitstoreal(hv));
      n_noise = noise.size();
      $fclose(fd);
      if (n_noise != 6 * ns) $fatal(1, "plant_io: %s has %0d noise values, header says %0d samples", fn, n_noise, ns);
    end
    if ($value$plusargs("plant_log=%s", fn)) begin
      flog = $fopen(fn, "w");
      if (flog == 0) $fatal(1, "plant_io: cannot open %s", fn);
    end
  end

  // ---------------------------------------------------------------- registers
  always_comb begin
    wr_ack = wr_req; rd_ack = rd_req;
    wr_err = wr_req && !(wr_addr == 16'h00 || wr_addr == 16'h10);
    rd_err = 1'b0;
    case (rd_addr)
      16'h04: rd_data = 32'(steps);
      16'h08: rd_data = z0_word;
      16'h0C: rd_data = z1_word;
      16'h10: rd_data = u_word;
      16'h14: rd_data = {31'b0, fallen};
      default: begin rd_data = '0; rd_err = rd_req; end
    endcase
  end

  // x (real) is the model's state, updated here only; the registers are flops
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      steps <= 0; u_word <= '0; fallen <= 1'b0;
      z0_word <= sensor(x[0] + nz(0, 0), ez0);
      z1_word <= sensor(x[2] + nz(0, 1), ez1);
    end else if (wr_req && !wr_err) begin
      if (wr_addr == 16'h10) u_word <= wr_data;
      else if (wr_data[0]) begin
        real f;
        f = $itor($signed(u_word)) * (2.0 ** eu);
        if (flog != 0)
          $fdisplay(flog, "%0d %h %h %h %h %0d %0d %0d", steps, $realtobits(x[0]), $realtobits(x[1]),
                    $realtobits(x[2]), $realtobits(x[3]), z0_word, z1_word, $signed(u_word));
        rk4(x, f);
        for (int i = 0; i < 4; i++) x[i] = x[i] + nz(steps, 2 + i);
        if (x[2] > THETA_LIMIT || x[2] < -THETA_LIMIT) fallen <= 1'b1;
        steps <= steps + 1;
        // the next period's sensors, with that period's noise
        z0_word <= sensor(x[0] + nz(steps + 1, 0), ez0);
        z1_word <= sensor(x[2] + nz(steps + 1, 1), ez1);
      end
    end
  end

  final if (flog != 0) $fclose(flog);

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{wr_strb};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule

`default_nettype wire
