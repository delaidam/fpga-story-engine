// Token engine of the stories260K integer model. It is layer_core (one transformer layer per start, same interface and same
// numbers) extended with a token mode: embedding load, the five layers one after the other, final norm, logits and argmax.
//
//   layer mode (as layer_core): x_we/start/layer/pos, done.
//   token mode: pulse tstart with tok (0..511) and pos; tdone pulses when the 512 logits are in the logit RAM and amax holds the
//   index of the largest one (lowest index on ties). The K/V cache in the memory stays valid between tokens.
//   The final norm and the logits use the same norm unit and the same engine as the layers.
//
//   host: load x (64 INT16) with x_we, pulse start with layer (0..4) and pos (0..511), wait for done, read x. busy is high in between.
//   memory: request/data port of sdram_ctrl (one 32-bit word per clock). All weights and the K/V cache are in the SDRAM (map in README).
//   One shared 4-lane engine does every matrix product, every q.k score and every p.v sum; the special units (norm, rope, softmax,
//   silu, residual add, product) are separate modules. Control is a state machine that runs "jobs": a job streams one block of words
//   from the memory through the engine (the operands from the other side come from the activation RAM or from the softmax RAM) and
//   hands every engine result to a small "sink" that depends on the job. No stall on the engine side, so the only stalls come from the
//   memory.
//   trace outputs (tr_*): one event per intermediate array element, used by the test benches only; unconnected in the harness.
module story_core
  import layer_pkg::*;
  import layer_params::*;
  import story_params::*;
