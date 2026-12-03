// mlkem_ntt_small: small helper modules of the ML-KEM NTT core (plain Verilog-2005).
//   mlkem_ntt_dly    N-stage delay line, synchronous active-low reset (N >= 1)
//   mlkem_ntt_opseq  operation counter of the layer / constant-pass sequencer
//   mlkem_ntt_opdec  combinational decode of the counter into word numbers, twiddle number, bank
//   mlkem_ntt_rom    twiddle ROM read from the hex file (simulation; mlkem_ntt_rom_case is the synthesis twin)
//   mlkem_ntt_mem    behavioral memory model of one bank (LR cycles read latency)
`default_nettype none

module mlkem_ntt_dly #(parameter W = 1, parameter N = 1) (
  input wire clk, input wire rst_n,
  input wire [W-1:0] d, output wire [W-1:0] q);
  genvar i;
  generate
    for (i = 0; i < N; i = i + 1) begin : g_s
      reg [W-1:0] r;
      if (i == 0) begin : g_f
        always @(posedge clk) r <= rst_n ? d : {W{1'b0}};
      end else begin : g_o
        always @(posedge clk) r <= rst_n ? g_s[i-1].r : {W{1'b0}};
      end
    end
  endgenerate
  assign q = g_s[N-1].r;
endmodule

// Counter of one sequencer. cnt = {layer(3), index(6)} in the layer phase (cph = 0, 7 layers x 64 operations),
// cnt[6:0] = word number in the constant pass (cph = 1, 128 operations).
// clr loads the start state: cph = cmul_i, fin = fin_i (fin = INTT: a constant pass follows the 7 layers).
// last is high on the final operation of the command.
module mlkem_ntt_opseq (
  input wire clk, input wire rst_n,
  input wire clr, input wire cmul_i, input wire fin_i,
  input wire adv,
  output reg cph, output reg [8:0] cnt, output wire last);
  reg fin;
  assign last = cph ? (cnt[6:0] == 7'd127) : ((cnt == 9'd447) && !fin);
  always @(posedge clk) begin
    if (!rst_n) begin
      cph <= 1'b0; cnt <= 9'd0; fin <= 1'b0;
    end else if (clr) begin
      cph <= cmul_i; cnt <= 9'd0; fin <= fin_i;
    end else if (adv) begin
      if (cph) begin
        cnt <= cnt + 9'd1;
      end else if (cnt == 9'd447) begin
        if (fin) begin
          cph <= 1'b1; cnt <= 9'd0;
        end
      end else begin
        cnt <= cnt + 9'd1;
      end
    end
  end
endmodule

// Decode. NTT layer k (0..6): half distance d = 2^(6-k); INTT layer k: d = 2^k. i = operation index in the layer.
//   s = log2(d), j = i mod d, g = i div d, wa = g*2d + j, wb = wa + d,
//   twiddle = 2^k + g (NTT)  |  128/2^k - 1 - g (INTT).   Constant pass: wa = cnt[6:0].
module mlkem_ntt_opdec (
  input wire cph, input wire [8:0] cnt, input wire inv,
  output wire [6:0] wa, output wire [6:0] wb, output wire [6:0] tw, output wire bk);
  wire [2:0] k = cnt[8:6];
  wire [5:0] i = cnt[5:0];
  wire [2:0] s = inv ? k : (3'd6 - k);
  wire [6:0] mask = (7'd1 << s) - 7'd1;
  wire [5:0] j = i & mask[5:0];
  wire [5:0] g = i >> s;
  wire [6:0] gs = {1'b0, g} << s;
  wire [6:0] wa_l = (gs << 1) | {1'b0, j};
  wire [6:0] wb_l = wa_l | (7'd1 << s);
  wire [6:0] tw_n = (7'd1 << k) + {1'b0, g};
  wire [7:0] top = 8'd128 >> k;
  wire [6:0] tw_i = top[6:0] - 7'd1 - {1'b0, g};
  assign wa = cph ? cnt[6:0] : wa_l;
  assign wb = cph ? 7'd0 : wb_l;
  assign tw = cph ? 7'd0 : (inv ? tw_i : tw_n);
  assign bk = ^wa;
endmodule

module mlkem_ntt_rom (input wire [6:0] addr, output wire [11:0] data);
  reg [11:0] rom_m [0:127];
  initial $readmemh("zetas_kred2.hex", rom_m);
  assign data = rom_m[addr];
endmodule

// One bank. DUAL = 0: single port (req, we, addr, wdata, rdata). DUAL = 1: read port (req, addr, rdata) and write port (wreq, waddr, wdata).
// A read request in cycle t shows its data on rdata in cycle t + LR (rdata holds between reads).
module mlkem_ntt_mem #(parameter LR = 1, parameter DUAL = 0, parameter DEPTH = 256) (
  input wire clk,
  input wire req, input wire we, input wire [$clog2(DEPTH)-1:0] addr,
  input wire wreq, input wire [$clog2(DEPTH)-1:0] waddr,
  input wire [23:0] wdata,
  output wire [23:0] rdata);
  reg [23:0] mem [0:DEPTH-1];
  reg [23:0] r1, r2;
  wire do_w = DUAL ? wreq : (req && we);
  wire [$clog2(DEPTH)-1:0] wa = DUAL ? waddr : addr;
  wire do_r = req && (DUAL ? 1'b1 : !we);
  always @(posedge clk) begin
    if (do_w) mem[wa] <= wdata;
    if (do_r) r1 <= mem[addr];
    r2 <= r1;
  end
  assign rdata = (LR == 1) ? r1 : r2;
endmodule
`default_nettype wire
