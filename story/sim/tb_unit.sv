// Test bench for the two test entries of story_core that run a part of the token step by themselves:
//   layer 5: the final norm alone (x in the residual RAM, result on the trace bus)    layer 6: the embedding load alone (x readable)
// The memory is the simulation-only ideal memory, filled through ld_*.
module tb_unit (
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
    input  logic [8:0]  tok,
    output logic        busy,
    output logic        done,
    output logic [4:0]  tr_v,
    output logic [57:0] tr_c1,
    output logic [57:0] tr_c2
);
  logic        req_valid, req_ready, req_write, wv, wr_, rv, rr;
  logic [20:0] req_addr;
  logic [7:0]  len;
  logic [31:0] wd, rd;
  logic [3:0]  wm;
  logic [57:0] u0, u3, u4;
  logic [4:0]  st_o;
  logic [1:0]  js_o;
  logic        beat_o, memwait_o, tdone;
  logic [8:0]  amax;
  logic [31:0] lg_rdata;
  story_core u_core (
      .clk(clk), .rst(rst), .x_we(x_we), .x_waddr(x_waddr), .x_wdata(x_wdata), .x_raddr(x_raddr), .x_rdata(x_rdata),
      .start(start), .layer(layer), .pos(9'd0), .busy(busy), .done(done),
      .tstart(1'b0), .tok(tok), .tdone(tdone), .amax(amax), .lg_raddr(9'd0), .lg_rdata(lg_rdata),
      .req_valid(req_valid), .req_ready(req_ready), .req_addr(req_addr), .req_write(req_write), .req_len_m1(len),
      .wdata_valid(wv), .wdata_ready(wr_), .wdata(wd), .wmask(wm), .rdata_valid(rv), .rdata_ready(rr), .rdata(rd),
      .tr_v(tr_v), .tr_c0(u0), .tr_c1(tr_c1), .tr_c2(tr_c2), .tr_c3(u3), .tr_c4(u4), .st_o(st_o), .js_o(js_o), .beat_o(beat_o), .memwait_o(memwait_o));
  mem_ideal u_mem (
      .clk(clk), .rst(rst), .req_valid(req_valid), .req_ready(req_ready), .req_addr(req_addr), .req_write(req_write), .req_len_m1(len),
      .wdata_valid(wv), .wdata_ready(wr_), .wdata(wd), .wmask(wm), .rdata_valid(rv), .rdata_ready(rr), .rdata(rd),
      .ld_we(ld_we), .ld_addr(ld_addr), .ld_data(ld_data));
  logic unused;
  assign unused = &{1'b0, u0, u3, u4, st_o, js_o, beat_o, memwait_o, tdone, amax, lg_rdata};
endmodule
