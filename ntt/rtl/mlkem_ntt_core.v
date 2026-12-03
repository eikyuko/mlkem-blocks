// mlkem_ntt_core: ML-KEM (FIPS 203) NTT core, plain Verilog-2005. Memory is outside (two banks, simple ports).
//
// PARAMETERS
//   NBF   1 | 2     butterflies (NBF = 2: even and odd coefficient lane at the same cycle; NBF = 1: lane 0 then lane 1)
//   LR    1 | 2     read latency of the external memory: data of a read request of cycle t is on rdata in cycle t + LR
//   PIPE  0 | 1 | 2 PIPE of mlkem_bfly_kred2
//   NSLOT 2 | 4 | 8 polynomial slots (default 4). A polynomial is 128 words of 24 bit, word w = {f[2w+1], f[2w]}.
//   ROMCASE 0 | 1   twiddle ROM: 0 = mlkem_ntt_rom ($readmemh of zetas_kred2.hex), 1 = mlkem_ntt_rom_case (case statement, for synthesis)
// A value outside the supported set stops elaboration (a module that does not exist is instantiated).
//
// MEMORY. Word w of a slot lives in bank parity(w) (XOR of its 7 bits), at address {slot, w[6:1]} (SW + 6 bits).
//   NBF = 1: per bank one single port: bN_req, bN_we, bN_addr, bN_wdata, bN_rdata (bN_wreq / bN_waddr are 0).
//   NBF = 2: per bank a read port (bN_req, bN_addr, bN_rdata) and a write port (bN_wreq, bN_waddr, bN_wdata) (bN_we is 0).
// When NBF = 1 and LR + PIPE is odd the core adds one register stage on the read data (padding), so reads and writes never meet.
//
// CONTROL. start (1 cycle, ignored while busy; busy start -> err for 1 cycle), cmd, src_a, src_b, dst.
//   cmd 0 NTT   (src_a -> dst; layer 1 reads src_a and writes dst, later layers work in place on dst; src_a = dst is in place)
//   cmd 1 INTT  (end constant 512), cmd 2 INTT_M (end constant 1441): same slots as NTT, 7 layers + constant pass
//   cmd 3 BCM   dst = src_a * src_b (BaseCaseMultiply, result carries one factor c). src_a must differ from src_b; dst may equal either.
//   cmd 4 ACC   dst = dst + src_a * src_b (accumulate in place)
//   cmd 5 CMUL  dst = src_a * 1353 (to the Montgomery form; src_a = dst allowed)
//   Refused (err for 1 cycle, nothing runs): cmd 6 and 7; BCM / ACC with src_a = src_b; ACC with dst = src_a or dst = src_b (ACC accumulates in dst).
//   Cycle 0 of a command is the first cycle with busy = 1 (the cycle after start). busy falls and done is high for one cycle in the cycle
//   after the last memory write. A new start may come in that cycle.
// Reset is synchronous, active low; it stops a running command (memory content is not touched).
`default_nettype none
module mlkem_ntt_core #(
  parameter NBF = 1, parameter LR = 1, parameter PIPE = 0, parameter NSLOT = 4, parameter ROMCASE = 0
) (
  input wire clk, input wire rst_n,
  input wire start, input wire [2:0] cmd,
  input wire [$clog2(NSLOT)-1:0] src_a, input wire [$clog2(NSLOT)-1:0] src_b, input wire [$clog2(NSLOT)-1:0] dst,
  output wire busy, output wire done, output wire err,
  output wire b0_req, output wire b0_we, output wire [$clog2(NSLOT)+5:0] b0_addr, output wire [23:0] b0_wdata, input wire [23:0] b0_rdata,
  output wire b0_wreq, output wire [$clog2(NSLOT)+5:0] b0_waddr,
  output wire b1_req, output wire b1_we, output wire [$clog2(NSLOT)+5:0] b1_addr, output wire [23:0] b1_wdata, input wire [23:0] b1_rdata,
  output wire b1_wreq, output wire [$clog2(NSLOT)+5:0] b1_waddr);

  localparam SW = $clog2(NSLOT);
  localparam AW = SW + 6;
  localparam PAD = (NBF == 1 && ((LR + PIPE) % 2) == 1) ? 1 : 0;
  localparam LRE = LR + PAD;                       // read latency seen by the datapath
  localparam DW = LRE + PIPE + ((NBF == 1) ? 1 : 0);   // read request -> write request of the same operation
  localparam NPAIR = 128 / NBF;                    // BCM word pairs per engine
  localparam [7:0] NP8 = NPAIR[7:0];
  localparam [7:0] NPL8 = NPAIR[7:0] - 8'd1;

  generate
    if (NBF < 1 || NBF > 2) begin : g_bad_nbf
      mlkem_ntt_ERROR_NBF_value_not_supported bad_nbf();
    end
    if (LR < 1 || LR > 2) begin : g_bad_lr
      mlkem_ntt_ERROR_LR_value_not_supported bad_lr();
    end
    if (PIPE < 0 || PIPE > 2) begin : g_bad_pipe
      mlkem_ntt_ERROR_PIPE_value_not_supported bad_pipe();
    end
    if (NSLOT != 2 && NSLOT != 4 && NSLOT != 8) begin : g_bad_nslot
      mlkem_ntt_ERROR_NSLOT_value_not_supported bad_nslot();
    end
  endgenerate

  // BCM template (generated from ntt/agu.py BCM_TEMPLATE, see gen_tools.py): offsets from the pair start (cycle 5*s).
  // Fields, 4 bit each from bit 0: rf rg ra  i0 i1 i2 i3 i4  W.   Key = NBF*100 + LRE*10 + PIPE.
  function [35:0] mlkem_ntt_tpl;
    input integer key;
    begin
      mlkem_ntt_tpl = 36'h0;
      case (key)
      110: mlkem_ntt_tpl = 36'h874653210;
      111: mlkem_ntt_tpl = 36'h964753210;
      112: mlkem_ntt_tpl = 36'hd74a63210;
      120: mlkem_ntt_tpl = 36'h987654210;
      121: mlkem_ntt_tpl = 36'hb97865320;
      122: mlkem_ntt_tpl = 36'heb7854210;
      130: mlkem_ntt_tpl = 36'hb98a76320;
      131: mlkem_ntt_tpl = 36'hca8976310;
      132: mlkem_ntt_tpl = 36'hfc8965210;
      210: mlkem_ntt_tpl = 36'h874653210;
      211: mlkem_ntt_tpl = 36'h964753210;
      212: mlkem_ntt_tpl = 36'hd74a63210;
      220: mlkem_ntt_tpl = 36'h987654210;
      221: mlkem_ntt_tpl = 36'ha86754210;
      222: mlkem_ntt_tpl = 36'heb7854210;
      230: mlkem_ntt_tpl = 36'ha98765210;
      231: mlkem_ntt_tpl = 36'hb97865210;
      232: mlkem_ntt_tpl = 36'hfc8965210;
      default: mlkem_ntt_tpl = 36'h0;
      endcase
    end
  endfunction
  localparam [35:0] TP = mlkem_ntt_tpl(NBF * 100 + LRE * 10 + PIPE);
  localparam integer O_RF = {28'd0, TP[3:0]};
  localparam integer O_RG = {28'd0, TP[7:4]};
  localparam integer O_RA = {28'd0, TP[11:8]};
  localparam integer O_I0 = {28'd0, TP[15:12]};
  localparam integer O_I1 = {28'd0, TP[19:16]};
  localparam integer O_I2 = {28'd0, TP[23:20]};
  localparam integer O_I3 = {28'd0, TP[27:24]};
  localparam integer O_I4 = {28'd0, TP[31:28]};
  localparam integer O_W = {28'd0, TP[35:32]};
  localparam O_G  = O_I2 - 1;                      // gamma ROM read, one cycle before the third multiplication
  // largest tap offset of the pair-start delay line
  localparam M1 = (O_W > O_I4 + PIPE) ? O_W : (O_I4 + PIPE);
  localparam M2 = (O_I2 + PIPE > O_I3 + PIPE) ? (O_I2 + PIPE) : (O_I3 + PIPE);
  localparam M3 = (M1 > M2) ? M1 : M2;
  localparam M4 = (O_RA + LRE > O_I0 + PIPE) ? (O_RA + LRE) : (O_I0 + PIPE);
  localparam M5 = (O_I1 + PIPE > M4) ? (O_I1 + PIPE) : M4;
  localparam MAXO = (M3 > M5) ? M3 : M5;

  // ------------------------------------------------------------------ command registers
  reg busy_q, done_q, err_q;
  reg [2:0] cmd_q;
  reg [SW-1:0] sa_q, sb_q, d_q;
  reg [11:0] k_q;
  wire cmd_ok = (cmd <= 3'd5);
  wire slot_ok = !((cmd == 3'd3 || cmd == 3'd4) && (src_a == src_b)) && !((cmd == 3'd4) && (dst == src_a || dst == src_b));
  wire go = start && !busy_q && cmd_ok && slot_ok;
  wire bad = start && (busy_q || !cmd_ok || !slot_ok);
  wire is_intt = (cmd_q == 3'd1) || (cmd_q == 3'd2);
  wire is_bcm  = (cmd_q == 3'd3) || (cmd_q == 3'd4);
  wire is_acc  = (cmd_q == 3'd4);
  wire is_cmul = (cmd_q == 3'd5);
  wire fin_now;
  wire wv;
  wire w_last;
  always @(posedge clk) begin
    if (!rst_n) begin
      busy_q <= 1'b0; done_q <= 1'b0; err_q <= 1'b0;
      cmd_q <= 3'd0; sa_q <= {SW{1'b0}}; sb_q <= {SW{1'b0}}; d_q <= {SW{1'b0}}; k_q <= 12'd0;
    end else begin
      err_q <= bad;
      done_q <= 1'b0;
      if (go) begin
        busy_q <= 1'b1;
        cmd_q <= cmd; sa_q <= src_a; sb_q <= src_b; d_q <= dst;
        k_q <= (cmd == 3'd1) ? 12'd512 : ((cmd == 3'd2) ? 12'd1441 : 12'd1353);
      end else if (fin_now) begin
        busy_q <= 1'b0; done_q <= 1'b1;
      end
    end
  end
  assign busy = busy_q;
  assign done = done_q;
  assign err = err_q;

  // ------------------------------------------------------------------ layer / constant pass sequencer
  wire go_mul = (cmd == 3'd5);
  wire go_fin = (cmd == 3'd1) || (cmd == 3'd2);
  reg tog, rd_act;
  wire iv = rd_act && !is_bcm && ((NBF == 2) || !tog);   // an operation is read in this cycle
  wire rcph;
  wire [8:0] rcnt;
  wire r_last;
  mlkem_ntt_opseq rseq(.clk(clk), .rst_n(rst_n), .clr(go), .cmul_i(go_mul), .fin_i(go_fin), .adv(iv),
                       .cph(rcph), .cnt(rcnt), .last(r_last));
  always @(posedge clk) begin
    if (!rst_n || fin_now) begin
      tog <= 1'b0; rd_act <= 1'b0;
    end else if (go) begin
      tog <= 1'b0; rd_act <= 1'b1;
    end else begin
      tog <= ~tog;
      if (iv && r_last) rd_act <= 1'b0;
    end
  end
  wire [6:0] wa, wb, wtw;
  wire pa;
  mlkem_ntt_opdec rdec(.cph(rcph), .cnt(rcnt), .inv(is_intt), .wa(wa), .wb(wb), .tw(wtw), .bk(pa));
  wire first_pass = (!rcph && (rcnt[8:6] == 3'd0)) || (rcph && is_cmul);
  wire [SW-1:0] rslot = first_pass ? sa_q : d_q;
  wire [AW-1:0] adA = {rslot, wa[6:1]};
  wire [AW-1:0] adB = {rslot, wb[6:1]};
  wire lrq0 = iv && (!rcph || !pa);
  wire lrq1 = iv && (!rcph || pa);
  wire [AW-1:0] lra0 = pa ? adB : adA;
  wire [AW-1:0] lra1 = pa ? adA : adB;

  // delay to the data arrival cycle c = t0 + LRE
  wire cv, cpa, ckc;
  mlkem_ntt_dly #(.W(3), .N(LRE)) d_arr(.clk(clk), .rst_n(rst_n), .d({iv, pa, rcph}), .q({cv, cpa, ckc}));
  // twiddle index, delayed by LRE-1, then ROM, then register wr_q (valid in cycle c)
  wire tv, tkc;
  wire [6:0] tidx;
  generate
    if (LRE == 1) begin : g_twd0
      assign tv = iv; assign tkc = rcph; assign tidx = wtw;
    end else begin : g_twd
      mlkem_ntt_dly #(.W(9), .N(LRE - 1)) d_tw(.clk(clk), .rst_n(rst_n), .d({iv, rcph, wtw}), .q({tv, tkc, tidx}));
    end
  endgenerate

  // ------------------------------------------------------------------ memory read data (with padding stage)
  wire [23:0] rd0, rd1;
  generate
    if (PAD == 1) begin : g_pad
      reg [23:0] q0, q1;
      always @(posedge clk) begin q0 <= b0_rdata; q1 <= b1_rdata; end
      assign rd0 = q0; assign rd1 = q1;
    end else begin : g_nopad
      assign rd0 = b0_rdata; assign rd1 = b1_rdata;
    end
  endgenerate
  wire [23:0] rwA = cpa ? rd1 : rd0;
  wire [23:0] rwB = cpa ? rd0 : rd1;

  // ------------------------------------------------------------------ BCM sequencing (pair start every 5 cycles)
  reg [2:0] bph;
  reg [7:0] sc;
  wire bcm_run = busy_q && is_bcm;
  wire pst = bcm_run && (bph == 3'd0) && (sc < NP8);
  always @(posedge clk) begin
    if (!rst_n || go) begin
      bph <= 3'd0; sc <= 8'd0;
    end else if (bcm_run) begin
      bph <= (bph == 3'd4) ? 3'd0 : (bph + 3'd1);
      if (bph == 3'd4) sc <= sc + 8'd1;
    end
  end
  wire [MAXO:0] pd;
  assign pd[0] = pst;
  genvar gk;
  generate
    for (gk = 1; gk <= MAXO; gk = gk + 1) begin : g_pd
      reg r;
      always @(posedge clk) r <= rst_n ? pd[gk-1] : 1'b0;
      assign pd[gk] = r;
    end
  endgenerate
  // slot of the pair that is at offset o of its schedule: sc - o/5
  localparam integer IC_RF = O_RF / 5;
  localparam [7:0] C_RF = IC_RF[7:0];
  localparam integer IC_RG = O_RG / 5;
  localparam [7:0] C_RG = IC_RG[7:0];
  localparam integer IC_RA = O_RA / 5;
  localparam [7:0] C_RA = IC_RA[7:0];
  localparam integer IC_CF = (O_RF + LRE) / 5;
  localparam [7:0] C_CF = IC_CF[7:0];
  localparam integer IC_CG = (O_RG + LRE) / 5;
  localparam [7:0] C_CG = IC_CG[7:0];
  localparam integer IC_CA = (O_RA + LRE) / 5;
  localparam [7:0] C_CA = IC_CA[7:0];
  localparam integer IC_I0 = O_I0 / 5;
  localparam [7:0] C_I0 = IC_I0[7:0];
  localparam integer IC_I1 = O_I1 / 5;
  localparam [7:0] C_I1 = IC_I1[7:0];
  localparam integer IC_I3 = O_I3 / 5;
  localparam [7:0] C_I3 = IC_I3[7:0];
  localparam integer IC_I4 = O_I4 / 5;
  localparam [7:0] C_I4 = IC_I4[7:0];
  localparam integer IC_G = O_G / 5;
  localparam [7:0] C_G = IC_G[7:0];
  localparam integer IC_W = O_W / 5;
  localparam [7:0] C_W = IC_W[7:0];
  wire [7:0] s_rf = sc - C_RF;
  wire [7:0] s_rg = sc - C_RG;
  wire [7:0] s_ra = sc - C_RA;
  wire [7:0] s_cf = sc - C_CF;
  wire [7:0] s_cg = sc - C_CG;
  wire [7:0] s_ca = sc - C_CA;
  wire [7:0] s_g  = sc - C_G;
  wire [7:0] s_i0 = sc - C_I0;
  wire [7:0] s_i1 = sc - C_I1;
  wire [7:0] s_i3 = sc - C_I3;
  wire [7:0] s_i4 = sc - C_I4;
  wire [7:0] s_w  = sc - C_W;
  wire t_rf = pd[O_RF];
  wire t_rg = pd[O_RG];
  wire t_ra = pd[O_RA] && is_acc;
  wire t_cf = pd[O_RF + LRE];
  wire t_cg = pd[O_RG + LRE];
  wire t_ca = pd[O_RA + LRE] && is_acc;
  wire t_g  = pd[O_G];
  wire t_w  = pd[O_W];
  wire bcm_end = t_w && (s_w == NPL8);
  assign fin_now = is_bcm ? bcm_end : (wv && w_last);
  // word number inside a bank at each event (NBF = 2: pair number, NBF = 1: pair number / 2)
  wire [5:0] m_rf = (NBF == 2) ? s_rf[5:0] : s_rf[6:1];
  wire [5:0] m_rg = (NBF == 2) ? s_rg[5:0] : s_rg[6:1];
  wire [5:0] m_ra = (NBF == 2) ? s_ra[5:0] : s_ra[6:1];
  wire [5:0] m_g  = (NBF == 2) ? s_g[5:0] : s_g[6:1];
  wire [5:0] m_w  = (NBF == 2) ? s_w[5:0] : s_w[6:1];
  wire [AW-1:0] a_rf = {sa_q, m_rf};
  wire [AW-1:0] a_rg = {sb_q, m_rg};
  wire [AW-1:0] a_ra = {d_q, m_ra};
  wire [AW-1:0] a_w  = {d_q, m_w};

  // ------------------------------------------------------------------ twiddle register wr_q / wr_nq
  wire [6:0] rom_addr = is_bcm ? {1'b1, m_g} : tidx;
  wire [11:0] rom_data;
  generate
    if (ROMCASE == 1) begin : g_romc
      mlkem_ntt_rom_case rom(.addr(rom_addr), .data(rom_data));
    end else begin : g_romh
      mlkem_ntt_rom rom(.addr(rom_addr), .data(rom_data));
    end
  endgenerate
  reg [11:0] wr_q, wr_nq;
  wire wr_en = is_bcm ? t_g : tv;
  always @(posedge clk) begin
    if (wr_en) begin
      wr_q <= (!is_bcm && tkc) ? k_q : rom_data;
      wr_nq <= 12'd3329 - rom_data;
    end
  end

  // ------------------------------------------------------------------ butterflies and their input / output muxes
  wire [12*NBF-1:0] bu, bv, bw, bx, by;
  wire [12*NBF-1:0] lu, lv;          // layer inputs
  wire [12*NBF-1:0] cu, cv_, cw;      // BCM inputs (from the engines)
  wire bmode = !is_bcm && (is_intt || is_cmul);
  genvar l;
  generate
    for (l = 0; l < NBF; l = l + 1) begin : g_bf
      assign bu[12*l +: 12] = is_bcm ? cu[12*l +: 12] : lu[12*l +: 12];
      assign bv[12*l +: 12] = is_bcm ? cv_[12*l +: 12] : lv[12*l +: 12];
      assign bw[12*l +: 12] = is_bcm ? cw[12*l +: 12] : wr_q;
      mlkem_bfly_kred2 #(.PIPE(PIPE)) bfly(.clk(clk), .rst_n(rst_n), .mode(bmode),
        .u(bu[12*l +: 12]), .v(bv[12*l +: 12]), .wr(bw[12*l +: 12]), .x(bx[12*l +: 12]), .y(by[12*l +: 12]));
    end
  endgenerate

  // layer inputs and layer write data
  wire [23:0] wdA, wdB;
  generate
    if (NBF == 2) begin : g_lay2
      assign lu[11:0]  = ckc ? 12'd0 : rwA[11:0];
      assign lv[11:0]  = ckc ? rwA[11:0] : rwB[11:0];
      assign lu[23:12] = ckc ? 12'd0 : rwA[23:12];
      assign lv[23:12] = ckc ? rwA[23:12] : rwB[23:12];
      assign wdA = {bx[23:12], bx[11:0]};
      assign wdB = {by[23:12], by[11:0]};
    end else begin : g_lay1
      reg [11:0] hu, hv, xh, yh;
      wire lane1;
      mlkem_ntt_dly #(.W(1), .N(1)) d_l1(.clk(clk), .rst_n(rst_n), .d(cv), .q(lane1));
      always @(posedge clk) begin
        hu <= ckc ? 12'd0 : rwA[23:12];
        hv <= ckc ? rwA[23:12] : rwB[23:12];
        xh <= bx;
        yh <= by;
      end
      assign lu = lane1 ? hu : (ckc ? 12'd0 : rwA[11:0]);
      assign lv = lane1 ? hv : (ckc ? rwA[11:0] : rwB[11:0]);
      assign wdA = {bx, xh};
      assign wdB = {by, yh};
    end
  endgenerate

  // layer write side: same sequence again, DW cycles behind the read side
  mlkem_ntt_dly #(.W(1), .N(DW)) d_wv(.clk(clk), .rst_n(rst_n), .d(iv), .q(wv));
  wire wcph;
  wire [8:0] wcnt;
  mlkem_ntt_opseq wseq(.clk(clk), .rst_n(rst_n), .clr(go), .cmul_i(go_mul), .fin_i(go_fin), .adv(wv),
                       .cph(wcph), .cnt(wcnt), .last(w_last));
  wire [6:0] xa, xb, xtw;
  wire pw;
  mlkem_ntt_opdec wdec(.cph(wcph), .cnt(wcnt), .inv(is_intt), .wa(xa), .wb(xb), .tw(xtw), .bk(pw));
  wire [AW-1:0] wadA = {d_q, xa[6:1]};
  wire [AW-1:0] wadB = {d_q, xb[6:1]};
  wire lwq0 = wv && (!wcph || !pw);
  wire lwq1 = wv && (!wcph || pw);
  wire [AW-1:0] lwa0 = pw ? wadB : wadA;
  wire [AW-1:0] lwa1 = pw ? wadA : wadB;
  wire [23:0] wdp = wcph ? wdB : wdA;                 // word A bank data
  wire [23:0] lwd0 = pw ? wdB : wdp;
  wire [23:0] lwd1 = pw ? wdp : wdB;

  // ------------------------------------------------------------------ BCM engines
  wire [AW-1:0] bra0, bra1, bwa0, bwa1;
  wire brq0, brq1, bwq0, bwq1;
  wire [23:0] bwd0, bwd1;
  wire [23:0] res_w [0:NBF-1];                        // {c1, c0} of each engine at the write tap
  genvar e;
  generate
    for (e = 0; e < NBF; e = e + 1) begin : g_eng
      reg [23:0] fb0, fb1, gb0, gb1, ab0, ab1;
      reg [11:0] t1, tA, t3, c0r, c1r;
      reg sg;
      // capture bank data of this engine
      wire [23:0] rdf = (NBF == 2) ? ((e == 0) ? rd0 : rd1) : (s_cf[0] ? rd1 : rd0);
      wire [23:0] rdg = (NBF == 2) ? ((e == 0) ? rd0 : rd1) : (s_cg[0] ? rd1 : rd0);
      wire [23:0] rda = (NBF == 2) ? ((e == 0) ? rd0 : rd1) : (s_ca[0] ? rd1 : rd0);
      always @(posedge clk) begin
        if (t_cf) begin if (s_cf[0]) fb1 <= rdf; else fb0 <= rdf; end
        if (t_cg) begin if (s_cg[0]) gb1 <= rdg; else gb0 <= rdg; end
        if (t_ca) begin if (s_ca[0]) ab1 <= rda; else ab0 <= rda; end
      end
      // multiplications
      wire t_i0 = pd[O_I0];
      wire t_i1 = pd[O_I1];
      wire t_i2 = pd[O_I2];
      wire t_i3 = pd[O_I3];
      wire t_i4 = pd[O_I4];
      wire p0 = s_i0[0];
      wire p1 = s_i1[0];
      wire p3 = s_i3[0];
      wire p4 = s_i4[0];
      wire [23:0] f0 = p0 ? fb1 : fb0;
      wire [23:0] g0 = p0 ? gb1 : gb0;
      wire [23:0] f1 = p1 ? fb1 : fb0;
      wire [23:0] g1 = p1 ? gb1 : gb0;
      wire [23:0] a1 = p1 ? ab1 : ab0;
      wire [23:0] f3 = p3 ? fb1 : fb0;
      wire [23:0] g3 = p3 ? gb1 : gb0;
      wire [23:0] a3 = p3 ? ab1 : ab0;
      wire [23:0] f4 = p4 ? fb1 : fb0;
      wire [23:0] g4 = p4 ? gb1 : gb0;
      wire [11:0] wg = sg ? wr_nq : wr_q;
      wire [11:0] uu1 = is_acc ? a1[11:0] : 12'd0;
      wire [11:0] uu3 = is_acc ? a3[23:12] : 12'd0;
      assign cu[12*e +: 12] = t_i1 ? uu1 : (t_i2 ? tA : (t_i3 ? uu3 : (t_i4 ? t3 : 12'd0)));
      assign cv_[12*e +: 12] = t_i0 ? f0[23:12] : (t_i1 ? f1[11:0] : (t_i2 ? t1 : (t_i3 ? f3[23:12] : (t_i4 ? f4[11:0] : 12'd0))));
      assign cw[12*e +: 12] = t_i0 ? g0[23:12] : (t_i1 ? g1[11:0] : (t_i2 ? wg : (t_i3 ? g3[11:0] : (t_i4 ? g4[23:12] : 12'd0))));
      wire [11:0] xe = bx[12*e +: 12];
      always @(posedge clk) begin
        if (pd[O_I0 + PIPE]) t1 <= xe;
        if (pd[O_I1 + PIPE]) tA <= xe;
        if (pd[O_I2 + PIPE]) c0r <= xe;
        if (pd[O_I3 + PIPE]) t3 <= xe;
        if (pd[O_I4 + PIPE]) c1r <= xe;
        if (t_g) sg <= ((NBF == 2) ? (e == 1) : s_g[0]) ^ (^m_g);
      end
      assign res_w[e] = {c1r, c0r};
    end
  endgenerate
  // bank requests of the BCM (NBF = 2: engine = bank, NBF = 1: bank = pair number & 1)
  wire mb_rf0 = (NBF == 2) ? 1'b1 : !s_rf[0];
  wire mb_rf1 = (NBF == 2) ? 1'b1 : s_rf[0];
  wire mb_rg0 = (NBF == 2) ? 1'b1 : !s_rg[0];
  wire mb_rg1 = (NBF == 2) ? 1'b1 : s_rg[0];
  wire mb_ra0 = (NBF == 2) ? 1'b1 : !s_ra[0];
  wire mb_ra1 = (NBF == 2) ? 1'b1 : s_ra[0];
  wire mb_w0 = (NBF == 2) ? 1'b1 : !s_w[0];
  wire mb_w1 = (NBF == 2) ? 1'b1 : s_w[0];
  assign brq0 = (t_rf && mb_rf0) || (t_rg && mb_rg0) || (t_ra && mb_ra0);
  assign brq1 = (t_rf && mb_rf1) || (t_rg && mb_rg1) || (t_ra && mb_ra1);
  assign bra0 = (t_rf && mb_rf0) ? a_rf : ((t_rg && mb_rg0) ? a_rg : a_ra);
  assign bra1 = (t_rf && mb_rf1) ? a_rf : ((t_rg && mb_rg1) ? a_rg : a_ra);
  assign bwq0 = t_w && mb_w0;
  assign bwq1 = t_w && mb_w1;
  assign bwa0 = a_w;
  assign bwa1 = a_w;
  assign bwd0 = res_w[0];
  assign bwd1 = res_w[NBF - 1];

  // ------------------------------------------------------------------ memory ports
  wire rq0 = is_bcm ? brq0 : lrq0;
  wire rq1 = is_bcm ? brq1 : lrq1;
  wire [AW-1:0] ra0 = is_bcm ? bra0 : lra0;
  wire [AW-1:0] ra1 = is_bcm ? bra1 : lra1;
  wire wq0 = is_bcm ? bwq0 : lwq0;
  wire wq1 = is_bcm ? bwq1 : lwq1;
  wire [AW-1:0] wa0 = is_bcm ? bwa0 : lwa0;
  wire [AW-1:0] wa1 = is_bcm ? bwa1 : lwa1;
  wire [23:0] wd0 = is_bcm ? bwd0 : lwd0;
  wire [23:0] wd1 = is_bcm ? bwd1 : lwd1;
  generate
    if (NBF == 1) begin : g_port1
      assign b0_req = rq0 || wq0;  assign b0_we = wq0;  assign b0_addr = wq0 ? wa0 : ra0;  assign b0_wdata = wd0;
      assign b1_req = rq1 || wq1;  assign b1_we = wq1;  assign b1_addr = wq1 ? wa1 : ra1;  assign b1_wdata = wd1;
      assign b0_wreq = 1'b0;  assign b0_waddr = {AW{1'b0}};
      assign b1_wreq = 1'b0;  assign b1_waddr = {AW{1'b0}};
    end else begin : g_port2
      assign b0_req = rq0;  assign b0_we = 1'b0;  assign b0_addr = ra0;  assign b0_wdata = wd0;
      assign b1_req = rq1;  assign b1_we = 1'b0;  assign b1_addr = ra1;  assign b1_wdata = wd1;
      assign b0_wreq = wq0;  assign b0_waddr = wa0;
      assign b1_wreq = wq1;  assign b1_waddr = wa1;
    end
  endgenerate
endmodule
`default_nettype wire
