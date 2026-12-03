// mlkem_ntt_top: mlkem_ntt_apb plus two behavioural memory banks (mlkem_ntt_mem). For demos and tests only.
// A real design connects its own SRAM to the memory ports of mlkem_ntt_apb and does not use this file.
// The banks are plain reg arrays (NSLOT * 64 words of 24 bit each); a test bench can reach them as mem0.mem and mem1.mem.
// Parameters and the register map are those of mlkem_ntt_apb.
`default_nettype none
module mlkem_ntt_top #(
  parameter NBF = 1, parameter LR = 1, parameter PIPE = 0, parameter NSLOT = 4, parameter ROMCASE = 0
) (
  input wire PCLK, input wire PRESETn,
  input wire PSEL, input wire PENABLE, input wire PWRITE,
  input wire [7:0] PADDR, input wire [31:0] PWDATA,
  output wire [31:0] PRDATA, output wire PREADY, output wire PSLVERR,
  output wire irq);

  localparam AW = $clog2(NSLOT) + 6;
  wire b0_req, b0_we, b0_wreq, b1_req, b1_we, b1_wreq;
  wire [AW-1:0] b0_addr, b0_waddr, b1_addr, b1_waddr;
  wire [23:0] b0_wdata, b1_wdata, b0_rdata, b1_rdata;

  mlkem_ntt_apb #(.NBF(NBF), .LR(LR), .PIPE(PIPE), .NSLOT(NSLOT), .ROMCASE(ROMCASE)) apb(
    .PCLK(PCLK), .PRESETn(PRESETn), .PSEL(PSEL), .PENABLE(PENABLE), .PWRITE(PWRITE), .PADDR(PADDR), .PWDATA(PWDATA),
    .PRDATA(PRDATA), .PREADY(PREADY), .PSLVERR(PSLVERR), .irq(irq),
    .b0_req(b0_req), .b0_we(b0_we), .b0_addr(b0_addr), .b0_wdata(b0_wdata), .b0_rdata(b0_rdata), .b0_wreq(b0_wreq), .b0_waddr(b0_waddr),
    .b1_req(b1_req), .b1_we(b1_we), .b1_addr(b1_addr), .b1_wdata(b1_wdata), .b1_rdata(b1_rdata), .b1_wreq(b1_wreq), .b1_waddr(b1_waddr));

  mlkem_ntt_mem #(.LR(LR), .DUAL(NBF == 2), .DEPTH(NSLOT * 64)) mem0(.clk(PCLK), .req(b0_req), .we(b0_we), .addr(b0_addr),
    .wreq(b0_wreq), .waddr(b0_waddr), .wdata(b0_wdata), .rdata(b0_rdata));
  mlkem_ntt_mem #(.LR(LR), .DUAL(NBF == 2), .DEPTH(NSLOT * 64)) mem1(.clk(PCLK), .req(b1_req), .we(b1_we), .addr(b1_addr),
    .wreq(b1_wreq), .waddr(b1_waddr), .wdata(b1_wdata), .rdata(b1_rdata));
endmodule
`default_nettype wire
