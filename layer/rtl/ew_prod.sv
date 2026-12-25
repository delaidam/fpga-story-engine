// Elementwise product with rescale: y = rs(a * b, sh, 16), same as the hu step of the model. Latency 5 clocks, one per clock.
module ew_prod #(
    parameter bit BUG_ROUND = 1'b0       // negative control: rounding constant missing
) (
    input  logic               clk,
    input  logic               rst,
    input  logic               in_v,
    input  logic signed [15:0] a,
    input  logic signed [15:0] b,
    input  logic signed [6:0]  sh,
    output logic               out_v,
    output logic signed [15:0] y
);
  logic signed [31:0] p_r, p_c;
  logic signed [6:0]  sh1;
  logic               v1;
  assign p_c = a * b;
  always_ff @(posedge clk) begin
    if (rst) v1 <= 1'b0; else v1 <= in_v;
    p_r <= p_c; sh1 <= sh;
  end
  logic [15:0] yy;
  logic [0:0]  tg;
  rs_pipe #(.W(32), .LMAX(4), .RMAX(24), .OB(16), .UNS(1'b0), .BUG(BUG_ROUND)) u_r (
      .clk(clk), .rst(rst), .v_in(v1), .a(p_r), .s(sh1), .tag_in(1'b0), .v_out(out_v), .y(yy), .tag_out(tg));
  assign y = signed'(yy);
  logic unused;
  assign unused = &{1'b0, tg};
endmodule
