// Simulation replacement of rtl/sdram_pll.sv (same module name and ports). The testbench toggles clk_in as a master clock that is
// 16 times faster than the system clock; this module divides it by 16 and delays the SDRAM clock by psda master ticks
// (one tick = 22.5 degrees of the system clock, the step of the real PLL). Not synthesizable.
module sdram_pll #(
    parameter bit DYN = 1'b0,
    parameter logic [3:0] PHASE_STATIC = 4'd4,
    parameter int FBDIV_SEL = 1,
    parameter int ODIV_SEL  = 16
) (
    input  logic       clk_in,
    input  logic [3:0] psda,
    output logic       clk_sys,
    output logic       clk_sdram,
    output logic       lock
);
  logic [3:0] cnt;
  logic [6:0] lk;
  logic [3:0] ps_use;
  assign ps_use = DYN ? psda : PHASE_STATIC;
  always @(posedge clk_in or negedge clk_in) begin
    cnt <= cnt + 4'd1;
    if (lk != 7'd100) lk <= lk + 7'd1;
  end
  initial begin cnt = '0; lk = '0; end
  assign clk_sys   = cnt[3];
  assign clk_sdram = ((cnt - ps_use) & 4'h8) != 4'h0;
  assign lock      = (lk == 7'd100);
  logic unused;
  assign unused = &{1'b0, FBDIV_SEL[0], ODIV_SEL[0]};
endmodule
