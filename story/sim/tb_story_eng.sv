// Simulation top for the story engine with the real SDRAM controller. The SDRAM pins are exported so that the C++ model of the
// memory (sdram/sim/sdram_model.h) can sit on them. The PLL is the simulation replacement (master clock 16 x f_sys).
// A stall shim between the engine and the controller adds random wait states (probability stall_p / 256 per clock and gate).
module tb_story_eng #(
    parameter logic [3:0] PHASE = 4'd6
) (
    input  logic        clk_in,
    input  logic        rst,
    output logic        clk_sys_o,
    output logic        clk_sdram_o,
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
    output logic        ev_valid,
    input  logic        ev_done,
    output logic [1:0]  ev_kind,
    output logic [8:0]  ev_tok,
    output logic [8:0]  ev_pos,
    output logic [31:0] ev_clk,
    output logic [31:0] ev_tot,
    output logic [2:0]  ev_reason,
    output logic [8:0]  st_pos,
    output logic [8:0]  st_gen,
    input  logic [8:0]  lg_raddr,
    output logic [31:0] lg_rdata,
    input  logic [7:0]  stall_p,
    output logic        init_done,
    output logic        sd_cke,
    output logic        sd_cs_n,
    output logic        sd_ras_n,
    output logic        sd_cas_n,
    output logic        sd_we_n,
    output logic [3:0]  sd_dqm,
    output logic [10:0] sd_addr,
    output logic [1:0]  sd_ba,
    output logic [31:0] dq_out,
    output logic        dq_oe,
    input  logic [31:0] dq_in
);
  logic clk, clk_sdram, lock;
  sdram_pll #(.DYN(1'b0), .PHASE_STATIC(PHASE)) u_pll (.clk_in(clk_in), .psda(4'd0), .clk_sys(clk), .clk_sdram(clk_sdram), .lock(lock));
  assign clk_sys_o = clk;
  assign clk_sdram_o = clk_sdram;

  logic        req_valid, req_ready, req_write, wv, wr_, rv, rr;
  logic [20:0] req_addr;
  logic [7:0]  len;
  logic [31:0] wd, rd;
  logic [3:0]  wm;
  logic        m_req_valid, m_req_ready, m_wv, m_wr, m_rv, m_rr;
  logic [31:0] lf;
  always_ff @(posedge clk) begin
    if (rst && lf == 32'd0) lf <= 32'hACE1_1234;
    else lf <= {lf[30:0], lf[31] ^ lf[21] ^ lf[1] ^ lf[0]};
  end
  logic g1, g2, g3;
  assign g1 = (lf[7:0]   >= stall_p);
  assign g2 = (lf[15:8]  >= stall_p);
  assign g3 = (lf[23:16] >= stall_p);
  assign m_req_valid = req_valid && g1;
  assign req_ready   = m_req_ready && g1;
  assign m_wv        = wv && g2;
  assign wr_         = m_wr && g2;
  assign rv          = m_rv && g3;
  assign m_rr        = rr && g3;
  logic idle_unused;
  sdram_ctrl u_ctrl (
      .clk(clk), .rst(rst), .req_valid(m_req_valid), .req_ready(m_req_ready), .req_addr(req_addr), .req_write(req_write), .req_len_m1(len),
      .wdata_valid(m_wv), .wdata_ready(m_wr), .wdata(wd), .wmask(wm), .rdata_valid(m_rv), .rdata_ready(m_rr), .rdata(rd),
      .init_done(init_done), .idle(idle_unused),
      .sd_cke(sd_cke), .sd_cs_n(sd_cs_n), .sd_ras_n(sd_ras_n), .sd_cas_n(sd_cas_n), .sd_we_n(sd_we_n), .sd_dqm(sd_dqm),
      .sd_addr(sd_addr), .sd_ba(sd_ba), .dq_out(dq_out), .dq_oe(dq_oe), .dq_in(dq_in));
  logic ev_hold;
  logic [31:0] stall_o;
  story_engine u_eng (
      .clk(clk), .rst(rst), .cmd_story(cmd_story), .n_prompt(n_prompt), .max_new(max_new), .stop_end(stop_end),
      .cmd_step(cmd_step), .step_tok(step_tok), .step_pos(step_pos), .cmd_abort(cmd_abort),
      .pw_we(pw_we), .pw_addr(pw_addr), .pw_data(pw_data), .running(running),
      .ev_valid(ev_valid), .ev_done(ev_done), .ev_kind(ev_kind), .ev_tok(ev_tok), .ev_pos(ev_pos), .ev_clk(ev_clk), .ev_tot(ev_tot),
      .ev_reason(ev_reason), .st_pos(st_pos), .st_gen(st_gen), .st_is_step(ev_hold), .st_stall(stall_o), .lg_raddr(lg_raddr), .lg_rdata(lg_rdata),
      .req_valid(req_valid), .req_ready(req_ready), .req_addr(req_addr), .req_write(req_write), .req_len_m1(len),
      .wdata_valid(wv), .wdata_ready(wr_), .wdata(wd), .wmask(wm), .rdata_valid(rv), .rdata_ready(rr), .rdata(rd));
  logic unused;
  assign unused = &{1'b0, lock, idle_unused, ev_hold, stall_o};
endmodule
