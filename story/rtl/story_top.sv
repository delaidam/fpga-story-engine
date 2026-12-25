// Board top for the Tang Nano 20K: 27 MHz clock, USB-UART (rx 70, tx 69) and the embedded SDRAM. Nothing else is driven, no LEDs.
// Port names of the SDRAM are the special names of the GW2AR-18 package; the tools connect them to the memory inside the package.
// The PLL makes the 54 MHz system clock and the SDRAM clock; PHASE is the static phase of the SDRAM clock in 22.5 degree steps
// (6 = 135 degrees at 54 MHz, the value found by the SDRAM tests).
module story_top #(
    parameter logic [3:0] PHASE = 4'd6,
    parameter int BAUD = 115200               // only the bit-level simulation changes this (shorter bit time)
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
  sdram_pll #(.DYN(1'b0), .PHASE_STATIC(PHASE)) u_pll (
      .clk_in(clk_27), .psda(4'd0), .clk_sys(clk_sys), .clk_sdram(clk_sdram), .lock(lock)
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
  story_sys #(.BAUD(BAUD)) u_sys (
      .clk(clk_sys), .rst(rst), .rxd(uart_rx), .txd(uart_tx),
      .sd_cke(O_sdram_cke), .sd_cs_n(O_sdram_cs_n), .sd_ras_n(O_sdram_ras_n), .sd_cas_n(O_sdram_cas_n), .sd_we_n(O_sdram_wen_n),
      .sd_dqm(O_sdram_dqm), .sd_addr(O_sdram_addr), .sd_ba(O_sdram_ba), .dq_out(dq_out), .dq_oe(dq_oe), .dq_in(dq_in)
  );
  assign IO_sdram_dq = dq_oe ? dq_out : 32'bz;
  assign dq_in = IO_sdram_dq;
endmodule
