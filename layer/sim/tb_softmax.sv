module tb_softmax (
    input  logic clk, input logic rst, input logic signed [6:0] sh_d, input logic start, input logic s1_v, input logic s2_v,
    input  logic signed [39:0] s_data, output logic pipe_idle, input logic div_start, output logic div_done,
    input  logic [7:0] pr_addr, output logic [15:0] pr_e, output logic [15:0] pr_o,
    output logic tr_v, output logic [1:0] tr_k, output logic [8:0] tr_idx, output logic [24:0] tr_val
);
  softmax_unit u (.*);
endmodule
