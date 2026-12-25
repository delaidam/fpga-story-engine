// Test wrapper (simulation only): PLL replacement, controller, memory test and the matrix engine fed from the read stream.
// The SDRAM pins are exported so that the C++ model can sit on them.
module tb_core #(
    parameter int CLK_HZ   = 54_000_000,
    parameter int CL       = 2,
    parameter int CAP_LATE = 0,
    parameter int R2W_EXTRA = 0,
    parameter int RD_EXTRA = 0
) (
    input  logic        clk_in,
    input  logic        rst,
    input  logic [3:0]  psda,
    input  logic        use_mt,
    input  logic        use_eng,
    output logic        clk_sys_o,
    output logic        clk_sdram_o,
    // host side of the controller
    input  logic        h_req_valid,
    output logic        h_req_ready,
    input  logic [20:0] h_req_addr,
    input  logic        h_req_write,
    input  logic [7:0]  h_req_len_m1,
    input  logic        h_wvalid,
    output logic        h_wready,
    input  logic [31:0] h_wdata,
    input  logic [3:0]  h_wmask,
    output logic        h_rvalid,
    input  logic        h_rready,
    output logic [31:0] h_rdata,
    output logic        init_done,
    output logic        idle,
    // memory test
    input  logic        mt_start,
    input  logic [15:0] mt_nblk,
    input  logic [4:0]  mt_pat,
    input  logic        mt_endless,
    input  logic [23:0] mt_wait,
    output logic        mt_running,
    output logic        mt_done,
    output logic [31:0] mt_pass,
    output logic [2:0]  mt_pat_idx,
    output logic [31:0] mt_err,
    output logic [20:0] mt_first_addr,
    output logic [31:0] mt_first_exp,
    output logic [31:0] mt_first_got,
    output logic [31:0] mt_cyc_w,
    output logic [31:0] mt_cyc_r,
    // engine
    input  logic        e_aw_en,
    input  logic [1:0]  e_aw_lane,
    input  logic [5:0]  e_aw_idx,
    input  logic [15:0] e_aw_data,
    input  logic [5:0]  e_nw_m1,
    input  logic signed [6:0] e_shift,
    input  logic [1:0]  e_sel,
    input  logic        e_oready,
    output logic        e_out_valid,
    output logic signed [39:0] e_sum,
    output logic signed [16:0] e_res,
    // SDRAM pins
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
  sdram_pll #(.DYN(1'b1)) u_pll (.clk_in(clk_in), .psda(psda), .clk_sys(clk), .clk_sdram(clk_sdram), .lock(lock));
  assign clk_sys_o = clk;
  assign clk_sdram_o = clk_sdram;

  logic        c_req_valid, c_req_ready, c_req_write, c_wvalid, c_wready, c_rvalid, c_rready;
  logic [20:0] c_req_addr;
  logic [7:0]  c_req_len;
  logic [31:0] c_wdata, c_rdata;
  logic [3:0]  c_wmask;
  sdram_ctrl #(.CLK_HZ(CLK_HZ), .CL(CL), .CAP_LATE(CAP_LATE), .R2W_EXTRA(R2W_EXTRA), .RD_EXTRA(RD_EXTRA)) u_ctrl (
      .clk(clk), .rst(rst),
      .req_valid(c_req_valid), .req_ready(c_req_ready), .req_addr(c_req_addr), .req_write(c_req_write), .req_len_m1(c_req_len),
      .wdata_valid(c_wvalid), .wdata_ready(c_wready), .wdata(c_wdata), .wmask(c_wmask),
      .rdata_valid(c_rvalid), .rdata_ready(c_rready), .rdata(c_rdata),
      .init_done(init_done), .idle(idle),
      .sd_cke(sd_cke), .sd_cs_n(sd_cs_n), .sd_ras_n(sd_ras_n), .sd_cas_n(sd_cas_n), .sd_we_n(sd_we_n), .sd_dqm(sd_dqm),
      .sd_addr(sd_addr), .sd_ba(sd_ba), .dq_out(dq_out), .dq_oe(dq_oe), .dq_in(dq_in)
  );

  logic        m_req_valid, m_req_write, m_wvalid, m_rready;
  logic [20:0] m_req_addr;
  logic [7:0]  m_req_len;
  logic [31:0] m_wdata;
  logic [3:0]  m_wmask;
  mem_test u_mt (
      .clk(clk), .rst(rst), .start(mt_start), .cfg_nblk(mt_nblk), .cfg_pat(mt_pat), .cfg_endless(mt_endless), .cfg_wait(mt_wait),
      .running(mt_running), .done(mt_done), .pass_cnt(mt_pass), .pat_idx(mt_pat_idx), .err_cnt(mt_err), .first_addr(mt_first_addr),
      .first_exp(mt_first_exp), .first_got(mt_first_got), .cyc_w(mt_cyc_w), .cyc_r(mt_cyc_r),
      .init_done(init_done), .c_idle(idle),
      .req_valid(m_req_valid), .req_ready(c_req_ready), .req_addr(m_req_addr), .req_write(m_req_write), .req_len_m1(m_req_len),
      .wdata_valid(m_wvalid), .wdata_ready(c_wready), .wdata(m_wdata), .wmask(m_wmask),
      .rdata_valid(c_rvalid), .rdata_ready(m_rready), .rdata(c_rdata)
  );

  assign c_req_valid = use_mt ? m_req_valid : h_req_valid;
  assign c_req_addr  = use_mt ? m_req_addr  : h_req_addr;
  assign c_req_write = use_mt ? m_req_write : h_req_write;
  assign c_req_len   = use_mt ? m_req_len   : h_req_len_m1;
  assign c_wvalid    = use_mt ? m_wvalid    : h_wvalid;
  assign c_wdata     = use_mt ? m_wdata     : h_wdata;
  assign c_wmask     = use_mt ? m_wmask     : h_wmask;
  assign h_req_ready = c_req_ready;
  assign h_wready    = c_wready;
  assign h_rvalid    = c_rvalid;
  assign h_rdata     = c_rdata;

  // ---------------- weight stream into the matrix engine ----------------
  // One read word = four INT8 weights = the four lanes of one engine beat. The activation vector sits in a small RAM written by the test.
  logic [16:0] act [64][4];
  logic [5:0]  wi;
  logic        in_valid, in_ready, in_last;
  logic [67:0] in_a, in_b;
  assign in_valid = use_eng && c_rvalid;
  assign in_last  = (wi == e_nw_m1);
  always_comb begin
    for (int i = 0; i < 4; i++) begin
      in_a[17*i +: 17] = {{9{c_rdata[8*i+7]}}, c_rdata[8*i +: 8]};
      in_b[17*i +: 17] = act[wi][i];
    end
  end
  assign c_rready = use_mt ? m_rready : (use_eng ? in_ready : h_rready);
  always_ff @(posedge clk) begin
    if (e_aw_en) act[e_aw_idx][e_aw_lane] <= {e_aw_data[15], e_aw_data};
    if (rst) wi <= '0;
    else if (in_valid && in_ready) wi <= in_last ? 6'd0 : wi + 6'd1;
  end
  engine u_eng (
      .clk(clk), .rst(rst), .in_valid(in_valid), .in_ready(in_ready), .in_a(in_a), .in_b(in_b), .in_en(4'hF), .in_last(in_last),
      .in_shift(e_shift), .in_sel(e_sel), .out_valid(e_out_valid), .out_ready(e_oready), .out_sum(e_sum), .out_res(e_res)
  );
  logic unused;
  assign unused = &{1'b0, lock};
endmodule
