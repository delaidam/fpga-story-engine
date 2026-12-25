// Rescale unit. Same function as rs() in model_int.py:
//   shift > 0 : add 2^(shift-1), arithmetic shift right by shift (round half up, ties towards +infinity)
//   shift <= 0: exact left shift by -shift
//   then saturate symmetrically to +-(2^(bits-1)-1), bits = 8, 15, 16 or 17 (sel = 0..3).
// Legal shift range: -8 .. 40 (shift is a 7-bit signed input; values outside the range give undefined results).
// Three pipeline stages, all advance together when en = 1. Registers that carry data have no reset, only the valid bits do.
module rescale (
    input  logic               clk,
    input  logic               rst,
    input  logic               en,         // pipeline advance (global stall when low)
    input  logic               in_valid,
    input  logic signed [39:0] in_sum,
    input  logic signed [6:0]  in_shift,
    input  logic        [1:0]  in_sel,
    output logic               out_valid,
    output logic signed [39:0] out_sum,    // the unscaled sum, delayed to stay with its result
    output logic signed [16:0] out_res
);
  // Work in a domain scaled by 2^8 so that a left shift of up to 8 becomes a right shift by 0..8 and the rounding
  // constant is always an integer: x = sum << 8, total right shift t = shift + 8 (0..48).
  logic signed [48:0] za, yb;
  logic        [5:0]  ta;
  logic        [1:0]  sela, selb;
  logic signed [39:0] suma, sumb;
  logic               va, vb;

  // Stage A: scale by 2^8 and add the rounding constant (only when shifting right by at least 1)
  logic signed [6:0]  t7;
  logic signed [48:0] x49, rnd;
  logic               unused_t7;               // bit 6 of t7 is 0 for legal shifts
  assign unused_t7 = &{1'b0, t7[6]};
  always_comb begin
    t7  = in_shift + 7'sd8;                                // 0..48 for legal shifts
    x49 = {{9{in_sum[39]}}, in_sum} << 8;
    rnd = '0;
    if (in_shift > 7'sd0) begin
`ifdef BUG_ROUND
      rnd = (49'sd1 << (t7[5:0] - 6'd1)) - 49'sd1;       // injected bug: ties round down
`else
      rnd = 49'sd1 << (t7[5:0] - 6'd1);
`endif
    end
  end

  always_ff @(posedge clk) begin
    if (en) begin
      za   <= x49 + rnd;
`ifdef BUG_SHLEFT
      ta   <= (in_shift > 7'sd0) ? t7[5:0] : 6'd8;         // injected bug: left shifts ignored
`else
      ta   <= t7[5:0];
`endif
      sela <= in_sel;
      suma <= in_sum;
    end
  end

  // Stage B: arithmetic shift right
  always_ff @(posedge clk) begin
    if (en) begin
      yb   <= za >>> ta;
      selb <= sela;
      sumb <= suma;
    end
  end

  // Stage C: symmetric saturation (the most negative code never appears)
  logic signed [16:0] lim;
  always_comb begin
    case (selb)
      2'd0:    lim = 17'sd127;
      2'd1:    lim = 17'sd16383;
      2'd2:    lim = 17'sd32767;
      default: lim = 17'sd65535;
    endcase
  end
  logic signed [16:0] satv;
  logic signed [48:0] limw;
  assign limw = 49'(lim);                // lim is positive, so this is a plain widening
  always_comb begin
    if (yb > limw)                satv = lim;
`ifdef BUG_SATNEG
    else if (yb < -limw - 49'sd1) satv = -lim - 17'sd1;   // injected bug: asymmetric negative limit
`else
    else if (yb < -limw)          satv = -lim;
`endif
    else                                       satv = yb[16:0];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      va <= 1'b0; vb <= 1'b0; out_valid <= 1'b0;
    end else if (en) begin
      va <= in_valid; vb <= va; out_valid <= vb;
    end
    if (en) begin
      out_res <= satv;
      out_sum <= sumb;
    end
  end
endmodule
