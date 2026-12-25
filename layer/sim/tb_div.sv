module tb_div (
    input  logic clk, input logic rst, input logic start, input logic [39:0] num, input logic [24:0] den,
    output logic busy, output logic done, output logic [15:0] q);
  div_seq u (.clk(clk), .rst(rst), .start(start), .num(num), .den(den), .busy(busy), .done(done), .q(q));
endmodule
