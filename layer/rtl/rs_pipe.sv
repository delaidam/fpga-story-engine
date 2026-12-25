// The one rescale of the project, same function as rs() in model_int.py:
//   shift s > 0: add 2^(s-1), arithmetic shift right by s (round half up); s <= 0: exact left shift by -s;
//   then saturate: signed symmetric +-(2^(OB-1)-1), or unsigned 0..2^OB-1 (UNS = 1).
// Legal shift range: -LMAX .. RMAX. Three pipeline stages (add, shift, saturate), no stall: a result appears 3 clocks after the input.
// A tag travels with the value. BUG = 1 removes the rounding constant (negative control).
module rs_pipe #(
    parameter int  W    = 40,
    parameter int  LMAX = 0,
    parameter int  RMAX = 16,
    parameter int  OB   = 16,
    parameter bit  UNS  = 1'b0,
    parameter int  TW   = 1,
    parameter bit  BUG  = 1'b0
) (
    input  logic                 clk,
    input  logic                 rst,
    input  logic                 v_in,
    input  logic signed [W-1:0]  a,
    input  logic signed [6:0]    s,
    input  logic [TW-1:0]        tag_in,
    output logic                 v_out,
    output logic [OB-1:0]        y,
    output logic [TW-1:0]        tag_out
);
  localparam int XW = W + LMAX + 1;
  localparam int TM = RMAX + LMAX;
  localparam int TB = (TM < 1) ? 1 : $clog2(TM + 1);

  // stage A: scale by 2^LMAX so that every legal shift becomes a right shift by t = s + LMAX, add the rounding constant
  logic signed [XW-1:0] za;
  logic [TB-1:0]        ta;
  logic                 va;
  logic [TW-1:0]        tga;
  // syn_keep is needed: without it the synthesis tool merges a product in front of this unit with the adder below into one DSP
  // block and loses the shift by LMAX of the product (seen in the netlist and on the board: results 16 times too small).
  logic signed [XW-1:0] x_w /* synthesis syn_keep = 1 */;
  logic signed [XW-1:0] rnd;
  logic signed [7:0]    t8;
  assign t8  = 8'(s) + 8'(LMAX);
  // a * 2^LMAX, sign-extended by one bit
  generate
    if (LMAX == 0) begin : g_noshift
      assign x_w = {a[W-1], a};
    end else begin : g_shift
      assign x_w = {a[W-1], a, {LMAX{1'b0}}};
    end
  endgenerate
  always_comb begin
    rnd = '0;
    if (s > 7'sd0 && !BUG) rnd = XW'(1) <<< (t8 - 8'sd1);
  end
  always_ff @(posedge clk) begin
    if (rst) va <= 1'b0; else va <= v_in;
    za  <= x_w + rnd;
    ta  <= t8[TB-1:0];
    tga <= tag_in;
  end

  // stage B: arithmetic shift right
  logic signed [XW-1:0] yb;
  logic                 vb;
  logic [TW-1:0]        tgb;
  always_ff @(posedge clk) begin
    if (rst) vb <= 1'b0; else vb <= va;
    yb  <= za >>> ta;
    tgb <= tga;
  end

  // stage C: saturate
  logic signed [XW-1:0] hi, lo;
  logic [OB-1:0]        sat_v;
  always_comb begin
    if (UNS) begin
      hi = (XW'(1) <<< OB) - XW'(1); lo = '0;
    end else begin
      hi = (XW'(1) <<< (OB - 1)) - XW'(1); lo = -hi;
    end
    if (yb > hi)      sat_v = hi[OB-1:0];
    else if (yb < lo) sat_v = lo[OB-1:0];
    else              sat_v = yb[OB-1:0];
  end
  always_ff @(posedge clk) begin
    if (rst) v_out <= 1'b0; else v_out <= vb;
    y       <= sat_v;
    tag_out <= tgb;
  end
endmodule
