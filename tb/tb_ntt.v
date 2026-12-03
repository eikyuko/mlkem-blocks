// Combined butterfly in a 256-point NTT / inverse NTT (Verilog-2005).
// Compile: -DDUT=<module> -DZET=\"zetas_<tag>.hex\" -Ptb_ntt.INV=0|1 -Ptb_ntt.PIPE=0|1|2 [-Ptb_ntt.BAD_I=<1..127>]
// The vector files are given as -DPIN=\"...\" -DPOUT=\"...\" (input and expected polynomials, 100 each).
// INV=0: Algorithm 9 (mode=0, u=f[j], v=f[j+len]). INV=1: Algorithm 10 (mode=1, u=f[j], v=f[j+len], i counts down from 127);
// the testbench applies the final multiplication by 128^-1 = 3303 itself.
// The butterfly is fed once and read PIPE clocks later. BAD_I != 0 adds 1 to that zeta (wr) as a control.
`timescale 1ns/1ps
module tb_ntt;
  parameter NPOLY = 100;
  parameter PIPE = 0;
  parameter INV = 0;
  parameter BAD_I = 0;
  localparam Q = 3329;
  reg [11:0] pin  [0:256*NPOLY-1];
  reg [11:0] pout [0:256*NPOLY-1];
  reg [11:0] zet  [0:127];
  reg [11:0] f [0:255];
  reg clk, rst_n, mode;
  reg [11:0] u, v, wr;
  wire [11:0] x, y;
  integer p, k, len, start, j, i, bad, firstp, sc, t;

  `DUT #(.PIPE(PIPE)) dut(.clk(clk), .rst_n(rst_n), .mode(mode), .u(u), .v(v), .wr(wr), .x(x), .y(y));

  task fly; begin
    #1;
    for (t = 0; t < PIPE; t = t + 1) begin clk = 1; #1; clk = 0; #1; end
  end endtask

  initial begin
    $readmemh(`PIN, pin); $readmemh(`POUT, pout);
    $readmemh(`ZET, zet);
    if (BAD_I != 0) zet[BAD_I] = (zet[BAD_I] + 1) % Q;
    bad = 0; firstp = -1;
    clk = 0; rst_n = 0; mode = INV; u = 0; v = 0; wr = 0;
    #1 clk = 1; #1 clk = 0; #1 clk = 1; #1 clk = 0; rst_n = 1;
    for (p = 0; p < NPOLY; p = p + 1) begin
      for (k = 0; k < 256; k = k + 1) f[k] = pin[256*p+k];
      if (!INV) begin
        i = 1; len = 128;
        while (len >= 2) begin
          start = 0;
          while (start < 256) begin
            wr = zet[i]; i = i + 1;
            for (j = start; j < start + len; j = j + 1) begin
              u = f[j]; v = f[j+len]; fly;
              f[j] = x; f[j+len] = y;
            end
            start = start + 2*len;
          end
          len = len / 2;
        end
      end else begin
        i = 127; len = 2;
        while (len <= 128) begin
          start = 0;
          while (start < 256) begin
            wr = zet[i]; i = i - 1;
            for (j = start; j < start + len; j = j + 1) begin
              u = f[j]; v = f[j+len]; fly;
              f[j] = x; f[j+len] = y;
            end
            start = start + 2*len;
          end
          len = len * 2;
        end
        for (k = 0; k < 256; k = k + 1) f[k] = (f[k] * 3303) % Q;
      end
      for (k = 0; k < 256; k = k + 1) begin
        if (f[k] !== pout[256*p+k]) begin
          if (firstp < 0) begin
            firstp = p;
            $display("first mismatch poly %0d coeff %0d: got %0d want %0d", p, k, f[k], pout[256*p+k]);
          end
          bad = bad + 1;
        end
      end
    end
    if (bad == 0) $display("PASS n=%0d", NPOLY);
    else          $display("FAIL n=%0d", bad);
    $finish;
  end
endmodule
