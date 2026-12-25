module tb_silu (
    input logic clk, input logic rst, input logic in_v, input logic signed [15:0] g, input logic signed [6:0] sh,
    output logic out_v, output logic signed [15:0] out_a);
  silu_unit u (.*);
endmodule
