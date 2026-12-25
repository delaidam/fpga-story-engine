// Softmax unit for one head, same steps as IntModel.softmax:
//   D = max - score;  d1 = rs(D, sh_d, 21, unsigned);  dfp = rs(d1 * 23170, 16, 20, unsigned)
//   E = exp(-dfp) from the two tables (0 when dfp >= 16 << 10);  Z = sum E;  p = ((E << 15) + (Z >> 1)) // Z
// Use: start (clears max, Z, counters); pass 1: s1_v with every score (maximum); pass 2: s2_v with the same scores in the same order
// (E is stored, Z accumulated); wait for pipe_idle; div_start: the divider turns E into p one element after the other (about 20
// clocks each), results overwrite E in the same RAM and div_done pulses at the end. Then p is read through (pr_addr -> pr_e, pr_o):
// pr_e = p[2a], pr_o = p[2a+1], one clock after the address. Up to 512 elements.
module softmax_unit
  import layer_pkg::*;
  import layer_params::*;
(
    input  logic               clk,
    input  logic               rst,
    input  logic signed [6:0]  sh_d,
    input  logic               start,
    input  logic               s1_v,
    input  logic               s2_v,
    input  logic signed [39:0] s_data,
    output logic               pipe_idle,
    input  logic               div_start,
    output logic               div_done,
    input  logic [7:0]         pr_addr,
    output logic [15:0]        pr_e,
    output logic [15:0]        pr_o,
    output logic               tr_v,
    output logic [1:0]         tr_k,        // 0 = E, 1 = Z, 2 = p
    output logic [8:0]         tr_idx,
    output logic [24:0]        tr_val
);
  // ---------------- pass 1: maximum ----------------
  logic signed [39:0] max_r;
  always_ff @(posedge clk) begin
    if (start) max_r <= {1'b1, 39'b0};
    else if (s1_v && s_data > max_r) max_r <= s_data;
  end

  // ---------------- pass 2: E pipeline ----------------
  logic signed [40:0] d_r;
  logic               v_d;
  logic               start_q;
  always_ff @(posedge clk) begin
    if (rst) v_d <= 1'b0; else v_d <= s2_v;
    d_r <= 41'(max_r) - 41'(s_data);
  end
  logic        v_d1;
  logic [20:0] d1;
  logic [0:0]  tg0;
  rs_pipe #(.W(41), .LMAX(0), .RMAX(20), .OB(21), .UNS(1'b1)) u_r1 (
      .clk(clk), .rst(rst), .v_in(v_d), .a(d_r), .s(sh_d), .tag_in(1'b0), .v_out(v_d1), .y(d1), .tag_out(tg0));
  logic signed [36:0] m_r;
  logic               v_m;
  logic [35:0]        m_c;
  assign m_c = d1 * 15'(SCORE_C);
  always_ff @(posedge clk) begin
    if (rst) v_m <= 1'b0; else v_m <= v_d1;
    m_r <= {1'b0, m_c};
  end
  logic        v_f;
  logic [19:0] dfp;
  logic [0:0]  tg1;
  rs_pipe #(.W(37), .LMAX(0), .RMAX(20), .OB(20), .UNS(1'b1)) u_r2 (
      .clk(clk), .rst(rst), .v_in(v_m), .a(m_r), .s(7'sd16), .tag_in(1'b0), .v_out(v_f), .y(dfp), .tag_out(tg1));
  logic [15:0] ef_q;
  logic [9:0]  f_a;
  assign f_a = dfp[9:0];
  rom_sync #(.W(16), .N(1024), .FILE(F_EXPFRAC)) u_ef (.clk(clk), .addr(f_a), .q(ef_q));
  logic [15:0] ei_mem [16];
  initial $readmemh(F_EXPINT, ei_mem);
  logic [3:0]  k1;
  logic        big1, v_e1, big2, v_e2;
  logic [15:0] ei;
  logic [31:0] pe_r, pe_c;
  assign ei   = ei_mem[k1];
  assign pe_c = ei * ef_q;
  always_ff @(posedge clk) begin
    if (rst) begin v_e1 <= 1'b0; v_e2 <= 1'b0; end
    else begin v_e1 <= v_f; v_e2 <= v_e1; end
    k1   <= (dfp[19:14] != 6'd0) ? 4'd15 : dfp[13:10];
    big1 <= (dfp[19:14] != 6'd0);
    big2 <= big1;
    pe_r <= pe_c;
  end
  logic        v_e;
  logic [15:0] e_y;
  logic [0:0]  big_o;
  rs_pipe #(.W(33), .LMAX(0), .RMAX(16), .OB(16), .UNS(1'b1), .TW(1)) u_r3 (
      .clk(clk), .rst(rst), .v_in(v_e2), .a({1'b0, pe_r}), .s(7'sd15), .tag_in(big2), .v_out(v_e), .y(e_y), .tag_out(big_o));
  logic [15:0] e_val;
  assign e_val = big_o[0] ? 16'd0 : e_y;

  // in-flight counter for pipe_idle
  logic [3:0] infl;
  always_ff @(posedge clk) begin
    if (rst || start) infl <= '0;
    else infl <= infl + {3'b000, s2_v} - {3'b000, v_e};
  end
  assign pipe_idle = (infl == 4'd0);

  // ---------------- E / p storage ----------------
  logic [15:0] ram_e [256];
  logic [15:0] ram_o [256];
  logic [9:0]  ecnt;                 // number of E values written
  logic [24:0] z_r;
  logic [9:0]  tcnt;
  typedef enum logic [2:0] {D_IDLE, D_RD, D_ST, D_RUN} dst_t;
  dst_t        dst;
  logic [15:0] q_div;
  logic        dv_done, dv_busy;
  logic [39:0] num;
  logic [15:0] rd_e, rd_o, e_in;
  logic [7:0]  raddr;
  logic        wr_en, wr_odd;
  logic [7:0]  wr_addr;
  logic [15:0] wr_data;
  logic        dv_active;
  assign dv_active = (dst != D_IDLE);
  assign raddr = dv_active ? tcnt[8:1] : pr_addr;
  assign e_in  = tcnt[0] ? rd_o : rd_e;
`ifdef BUG_SM_NOROUND
  assign num = {9'b0, e_in, 15'b0};                                   // injected bug: no rounding term
`else
  assign num = {9'b0, e_in, 15'b0} + {15'b0, z_r[24:1]};
`endif
  always_comb begin
    if (dv_active) begin
      wr_en = dv_done; wr_odd = tcnt[0]; wr_addr = tcnt[8:1]; wr_data = q_div;
    end else begin
      wr_en = v_e; wr_odd = ecnt[0]; wr_addr = ecnt[8:1]; wr_data = e_val;
    end
  end
  always_ff @(posedge clk) begin
    if (wr_en && !wr_odd) ram_e[wr_addr] <= wr_data;
    if (wr_en && wr_odd)  ram_o[wr_addr] <= wr_data;
    rd_e <= ram_e[raddr];
    rd_o <= ram_o[raddr];
  end
  assign pr_e = rd_e;
  assign pr_o = rd_o;

  div_seq u_div (.clk(clk), .rst(rst), .start(dst == D_ST), .num(num), .den(z_r), .busy(dv_busy), .done(dv_done), .q(q_div));

  always_ff @(posedge clk) begin
    start_q <= start;
    if (rst) begin
      dst <= D_IDLE; ecnt <= '0; z_r <= '0; tcnt <= '0;
    end else begin
      if (start) begin ecnt <= '0; z_r <= '0; end
      else if (v_e) begin ecnt <= ecnt + 10'd1; z_r <= z_r + 25'(e_val); end
      case (dst)
        D_IDLE: if (div_start) begin dst <= D_RD; tcnt <= '0; end
        D_RD:   dst <= D_ST;
        D_ST:   dst <= D_RUN;
        D_RUN:  if (dv_done) begin
                  tcnt <= tcnt + 10'd1;
                  dst  <= (tcnt + 10'd1 == ecnt) ? D_IDLE : D_RD;
                end
        default: dst <= D_IDLE;
      endcase
    end
  end
  assign div_done = (dst == D_RUN) && dv_done && (tcnt + 10'd1 == ecnt);

  // trace: E when written, Z when the division starts, p when written
  always_comb begin
    tr_v = 1'b0; tr_k = 2'd0; tr_idx = '0; tr_val = '0;
    if (dv_active) begin
      if (dst == D_RD && tcnt == 10'd0) begin tr_v = 1'b1; tr_k = 2'd1; tr_idx = '0; tr_val = z_r; end
      else if (dv_done) begin tr_v = 1'b1; tr_k = 2'd2; tr_idx = tcnt[8:0]; tr_val = 25'(q_div); end
    end else if (v_e) begin
      tr_v = 1'b1; tr_k = 2'd0; tr_idx = ecnt[8:0]; tr_val = 25'(e_val);
    end
  end
  logic unused;
  assign unused = &{1'b0, tg0, tg1, dv_busy, start_q};
endmodule
