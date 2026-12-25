// Story controller around the token engine. It runs a prompt, feeds the own argmax back, and reports every new token as an event.
//
//   cmd_story : start a story. The prompt (n_prompt tokens, 1..511) is in the prompt RAM (pw_* port). Position p of the prompt is
//               processed at position p; the outputs of the prompt steps are dropped except the last one, which is the first new token.
//   cmd_step  : one token step at (step_tok, step_pos); the result is one STEP event, the logits stay in the logit RAM.
//   cmd_abort : the story stops after the token step that is running (at most one step, 13 ms at the longest position).
//   Story ends: the new token is the end token (token 1, only when stop_end is set), max_new new tokens were made, or position 511
//   was processed. The token that causes the stop is still reported, with the reason in the event.
//   st_stall counts the clocks the controller waited because the UART was still sending the previous event.
//   Events: kind 1 token, 2 end without token (abort during the prompt), 3 step. The user clears ev_valid with ev_done.
module story_engine (
    input  logic        clk,
    input  logic        rst,
    input  logic        cmd_story,
    input  logic [8:0]  n_prompt,
    input  logic [8:0]  max_new,
    input  logic        stop_end,
    input  logic        cmd_step,
    input  logic [8:0]  step_tok,
    input  logic [8:0]  step_pos,
    input  logic        cmd_abort,
    input  logic        pw_we,
    input  logic [8:0]  pw_addr,
    input  logic [8:0]  pw_data,
    output logic        running,
    // events
    output logic        ev_valid,
    input  logic        ev_done,
    output logic [1:0]  ev_kind,
    output logic [8:0]  ev_tok,
    output logic [8:0]  ev_pos,
    output logic [31:0] ev_clk,
    output logic [31:0] ev_tot,
    output logic [2:0]  ev_reason,
    // status
    output logic [8:0]  st_pos,
    output logic [8:0]  st_gen,
    output logic        st_is_step,
    output logic [31:0] st_stall,
    // logits
    input  logic [8:0]  lg_raddr,
    output logic [31:0] lg_rdata,
    // memory port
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
    input  logic [31:0] rdata
);
  typedef enum logic [2:0] {C_IDLE, C_FETCH0, C_FETCH1, C_GO, C_WAIT, C_POST} cst_t;
  cst_t        cs;
  logic [8:0]  n_q, max_q, pos, gen, tok_cur, am_q, prm_ra;
  logic        stop_q, step_mode, abort_q, ts, td;
  logic [31:0] cyc, tot, stall;
  assign st_stall = stall;
  logic [8:0]  amax;
  logic [8:0]  prm_q;
  logic [8:0]  prm_mem [512];
  always_ff @(posedge clk) begin
    if (pw_we) prm_mem[pw_addr] <= pw_data;
    prm_q <= prm_mem[prm_ra];
  end

  logic busy_unused, done_unused, beat_o, memwait_o;
  logic [15:0] x_rdata_u;
  logic [4:0]  tr_v, st_o;
  logic [57:0] tr_c0, tr_c1, tr_c2, tr_c3, tr_c4;
  logic [1:0]  js_o;
  story_core u_core (
      .clk(clk), .rst(rst), .x_we(1'b0), .x_waddr(6'd0), .x_wdata(16'd0), .x_raddr(6'd0), .x_rdata(x_rdata_u),
      .start(1'b0), .layer(3'd0), .pos(step_mode ? step_pos : pos), .busy(busy_unused), .done(done_unused),
      .tstart(ts), .tok(tok_cur), .tdone(td), .amax(amax), .lg_raddr(lg_raddr), .lg_rdata(lg_rdata),
      .req_valid(req_valid), .req_ready(req_ready), .req_addr(req_addr), .req_write(req_write), .req_len_m1(req_len_m1),
      .wdata_valid(wdata_valid), .wdata_ready(wdata_ready), .wdata(wdata), .wmask(wmask),
      .rdata_valid(rdata_valid), .rdata_ready(rdata_ready), .rdata(rdata),
      .tr_v(tr_v), .tr_c0(tr_c0), .tr_c1(tr_c1), .tr_c2(tr_c2), .tr_c3(tr_c3), .tr_c4(tr_c4), .st_o(st_o), .js_o(js_o), .beat_o(beat_o), .memwait_o(memwait_o));
  logic unused;
  assign unused = &{1'b0, busy_unused, done_unused, x_rdata_u, tr_v, tr_c0, tr_c1, tr_c2, tr_c3, tr_c4, st_o, js_o, beat_o, memwait_o};

  assign running   = (cs != C_IDLE);
  assign st_pos    = step_mode ? step_pos : pos;
  assign st_gen    = gen;
  assign st_is_step = step_mode;

  // BUG_POS_NOINC (test only): the position is not incremented while new tokens are fed back.
  // reason codes: 0 more to come, 1 end token, 2 maximum length, 3 position limit, 4 aborted
  logic        prefill;
  logic [2:0]  rsn;
  logic [9:0]  gen_next;
  assign prefill  = ({1'b0, pos} + 10'd1 < {1'b0, n_q});
  assign gen_next = {1'b0, gen} + 10'd1;
  always_comb begin
    if (stop_q && am_q == 9'd1) rsn = 3'd1;
    else if (gen_next >= {1'b0, max_q}) rsn = 3'd2;
    else if (pos == 9'd511) rsn = 3'd3;
    else if (abort_q) rsn = 3'd4;
    else rsn = 3'd0;
  end

  always_ff @(posedge clk) begin
    ts <= 1'b0;
    if (ev_done) ev_valid <= 1'b0;
    if (rst) begin
      cs <= C_IDLE; ev_valid <= 1'b0; abort_q <= 1'b0; step_mode <= 1'b0; pos <= '0; gen <= '0; cyc <= '0; tot <= '0; stall <= '0;
    end else begin
      if (cmd_abort && cs != C_IDLE) abort_q <= 1'b1;
      if (cs != C_IDLE) tot <= tot + 32'd1;
      if (cs == C_POST && ev_valid && !step_mode && !prefill) stall <= stall + 32'd1;      // clocks lost waiting for the UART
      case (cs)
        C_IDLE: begin
          if (cmd_story) begin
            n_q <= n_prompt; max_q <= max_new; stop_q <= stop_end; step_mode <= 1'b0; abort_q <= 1'b0;
            pos <= '0; gen <= '0; tot <= '0; stall <= '0; prm_ra <= '0; cs <= C_FETCH0;
          end else if (cmd_step) begin
            step_mode <= 1'b1; abort_q <= 1'b0; tok_cur <= step_tok; tot <= '0; cs <= C_GO;
          end
        end
        C_FETCH0: cs <= C_FETCH1;
        C_FETCH1: begin tok_cur <= prm_q; cs <= C_GO; end
        C_GO: begin ts <= 1'b1; cyc <= '0; cs <= C_WAIT; end
        C_WAIT: begin
          cyc <= cyc + 32'd1;
          if (td) begin am_q <= amax; cs <= C_POST; end
        end
        C_POST: begin
          if (step_mode) begin
            if (!ev_valid) begin
              ev_valid <= 1'b1; ev_kind <= 2'd3; ev_tok <= am_q; ev_pos <= step_pos; ev_clk <= cyc; ev_tot <= tot; ev_reason <= 3'd0;
              cs <= C_IDLE; step_mode <= 1'b0; ev_pos <= step_pos;
            end
          end else if (prefill) begin
            if (abort_q) begin
              if (!ev_valid) begin
                ev_valid <= 1'b1; ev_kind <= 2'd2; ev_tok <= '0; ev_pos <= pos; ev_clk <= cyc; ev_tot <= tot; ev_reason <= 3'd4; cs <= C_IDLE;
              end
            end else begin
              pos <= pos + 9'd1;
              prm_ra <= pos + 9'd1; cs <= C_FETCH0;
            end
          end else if (!ev_valid) begin
            ev_valid <= 1'b1; ev_kind <= 2'd1; ev_tok <= am_q; ev_pos <= pos; ev_clk <= cyc; ev_tot <= tot; ev_reason <= rsn;
            gen <= gen + 9'd1;
            if (rsn != 3'd0) cs <= C_IDLE;
            else begin
`ifndef BUG_POS_NOINC
              pos <= pos + 9'd1;
`endif
`ifndef BUG_PREV_TOKEN
              tok_cur <= am_q;
`endif
              cs <= C_GO;
            end
          end
        end
        default: cs <= C_IDLE;
      endcase
    end
  end
endmodule