(
    input  logic        clk,
    input  logic        rst,
    // host
    input  logic        x_we,
    input  logic [5:0]  x_waddr,
    input  logic [15:0] x_wdata,
    input  logic [5:0]  x_raddr,
    output logic [15:0] x_rdata,
    input  logic        start,
    input  logic [2:0]  layer,
    input  logic [8:0]  pos,
    output logic        busy,
    output logic        done,
    // token mode
    input  logic        tstart,
    input  logic [8:0]  tok,
    output logic        tdone,
    output logic [8:0]  amax,
    input  logic [8:0]  lg_raddr,
    output logic [31:0] lg_rdata,
    // memory (same signals as sdram_ctrl)
    output logic        req_valid,
    input  logic        req_ready,
    output logic [20:0] req_addr,
    output logic        req_write,
    output logic [7:0]  req_len_m1,
    output logic        wdata_valid,
    input  logic        wdata_ready,
    output logic [31:0] wdata,
    output logic [3:0]  wmask,
    input  logic        rdata_valid,
    output logic        rdata_ready,
    input  logic [31:0] rdata,
    // test and measurement outputs
    output logic [4:0]  tr_v,
    output logic [57:0] tr_c0,
    output logic [57:0] tr_c1,
    output logic [57:0] tr_c2,
    output logic [57:0] tr_c3,
    output logic [57:0] tr_c4,
    output logic [4:0]  st_o,
    output logic [1:0]  js_o,
    output logic        beat_o,        // an engine beat is accepted in this clock
    output logic        memwait_o      // a job waits for memory data in this clock
);
  // ------------------------------------------------------------------ constants
  typedef enum logic [4:0] {ST_IDLE, ST_N1, ST_MVQ, ST_MVK, ST_MVV, ST_KVW, ST_SC1, ST_SC2, ST_DIV, ST_PV,
                            ST_MVO, ST_N2, ST_MVG, ST_MVW2, ST_FIN, ST_EMB, ST_NF, ST_LOG, ST_TFIN} st_t;
  typedef enum logic [1:0] {JP0, JP1, JRUN, JDRN} js_t;
  typedef enum logic [1:0] {K_MV, K_QK, K_PV} kind_t;
  typedef enum logic [3:0] {SK_NONE, SK_ROPEQ, SK_ROPEK, SK_V, SK_S1, SK_S2, SK_O, SK_RES1, SK_RES2, SK_GU, SK_LOG} sink_t;

  st_t     st;
  js_t     js;
  logic [2:0] l_q, h_q, d_q;
  logic [8:0] pos_q;
  logic [1:0] sub;
  assign st_o = st;
  assign js_o = js;
  assign busy = (st != ST_IDLE);

  function automatic logic signed [6:0] prm(input logic [2:0] l, input logic [3:0] id);
    return {2'b00, PT[l][id]};
  endfunction

  // ------------------------------------------------------------------ memories and units
  logic        aw_en;
  logic [6:0]  aw_addr;
  logic [1:0]  aw_bank;
  logic [15:0] aw_data;
  logic [6:0]  ar_addr;
  logic [63:0] aq;
  aram u_aram (.clk(clk), .we(aw_en), .waddr(aw_addr), .wbank(aw_bank), .wdata(aw_data), .raddr(ar_addr), .q(aq));

  logic        xw_en;
  logic [5:0]  xw_addr;
  logic [15:0] xw_data;
  logic [5:0]  xr_addr;
  logic [15:0] xr_q;
  xram u_xram (.clk(clk), .we(xw_en), .waddr(xw_addr), .wdata(xw_data), .raddr(xr_addr), .q(xr_q));
  assign x_rdata = xr_q;

  // norm unit and its gain ROM
  logic        nu_start, nu_done, nu_busy;
  logic [5:0]  nu_xr_addr, nu_g_idx;
  logic [9:0]  g_rom_addr;
  logic [15:0] g_q;
  logic        nu_h_we, nu_n_v, nu_ss_v;
  logic [5:0]  nu_h_idx, nu_n_idx;
  logic signed [15:0] nu_h_data, nu_n_data;
  logic [36:0] nu_ss;
  logic        in_norm;
  logic        unused_nb;
  assign unused_nb = nu_busy;
  assign in_norm = (st == ST_N1) || (st == ST_N2) || (st == ST_NF);
  always_comb begin
    if (st == ST_NF) g_rom_addr = 10'd640 + {4'b0, nu_g_idx};                       // gain of the final norm
    else g_rom_addr = (st == ST_N1 ? 10'd0 : 10'd320) + {1'b0, l_q, 6'b0} + {4'b0, nu_g_idx};
  end
  rom_sync #(.W(16), .N(704), .FILE(F_GAINS)) u_gain (.clk(clk), .addr(g_rom_addr), .q(g_q));
  norm_unit #(.EPS(EPS)) u_norm (
      .clk(clk), .rst(rst), .start(nu_start), .gsh((st == ST_NF) ? 7'(FINAL_NSH) : prm(l_q, (st == ST_N1) ? P_N1SH : P_N2SH)),
      .xr_addr(nu_xr_addr), .xr_data(signed'(xr_q)), .g_addr(nu_g_idx), .g_data(signed'(g_q)),
      .h_we(nu_h_we), .h_idx(nu_h_idx), .h_data(nu_h_data), .n_v(nu_n_v), .n_idx(nu_n_idx), .n_data(nu_n_data),
      .ss_v(nu_ss_v), .ss_val(nu_ss), .busy(nu_busy), .done(nu_done));

  // engine
  logic        e_iv, e_last, e_ov;
  logic [67:0] e_a, e_b;
  logic [3:0]  e_en;
  logic signed [6:0] e_sh;
  logic [1:0]  e_sel;
  logic signed [39:0] e_sum;
  logic signed [16:0] e_res;
  logic        e_ready_unused;
  engine u_eng (.clk(clk), .rst(rst), .in_valid(e_iv), .in_ready(e_ready_unused), .in_a(e_a), .in_b(e_b), .in_en(e_en), .in_last(e_last),
                .in_shift(e_sh), .in_sel(e_sel), .out_valid(e_ov), .out_ready(1'b1), .out_sum(e_sum), .out_res(e_res));

  // softmax unit
  logic        sm_start, sm_s1, sm_s2, sm_idle, sm_dstart, sm_ddone;
  logic [7:0]  pr_addr;
  logic [15:0] pr_e, pr_o;
  logic        sm_tv;
  logic [1:0]  sm_tk;
  logic [8:0]  sm_tidx;
  logic [24:0] sm_tval;
  softmax_unit u_sm (
      .clk(clk), .rst(rst), .sh_d(prm(l_q, P_SMD)), .start(sm_start), .s1_v(sm_s1), .s2_v(sm_s2), .s_data(e_sum),
      .pipe_idle(sm_idle), .div_start(sm_dstart), .div_done(sm_ddone), .pr_addr(pr_addr), .pr_e(pr_e), .pr_o(pr_o),
      .tr_v(sm_tv), .tr_k(sm_tk), .tr_idx(sm_tidx), .tr_val(sm_tval));

  // rope unit
  logic        rp_iv, rp_ov;
  logic signed [15:0] rp_a, rp_b, rp_oa, rp_ob;
  logic [1:0]  rp_pair;
  logic signed [6:0] rp_sh;
  rope_unit #(.BUG_SIGN(1'b0)) u_rope (.clk(clk), .rst(rst), .in_v(rp_iv), .pos(pos_q), .pair(rp_pair), .a(rp_a), .b(rp_b), .sh(rp_sh),
                                       .out_v(rp_ov), .oa(rp_oa), .ob(rp_ob));

  // silu, product, residual add
  logic        su_iv, su_ov, ew_iv, ew_ov, ra_iv, ra_ov;
  logic signed [15:0] su_a, ew_y, ra_y, ra_x;
  logic signed [15:0] a_reg;
  logic signed [16:0] ra_t;
  silu_unit u_silu (.clk(clk), .rst(rst), .in_v(su_iv), .g(e_res[15:0]), .sh(prm(l_q, P_SILU)), .out_v(su_ov), .out_a(su_a));
`ifdef BUG_RS_ROUND
  localparam bit BUGR = 1'b1;
`else
  localparam bit BUGR = 1'b0;
`endif
  ew_prod #(.BUG_ROUND(BUGR)) u_ew (.clk(clk), .rst(rst), .in_v(ew_iv), .a(a_reg), .b(e_res[15:0]), .sh(prm(l_q, P_HU)), .out_v(ew_ov), .y(ew_y));
  resid_add u_ra (.clk(clk), .rst(rst), .in_v(ra_iv), .x(ra_x), .t(ra_t), .out_v(ra_ov), .y(ra_y));

  // ------------------------------------------------------------------ job descriptor (from the state)
  logic [20:0] j_addr;
  logic [13:0] j_nw;
  logic [8:0]  j_lenm1;
  logic [9:0]  j_nout;
  logic [6:0]  j_abase;
  logic signed [6:0] j_sh;
  logic [1:0]  j_sel;
  kind_t       j_kind;
  sink_t       j_sink;
  logic [5:0]  j_drain;
  logic [20:0] wb;
  logic [2:0]  l_kv;
  logic [4:0]  kvi;                  // l_kv * 4 + kv head
  logic [7:0]  vpg;                  // page index of V: (l_kv*4 + kvh) * 8 + d
  logic [9:0]  npos1;
  assign npos1 = {1'b0, pos_q} + 10'd1;
  always_comb begin
    case (l_q)
      3'd0: wb = 21'd0;
      3'd1: wb = 21'(W_PER_LAYER);
      3'd2: wb = 21'(2 * W_PER_LAYER);
      3'd3: wb = 21'(3 * W_PER_LAYER);
      default: wb = 21'(4 * W_PER_LAYER);
    endcase
`ifdef BUG_STALE_KV_ODD
    l_kv = h_q[0] ? ((l_q == 3'd0) ? 3'd4 : l_q - 3'd1) : l_q;       // injected bug: the odd head reads the cache of another layer
`else
    l_kv = l_q;
`endif
    kvi = {l_kv, 2'b00} + {3'b000, h_q[2:1]};
    vpg = {kvi, d_q};
    j_addr = '0; j_nw = '0; j_lenm1 = 9'd15; j_nout = '0; j_abase = '0; j_sh = '0; j_sel = 2'd2; j_kind = K_MV; j_sink = SK_NONE; j_drain = 6'd8;
    case (st)
      ST_MVQ: begin j_addr = wb + 21'(OFF_WQ); j_nw = 14'd1024; j_nout = 10'd64; j_abase = 7'(SEC_H); j_sh = prm(l_q, P_QP); j_sink = SK_ROPEQ; j_drain = 6'd24; end
      ST_MVK: begin j_addr = wb + 21'(OFF_WK); j_nw = 14'd512; j_nout = 10'd32; j_abase = 7'(SEC_H); j_sh = prm(l_q, P_KP); j_sink = SK_ROPEK; j_drain = 6'd24; end
      ST_MVV: begin j_addr = wb + 21'(OFF_WV); j_nw = 14'd512; j_nout = 10'd32; j_abase = 7'(SEC_H); j_sh = prm(l_q, P_V); j_sink = SK_V; end
      ST_SC1, ST_SC2: begin
        j_kind = K_QK; j_addr = 21'(KBASE) + {5'b0, kvi, 11'b0}; j_nw = {2'b00, npos1, 2'b00}; j_lenm1 = 9'd3;
        j_nout = {1'b0, pos_q} + 10'd1; j_sel = 2'd3; j_sink = (st == ST_SC1) ? SK_S1 : SK_S2; j_drain = (st == ST_SC1) ? 6'd6 : 6'd24;
      end
      ST_PV: begin
        j_kind = K_PV; j_addr = 21'(VBASE) + {5'b0, vpg, 8'b0}; j_nw = {5'b0, pos_q[8:1]} + 14'd1; j_lenm1 = {1'b0, pos_q[8:1]};
        j_nout = 10'd1; j_sh = prm(l_q, P_PV); j_sink = SK_O; j_drain = 6'd8;
      end
      ST_MVO: begin j_addr = wb + 21'(OFF_WO); j_nw = 14'd1024; j_nout = 10'd64; j_abase = 7'(SEC_O); j_sh = prm(l_q, P_WO); j_sel = 2'd3; j_sink = SK_RES1; end
      ST_MVG: begin j_addr = wb + 21'(OFF_W13); j_nw = 14'd5504; j_nout = 10'd344; j_abase = 7'(SEC_H); j_sink = SK_GU; j_drain = 6'd24; end
      ST_LOG: begin j_addr = 21'(EMB_BASE); j_nw = 14'd8192; j_lenm1 = 9'd15; j_nout = 10'd512; j_abase = 7'(SEC_H); j_sel = 2'd3; j_sink = SK_LOG; end
      ST_MVW2: begin j_addr = wb + 21'(OFF_W2); j_nw = 14'd2752; j_lenm1 = 9'd42; j_nout = 10'd64; j_abase = 7'(SEC_HU); j_sh = prm(l_q, P_W2); j_sel = 2'd3; j_sink = SK_RES2; end
      default: ;
    endcase
  end

  // ------------------------------------------------------------------ job state
  logic [20:0] q_addr;
  logic [13:0] q_rem, wc;
  logic [8:0]  bi, lenm1_q;
  logic [9:0]  oc, nout_q;
  logic [6:0]  abase_q;
  logic signed [6:0] sh_q;
  logic [1:0]  sel_q;
  kind_t       kind_q;
  sink_t       sink_q;
  logic [5:0]  dc;
  logic        rowp;
  logic [5:0]  rpcnt;
  logic [7:0]  hcnt, sidx;
  logic signed [15:0] a_hold;

  logic        consume, blast;
  logic [8:0]  bi_n;
  assign consume = (js == JRUN) && rdata_valid && (wc != 14'd0);
  logic        in_emb;
  logic [1:0]  esub;                 // embedding load: 0 request, 1 wait for a word, 2 write its four bytes
  logic [3:0]  ewi;
  logic [1:0]  ebi;
  logic [31:0] eword;
  logic [8:0]  tok_q;
  logic        tmode_q;
  assign in_emb  = (st == ST_EMB);
  assign rdata_ready = ((js == JRUN) && (wc != 14'd0)) || (in_emb && esub == 2'd1);
  assign blast = (bi == lenm1_q);
  assign bi_n  = consume ? (blast ? 9'd0 : bi + 9'd1) : bi;
  assign beat_o = consume;
  assign memwait_o = (js == JRUN) && (wc != 14'd0) && !rdata_valid;

  // read requests for the job (in chunks of at most 256 words)
  logic        rd_rq_v;
  logic [8:0]  rd_len;
  assign rd_rq_v = (js == JRUN) && (q_rem != 14'd0);
  assign rd_len  = (q_rem > 14'd256) ? 9'd256 : q_rem[8:0];

  // operand read addresses (one clock read: the address of the beat that will be at the head after this clock)
  logic [6:0]  kv_raddr;
  logic        in_kvw;
  assign in_kvw  = (st == ST_KVW);
  always_comb begin
    if (in_kvw)                ar_addr = kv_raddr;
    else if (kind_q == K_QK)   ar_addr = 7'(SEC_Q) + {3'b000, h_q, 1'b0} + {6'b0, bi_n[1]};
    else                       ar_addr = abase_q + {1'b0, bi_n[5:0]};
  end
  assign pr_addr = bi_n[7:0];

  // beat assembly
  logic signed [15:0] aqv [4];
  always_comb begin
    for (int i = 0; i < 4; i++) aqv[i] = signed'(aq[16*i +: 16]);
    e_a = '0; e_b = '0; e_en = 4'hF;
    case (kind_q)
      K_MV: begin
        for (int i = 0; i < 4; i++) begin
          e_a[17*i +: 17] = 17'(signed'(rdata[8*i +: 8]));
          e_b[17*i +: 17] = 17'(aqv[i]);
        end
      end
      K_QK: begin
        e_en = 4'b0011;
        e_a[16:0]  = 17'(signed'(rdata[15:0]));
        e_a[33:17] = 17'(signed'(rdata[31:16]));
        e_b[16:0]  = bi[0] ? 17'(aqv[2]) : 17'(aqv[0]);
        e_b[33:17] = bi[0] ? 17'(aqv[3]) : 17'(aqv[1]);
      end
      default: begin
        e_en = (blast && !pos_q[0]) ? 4'b0001 : 4'b0011;
        e_a[16:0]  = 17'(signed'(rdata[15:0]));
        e_a[33:17] = 17'(signed'(rdata[31:16]));
        e_b[16:0]  = {1'b0, pr_e};
        e_b[33:17] = {1'b0, pr_o};
      end
    endcase
  end
  assign e_iv   = consume;
  assign e_last = blast;
  assign e_sel  = sel_q;
  assign e_sh   = (sink_q == SK_GU) ? (rowp ? prm(l_q, P_U) : prm(l_q, P_G)) : sh_q;

  // ------------------------------------------------------------------ sinks
  logic sk_rope;
  assign sk_rope = (sink_q == SK_ROPEQ) || (sink_q == SK_ROPEK);
  assign rp_iv   = e_ov && sk_rope && oc[0];
  assign rp_a    = a_hold;
  assign rp_b    = e_res[15:0];
  assign rp_pair = oc[2:1];
  assign rp_sh   = prm(l_q, (sink_q == SK_ROPEQ) ? P_ROPEQ : P_ROPEK);

  assign sm_s1 = e_ov && (sink_q == SK_S1);
  assign sm_s2 = e_ov && (sink_q == SK_S2);
  assign sm_start = (js == JP0) && (st == ST_SC1);

  assign su_iv = e_ov && (sink_q == SK_GU) && !oc[0];
  assign ew_iv = e_ov && (sink_q == SK_GU) && oc[0];

  // residual: read x[oc] while the result is produced, add one clock later, write back
  logic        rs_v1;
  logic [5:0]  rs_i1, rs_i2;
  logic signed [16:0] rs_t1;
  assign ra_iv = rs_v1;
  assign ra_x  = signed'(xr_q);
  assign ra_t  = rs_t1;
  always_ff @(posedge clk) begin
    if (rst) rs_v1 <= 1'b0; else rs_v1 <= e_ov && (sink_q == SK_RES1 || sink_q == SK_RES2);
    rs_t1 <= e_res; rs_i1 <= oc[5:0]; rs_i2 <= rs_i1;
  end

  // rope output: two writes in two clocks
  logic        rp_w2;
  logic signed [15:0] rp_ob_q;
  logic [5:0]  rp_e0;
  always_ff @(posedge clk) begin
    if (rst) rp_w2 <= 1'b0; else rp_w2 <= rp_ov;
    rp_ob_q <= rp_ob;
  end
  assign rp_e0 = {rpcnt[4:0], 1'b0};

  // activation RAM write mux
  logic [6:0] sec_rp;
  assign sec_rp = (sink_q == SK_ROPEQ) ? 7'(SEC_Q) : 7'(SEC_K);
  always_comb begin
    aw_en = 1'b0; aw_addr = '0; aw_bank = '0; aw_data = '0;
    if (nu_h_we) begin
      aw_en = 1'b1; aw_addr = 7'(SEC_H) + {3'b000, nu_h_idx[5:2]}; aw_bank = nu_h_idx[1:0]; aw_data = nu_h_data;
    end else if (rp_ov) begin
      aw_en = 1'b1; aw_addr = sec_rp + {3'b000, rp_e0[5:2]}; aw_bank = rp_e0[1:0]; aw_data = rp_oa;
    end else if (rp_w2) begin
      aw_en = 1'b1; aw_addr = sec_rp + {3'b000, rp_e0[5:2]}; aw_bank = {rp_e0[1], 1'b1}; aw_data = rp_ob_q;
    end else if (e_ov && sink_q == SK_V) begin
      aw_en = 1'b1; aw_addr = 7'(SEC_V) + {4'b0000, oc[4:2]}; aw_bank = oc[1:0]; aw_data = e_res[15:0];
    end else if (e_ov && sink_q == SK_O) begin
      aw_en = 1'b1; aw_addr = 7'(SEC_O) + {3'b000, h_q, d_q[2]}; aw_bank = d_q[1:0]; aw_data = e_res[15:0];
    end else if (ew_ov) begin
      aw_en = 1'b1; aw_addr = 7'(SEC_HU) + {1'b0, hcnt[7:2]}; aw_bank = hcnt[1:0]; aw_data = ew_y;
    end
  end

  // ------------------------------------------------------------------ flush of K and V to the memory
  logic [5:0]  fi;
  logic [1:0]  fst;                 // 0 present address, 1 data valid, 2 request
  logic        kv_rq_done, kv_wd_done;
  logic [20:0] kv_addr;
  logic [31:0] kv_wdata;
  logic [3:0]  kv_wmask;
  logic [8:0]  pos_w;
`ifdef BUG_KV_OFF
  assign pos_w = pos_q + 9'd1;                                   // injected bug: K of this position goes to the next slot
`else
  assign pos_w = pos_q;
`endif
  logic [4:0] fe;
  logic signed [15:0] fv, fk_lo, fk_hi;
  always_comb begin
    fe = fi[4:0] - 5'd16;
    kv_raddr = (fi < 6'd16) ? (7'(SEC_K) + {4'b0000, fi[3:1]}) : (7'(SEC_V) + {4'b0000, fe[4:2]});
    fk_lo = aqv[{fi[0], 1'b0}];
    fk_hi = aqv[{fi[0], 1'b1}];
    fv    = aqv[fe[1:0]];
    if (fi < 6'd16) begin
      kv_addr  = 21'(KBASE) + {5'b0, ({l_q, 2'b00} + {3'b000, fi[3:2]}), 11'b0} + {10'b0, pos_w, 2'b00} + {19'b0, fi[1:0]};
      kv_wdata = {fk_hi, fk_lo};
      kv_wmask = 4'hF;
    end else begin
      kv_addr  = 21'(VBASE) + {5'b0, ({l_q, 2'b00} + {3'b000, fe[4:3]}), fe[2:0], 8'b0} + {12'b0, pos_q[8:1]};
      kv_wdata = {fv, fv};
      kv_wmask = pos_q[0] ? 4'b1100 : 4'b0011;
    end
  end
  logic kv_rv, kv_wv;
  assign kv_rv = in_kvw && (fst == 2'd2) && !kv_rq_done;
  assign kv_wv = in_kvw && (fst == 2'd2) && !kv_wd_done;

  // memory port
  assign req_valid   = in_kvw ? kv_rv : (in_emb ? (esub == 2'd0) : rd_rq_v);
  assign req_write   = in_kvw;
  assign req_addr    = in_kvw ? kv_addr : (in_emb ? (21'(EMB_BASE) + {8'b0, tok_q, 4'b0}) : q_addr);
  assign req_len_m1  = in_kvw ? 8'd0 : (in_emb ? 8'd15 : (rd_len[7:0] - 8'd1));
  assign wdata_valid = kv_wv;
  assign wdata       = kv_wdata;
  assign wmask       = kv_wmask;

  // ------------------------------------------------------------------ embedding value and logit sink
  // x = rs(emb, we - f_x, 16): EMB_SH is checked by gen/gen.py to be <= 0 (exact left shift, no saturation possible)
  logic signed [7:0]  emb_b;
  logic signed [15:0] emb_x;
  assign emb_b = signed'(eword[8*ebi +: 8]);
  assign emb_x = {{(8 + EMB_SH){emb_b[7]}}, emb_b, {(-EMB_SH){1'b0}}};

  logic        lg_v;
  logic [8:0]  lg_idx9;
  logic        lgw_v;
  logic [8:0]  lgw_idx;
  logic signed [39:0] lgw_val;
  logic [31:0] lg_mem [512];
  logic        am_clr;
  logic [8:0]  am_idx;
  logic signed [39:0] am_val;
  logic        unused_am;
  assign lg_v = e_ov && (sink_q == SK_LOG);
`ifdef BUG_LOGIT_SHIFT
  assign lg_idx9 = oc[8:0] + 9'd1;                    // injected bug: logit i is filed under index i + 1
`else
  assign lg_idx9 = oc[8:0];
`endif
  assign am_clr = (st == ST_LOG) && (js == JP0);
  always_ff @(posedge clk) begin
    if (rst) lgw_v <= 1'b0; else lgw_v <= lg_v;
    lgw_idx <= lg_idx9; lgw_val <= e_sum;
    if (lgw_v) lg_mem[lgw_idx] <= lgw_val[31:0];
    lg_rdata <= lg_mem[lg_raddr];
  end
  argmax_unit u_am (.clk(clk), .clr(am_clr), .v(lgw_v), .idx(lgw_idx), .val(lgw_val), .best_idx(am_idx), .best_val(am_val));
  assign amax = am_idx;
  assign unused_am = &{1'b0, am_val};

  // ------------------------------------------------------------------ residual RAM ports
  always_comb begin
    xw_en = 1'b0; xw_addr = x_waddr; xw_data = x_wdata;
    if (ra_ov) begin xw_en = 1'b1; xw_addr = rs_i2; xw_data = ra_y; end
    else if (in_emb && esub == 2'd2) begin xw_en = 1'b1; xw_addr = {ewi, ebi}; xw_data = emb_x; end
    else if (!busy && x_we) begin xw_en = 1'b1; end
    xr_addr = in_norm ? nu_xr_addr : (busy ? oc[5:0] : x_raddr);
  end

  // ------------------------------------------------------------------ main state machine
  st_t st_next;
  always_comb begin
    case (st)
      ST_EMB: st_next = ST_N1;
      ST_NF:  st_next = ST_LOG;
      ST_LOG: st_next = ST_TFIN;
      ST_N1:  st_next = ST_MVQ;
      ST_MVQ: st_next = ST_MVK;
      ST_MVK: st_next = ST_MVV;
      ST_MVV: st_next = ST_KVW;
      ST_KVW: st_next = ST_SC1;
      ST_SC1: st_next = ST_SC2;
      ST_SC2: st_next = ST_DIV;
      ST_DIV: st_next = ST_PV;
      ST_PV:  st_next = (d_q != 3'd7) ? ST_PV : ((h_q != 3'd7) ? ST_SC1 : ST_MVO);
      ST_MVO: st_next = ST_N2;
      ST_N2:  st_next = ST_MVG;
      ST_MVG: st_next = ST_MVW2;
      ST_MVW2: st_next = ST_FIN;
      default: st_next = ST_IDLE;
    endcase
  end
  task automatic advance();
    st <= st_next; js <= JP0; sub <= 2'd0;
    if (st == ST_PV) begin
      if (d_q != 3'd7) d_q <= d_q + 3'd1;
      else begin d_q <= 3'd0; if (h_q != 3'd7) h_q <= h_q + 3'd1; end
    end
    if (st_next == ST_KVW) begin fi <= '0; fst <= 2'd0; end
  endtask

  assign nu_start = in_norm && (sub == 2'd0);
  assign sm_dstart = (st == ST_DIV) && (sub == 2'd0) && sm_idle;

  always_ff @(posedge clk) begin
    done <= 1'b0; tdone <= 1'b0;
    if (rst) begin
      tmode_q <= 1'b0; esub <= '0;
      st <= ST_IDLE; js <= JP0; sub <= '0; wc <= '0; q_rem <= '0; oc <= '0; bi <= '0; rowp <= 1'b0;
      kind_q <= K_MV; sink_q <= SK_NONE; fi <= '0; fst <= '0; kv_rq_done <= 1'b0; kv_wd_done <= 1'b0;
    end else begin
      // ---------- per job counters that run in every state
      if (e_ov) oc <= oc + 10'd1;
      if (rp_w2) rpcnt <= rpcnt + 6'd1;
      if (e_ov && sk_rope && !oc[0]) a_hold <= e_res[15:0];
      if (su_ov) begin a_reg <= su_a; sidx <= sidx + 8'd1; end
      if (ew_ov) hcnt <= hcnt + 8'd1;
      if (consume) begin
        wc <= wc - 14'd1; bi <= bi_n;
        if (blast) rowp <= ~rowp;
      end
      if (rd_rq_v && req_ready) begin q_addr <= q_addr + 21'(rd_len); q_rem <= q_rem - 14'(rd_len); end

      case (st)
        ST_IDLE: if (start) begin
          l_q <= layer; pos_q <= pos; h_q <= '0; d_q <= '0; sub <= 2'd0; tmode_q <= 1'b0; tok_q <= tok; esub <= 2'd0; ewi <= '0; ebi <= '0;
          // layer 5 and 6 are test entries: the final norm alone, and the embedding load alone (both end with done)
          st <= (layer == 3'd5) ? ST_NF : ((layer == 3'd6) ? ST_EMB : ST_N1);
        end else if (tstart) begin
          l_q <= '0; pos_q <= pos; tok_q <= tok; h_q <= '0; d_q <= '0; st <= ST_EMB; sub <= 2'd0; js <= JP0; tmode_q <= 1'b1;
          esub <= 2'd0; ewi <= '0; ebi <= '0;
        end
        ST_EMB: begin
          case (esub)
            2'd0: if (req_valid && req_ready) esub <= 2'd1;
            2'd1: if (rdata_valid) begin eword <= rdata; esub <= 2'd2; ebi <= 2'd0; end
            default: begin
              ebi <= ebi + 2'd1;
              if (ebi == 2'd3) begin
                if (ewi == 4'd15) begin
                  if (tmode_q) advance(); else begin st <= ST_IDLE; done <= 1'b1; end
                end else begin ewi <= ewi + 4'd1; esub <= 2'd1; end
              end
            end
          endcase
        end
        ST_TFIN: begin st <= ST_IDLE; tdone <= 1'b1; tmode_q <= 1'b0; end
        ST_N1, ST_N2, ST_NF: begin
          if (sub == 2'd0) sub <= 2'd1;
          else if (nu_done) begin
            if (st == ST_NF && !tmode_q) begin st <= ST_IDLE; done <= 1'b1; end      // test entry: the final norm alone
            else advance();
          end
        end
        ST_KVW: begin
          case (fst)
            2'd0: fst <= 2'd1;
            2'd1: begin fst <= 2'd2; kv_rq_done <= 1'b0; kv_wd_done <= 1'b0; end
            default: begin
              if (kv_rv && req_ready) kv_rq_done <= 1'b1;
              if (kv_wv && wdata_ready) kv_wd_done <= 1'b1;
              if ((kv_rq_done || (kv_rv && req_ready)) && (kv_wd_done || (kv_wv && wdata_ready))) begin
                fst <= 2'd0;
                if (fi == 6'd47) advance(); else fi <= fi + 6'd1;
              end
            end
          endcase
        end
        ST_DIV: begin
          if (sub == 2'd0) begin if (sm_idle) sub <= 2'd1; end
          else if (sm_ddone) advance();
        end
        ST_FIN: begin
          if (tmode_q) begin
            sub <= 2'd0; js <= JP0;
            if (l_q == 3'd4) begin
`ifdef BUG_NO_FINAL_NORM
              st <= ST_LOG;                                  // injected bug: the final norm is skipped
`else
              st <= ST_NF;
`endif
            end else begin l_q <= l_q + 3'd1; h_q <= '0; d_q <= '0; st <= ST_N1; end
          end else begin st <= ST_IDLE; done <= 1'b1; end
        end
        default: begin
          // jobs
          case (js)
            JP0: begin
              q_addr <= j_addr; q_rem <= j_nw; wc <= j_nw; bi <= '0; oc <= '0; rowp <= 1'b0; rpcnt <= '0; hcnt <= '0; sidx <= '0;
              lenm1_q <= j_lenm1; nout_q <= j_nout; abase_q <= j_abase; sh_q <= j_sh; sel_q <= j_sel; kind_q <= j_kind; sink_q <= j_sink;
              dc <= j_drain; js <= JP1;
            end
            JP1: js <= JRUN;
            JRUN: if (wc == 14'd0 && oc == nout_q) js <= JDRN;
            JDRN: begin
              if (dc == 6'd0) advance(); else dc <= dc - 6'd1;
            end
          endcase
        end
      endcase
    end
  end

  // ------------------------------------------------------------------ trace
  function automatic logic [57:0] tpack(input logic [4:0] id, input logic [12:0] idx, input logic signed [39:0] val);
    return {id, idx, val};
  endfunction
  logic        t0v, t4v;
  logic [57:0] t0, t4;
  logic [12:0] hd_idx;
  assign hd_idx = {7'b0, h_q, d_q};
  always_comb begin
    t0v = 1'b0; t0 = '0; t4v = 1'b0; t4 = '0;
    if (e_ov) begin
      case (sink_q)
        SK_ROPEQ: begin t0v = 1'b1; t0 = tpack(T_QP, {3'b0, oc}, 40'(e_res)); end
        SK_ROPEK: begin t0v = 1'b1; t0 = tpack(T_KP, {3'b0, oc}, 40'(e_res)); end
        SK_V:     begin t0v = 1'b1; t0 = tpack(T_V, {3'b0, oc}, 40'(e_res)); end
        SK_S2:    begin t0v = 1'b1; t0 = tpack(T_SCORE, {1'b0, h_q, oc[8:0]}, e_sum); end
        SK_O:     begin t0v = 1'b1; t0 = tpack(T_OACC, hd_idx, e_sum); end
        SK_RES1:  begin t0v = 1'b1; t0 = tpack(T_WO, {3'b0, oc}, 40'(e_res)); end
        SK_RES2:  begin t0v = 1'b1; t0 = tpack(T_W2, {3'b0, oc}, 40'(e_res)); end
        SK_GU:    begin t0v = 1'b1; t0 = tpack(oc[0] ? T_U : T_G, {4'b0, oc[9:1]}, 40'(e_res)); end
        default: ;
      endcase
    end
    if (rp_ov)        begin t4v = 1'b1; t4 = tpack((sink_q == SK_ROPEQ) ? T_Q : T_K, {7'b0, rp_e0}, 40'(rp_oa)); end
    else if (rp_w2)   begin t4v = 1'b1; t4 = tpack((sink_q == SK_ROPEQ) ? T_Q : T_K, {7'b0, rp_e0} + 13'd1, 40'(rp_ob_q)); end
    else if (e_ov && sink_q == SK_O) begin t4v = 1'b1; t4 = tpack(T_O, hd_idx, 40'(e_res)); end
    else if (su_ov)   begin t4v = 1'b1; t4 = tpack(T_SILU, {5'b0, sidx}, 40'(su_a)); end
    else if (ew_ov)   begin t4v = 1'b1; t4 = tpack(T_HU, {5'b0, hcnt}, 40'(ew_y)); end
    else if (ra_ov)   begin t4v = 1'b1; t4 = tpack((sink_q == SK_RES1) ? T_XA : T_XF, {7'b0, rs_i2}, 40'(ra_y)); end
  end
  logic [57:0] t1, t2, t3;
  logic        t1v;
  always_comb begin
    t1v = 1'b0; t1 = '0;
    if (nu_ss_v) begin t1v = 1'b1; t1 = tpack((st == ST_N1) ? T_SS1 : T_SS2, 13'd0, 40'(nu_ss)); end
    else if (nu_n_v) begin t1v = 1'b1; t1 = tpack((st == ST_N1) ? T_N1 : T_N2, {7'b0, nu_n_idx}, 40'(nu_n_data)); end
    t2 = tpack((st == ST_N1) ? T_H1 : T_H2, {7'b0, nu_h_idx}, 40'(nu_h_data));
    t3 = tpack((sm_tk == 2'd0) ? T_E : ((sm_tk == 2'd1) ? T_Z : T_P),
               (sm_tk == 2'd1) ? {10'b0, h_q} : {1'b0, h_q, sm_tidx}, 40'(sm_tval));
  end
  assign tr_v  = {t4v, sm_tv, nu_h_we, t1v, t0v};
  assign tr_c0 = t0;
  assign tr_c1 = t1;
  assign tr_c2 = t2;
  assign tr_c3 = t3;
  assign tr_c4 = t4;
endmodule
