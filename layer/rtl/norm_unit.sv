// RMS-norm unit, same steps as IntModel.norm:
//   ss = sum(x*x) + eps;  p = leading-one position;  m, k = table(p parity, 9 bits below the leading one), p >> 1
//   n = rs(x*m, k, 16);   h = rs(n*gain, gsh, 16)   with gsh = 12 + gain_shift - f_out (given as an input)
// The unit reads x twice (sum pass and scale pass) through a one-clock RAM port and the gains through another, and writes h.
// About 64 + 15 + 64 + 12 clocks per vector.
module norm_unit
  import layer_pkg::*;
#(
    parameter int EPS = 671
) (
    input  logic               clk,
    input  logic               rst,
    input  logic               start,
    input  logic signed [6:0]  gsh,
    output logic [5:0]         xr_addr,
    input  logic signed [15:0] xr_data,
    output logic [5:0]         g_addr,       // index inside the gain vector
    input  logic signed [15:0] g_data,       // one clock after g_addr
    output logic               h_we,
    output logic [5:0]         h_idx,
    output logic signed [15:0] h_data,
    output logic               n_v,
    output logic [5:0]         n_idx,
    output logic signed [15:0] n_data,
    output logic               ss_v,
    output logic [36:0]        ss_val,
    output logic               busy,
    output logic               done
);
  typedef enum logic [3:0] {S_IDLE, S_P1, S_P1W, S_C1, S_C2, S_C3, S_C4, S_P2, S_P2W} st_t;
  st_t st;
  logic [6:0]  cnt;
  logic signed [6:0] gsh_q;
  assign busy = (st != S_IDLE);

  // ---- phase 1: sum of squares ----
  logic        v1, v2;
  logic [31:0] sq_r;
  logic signed [31:0] sq_c;
  assign sq_c = xr_data * xr_data;
  logic [36:0] acc, ss;
  always_ff @(posedge clk) begin
    if (rst) begin v1 <= 1'b0; v2 <= 1'b0; end
    else begin v1 <= (st == S_P1); v2 <= v1; end
    sq_r <= sq_c;
    if (st == S_IDLE) acc <= '0;
    else if (v2) acc <= acc + 37'(sq_r);
  end

  // ---- leading one, table lookup ----
  logic        p0_r;
  logic [8:0]  f_r;
  logic [4:0]  k_r;
  logic [5:0]  p_c;
  logic [36:0] ss_al;
  logic        unused_al;
  assign unused_al = &{1'b0, ss_al[36], ss_al[26:0]};
  always_comb begin
    p_c = 6'd0;
    for (int i = 0; i < 37; i++) if (ss[i]) p_c = 6'(i);
    ss_al = ss << (6'd36 - p_c);
  end
  logic [15:0] m_q;
  logic [9:0]  rom_a;
  rom_sync #(.W(16), .N(1024), .FILE(F_RSQRT)) u_rsq (.clk(clk), .addr(rom_a), .q(m_q));
  assign rom_a = {p0_r, f_r};
  logic [15:0] m_r;

  always_ff @(posedge clk) begin
    if (rst) begin st <= S_IDLE; cnt <= '0; end
    else case (st)
      S_IDLE: if (start) begin st <= S_P1; cnt <= '0; gsh_q <= gsh; end
      S_P1:   begin cnt <= cnt + 7'd1; if (cnt == 7'd63) begin st <= S_P1W; cnt <= '0; end end
      S_P1W:  begin cnt <= cnt + 7'd1; if (cnt == 7'd4) st <= S_C1; end
      S_C1:   st <= S_C2;
      S_C2:   st <= S_C3;
      S_C3:   st <= S_C4;
      S_C4:   begin st <= S_P2; cnt <= '0; end
      S_P2:   begin cnt <= cnt + 7'd1; if (cnt == 7'd63) st <= S_P2W; end
      S_P2W:  if (done) st <= S_IDLE;
      default: st <= S_IDLE;
    endcase
    if (st == S_C1) begin ss <= acc + 37'(EPS); end
    if (st == S_C2) begin p0_r <= p_c[0]; f_r <= ss_al[35:27]; k_r <= p_c[5:1]; end
    if (st == S_C4) m_r <= m_q;
  end
  assign ss_v   = (st == S_C2);
  assign ss_val = ss;
  assign xr_addr = cnt[5:0];

  // ---- phase 2: n = rs(x*m), h = rs(n*gain) ----
  logic              p2v1;
  logic [5:0]        idx1;
  logic signed [32:0] xm_r, xm_c;
  logic signed [16:0] m_s;
  assign m_s  = {1'b0, m_r};
  assign xm_c = xr_data * m_s;
  logic              p2v2;
  logic [5:0]        idx2;
  always_ff @(posedge clk) begin
    if (rst) begin p2v1 <= 1'b0; p2v2 <= 1'b0; end
    else begin p2v1 <= (st == S_P2); p2v2 <= p2v1; end
    idx1 <= cnt[5:0]; idx2 <= idx1;
    xm_r <= xm_c;
  end
  logic        n_vo;
  logic [15:0] n_y;
  logic [5:0]  n_tag;
  rs_pipe #(.W(33), .LMAX(0), .RMAX(20), .OB(16), .UNS(1'b0), .TW(6)) u_rn (
      .clk(clk), .rst(rst), .v_in(p2v2), .a(xm_r), .s({2'b00, k_r}), .tag_in(idx2),
      .v_out(n_vo), .y(n_y), .tag_out(n_tag));
  assign n_v    = n_vo;
  assign n_idx  = n_tag;
  assign n_data = signed'(n_y);
  assign g_addr = n_tag;
  logic signed [15:0] n_d;
  logic               n_vd;
  logic [5:0]         n_td;
  logic signed [31:0] ng_r, ng_c;
  assign ng_c = n_d * g_data;
  logic               ng_v;
  logic [5:0]         ng_t;
  always_ff @(posedge clk) begin
    if (rst) begin n_vd <= 1'b0; ng_v <= 1'b0; end
    else begin n_vd <= n_vo; ng_v <= n_vd; end
    n_d <= signed'(n_y); n_td <= n_tag;
    ng_r <= ng_c; ng_t <= n_td;
  end
  logic        h_vo;
  logic [15:0] h_y;
  logic [5:0]  h_tag;
  rs_pipe #(.W(32), .LMAX(4), .RMAX(24), .OB(16), .UNS(1'b0), .TW(6)) u_rh (
      .clk(clk), .rst(rst), .v_in(ng_v), .a(ng_r), .s(gsh_q), .tag_in(ng_t),
      .v_out(h_vo), .y(h_y), .tag_out(h_tag));
  assign h_we   = h_vo;
  assign h_idx  = h_tag;
  assign h_data = signed'(h_y);
  assign done   = h_vo && (h_tag == 6'd63);
endmodule
