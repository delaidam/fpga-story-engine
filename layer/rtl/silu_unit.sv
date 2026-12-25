// SiLU with table interpolation, same steps as IntModel.silu:
//   u = rs(g, sh, 15);  i = u + 16384;  j = i >> 5;  r = i & 31;  out = T[j] + rs((T[j+1] - T[j]) * r, 5, 16)
// sh = f_g - 10. Latency 9 clocks, one value per clock.
module silu_unit
  import layer_pkg::*;
(
    input  logic               clk,
    input  logic               rst,
    input  logic               in_v,
    input  logic signed [15:0] g,
    input  logic signed [6:0]  sh,
    output logic               out_v,
    output logic signed [15:0] out_a
);
  logic        vu;
  logic [14:0] uy;
  logic [0:0]  utag;
  rs_pipe #(.W(16), .LMAX(4), .RMAX(12), .OB(15), .UNS(1'b0)) u_ru (
      .clk(clk), .rst(rst), .v_in(in_v), .a(g), .s(sh), .tag_in(1'b0), .v_out(vu), .y(uy), .tag_out(utag));
  logic [14:0] ii;                        // i = u + 16384 (1 .. 32767): flips bit 14 of the 15-bit two's complement value
  logic [9:0]  j;
  logic [4:0]  r;
  assign ii = {~uy[14], uy[13:0]};
  assign j  = ii[14:5];
  assign r  = ii[4:0];
  logic [10:0] ja, jb;
  assign ja = {1'b0, j};
  assign jb = {1'b0, j} + 11'd1;
  logic signed [15:0] t0, t1;
  rom_sync #(.W(16), .N(1025), .FILE(F_SILU)) u_ta (.clk(clk), .addr(ja), .q(t0));
  rom_sync #(.W(16), .N(1025), .FILE(F_SILU)) u_tb (.clk(clk), .addr(jb), .q(t1));
  // the ROM output belongs to the address of the previous clock, so r and the valid bit are delayed by one clock to line up
  logic        v1;
  logic [4:0]  r1;
  always_ff @(posedge clk) begin
    if (rst) v1 <= 1'b0; else v1 <= vu;
    r1 <= r;
  end
  logic signed [21:0] pr_c, pr_r;
  logic               v2;
  logic signed [15:0] t0_2, t0_3, t0_4, t0_5;
  logic signed [16:0] df_c;
  assign df_c = 17'(t1) - 17'(t0);
  assign pr_c = df_c * $signed({1'b0, r1});
  always_ff @(posedge clk) begin
    if (rst) v2 <= 1'b0; else v2 <= v1;
    pr_r <= pr_c; t0_2 <= t0;
    t0_3 <= t0_2; t0_4 <= t0_3; t0_5 <= t0_4;
  end
  logic        vi;
  logic [15:0] iy;
  logic [0:0]  itag;
  rs_pipe #(.W(22), .LMAX(0), .RMAX(8), .OB(16), .UNS(1'b0)) u_ri (
      .clk(clk), .rst(rst), .v_in(v2), .a(pr_r), .s(7'sd5), .tag_in(1'b0), .v_out(vi), .y(iy), .tag_out(itag));
  always_ff @(posedge clk) begin
    if (rst) out_v <= 1'b0; else out_v <= vi;
    out_a <= t0_5 + signed'(iy);
  end
  logic unused;
  assign unused = &{1'b0, utag, itag};
endmodule
