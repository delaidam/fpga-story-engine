// Simulation top: layer_core with the real SDRAM controller. The SDRAM pins are exported so that the C++ model of the memory
// (sdram/sim/sdram_model.h) can sit on them. The PLL is the simulation replacement of sdram/rtl/sdram_pll.sv (master clock 16 x f_sys).
// A stall shim between the core and the controller adds random wait states (probability stall_p / 256 per clock and gate).
module tb_layer_sdram #(
    parameter logic [3:0] PHASE = 4'd6
) (
    input  logic        clk_in,
    input  logic        rst,
    output logic        clk_sys_o,
    output logic        clk_sdram_o,
    input  logic        x_we,
    input  logic [5:0]  x_waddr,
    input  logic [15:0] x_wdata,
    input  logic [5:0]  x_raddr,
    output logic [15:0] x_rdata,
    input  logic        start,
    input  logic [2:0]  layer,
    input  logic [8:0]  pos,
    input  logic [7:0]  stall_p,
    output logic        busy,
    output logic        done,
    output logic        init_done,
    output logic [4:0]  tr_v,
    output logic [57:0] tr_c0,
    output logic [57:0] tr_c1,
    output logic [57:0] tr_c2,
    output logic [57:0] tr_c3,
    output logic [57:0] tr_c4,
    output logic [4:0]  st_o,
    output logic [1:0]  js_o,
    output logic        beat_o,
    output logic        memwait_o,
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
  layer_core u_core (
      .clk(clk), .rst(rst), .x_we(x_we), .x_waddr(x_waddr), .x_wdata(x_wdata), .x_raddr(x_raddr), .x_rdata(x_rdata),
      .start(start), .layer(layer), .pos(pos), .busy(busy), .done(done),
      .req_valid(req_valid), .req_ready(req_ready), .req_addr(req_addr), .req_write(req_write), .req_len_m1(len),
      .wdata_valid(wv), .wdata_ready(wr_), .wdata(wd), .wmask(wm), .rdata_valid(rv), .rdata_ready(rr), .rdata(rd),
      .tr_v(tr_v), .tr_c0(tr_c0), .tr_c1(tr_c1), .tr_c2(tr_c2), .tr_c3(tr_c3), .tr_c4(tr_c4),
      .st_o(st_o), .js_o(js_o), .beat_o(beat_o), .memwait_o(memwait_o));
  logic unused;
  assign unused = &{1'b0, lock, idle_unused};
endmodule
