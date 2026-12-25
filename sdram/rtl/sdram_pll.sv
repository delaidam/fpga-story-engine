// The only file that touches the Gowin PLL primitive. 27 MHz in, system clock (phase 0) and SDRAM clock (phase psda x 22.5 degrees).
// 27 MHz x 2 = 54 MHz; VCO = 54 x 16 = 864 MHz (assumed to be inside the VCO range of the data sheet, which is not installed).
// For 81 MHz use FBDIV_SEL = 2 and ODIV_SEL = 8 (VCO 648 MHz).
// DYN = 1: the phase comes from psda (dynamic, duty cycle kept at 50 % by DUTYDA = psda + 8). DYN = 0: static phase PHASE_STATIC.
// lock is high when the PLL reports lock; it may glitch while locking, so the top stretches it.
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
  localparam logic [3:0] DUTY_STATIC = PHASE_STATIC + 4'd8;
  function automatic string b4(input logic [3:0] v);
    return {v[3] ? "1" : "0", v[2] ? "1" : "0", v[1] ? "1" : "0", v[0] ? "1" : "0"};
  endfunction
  logic [3:0] ps_use, duty_use;
  assign ps_use   = DYN ? psda : PHASE_STATIC;
  assign duty_use = ps_use + 4'd8;
  logic unused_o1, unused_o2;
  rPLL #(
      .FCLKIN("27"), .DYN_IDIV_SEL("false"), .IDIV_SEL(0), .DYN_FBDIV_SEL("false"), .FBDIV_SEL(FBDIV_SEL),
      .DYN_ODIV_SEL("false"), .ODIV_SEL(ODIV_SEL),
      .PSDA_SEL(DYN ? "0000" : b4(PHASE_STATIC)),
      .DYN_DA_EN(DYN ? "true" : "false"),
      .DUTYDA_SEL(DYN ? "1000" : b4(DUTY_STATIC)),
      .CLKOUT_FT_DIR(1'b1), .CLKOUTP_FT_DIR(1'b1), .CLKOUT_DLY_STEP(0), .CLKOUTP_DLY_STEP(0),
      .CLKFB_SEL("internal"), .CLKOUT_BYPASS("false"), .CLKOUTP_BYPASS("false"), .CLKOUTD_BYPASS("false"),
      .DYN_SDIV_SEL(2), .CLKOUTD_SRC("CLKOUT"), .CLKOUTD3_SRC("CLKOUT"), .DEVICE("GW2AR-18C")
  ) u_pll (
      .CLKIN(clk_in), .CLKFB(1'b0), .RESET(1'b0), .RESET_P(1'b0), .FBDSEL(6'b0), .IDSEL(6'b0), .ODSEL(6'b0),
      .PSDA(ps_use), .DUTYDA(duty_use), .FDLY(4'b1111),
      .CLKOUT(clk_sys), .LOCK(lock), .CLKOUTP(clk_sdram), .CLKOUTD(unused_o1), .CLKOUTD3(unused_o2)
  );
endmodule
