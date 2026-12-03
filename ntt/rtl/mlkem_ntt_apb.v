// mlkem_ntt_apb: AMBA APB3 register wrapper around mlkem_ntt_core (plain Verilog-2005).
// The memory ports of the core pass straight through; the user connects two SRAM banks (see README).
//
// APB3: no wait states (PREADY is always 1). Registers are 32 bit, word aligned, PADDR[7:0] is a byte address.
//
//   0x00 ID        RO   32'h4D4C4E54 (ASCII "MLNT")
//   0x04 VERSION   RO   {major[15:0], minor[7:0], patch[7:0]} = 32'h00010000 (1.0.0)
//   0x08 CONFIG    RO   [3:0] NBF  [7:4] LR  [11:8] PIPE  [19:16] NSLOT  (the parameters of this instance)
//   0x0C CTRL      RW   [0] start (write 1 to start a command, always reads 0)
//                       [10:8] cmd  [14:12] src_a  [18:16] src_b  [22:20] dst  (read back what was written; other bits read 0)
//   0x10 STATUS    mixed [0] busy (RO)  [1] done (sticky, write 1 to clear)  [2] err (sticky, write 1 to clear)
//                       busy stays 1 through the cycle in which the core reports done, so busy = 0 is never seen without done = 1.
//   0x14 IRQ_MASK  RW   [1] done enable  [2] err enable (same bit positions as STATUS)
//   irq = (STATUS.done & IRQ_MASK[1]) | (STATUS.err & IRQ_MASK[2])  (level, no edge logic).
//
// A write to CTRL with start = 1 starts the command described by the fields written in the same transfer.
// Rejected starts set STATUS.err and run nothing (no memory access): a start while busy (the running command is not touched),
// cmd 6 or 7, a slot field >= NSLOT, and the slot combinations the core refuses (BCM / ACC with src_a = src_b, ACC with dst = src_a or src_b).
//
// PSLVERR is 1 in the access phase of a transfer to an unmapped address (a read or a write; PRDATA is 0, nothing is written),
// to an address with PADDR[1:0] != 0, and of a write to a read-only register (ID, VERSION, CONFIG; nothing is written).
// A write to STATUS bit 0 (busy) is ignored without an error. PSLVERR is 0 outside the access phase.
// Reset (PRESETn low, synchronous) also resets the core: a running command is stopped, memory content is not touched.
`default_nettype none
module mlkem_ntt_apb #(
  parameter NBF = 1, parameter LR = 1, parameter PIPE = 0, parameter NSLOT = 4, parameter ROMCASE = 0
) (
  input wire PCLK, input wire PRESETn,
  input wire PSEL, input wire PENABLE, input wire PWRITE,
  input wire [7:0] PADDR, input wire [31:0] PWDATA,
  output wire [31:0] PRDATA, output wire PREADY, output wire PSLVERR,
  output wire irq,
  output wire b0_req, output wire b0_we, output wire [$clog2(NSLOT)+5:0] b0_addr, output wire [23:0] b0_wdata, input wire [23:0] b0_rdata,
  output wire b0_wreq, output wire [$clog2(NSLOT)+5:0] b0_waddr,
  output wire b1_req, output wire b1_we, output wire [$clog2(NSLOT)+5:0] b1_addr, output wire [23:0] b1_wdata, input wire [23:0] b1_rdata,
  output wire b1_wreq, output wire [$clog2(NSLOT)+5:0] b1_waddr);

  localparam SW = $clog2(NSLOT);
  localparam [31:0] NSLOT32 = NSLOT;
  localparam [31:0] NBF32 = NBF;
  localparam [31:0] LR32 = LR;
  localparam [31:0] PIPE32 = PIPE;
  localparam [3:0] NSLOT4 = NSLOT32[3:0];
  localparam [31:0] ID_VALUE = 32'h4D4C4E54;
  localparam [31:0] VERSION_VALUE = 32'h00010000;
  localparam [3:0] NBF4 = NBF32[3:0];
  localparam [3:0] LR4 = LR32[3:0];
  localparam [3:0] PIPE4 = PIPE32[3:0];
  localparam [31:0] CONFIG_VALUE = {12'd0, NSLOT4, 4'd0, PIPE4, LR4, NBF4};

  localparam [5:0] A_ID = 6'd0;
  localparam [5:0] A_VERSION = 6'd1;
  localparam [5:0] A_CONFIG = 6'd2;
  localparam [5:0] A_CTRL = 6'd3;
  localparam [5:0] A_STATUS = 6'd4;
  localparam [5:0] A_IRQ_MASK = 6'd5;

  // ------------------------------------------------------------------ address decode
  wire aligned = (PADDR[1:0] == 2'b00);
  wire [5:0] widx = PADDR[7:2];
  wire hit_id = aligned && (widx == A_ID);
  wire hit_ver = aligned && (widx == A_VERSION);
  wire hit_cfg = aligned && (widx == A_CONFIG);
  wire hit_ctrl = aligned && (widx == A_CTRL);
  wire hit_stat = aligned && (widx == A_STATUS);
  wire hit_mask = aligned && (widx == A_IRQ_MASK);
  wire hit_ro = hit_id || hit_ver || hit_cfg;
  wire mapped = hit_ro || hit_ctrl || hit_stat || hit_mask;
  wire access = PSEL && PENABLE;
  wire wr_ok = access && PWRITE && mapped && !hit_ro;       // a write that takes effect
  assign PREADY = 1'b1;
  assign PSLVERR = access && (!mapped || (PWRITE && hit_ro));

  // ------------------------------------------------------------------ fields of the CTRL write data
  wire f_start = PWDATA[0];
  wire [2:0] f_cmd = PWDATA[10:8];
  wire [2:0] f_sa = PWDATA[14:12];
  wire [2:0] f_sb = PWDATA[18:16];
  wire [2:0] f_dst = PWDATA[22:20];
  wire slot_oob = ({1'b0, f_sa} >= NSLOT4) || ({1'b0, f_sb} >= NSLOT4) || ({1'b0, f_dst} >= NSLOT4);
  wire start_req = wr_ok && hit_ctrl && f_start;
  wire start_core = start_req && !slot_oob;
  wire start_oob = start_req && slot_oob;

  // ------------------------------------------------------------------ registers
  reg [2:0] ctrl_cmd, ctrl_sa, ctrl_sb, ctrl_dst;
  reg [2:1] mask_q;
  reg done_q, err_q;
  wire core_busy, core_done, core_err;
  always @(posedge PCLK) begin
    if (!PRESETn) begin
      ctrl_cmd <= 3'd0; ctrl_sa <= 3'd0; ctrl_sb <= 3'd0; ctrl_dst <= 3'd0;
      mask_q <= 2'd0;
      done_q <= 1'b0; err_q <= 1'b0;
    end else begin
      if (wr_ok && hit_ctrl) begin
        ctrl_cmd <= f_cmd; ctrl_sa <= f_sa; ctrl_sb <= f_sb; ctrl_dst <= f_dst;
      end
      if (wr_ok && hit_mask) mask_q <= PWDATA[2:1];
      if (wr_ok && hit_stat) begin
        if (PWDATA[1]) done_q <= 1'b0;
        if (PWDATA[2]) err_q <= 1'b0;
      end
      if (core_done) done_q <= 1'b1;                       // a new event wins over a clear in the same cycle
      if (core_err || start_oob) err_q <= 1'b1;
    end
  end
  assign irq = (done_q && mask_q[1]) || (err_q && mask_q[2]);

  // ------------------------------------------------------------------ read data
  wire [31:0] ctrl_rd = {9'd0, ctrl_dst, 1'b0, ctrl_sb, 1'b0, ctrl_sa, 1'b0, ctrl_cmd, 8'd0};
  wire busy_vis = core_busy || core_done;               // busy falls in the same cycle in which done becomes visible
  wire [31:0] stat_rd = {29'd0, err_q, done_q, busy_vis};
  wire [31:0] mask_rd = {29'd0, mask_q, 1'b0};
  reg [31:0] rd_mux;
  always @(*) begin
    rd_mux = 32'd0;
    if (hit_id) rd_mux = ID_VALUE;
    else if (hit_ver) rd_mux = VERSION_VALUE;
    else if (hit_cfg) rd_mux = CONFIG_VALUE;
    else if (hit_ctrl) rd_mux = ctrl_rd;
    else if (hit_stat) rd_mux = stat_rd;
    else if (hit_mask) rd_mux = mask_rd;
  end
  assign PRDATA = rd_mux;

  // ------------------------------------------------------------------ core
  mlkem_ntt_core #(.NBF(NBF), .LR(LR), .PIPE(PIPE), .NSLOT(NSLOT), .ROMCASE(ROMCASE)) core(
    .clk(PCLK), .rst_n(PRESETn),
    .start(start_core), .cmd(f_cmd), .src_a(f_sa[SW-1:0]), .src_b(f_sb[SW-1:0]), .dst(f_dst[SW-1:0]),
    .busy(core_busy), .done(core_done), .err(core_err),
    .b0_req(b0_req), .b0_we(b0_we), .b0_addr(b0_addr), .b0_wdata(b0_wdata), .b0_rdata(b0_rdata), .b0_wreq(b0_wreq), .b0_waddr(b0_waddr),
    .b1_req(b1_req), .b1_we(b1_we), .b1_addr(b1_addr), .b1_wdata(b1_wdata), .b1_rdata(b1_rdata), .b1_wreq(b1_wreq), .b1_waddr(b1_waddr));
endmodule
`default_nettype wire
