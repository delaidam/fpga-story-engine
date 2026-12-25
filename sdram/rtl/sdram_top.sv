// Tang Nano 20K top: 27 MHz clock, USB-UART (rx 70, tx 69) and the embedded SDRAM. Nothing else is driven.
// Port names of the SDRAM are the special names of the GW2AR-18 package; the tools connect them to the memory inside the package.
module sdram_top #(
    parameter bit DYN_PHASE = 1'b0,
    parameter logic [3:0] PHASE = 4'd4,
    parameter int CAP_LATE = 0
) (
    input  logic        clk_27,
    input  logic        uart_rx,
    output logic        uart_tx,
    output logic        O_sdram_clk,
    output logic        O_sdram_cke,
    output logic        O_sdram_cs_n,
    output logic        O_sdram_cas_n,
    output logic        O_sdram_ras_n,
    output logic        O_sdram_wen_n,
    output logic [3:0]  O_sdram_dqm,
    output logic [10:0] O_sdram_addr,
    output logic [1:0]  O_sdram_ba,
    inout  wire  [31:0] IO_sdram_dq
);
  logic       clk_sys, clk_sdram, lock;
  logic [3:0] phase;
  sdram_pll #(.DYN(DYN_PHASE), .PHASE_STATIC(PHASE)) u_pll (
      .clk_in(clk_27), .psda(phase), .clk_sys(clk_sys), .clk_sdram(clk_sdram), .lock(lock)
  );
  assign O_sdram_clk = clk_sdram;

  // the lock signal is watched for 2.4 ms (65536 clocks of 27 MHz) before the logic is released
  logic [16:0] lcnt;
  logic        lock_ok;
  always_ff @(posedge clk_27) begin
    if (!lock) begin lcnt <= '0; lock_ok <= 1'b0; end
    else begin
      if (!lcnt[16]) lcnt <= lcnt + 17'd1;
      lock_ok <= lcnt[16];
    end
  end
  logic [2:0] rs;
  always_ff @(posedge clk_sys or negedge lock_ok) begin
    if (!lock_ok) rs <= 3'b000; else rs <= {rs[1:0], 1'b1};
  end
  logic rst;
  assign rst = !rs[2];

  logic [31:0] dq_out, dq_in;
  logic        dq_oe;
  sdram_sys #(.DYN_PHASE(DYN_PHASE), .PHASE_DEF(PHASE), .CAP_LATE(CAP_LATE)) u_sys (
      .clk(clk_sys), .rst(rst), .rxd(uart_rx), .txd(uart_tx), .phase(phase),
      .sd_cke(O_sdram_cke), .sd_cs_n(O_sdram_cs_n), .sd_ras_n(O_sdram_ras_n), .sd_cas_n(O_sdram_cas_n), .sd_we_n(O_sdram_wen_n),
      .sd_dqm(O_sdram_dqm), .sd_addr(O_sdram_addr), .sd_ba(O_sdram_ba), .dq_out(dq_out), .dq_oe(dq_oe), .dq_in(dq_in)
  );
  assign IO_sdram_dq = dq_oe ? dq_out : 32'bz;
  assign dq_in = IO_sdram_dq;
endmodule
