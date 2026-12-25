// Simulation top: layer_core with the simulation-only ideal memory, and a stall shim between them (random wait states on the request,
// write-data and read-data handshakes, probability stall_p / 256 per clock and gate).
module tb_layer (
    input  logic        clk,
    input  logic        rst,
    input  logic        ld_we,
    input  logic [20:0] ld_addr,
    input  logic [31:0] ld_data,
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
    output logic [4:0]  tr_v,
    output logic [57:0] tr_c0,
    output logic [57:0] tr_c1,
    output logic [57:0] tr_c2,
    output logic [57:0] tr_c3,
    output logic [57:0] tr_c4,
    output logic [4:0]  st_o,
    output logic [1:0]  js_o,
    output logic        beat_o,
    output logic        memwait_o
);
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
  layer_core u_core (
      .clk(clk), .rst(rst), .x_we(x_we), .x_waddr(x_waddr), .x_wdata(x_wdata), .x_raddr(x_raddr), .x_rdata(x_rdata),
      .start(start), .layer(layer), .pos(pos), .busy(busy), .done(done),
      .req_valid(req_valid), .req_ready(req_ready), .req_addr(req_addr), .req_write(req_write), .req_len_m1(len),
      .wdata_valid(wv), .wdata_ready(wr_), .wdata(wd), .wmask(wm), .rdata_valid(rv), .rdata_ready(rr), .rdata(rd),
      .tr_v(tr_v), .tr_c0(tr_c0), .tr_c1(tr_c1), .tr_c2(tr_c2), .tr_c3(tr_c3), .tr_c4(tr_c4),
      .st_o(st_o), .js_o(js_o), .beat_o(beat_o), .memwait_o(memwait_o));
  mem_ideal u_mem (
      .clk(clk), .rst(rst), .req_valid(m_req_valid), .req_ready(m_req_ready), .req_addr(req_addr), .req_write(req_write), .req_len_m1(len),
      .wdata_valid(m_wv), .wdata_ready(m_wr), .wdata(wd), .wmask(wm), .rdata_valid(m_rv), .rdata_ready(m_rr), .rdata(rd),
      .ld_we(ld_we), .ld_addr(ld_addr), .ld_data(ld_data));
endmodule
