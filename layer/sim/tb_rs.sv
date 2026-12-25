// Test wrapper: five configurations of rs_pipe (signed 16, 17, 15 bits; unsigned 21, 16 bits), shift range -4..20.
module tb_rs (
    input  logic        clk,
    input  logic        rst,
    input  logic        v_in,
    input  logic signed [39:0] a,
    input  logic signed [6:0]  s,
    output logic        v_out,
    output logic [15:0] y0,
    output logic [16:0] y1,
    output logic [14:0] y2,
    output logic [20:0] y3,
    output logic [15:0] y4
);
  logic [4:0] v;
  logic [0:0] t [5];
  rs_pipe #(.W(40), .LMAX(4), .RMAX(20), .OB(16), .UNS(1'b0)) u0 (.clk(clk), .rst(rst), .v_in(v_in), .a(a), .s(s), .tag_in(1'b0), .v_out(v[0]), .y(y0), .tag_out(t[0]));
  rs_pipe #(.W(40), .LMAX(4), .RMAX(20), .OB(17), .UNS(1'b0)) u1 (.clk(clk), .rst(rst), .v_in(v_in), .a(a), .s(s), .tag_in(1'b0), .v_out(v[1]), .y(y1), .tag_out(t[1]));
  rs_pipe #(.W(40), .LMAX(4), .RMAX(20), .OB(15), .UNS(1'b0)) u2 (.clk(clk), .rst(rst), .v_in(v_in), .a(a), .s(s), .tag_in(1'b0), .v_out(v[2]), .y(y2), .tag_out(t[2]));
  rs_pipe #(.W(40), .LMAX(4), .RMAX(20), .OB(21), .UNS(1'b1)) u3 (.clk(clk), .rst(rst), .v_in(v_in), .a(a), .s(s), .tag_in(1'b0), .v_out(v[3]), .y(y3), .tag_out(t[3]));
  rs_pipe #(.W(40), .LMAX(4), .RMAX(20), .OB(16), .UNS(1'b1)) u4 (.clk(clk), .rst(rst), .v_in(v_in), .a(a), .s(s), .tag_in(1'b0), .v_out(v[4]), .y(y4), .tag_out(t[4]));
  assign v_out = v[0];
  logic unused;
  assign unused = &{1'b0, v[4:1], t[0], t[1], t[2], t[3], t[4]};
endmodule
