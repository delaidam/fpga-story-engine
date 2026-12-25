// RoPE unit, same steps as IntModel.rope for one pair:  a' = rs(a*c - b*d, sh, 16),  b' = rs(a*d + b*c, sh, 16)
// with c, d = table[pos][pair]. The tables are read inside (11-bit address {pos, pair}). Latency 7 clocks, one pair per clock.
module rope_unit
  import layer_pkg::*;
#(
    parameter bit BUG_SIGN = 1'b0         // negative control: wrong sign of the b*d term
) (
    input  logic               clk,
    input  logic               rst,
    input  logic               in_v,
    input  logic [8:0]         pos,
    input  logic [1:0]         pair,
    input  logic signed [15:0] a,
    input  logic signed [15:0] b,
    input  logic signed [6:0]  sh,
    output logic               out_v,
    output logic signed [15:0] oa,
    output logic signed [15:0] ob
);
  logic [10:0]        addr;
  logic signed [15:0] c_q, d_q;
  assign addr = {pos, pair};
  rom_sync #(.W(16), .N(2048), .FILE(F_COS)) u_cos (.clk(clk), .addr(addr), .q(c_q));
  rom_sync #(.W(16), .N(2048), .FILE(F_SIN)) u_sin (.clk(clk), .addr(addr), .q(d_q));

  logic signed [15:0] a1, b1;
  logic signed [6:0]  sh1, sh2, sh3;
  logic               v1, v2, v3;
  logic signed [31:0] ac, bd, ad, bc, ac_c, bd_c, ad_c, bc_c;
  assign ac_c = a1 * c_q;
  assign bd_c = b1 * d_q;
  assign ad_c = a1 * d_q;
  assign bc_c = b1 * c_q;
  logic signed [32:0] xs, ys;
  always_ff @(posedge clk) begin
    if (rst) begin v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; end
    else begin v1 <= in_v; v2 <= v1; v3 <= v2; end
    a1 <= a; b1 <= b; sh1 <= sh; sh2 <= sh1; sh3 <= sh2;
    ac <= ac_c; bd <= bd_c; ad <= ad_c; bc <= bc_c;
`ifdef BUG_ROPE_SIGN
    xs <= 33'(ac) + 33'(bd);                 // injected bug: wrong sign
`else
    xs <= 33'(ac) - 33'(bd);
`endif
    ys <= 33'(ad) + 33'(bc);
  end
  logic        vx, vy;
  logic [15:0] yx, yy;
  logic [0:0]  tx, ty;
  rs_pipe #(.W(33), .LMAX(0), .RMAX(24), .OB(16), .UNS(1'b0)) u_rx (
      .clk(clk), .rst(rst), .v_in(v3), .a(xs), .s(sh3), .tag_in(1'b0), .v_out(vx), .y(yx), .tag_out(tx));
  rs_pipe #(.W(33), .LMAX(0), .RMAX(24), .OB(16), .UNS(1'b0)) u_ry (
      .clk(clk), .rst(rst), .v_in(v3), .a(ys), .s(sh3), .tag_in(1'b0), .v_out(vy), .y(yy), .tag_out(ty));
  assign out_v = vx;
  assign oa = signed'(yx);
  assign ob = signed'(yy);
  logic unused;
  assign unused = &{1'b0, vy, tx, ty, BUG_SIGN};
endmodule
