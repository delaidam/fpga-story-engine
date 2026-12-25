// Test bench for argmax_unit alone.
module tb_argmax (
    input  logic               clk,
    input  logic               clr,
    input  logic               v,
    input  logic [8:0]         idx,
    input  logic signed [39:0] val,
    output logic [8:0]         best_idx,
    output logic signed [39:0] best_val
);
  argmax_unit u (.clk(clk), .clr(clr), .v(v), .idx(idx), .val(val), .best_idx(best_idx), .best_val(best_val));
endmodule
