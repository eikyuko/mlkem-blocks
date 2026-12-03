// Flat testbench for the combined CT / GS butterfly (Verilog-2005).
// Compile: -DDUT=<module> -DVEC=\"<tag>_ct.hex\" -Ptb_bfly.MODE=0|1 -Ptb_bfly.PIPE=0|1|2
// One vector line = u v wr x y. One vector enters per clock; the output is compared PIPE clocks later,
// so throughput 1 is checked as well. With PIPE > 0 the reset behaviour is checked first.
`timescale 1ns/1ps
module tb_bfly;
  parameter N = 100064;
  parameter PIPE = 0;
  parameter MODE = 0;
  reg [11:0] mem [0:5*N-1];
  reg clk, rst_n, mode;
  reg [11:0] u, v, wr;
  wire [11:0] x, y;
  integer i, k, bad, first, rbad;
  reg [11:0] x0, y0;

  `DUT #(.PIPE(PIPE)) dut(.clk(clk), .rst_n(rst_n), .mode(mode), .u(u), .v(v), .wr(wr), .x(x), .y(y));

  task tick; begin clk = 1; #1; clk = 0; #1; end endtask

  task chk(input integer j);
    begin
      if (x !== mem[5*j+3] || y !== mem[5*j+4]) begin
        if (first < 0) begin
          first = j;
          $display("first mismatch line %0d: u=%0d v=%0d wr=%0d got x=%0d y=%0d want x=%0d y=%0d",
                   j+1, mem[5*j], mem[5*j+1], mem[5*j+2], x, y, mem[5*j+3], mem[5*j+4]);
        end
        bad = bad + 1;
      end
    end
  endtask

  initial begin
    $readmemh(`VEC, mem);
    bad = 0; first = -1; rbad = 0;
    clk = 0; mode = MODE; u = 0; v = 0; wr = 0;
    rst_n = 0;
    tick; tick;
    if (PIPE > 0) begin
      // during reset the outputs must not depend on the inputs (the registers are 0)
      u = 12'd1234; v = 12'd77; wr = 12'd999; tick; x0 = x; y0 = y;
      u = 12'd5; v = 12'd3000; wr = 12'd2; tick;
      if (x !== x0 || y !== y0) rbad = 1;
    end
    rst_n = 1;
    for (i = 0; i < N + PIPE; i = i + 1) begin
      if (i < N) begin u = mem[5*i]; v = mem[5*i+1]; wr = mem[5*i+2]; end
      else begin u = 0; v = 0; wr = 0; end
      #1;
      if (PIPE == 0) chk(i);
      else if (i >= PIPE) chk(i - PIPE);
      tick;
    end
    if (bad == 0 && rbad == 0) $display("PASS n=%0d", N);
    else $display("FAIL n=%0d reset_bad=%0d", bad, rbad);
    $finish;
  end
endmodule
