// Residual add with saturation: y = sat(x + t, 16 bits symmetric), same as sat(x + t, 16) in model_int.py. One clock latency.
module resid_add (
    input  logic               clk,
    input  logic               rst,
    input  logic               in_v,
    input  logic signed [15:0] x,
    input  logic signed [16:0] t,
    output logic               out_v,
    output logic signed [15:0] y
);
  logic signed [17:0] s;
  assign s = 18'(x) + 18'(t);
  always_ff @(posedge clk) begin
    if (rst) out_v <= 1'b0; else out_v <= in_v;
`ifdef BUG_NOSAT_RES
    y <= s[15:0];                                      // injected bug: no saturation
`else
    if (s > 18'sd32767)       y <= 16'sd32767;
    else if (s < -18'sd32767) y <= -16'sd32767;
    else                      y <= s[15:0];
`endif
  end
endmodule
