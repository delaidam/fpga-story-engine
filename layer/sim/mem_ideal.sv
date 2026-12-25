// Simulation-only memory with the same request/data interface as sdram_ctrl, but no timing rules: requests run in order, one word per
// clock, read data come two clocks after the read, a 16-word read FIFO gives the same back pressure as the controller.
// ld_* is a back door to fill the memory before a test.
module mem_ideal (
    input  logic        clk,
    input  logic        rst,
    input  logic        req_valid,
    output logic        req_ready,
    input  logic [20:0] req_addr,
    input  logic        req_write,
    input  logic [7:0]  req_len_m1,
    input  logic        wdata_valid,
    output logic        wdata_ready,
    input  logic [31:0] wdata,
    input  logic [3:0]  wmask,
    output logic        rdata_valid,
    input  logic        rdata_ready,
    output logic [31:0] rdata,
    input  logic        ld_we,
    input  logic [20:0] ld_addr,
    input  logic [31:0] ld_data
);
  logic [31:0] mem [2097152];
  logic [29:0] q_mem [2];
  logic        q_wp, q_rp;
  logic [1:0]  q_cnt;
  logic        act, act_wr;
  logic [20:0] cur;
  logic [8:0]  rem;
  assign req_ready = (q_cnt != 2'd2);
  logic        push_req, pop_req;
  assign push_req = req_valid && req_ready;
  logic        fin;
  // read pipe
  logic [1:0]  pv;
  logic [31:0] pd [2];
  logic [31:0] ff [16];
  logic [3:0]  f_wp, f_rp;
  logic [4:0]  f_cnt;
  logic [4:0]  credits;
  logic        issue_rd, pop_rd;
  assign issue_rd = act && !act_wr && (rem != 9'd0) && (credits != 5'd0);
  assign wdata_ready = act && act_wr && wdata_valid && (rem != 9'd0);
  assign fin = (issue_rd || wdata_ready) && (rem == 9'd1);
  assign pop_req = (q_cnt != 2'd0) && (!act || fin);
  assign rdata_valid = (f_cnt != 5'd0);
  assign rdata = ff[f_rp];
  assign pop_rd = rdata_valid && rdata_ready;
  always_ff @(posedge clk) begin
    if (ld_we) mem[ld_addr] <= ld_data;
    if (push_req) q_mem[q_wp] <= {req_write, req_len_m1, req_addr};
    if (rst) begin
      q_wp <= 1'b0; q_rp <= 1'b0; q_cnt <= '0; act <= 1'b0; act_wr <= 1'b0; cur <= '0; rem <= '0;
      pv <= '0; f_wp <= '0; f_rp <= '0; f_cnt <= '0; credits <= 5'd16;
    end else begin
      if (push_req) q_wp <= ~q_wp;
      q_cnt <= q_cnt + {1'b0, push_req} - {1'b0, pop_req};
      if (issue_rd) begin cur <= cur + 21'd1; rem <= rem - 9'd1; end
      if (wdata_ready) begin
        cur <= cur + 21'd1; rem <= rem - 9'd1;
        for (int b = 0; b < 4; b++) if (wmask[b]) mem[cur][8*b +: 8] <= wdata[8*b +: 8];
      end
      if (pop_req) begin
        act <= 1'b1; act_wr <= q_mem[q_rp][29]; cur <= q_mem[q_rp][20:0]; rem <= {1'b0, q_mem[q_rp][28:21]} + 9'd1; q_rp <= ~q_rp;
      end else if (fin) act <= 1'b0;
      pv <= {pv[0], issue_rd};
      pd[0] <= mem[cur]; pd[1] <= pd[0];
      if (pv[1]) begin ff[f_wp] <= pd[1]; f_wp <= f_wp + 4'd1; end
      if (pop_rd) f_rp <= f_rp + 4'd1;
      f_cnt <= f_cnt + {4'd0, pv[1]} - {4'd0, pop_rd};
      credits <= credits - {4'd0, issue_rd} + {4'd0, pop_rd};
    end
  end
endmodule
