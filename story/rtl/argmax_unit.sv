// Running argmax over a stream of signed values: keeps the index of the largest value, the lowest index wins ties
// (the same rule as numpy argmax). clr starts a new search; v marks a valid element with its index and value.
module argmax_unit (
    input  logic               clk,
    input  logic               clr,
    input  logic               v,
    input  logic [8:0]         idx,
    input  logic signed [39:0] val,
    output logic [8:0]         best_idx,
    output logic signed [39:0] best_val
);
  logic have;
  logic take;
`ifdef BUG_TIE_LAST
  assign take = !have || (val >= best_val);               // injected bug: on a tie the later index wins
`else
  assign take = !have || (val > best_val);
`endif
  always_ff @(posedge clk) begin
    if (clr) have <= 1'b0;
    else if (v && take) begin best_val <= val; best_idx <= idx; have <= 1'b1; end
  end
endmodule
