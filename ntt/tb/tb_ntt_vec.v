// tb_ntt_vec: vector test of mlkem_ntt_core (direct core ports, behavioural memory banks).
//   Parameters (set with -G / -P): NBF LR PIPE ROMCASE NC (number of cases).
//   Files read from the current directory ($readmemh format, one 24 bit word per entry, word w = {x[2w+1], x[2w]}):
//     vec_in.hex   NC * 384 words: f, g, a of every case (slot 0 = f, slot 1 = g, slot 2 = a)
//     vec_exp.hex  NC * 896 words: per case the expected results NTT(f), INTT(f), INTT_M(f), BCM(f,g), ACC(a,f,g), CMUL(f), f*g
//   Per case it runs, with the memory loaded through a backdoor:
//     NTT 0->3, INTT 0->3, INTT_M 0->3, BCM 0,1->3, ACC 0,1->2 (slot 2 accumulates), CMUL 0->3
//     and the program NTT 0->0, NTT 1->1, BCM 0,1->3, INTT_M 3->3 (slot 3 = f*g)
//   It also counts the busy cycles of every command.
//   Output lines (the python driver parses them):
//     CYC NTT <n> INTT <n> INTT_M <n> BCM <n> ACC <n> CMUL <n>     busy cycles of the first case
//     CYCVAR <n>                                                   number of commands whose busy cycles differ from the first case
//     BAD ntt <n> intt <n> inttm <n> bcm <n> acc <n> cmul <n> prog <n>   number of cases with a wrong result per command
//     ERR <n>                                                      number of err pulses seen (must be 0)
//     END <NC>
`timescale 1ns/1ps
module tb_ntt_vec;
  parameter NBF = 1;
  parameter LR = 1;
  parameter PIPE = 0;
  parameter ROMCASE = 0;
  parameter NC = 4;
  localparam SW = 2;
  localparam AW = SW + 6;

  reg clk = 1'b0;
  reg rst_n = 1'b0;
  reg start = 1'b0;
  reg [2:0] cmd = 3'd0;
  reg [SW-1:0] src_a = 0, src_b = 0, dst = 0;
  wire busy, done, err;
  wire b0_req, b0_we, b0_wreq, b1_req, b1_we, b1_wreq;
  wire [AW-1:0] b0_addr, b0_waddr, b1_addr, b1_waddr;
  wire [23:0] b0_wdata, b1_wdata, b0_rdata, b1_rdata;

  mlkem_ntt_core #(.NBF(NBF), .LR(LR), .PIPE(PIPE), .NSLOT(4), .ROMCASE(ROMCASE)) dut(
    .clk(clk), .rst_n(rst_n), .start(start), .cmd(cmd), .src_a(src_a), .src_b(src_b), .dst(dst),
    .busy(busy), .done(done), .err(err),
    .b0_req(b0_req), .b0_we(b0_we), .b0_addr(b0_addr), .b0_wdata(b0_wdata), .b0_rdata(b0_rdata), .b0_wreq(b0_wreq), .b0_waddr(b0_waddr),
    .b1_req(b1_req), .b1_we(b1_we), .b1_addr(b1_addr), .b1_wdata(b1_wdata), .b1_rdata(b1_rdata), .b1_wreq(b1_wreq), .b1_waddr(b1_waddr));
  mlkem_ntt_mem #(.LR(LR), .DUAL(NBF == 2), .DEPTH(256)) mem0(.clk(clk), .req(b0_req), .we(b0_we), .addr(b0_addr),
    .wreq(b0_wreq), .waddr(b0_waddr), .wdata(b0_wdata), .rdata(b0_rdata));
  mlkem_ntt_mem #(.LR(LR), .DUAL(NBF == 2), .DEPTH(256)) mem1(.clk(clk), .req(b1_req), .we(b1_we), .addr(b1_addr),
    .wreq(b1_wreq), .waddr(b1_waddr), .wdata(b1_wdata), .rdata(b1_rdata));

  always #5 clk = ~clk;

  reg [23:0] vin [0:NC*384-1];
  reg [23:0] vexp [0:NC*896-1];
  integer cyc, nerr, cycvar, c, w, k;
  integer first [0:5];
  integer bad [0:6];
  integer nb;

  always @(posedge clk) begin
    if (busy) cyc = cyc + 1;
    if (err) nerr = nerr + 1;
  end

  task put_word;
    input integer slot;
    input integer wd;
    input [23:0] v;
    reg [6:0] w7;
    begin
      w7 = wd;
      if (^w7) mem1.mem[slot * 64 + (wd >> 1)] = v; else mem0.mem[slot * 64 + (wd >> 1)] = v;
    end
  endtask
  function [23:0] get_word;
    input integer slot;
    input integer wd;
    reg [6:0] w7;
    begin
      w7 = wd;
      get_word = (^w7) ? mem1.mem[slot * 64 + (wd >> 1)] : mem0.mem[slot * 64 + (wd >> 1)];
    end
  endfunction

  // run one command and wait for done; idx 0..5 = NTT INTT INTT_M BCM ACC CMUL records the busy cycles
  task run;
    input [2:0] c_;
    input [SW-1:0] a_;
    input [SW-1:0] b_;
    input [SW-1:0] d_;
    input integer idx;
    integer guard;
    begin
      cyc = 0;
      @(negedge clk);
      cmd = c_; src_a = a_; src_b = b_; dst = d_; start = 1'b1;
      @(negedge clk);
      start = 1'b0;
      guard = 0;
      while (!done && guard < 20000) begin @(posedge clk); guard = guard + 1; end
      if (guard >= 20000) begin nerr = nerr + 1000; end
      @(posedge clk);
      if (idx >= 0) begin
        if (c == 0) first[idx] = cyc;
        else if (first[idx] != cyc) cycvar = cycvar + 1;
      end
    end
  endtask

  task compare;
    input integer slot;
    input integer which;
    begin
      nb = 0;
      for (w = 0; w < 128; w = w + 1) begin
        if (get_word(slot, w) !== vexp[c * 896 + which * 128 + w]) nb = nb + 1;
      end
      if (nb != 0) bad[which] = bad[which] + 1;
    end
  endtask

  initial begin
    cyc = 0; nerr = 0; cycvar = 0;
    for (k = 0; k < 7; k = k + 1) bad[k] = 0;
    $readmemh("vec_in.hex", vin);
    $readmemh("vec_exp.hex", vexp);
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);
    for (c = 0; c < NC; c = c + 1) begin
      for (w = 0; w < 128; w = w + 1) begin
        put_word(0, w, vin[c * 384 + w]);
        put_word(1, w, vin[c * 384 + 128 + w]);
        put_word(2, w, vin[c * 384 + 256 + w]);
      end
      run(3'd0, 2'd0, 2'd0, 2'd3, 0);  compare(3, 0);
      run(3'd1, 2'd0, 2'd0, 2'd3, 1);  compare(3, 1);
      run(3'd2, 2'd0, 2'd0, 2'd3, 2);  compare(3, 2);
      run(3'd3, 2'd0, 2'd1, 2'd3, 3);  compare(3, 3);
      run(3'd4, 2'd0, 2'd1, 2'd2, 4);  compare(2, 4);
      run(3'd5, 2'd0, 2'd0, 2'd3, 5);  compare(3, 5);
      run(3'd0, 2'd0, 2'd0, 2'd0, -1);
      run(3'd0, 2'd1, 2'd1, 2'd1, -1);
      run(3'd3, 2'd0, 2'd1, 2'd3, -1);
      run(3'd2, 2'd3, 2'd3, 2'd3, -1);
      compare(3, 6);
    end
    $display("CYC NTT %0d INTT %0d INTT_M %0d BCM %0d ACC %0d CMUL %0d", first[0], first[1], first[2], first[3], first[4], first[5]);
    $display("CYCVAR %0d", cycvar);
    $display("BAD ntt %0d intt %0d inttm %0d bcm %0d acc %0d cmul %0d prog %0d", bad[0], bad[1], bad[2], bad[3], bad[4], bad[5], bad[6]);
    $display("ERR %0d", nerr);
    $display("END %0d", NC);
    $finish;
  end
endmodule
