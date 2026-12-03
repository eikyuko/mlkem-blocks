// tb_ntt_apb: self-checking test bench of mlkem_ntt_top (APB wrapper + core + behavioural memory).
//   Parameters (set with -G / -P): NBF LR PIPE ROMCASE NV (number of program vectors).
//   Files read from the current directory:
//     prog_in.hex   NV * 256 words (f then g of each vector), word w = {x[2w+1], x[2w]}, 6 hex digits, $readmemh format
//     prog_exp.hex  NV * 128 words, the expected f*g (schoolbook product in Z_q[X]/(X^256+1)), same word format
//   Checks: register reset values, read back, W1C, PSLVERR, irq, rejected starts, reset during a command, and the program
//   NTT f, NTT g, BCM, INTT_M driven through APB for every vector.
//   Prints one line per failed check, then a last line "PASS n=<checks>" or "FAIL n=<failed> of <checks>".
`timescale 1ns/1ps
module tb_ntt_apb;
  parameter NBF = 1;
  parameter LR = 1;
  parameter PIPE = 0;
  parameter ROMCASE = 0;
  parameter NV = 4;

  localparam [7:0] A_ID = 8'h00, A_VERSION = 8'h04, A_CONFIG = 8'h08, A_CTRL = 8'h0C, A_STATUS = 8'h10, A_MASK = 8'h14;
  localparam [3:0] NBF4 = NBF, LR4 = LR, PIPE4 = PIPE;
  localparam [2:0] C_NTT = 3'd0, C_INTT = 3'd1, C_INTT_M = 3'd2, C_BCM = 3'd3, C_ACC = 3'd4, C_CMUL = 3'd5;

  reg PCLK = 1'b0;
  reg PRESETn = 1'b0;
  reg PSEL = 1'b0, PENABLE = 1'b0, PWRITE = 1'b0;
  reg [7:0] PADDR = 8'h00;
  reg [31:0] PWDATA = 32'h0;
  wire [31:0] PRDATA;
  wire PREADY, PSLVERR, irq;

  mlkem_ntt_top #(.NBF(NBF), .LR(LR), .PIPE(PIPE), .NSLOT(4), .ROMCASE(ROMCASE)) dut(
    .PCLK(PCLK), .PRESETn(PRESETn), .PSEL(PSEL), .PENABLE(PENABLE), .PWRITE(PWRITE), .PADDR(PADDR), .PWDATA(PWDATA),
    .PRDATA(PRDATA), .PREADY(PREADY), .PSLVERR(PSLVERR), .irq(irq));

  always #5 PCLK = ~PCLK;

  integer nchk, nfail;
  reg [23:0] pin [0:NV*256-1];
  reg [23:0] pexp [0:NV*128-1];
  reg [31:0] rd;
  reg er;
  integer memacc;

  // protocol monitors: PREADY is always 1, PSLVERR is 0 outside the access phase
  always @(posedge PCLK) begin
    if (PREADY !== 1'b1) begin nfail = nfail + 1; $display("FAIL PREADY is not 1"); end
    if (!(PSEL && PENABLE) && PSLVERR !== 1'b0) begin nfail = nfail + 1; $display("FAIL PSLVERR outside the access phase"); end
    if (dut.b0_req || dut.b1_req || dut.b0_wreq || dut.b1_wreq) memacc = memacc + 1;
  end

  task check;
    input ok;
    input [8*72-1:0] msg;
    begin
      nchk = nchk + 1;
      if (!ok) begin
        nfail = nfail + 1;
        $display("FAIL %0s", msg);
      end
    end
  endtask

  task check32;
    input [31:0] got;
    input [31:0] want;
    input [8*72-1:0] msg;
    begin
      nchk = nchk + 1;
      if (got !== want) begin
        nfail = nfail + 1;
        $display("FAIL %0s: got %h want %h", msg, got, want);
      end
    end
  endtask

  // one APB transfer: setup phase, access phase (sampled just before the closing clock edge), idle
  task apb_xfer;
    input wr;
    input [7:0] a;
    input [31:0] d;
    begin
      @(negedge PCLK);
      PSEL = 1'b1; PENABLE = 1'b0; PWRITE = wr; PADDR = a; PWDATA = d;
      @(negedge PCLK);
      PENABLE = 1'b1;
      #4;
      rd = PRDATA;
      er = PSLVERR;
      @(negedge PCLK);
      PSEL = 1'b0; PENABLE = 1'b0; PWRITE = 1'b0; PADDR = 8'h00; PWDATA = 32'h0;
    end
  endtask

  // W / R: transfers that must not give PSLVERR.  WE / RE: transfers that must give PSLVERR (a read then returns 0).
  task W;
    input [7:0] a;
    input [31:0] d;
    begin
      apb_xfer(1'b1, a, d);
      check(!er, "write gave PSLVERR");
    end
  endtask
  task R;
    input [7:0] a;
    begin
      apb_xfer(1'b0, a, 32'h0);
      check(!er, "read gave PSLVERR");
    end
  endtask
  task WE;
    input [7:0] a;
    input [31:0] d;
    begin
      apb_xfer(1'b1, a, d);
      check(er, "write expected PSLVERR");
    end
  endtask
  task RE;
    input [7:0] a;
    begin
      apb_xfer(1'b0, a, 32'h0);
      check(er, "read expected PSLVERR");
      check32(rd, 32'h0, "read data of an unmapped address");
    end
  endtask

  function [31:0] ctrlw;
    input [2:0] c;
    input [2:0] a;
    input [2:0] b;
    input [2:0] d;
    begin
      ctrlw = {9'd0, d, 1'b0, b, 1'b0, a, 1'b0, c, 7'd0, 1'b1};
    end
  endfunction

  // poll STATUS until busy = 0 (at most 20000 reads)
  task wait_idle;
    integer g;
    begin
      g = 0;
      R(A_STATUS);
      while (rd[0] && g < 20000) begin R(A_STATUS); g = g + 1; end
      check(g < 20000, "timeout waiting for busy = 0");
    end
  endtask

  // memory backdoor: word w of a slot is in bank parity(w) at address slot*64 + (w >> 1)
  task put_word;
    input integer slot;
    input integer w;
    input [23:0] v;
    reg [6:0] w7;
    begin
      w7 = w;
      if (^w7) dut.mem1.mem[slot * 64 + (w >> 1)] = v; else dut.mem0.mem[slot * 64 + (w >> 1)] = v;
    end
  endtask
  function [23:0] get_word;
    input integer slot;
    input integer w;
    reg [6:0] w7;
    begin
      w7 = w;
      get_word = (^w7) ? dut.mem1.mem[slot * 64 + (w >> 1)] : dut.mem0.mem[slot * 64 + (w >> 1)];
    end
  endfunction

  integer i, v, w, bad, g, k;
  reg [31:0] stat;
  initial begin
    nchk = 0; nfail = 0; memacc = 0;
    $readmemh("prog_in.hex", pin);
    $readmemh("prog_exp.hex", pexp);
    repeat (3) @(negedge PCLK);
    PRESETn = 1'b1;
    repeat (2) @(negedge PCLK);

    // ---- 1. register reset values
    R(A_ID);      check32(rd, 32'h4D4C4E54, "ID");
    R(A_VERSION); check32(rd, 32'h00010000, "VERSION");
    R(A_CONFIG);  check32(rd, {12'd0, 4'd4, 4'd0, PIPE4, LR4, NBF4}, "CONFIG");
    R(A_CTRL);    check32(rd, 32'h0, "CTRL reset value");
    R(A_STATUS);  check32(rd, 32'h0, "STATUS reset value");
    R(A_MASK);    check32(rd, 32'h0, "IRQ_MASK reset value");
    check(irq === 1'b0, "irq after reset");

    // ---- 2. read back
    W(A_CTRL, {9'd0, 3'd3, 1'b0, 3'd2, 1'b0, 3'd1, 1'b0, 3'd5, 8'd0});   // start = 0: only stored
    R(A_CTRL); check32(rd, 32'h00321500 | 32'h00000000, "CTRL read back");
    W(A_CTRL, 32'hFFFFFFFE);
    R(A_CTRL); check32(rd, 32'h00777700, "CTRL read back, all field bits set, start 0");
    W(A_CTRL, 32'h0);
    R(A_CTRL); check32(rd, 32'h0, "CTRL read back zero");
    W(A_MASK, 32'hFFFFFFFF);
    R(A_MASK); check32(rd, 32'h6, "IRQ_MASK keeps only bits 2:1");
    W(A_MASK, 32'h2);
    R(A_MASK); check32(rd, 32'h2, "IRQ_MASK read back");
    W(A_MASK, 32'h0);
    memacc = 0;

    // ---- 3. PSLVERR on unmapped addresses, read-only writes
    RE(8'h18); RE(8'h1C); RE(8'h40); RE(8'h80); RE(8'hFC);
    RE(8'h01); RE(8'h0D); RE(8'h12);                    // PADDR[1:0] != 0
    WE(8'h18, 32'h1); WE(8'h40, 32'hFFFFFFFF); WE(8'hFC, 32'h0); WE(8'h0E, 32'h1);
    WE(A_ID, 32'h0); WE(A_VERSION, 32'hFFFFFFFF); WE(A_CONFIG, 32'h0);
    R(A_ID);      check32(rd, 32'h4D4C4E54, "ID unchanged after a write");
    R(A_VERSION); check32(rd, 32'h00010000, "VERSION unchanged after a write");
    R(A_STATUS);  check32(rd, 32'h0, "STATUS unchanged by unmapped accesses");
    R(A_CTRL);    check32(rd, 32'h0, "CTRL unchanged by unmapped accesses");
    check(memacc == 0, "memory access during register tests");

    // ---- 4. command, done, W1C, irq
    for (w = 0; w < 128; w = w + 1) put_word(0, w, pin[w]);
    W(A_CTRL, ctrlw(C_CMUL, 3'd0, 3'd0, 3'd1));
    R(A_STATUS); check(rd[0] === 1'b1, "busy after start");
    R(A_CTRL);   check32(rd, 32'h00100500, "CTRL read back after start (start reads 0)");
    wait_idle;
    R(A_STATUS); check32(rd, 32'h2, "STATUS after a command: done, no err, not busy");
    check(irq === 1'b0, "irq stays low with mask 0");
    W(A_MASK, 32'h4);
    check(irq === 1'b0, "irq stays low, only err enabled");
    W(A_MASK, 32'h2);
    check(irq === 1'b1, "irq high: done and done enabled");
    W(A_STATUS, 32'h0);
    R(A_STATUS); check32(rd, 32'h2, "W1C: writing 0 keeps done");
    W(A_STATUS, 32'h4);
    R(A_STATUS); check32(rd, 32'h2, "W1C: writing the err bit does not clear done");
    W(A_STATUS, 32'h1);
    R(A_STATUS); check32(rd, 32'h2, "write to busy bit is ignored");
    W(A_STATUS, 32'h2);
    R(A_STATUS); check32(rd, 32'h0, "W1C: writing 1 clears done");
    check(irq === 1'b0, "irq low after clearing done");
    W(A_MASK, 32'h0);
    // result of CMUL: slot 1 = 2285 * slot 0 (checked for the first word pair)
    check((get_word(1, 0) & 24'hFFF) === ((pin[0][11:0] * 2285) % 3329), "CMUL result word 0 low");
    check((get_word(1, 0) >> 12) === ((pin[0][23:12] * 2285) % 3329), "CMUL result word 0 high");

    // ---- 5. rejected starts set err, run nothing
    W(A_MASK, 32'h4);
    memacc = 0;
    W(A_CTRL, ctrlw(3'd6, 3'd0, 3'd0, 3'd1));
    R(A_STATUS); check32(rd, 32'h4, "cmd 6: err, not busy");
    check(irq === 1'b1, "irq high on err with err enabled");
    W(A_STATUS, 32'h4);
    R(A_STATUS); check32(rd, 32'h0, "W1C clears err");
    check(irq === 1'b0, "irq low after clearing err");
    W(A_CTRL, ctrlw(3'd7, 3'd1, 3'd1, 3'd1));
    R(A_STATUS); check32(rd, 32'h4, "cmd 7: err");
    W(A_STATUS, 32'h4);
    W(A_CTRL, ctrlw(C_NTT, 3'd4, 3'd0, 3'd1));
    R(A_STATUS); check32(rd, 32'h4, "src_a = 4 >= NSLOT: err");
    W(A_STATUS, 32'h4);
    W(A_CTRL, ctrlw(C_NTT, 3'd0, 3'd0, 3'd7));
    R(A_STATUS); check32(rd, 32'h4, "dst = 7 >= NSLOT: err");
    W(A_STATUS, 32'h4);
    W(A_CTRL, ctrlw(C_BCM, 3'd2, 3'd2, 3'd3));
    R(A_STATUS); check32(rd, 32'h4, "BCM with src_a = src_b: err");
    W(A_STATUS, 32'h4);
    W(A_CTRL, ctrlw(C_ACC, 3'd0, 3'd1, 3'd0));
    R(A_STATUS); check32(rd, 32'h4, "ACC with dst = src_a: err");
    W(A_STATUS, 32'h4);
    repeat (20) R(A_STATUS);
    check32(rd, 32'h0, "STATUS clean after the rejected starts");
    check(memacc == 0, "a rejected start touched the memory");
    W(A_MASK, 32'h0);

    // ---- 6. start while busy: err, the running command finishes normally
    W(A_CTRL, ctrlw(C_CMUL, 3'd0, 3'd0, 3'd2));
    W(A_CTRL, ctrlw(C_NTT, 3'd0, 3'd0, 3'd3));
    R(A_STATUS); check(rd[2] === 1'b1, "start while busy sets err");
    wait_idle;
    R(A_STATUS); check32(rd, 32'h6, "after busy start: done and err, not busy");
    check((get_word(2, 5) & 24'hFFF) === ((pin[5][11:0] * 2285) % 3329), "running command result intact after a busy start");
    W(A_STATUS, 32'h6);
    R(A_STATUS); check32(rd, 32'h0, "W1C clears both");

    // ---- 7. reset during a command
    W(A_MASK, 32'h6);
    W(A_CTRL, ctrlw(C_NTT, 3'd0, 3'd0, 3'd1));
    repeat (30) @(negedge PCLK);
    PRESETn = 1'b0;
    repeat (3) @(negedge PCLK);
    PRESETn = 1'b1;
    repeat (2) @(negedge PCLK);
    R(A_STATUS); check32(rd, 32'h0, "STATUS after reset during a command");
    R(A_CTRL);   check32(rd, 32'h0, "CTRL after reset");
    R(A_MASK);   check32(rd, 32'h0, "IRQ_MASK after reset");
    check(irq === 1'b0, "irq after reset during a command");
    for (w = 0; w < 128; w = w + 1) put_word(0, w, pin[w]);
    W(A_CTRL, ctrlw(C_CMUL, 3'd0, 3'd0, 3'd1));
    wait_idle;
    R(A_STATUS); check32(rd, 32'h2, "command after reset works");
    W(A_STATUS, 32'h2);

    // ---- 8. program NTT f, NTT g, BCM, INTT_M through APB for each vector (odd vectors wait on irq, even ones poll)
    bad = 0;
    for (v = 0; v < NV; v = v + 1) begin
      for (w = 0; w < 128; w = w + 1) begin
        put_word(0, w, pin[v * 256 + w]);
        put_word(1, w, pin[v * 256 + 128 + w]);
      end
      for (k = 0; k < 4; k = k + 1) begin
        W(A_MASK, (v % 2) ? 32'h6 : 32'h0);
        case (k)
          0: W(A_CTRL, ctrlw(C_NTT, 3'd0, 3'd0, 3'd2));
          1: W(A_CTRL, ctrlw(C_NTT, 3'd1, 3'd0, 3'd3));
          2: W(A_CTRL, ctrlw(C_BCM, 3'd2, 3'd3, 3'd2));
          default: W(A_CTRL, ctrlw(C_INTT_M, 3'd2, 3'd0, 3'd2));
        endcase
        if (v % 2) begin
          g = 0;
          while (!irq && g < 20000) begin @(negedge PCLK); g = g + 1; end
          check(g < 20000, "timeout waiting for irq");
        end else begin
          wait_idle;
        end
        R(A_STATUS); check32(rd, 32'h2, "STATUS after a program step: done only");
        W(A_STATUS, 32'h6);
        check(irq === 1'b0, "irq low after W1C");
      end
      for (w = 0; w < 128; w = w + 1) begin
        if (get_word(2, w) !== pexp[v * 128 + w]) bad = bad + 1;
      end
      check(bad == 0, "program result differs from the schoolbook product");
      bad = 0;
    end
    W(A_MASK, 32'h0);

    repeat (4) @(negedge PCLK);
    if (nfail == 0) $display("PASS n=%0d", nchk);
    else $display("FAIL n=%0d of %0d", nfail, nchk);
    $finish;
  end
endmodule
