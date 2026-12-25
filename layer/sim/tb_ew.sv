module tb_ew (
    input logic clk, input logic rst,
    input logic r_v, input logic signed [15:0] r_x, input logic signed [16:0] r_t, output logic r_ov, output logic signed [15:0] r_y,
    input logic p_v, input logic signed [15:0] p_a, input logic signed [15:0] p_b, input logic signed [6:0] p_sh,
    output logic p_ov, output logic signed [15:0] p_y);
  resid_add ur (.clk(clk), .rst(rst), .in_v(r_v), .x(r_x), .t(r_t), .out_v(r_ov), .y(r_y));
  ew_prod up (.clk(clk), .rst(rst), .in_v(p_v), .a(p_a), .b(p_b), .sh(p_sh), .out_v(p_ov), .y(p_y));
endmodule
