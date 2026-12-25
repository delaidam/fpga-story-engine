// Memory test over the whole SDRAM (or the first nblk x 256 words): for each selected pattern one write pass, a retention wait and
// one read pass with comparison. Patterns: 0 address in data, 1 inverted address, 2 walking ones, 3 walking zeros, 4 pseudo-random
// (xorshift sequence, seed changes with the pass number). Errors are counted; the first failing address with expected and read word
// is kept. Cycle counters of the last completed pass give the bandwidth. Endless mode repeats the passes and counts them.
module mem_test (
    input  logic        clk,
    input  logic        rst,
    // control
    input  logic        start,              // pulse, ignored while running
    input  logic [15:0] cfg_nblk,           // number of 256-word blocks, 1..8192
    input  logic [4:0]  cfg_pat,            // pattern mask
    input  logic        cfg_endless,
    input  logic [23:0] cfg_wait,           // retention wait in units of 1024 clocks
    // status
    output logic        running,
    output logic        done,
    output logic [31:0] pass_cnt,
    output logic [2:0]  pat_idx,
    output logic [31:0] err_cnt,
    output logic [20:0] first_addr,
    output logic [31:0] first_exp,
    output logic [31:0] first_got,
    output logic [31:0] cyc_w,              // clocks of the write passes of the last completed pass of all patterns
    output logic [31:0] cyc_r,
    // ports of the controller
    input  logic        init_done,
    input  logic        c_idle,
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
  typedef enum logic [3:0] {S_IDLE, S_WR, S_WDRAIN, S_WAIT, S_RD, S_RDRAIN, S_NEXT, S_DONE} st_t;
  st_t st;

  logic [15:0] nblk;
  logic [4:0]  pmask;
  logic        endless;
  logic [23:0] wait_cfg;
  logic [23:0] wait_cnt;
  logic [9:0]  wait_sub;

  // ---- pattern function: word for address a (sequential generators use the state) ----
  function automatic logic [31:0] xs(input logic [31:0] x);
    logic [31:0] y;
    y = x ^ (x << 13); y = y ^ (y >> 17); y = y ^ (y << 5);
    return y;
  endfunction
  function automatic logic [31:0] pat(input logic [2:0] p, input logic [20:0] a, input logic [31:0] r);
    case (p)
      3'd0: return {11'd0, a};
      3'd1: return ~{11'd0, a};
      3'd2: return 32'd1 << a[4:0];
      3'd3: return ~(32'd1 << a[4:0]);
      default: return r;
    endcase
  endfunction

  logic [31:0] seed;
  // ---- write side ----
  logic [20:0] w_addr;                       // address of the next word to generate
  logic [31:0] w_rnd;
  logic [21:0] w_left;                       // words still to generate
  logic        g_valid;
  logic [31:0] g_data;
  logic [13:0] rq_left;                      // requests still to issue (blocks)
  logic [20:0] rq_addr;
  logic        rq_write;
  // ---- read side ----
  logic [20:0] r_addr;
  logic [31:0] r_rnd;
  logic [21:0] r_left;
  logic [31:0] cnt_a;

  assign running = (st != S_IDLE) && (st != S_DONE);
  assign done    = (st == S_DONE);
  assign wmask   = 4'hF;
  assign rdata_ready = 1'b1;
  assign wdata_valid = g_valid;
  assign wdata       = g_data;
  assign req_write   = rq_write;
  assign req_len_m1  = 8'd255;
  assign req_addr    = rq_addr;
  assign req_valid   = ((st == S_WR) || (st == S_RD)) && (rq_left != '0);

  function automatic logic [2:0] next_pat(input logic [4:0] m, input logic [2:0] cur);   // next selected pattern after cur, 7 = none
    for (int i = 0; i < 5; i++) if (i > int'(cur) && m[i]) return 3'(i);
    return 3'd7;
  endfunction
  function automatic logic [2:0] first_p(input logic [4:0] m);
    for (int i = 0; i < 5; i++) if (m[i]) return 3'(i);
    return 3'd7;
  endfunction

  logic [31:0] cw_acc, cr_acc;
  logic        rd_match;
  logic [31:0] exp_w;
  assign exp_w = pat(pat_idx, r_addr, r_rnd);
  assign rd_match = (rdata == exp_w);

  always_ff @(posedge clk) begin
    if (rst) begin
      st <= S_IDLE; pass_cnt <= '0; pat_idx <= '0; err_cnt <= '0; first_addr <= '0; first_exp <= '0; first_got <= '0;
      cyc_w <= '0; cyc_r <= '0; g_valid <= 1'b0; rq_left <= '0; cw_acc <= '0; cr_acc <= '0; seed <= 32'h1BAD_B002;
      nblk <= 16'd1; pmask <= '0; endless <= 1'b0; wait_cfg <= '0; wait_cnt <= '0; wait_sub <= '0;
      w_addr <= '0; w_rnd <= '0; w_left <= '0; rq_addr <= '0; rq_write <= 1'b0; r_addr <= '0; r_rnd <= '0; r_left <= '0;
      cnt_a <= '0;
    end else begin
      case (st)
        S_IDLE, S_DONE: if (start && init_done) begin
          nblk <= (cfg_nblk == 16'd0) ? 16'd1 : ((cfg_nblk > 16'd8192) ? 16'd8192 : cfg_nblk);
          pmask <= (cfg_pat == 5'd0) ? 5'd1 : cfg_pat; endless <= cfg_endless; wait_cfg <= cfg_wait;
          pass_cnt <= '0; err_cnt <= '0; first_addr <= '0; first_exp <= '0; first_got <= '0; cyc_w <= '0; cyc_r <= '0;
          cw_acc <= '0; cr_acc <= '0; seed <= 32'h1BAD_B002;
          pat_idx <= first_p((cfg_pat == 5'd0) ? 5'd1 : cfg_pat);
          st <= S_NEXT; cnt_a <= '0;
        end
        // start a write pass of pattern pat_idx
        S_NEXT: begin
          w_addr <= '0; w_rnd <= seed ^ {29'd0, pat_idx}; w_left <= {nblk[13:0], 8'd0};
          rq_addr <= '0; rq_left <= nblk[13:0]; rq_write <= 1'b1; g_valid <= 1'b0; st <= S_WR; cnt_a <= '0;
        end
        S_WR: begin
          cnt_a <= cnt_a + 32'd1;
          if (req_valid && req_ready) begin rq_addr <= rq_addr + 21'd256; rq_left <= rq_left - 14'd1; end
          // data generator: refill the output register when it is empty or being taken
          if (!g_valid || wdata_ready) begin
            if (w_left != '0) begin
              g_valid <= 1'b1; g_data <= pat(pat_idx, w_addr, w_rnd);
              w_addr <= w_addr + 21'd1; w_rnd <= xs(w_rnd); w_left <= w_left - 22'd1;
            end else g_valid <= 1'b0;
          end
          if (w_left == '0 && !g_valid && rq_left == '0) st <= S_WDRAIN;
        end
        S_WDRAIN: begin
          cnt_a <= cnt_a + 32'd1;
          if (c_idle) begin cw_acc <= cw_acc + cnt_a; st <= S_WAIT; wait_cnt <= wait_cfg; wait_sub <= '0; end
        end
        S_WAIT: begin
          wait_sub <= wait_sub + 10'd1;
          if (wait_cnt == '0) begin
            r_addr <= '0; r_rnd <= seed ^ {29'd0, pat_idx}; r_left <= {nblk[13:0], 8'd0};
            rq_addr <= '0; rq_left <= nblk[13:0]; rq_write <= 1'b0; st <= S_RD; cnt_a <= '0;
          end else if (wait_sub == 10'd1023) wait_cnt <= wait_cnt - 24'd1;
        end
        S_RD: begin
          cnt_a <= cnt_a + 32'd1;
          if (req_valid && req_ready) begin rq_addr <= rq_addr + 21'd256; rq_left <= rq_left - 14'd1; end
          if (rdata_valid) begin
            r_addr <= r_addr + 21'd1; r_rnd <= xs(r_rnd); r_left <= r_left - 22'd1;
            if (!rd_match) begin
              if (err_cnt != 32'hFFFF_FFFF) err_cnt <= err_cnt + 32'd1;
              if (err_cnt == 32'd0) begin first_addr <= r_addr; first_exp <= exp_w; first_got <= rdata; end
            end
            if (r_left == 22'd1) st <= S_RDRAIN;
          end
        end
        S_RDRAIN: begin
          cr_acc <= cr_acc + cnt_a + 32'd1; st <= S_NEXT;
          if (next_pat(pmask, pat_idx) != 3'd7) pat_idx <= next_pat(pmask, pat_idx);
          else begin
            // one pass of all patterns is complete
            pass_cnt <= pass_cnt + 32'd1; cyc_w <= cw_acc; cyc_r <= cr_acc + cnt_a + 32'd1; cw_acc <= '0; cr_acc <= '0;
            pat_idx <= first_p(pmask); seed <= xs(seed ^ 32'h9E37_79B9);
            if (!endless) st <= S_DONE;
          end
        end
        default: st <= S_IDLE;
      endcase
    end
  end

  logic unused;
  assign unused = &{1'b0, nblk[15:14]};
endmodule
