module tb_rope (
    input logic clk, input logic rst, input logic in_v, input logic [8:0] pos, input logic [1:0] pair,
    input logic signed [15:0] a, input logic signed [15:0] b, input logic signed [6:0] sh,
    output logic out_v, output logic signed [15:0] oa, output logic signed [15:0] ob);
  rope_unit u (.*);
endmodule
