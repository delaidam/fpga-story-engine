// SDR SDRAM controller for the embedded 64 Mbit memory of the GW2AR-18 (4 banks x 2048 rows x 256 columns x 32 bit).
// Burst length 1 and one column command per word, so a sequential stream moves one word per clock.
// Word address = {row[10:0], bank[1:0], column[7:0]}: consecutive 256-word pages sit in consecutive banks, and the next page is
// opened (precharge + activate) a few words before it is needed. Rows stay open between requests (open-row policy).
//
// Request:  req_valid/req_ready, req_addr (word), req_write, req_len_m1 (length - 1, 1..256 words). A request may crossing row, bank and
//           the end of the memory (the address wraps to 0). Requests run strictly in order.
// Write:    wdata_valid/wdata_ready/wdata/wmask (wmask bit = 1 writes that byte). Exactly req length words are taken, one per
//           WRITE command, only when wdata_valid is high; the controller waits otherwise. wdata_valid must not depend on wdata_ready.
// Read:     rdata_valid/rdata_ready/rdata. A 16-word FIFO holds the data. A READ is only issued when a FIFO slot is reserved for it,
//           so a consumer that is not ready slows the stream down but no word is lost or reordered.
// A reset (rst) restarts the whole start-up sequence, including the power-up wait; the contents of the memory are kept but a
// write that was in flight is not defined.
module sdram_ctrl #(
    parameter int CLK_HZ   = 54_000_000,
    parameter int CL       = 2,            // CAS latency 2 or 3
    parameter int CAP_LATE = 0,            // 1: take the read data one clock later (see README)
    parameter int R2W_EXTRA = 0,           // extra clocks between the last read and the next write (1 at about 80 MHz)
    parameter int RD_EXTRA = 0,            // extra read-data register stages after the capture (0 or 1)
    parameter int T_RCD_NS = 20,
    parameter int T_RP_NS  = 20,
    parameter int T_RAS_NS = 45,
    parameter int T_RC_NS  = 70,
    parameter int T_RFC_NS = 70,
    parameter int T_WR_NS  = 15,
    parameter int T_RRD_NS = 15,
    parameter int REFI_NS  = 7500,         // one auto refresh per 7.5 us (64 ms / 8533), more often than 64 ms / 4096
    parameter int INIT_US  = 200,
    parameter int NAR_INIT = 8
) (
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
    output logic        init_done,
    output logic        idle,              // no request queued or running (reads may still be in the FIFO)
    // SDRAM pins (registered, to be placed in the IO cells)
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
  // ---------------- timing in clocks, rounded up (ns * kHz / 1e6) ----------------
  localparam int KHZ = CLK_HZ / 1000;
  function automatic int cyc(input int ns);
    return (ns * KHZ + 999_999) / 1_000_000;
  endfunction
`ifdef BUG_TRCD
  localparam int C_RCD = cyc(T_RCD_NS) - 1;           // injected bug: tRCD one clock too short
`else
  localparam int C_RCD = cyc(T_RCD_NS);
`endif
  localparam int C_RP   = cyc(T_RP_NS);
  localparam int C_RAS  = cyc(T_RAS_NS);
  localparam int C_RC   = cyc(T_RC_NS);
  localparam int C_RFC  = cyc(T_RFC_NS);
  localparam int C_WR   = (cyc(T_WR_NS) < 2) ? 2 : cyc(T_WR_NS);   // never less than 2 clocks (assumed, conservative)
  localparam int C_RRD  = cyc(T_RRD_NS);
  localparam int C_MRD  = 2;
  localparam int C_R2W  = CL + 2 + R2W_EXTRA;         // READ to WRITE: the bus is free one full clock after the last read word
  localparam int C_REFI = cyc(REFI_NS);
  localparam int C_INIT = INIT_US * (CLK_HZ / 1_000_000);
  localparam int LA     = C_RP + C_RCD + 4;           // open the next page when this many words are left in the current one (one more than needed: pf_page_r and pf_trig_r are one clock old)
  localparam int TW     = 8;                          // timer width
  localparam int RW     = $clog2(C_REFI + 1);
  localparam int IW     = $clog2(C_INIT + 1);
  localparam logic [10:0] MODE = {4'b0000, 3'(CL), 1'b0, 3'b000};   // A2:0 burst 1, A3 sequential, A6:4 CAS latency, A9=0 burst also for writes

  typedef enum logic [2:0] {OP_NOP, OP_ACT, OP_PRE, OP_PREA, OP_RD, OP_WR, OP_REF, OP_MRS} op_t;

  // ---------------- state ----------------
  typedef enum logic [2:0] {I_WAIT, I_AR, I_MRS, I_MRD, I_RUN} ist_t;
  ist_t           ist;
  logic [IW-1:0]  icnt;
  logic [3:0]     arn;
  logic           run;
  assign run = (ist == I_RUN);
  // 'inited' has no reset: it is 0 after configuration (power-up, long wait) and 1 once the memory was initialised, so a later reset
  // takes the short path (the open rows must not wait 200 us for their precharge).
  // (waiver: the initial value is the power-up value of the flip-flop, the lint tool counts it as a second driver)
  /* verilator lint_off MULTIDRIVEN */
  logic           inited;
  initial inited = 1'b0;
  always_ff @(posedge clk) if (run) inited <= 1'b1;
  /* verilator lint_on MULTIDRIVEN */
  assign init_done = run;

  logic [3:0]     b_open;
  logic [10:0]    b_row [4];
  logic [TW-1:0]  t_col [4], t_act [4], t_pre [4];
  logic [TW-1:0]  t_rrd, t_rfc, t_r2w;
  logic [RW-1:0]  ref_cnt;
  logic [3:0]     debt;

  // active request
  logic           act_valid, act_wr;
  logic [20:0]    cur_addr;
  logic [8:0]     rem;

  // request queue (2 entries)
  logic [29:0]    q_mem [2];
  logic           q_wp, q_rp;
  logic [1:0]     q_cnt;
  assign req_ready = (q_cnt != 2'd2);
  assign idle = !act_valid && (q_cnt == 2'd0);

  // ---------------- decision ----------------
  op_t            op;
  logic [1:0]     o_bank;
  logic [10:0]    o_row;
  logic [10:0]    c_row;
  logic [1:0]     c_bank;
  logic [7:0]     c_col;
  assign c_row  = cur_addr[20:10];
  assign c_bank = cur_addr[9:8];
  assign c_col  = cur_addr[7:0];

  logic [4:0]     credits;
  logic           open_pre_ok, all_act_ok;
  always_comb begin
    open_pre_ok = 1'b1;
    all_act_ok  = 1'b1;
    for (int b = 0; b < 4; b++) begin
      if (b_open[b] && t_pre[b] != '0) open_pre_ok = 1'b0;
      if (t_act[b] != '0) all_act_ok = 1'b0;
    end
  end

  logic [8:0]     left, win;
  logic           crossing, pf_exist, pf_trig, pf_same, pf_pre, pf_act, col_ok, dir_ok;
  logic [12:0]    pf_page, pf_page_r;
  logic           pf_trig_r;      // look-ahead decision registered one clock (shortens the longest path); cleared when the request stream changes
  logic [1:0]     pf_bank;
  logic [10:0]    pf_row;
  always_comb begin
    left     = 9'd256 - {1'b0, c_col};
    crossing    = rem > left;
    win      = crossing ? left : rem;
    pf_page  = crossing ? (cur_addr[20:8] + 13'd1) : q_mem[q_rp][20:8];
    pf_exist = act_valid && (crossing || (q_cnt != 2'd0));
    pf_trig  = pf_exist && (win <= 9'(LA));
    pf_bank  = pf_page_r[1:0];
    pf_row   = pf_page_r[12:2];
    pf_same  = b_open[pf_bank] && (b_row[pf_bank] == pf_row);
    pf_pre   = !pf_same && b_open[pf_bank] && (pf_bank != c_bank) && (t_pre[pf_bank] == '0);
    pf_act   = !b_open[pf_bank] && (pf_bank != c_bank) && (t_act[pf_bank] == '0) && (t_rrd == '0);
    col_ok   = b_open[c_bank] && (b_row[c_bank] == c_row) && (t_col[c_bank] == '0);
    dir_ok   = act_wr ? (wdata_valid && t_r2w == '0) : (credits != 5'd0);
  end

  always_comb begin
    op = OP_NOP; o_bank = c_bank; o_row = c_row;
    if (!run) begin
      if (icnt == '0) begin
        case (ist)
          I_WAIT: op = OP_PREA;
          I_AR:   op = OP_REF;
          I_MRS:  op = OP_MRS;
          default: op = OP_NOP;
        endcase
      end
    end else if (t_rfc == '0) begin
      if (debt != 4'd0) begin
        if (|b_open) begin if (open_pre_ok) op = OP_PREA; end
        else if (all_act_ok) op = OP_REF;
      end else if (act_valid) begin
        if (pf_trig_r && pf_pre) begin op = OP_PRE; o_bank = pf_bank; end
        else if (pf_trig_r && pf_act) begin op = OP_ACT; o_bank = pf_bank; o_row = pf_row; end
        else if (col_ok && dir_ok) op = act_wr ? OP_WR : OP_RD;
        else if (!col_ok) begin
          if (!b_open[c_bank]) begin
            if (t_act[c_bank] == '0 && t_rrd == '0) op = OP_ACT;
          end else if (b_row[c_bank] != c_row) begin
            if (t_pre[c_bank] == '0) op = OP_PRE;
          end
        end
      end
    end
  end

  logic col_cmd;
  assign col_cmd = (op == OP_RD) || (op == OP_WR);
  assign wdata_ready = (op == OP_WR);

  // ---------------- read data path ----------------
  localparam int RPOS = CL + CAP_LATE + RD_EXTRA; // clocks from the READ command register to a valid dq_cap
  logic [RPOS+1:0] rv;
  logic [31:0]     dq_cap0, dq_cap1, dq_cap;
  logic            push;
  logic [31:0]    rf_mem [16];
  logic [3:0]     rf_wp, rf_rp;
  logic [4:0]     rf_cnt;
  logic           pop;
  assign dq_cap = (RD_EXTRA != 0) ? dq_cap1 : dq_cap0;
`ifdef BUG_EARLY
  assign push = rv[RPOS-1];                           // injected bug: data taken one clock before it is valid
`else
  assign push = rv[RPOS];
`endif
  assign rdata_valid = (rf_cnt != 5'd0);
  assign rdata       = rf_mem[rf_rp];
  assign pop         = rdata_valid && rdata_ready;

  always_ff @(posedge clk) begin
    dq_cap0 <= dq_in;
    dq_cap1 <= dq_cap0;
    if (push) rf_mem[rf_wp] <= dq_cap;
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      rv <= '0; rf_wp <= '0; rf_rp <= '0; rf_cnt <= '0; credits <= 5'd16;
    end else begin
      rv <= {rv[RPOS:0], (op == OP_RD)};
      if (push) rf_wp <= rf_wp + 4'd1;
      if (pop)  rf_rp <= rf_rp + 4'd1;
      rf_cnt <= rf_cnt + {4'd0, push} - {4'd0, pop};
      credits <= credits - {4'd0, (op == OP_RD)} + {4'd0, pop};
    end
  end

  // ---------------- command registers ----------------
  function automatic logic [TW-1:0] dec(input logic [TW-1:0] v);
    return (v == '0) ? v : v - 1'b1;
  endfunction
  function automatic logic [TW-1:0] mx(input logic [TW-1:0] v, input int n);   // max(dec(v), n-1)
    logic [TW-1:0] d, l;
    d = dec(v); l = TW'(n - 1);
    return (d > l) ? d : l;
  endfunction

  always_ff @(posedge clk) begin
    if (rst) begin
      sd_cke <= 1'b1; sd_cs_n <= 1'b1; sd_ras_n <= 1'b1; sd_cas_n <= 1'b1; sd_we_n <= 1'b1;
      sd_dqm <= 4'hF; sd_addr <= '0; sd_ba <= '0; dq_oe <= 1'b0; dq_out <= '0;
    end else begin
      sd_cke <= 1'b1;
      sd_cs_n <= 1'b0; sd_ras_n <= 1'b1; sd_cas_n <= 1'b1; sd_we_n <= 1'b1;      // NOP
      sd_dqm <= run ? 4'h0 : 4'hF; dq_oe <= 1'b0;
      sd_ba <= o_bank; sd_addr <= '0;
      case (op)
        OP_ACT:  begin sd_ras_n <= 1'b0; sd_addr <= o_row; end
        OP_PRE:  begin sd_ras_n <= 1'b0; sd_we_n <= 1'b0; end
        OP_PREA: begin sd_ras_n <= 1'b0; sd_we_n <= 1'b0; sd_addr <= 11'h400; end
        OP_RD:   begin sd_cas_n <= 1'b0; sd_addr <= {3'b000, c_col}; end
        OP_WR:   begin
          sd_cas_n <= 1'b0; sd_we_n <= 1'b0; sd_addr <= {3'b000, c_col};
`ifdef BUG_MASK
          sd_dqm <= 4'h0;                             // injected bug: byte mask ignored
`else
          sd_dqm <= ~wmask;
`endif
          dq_out <= wdata; dq_oe <= 1'b1;
        end
        OP_REF:  begin sd_ras_n <= 1'b0; sd_cas_n <= 1'b0; end
        OP_MRS:  begin sd_ras_n <= 1'b0; sd_cas_n <= 1'b0; sd_we_n <= 1'b0; sd_addr <= MODE; sd_ba <= 2'b00; end
        default: ;
      endcase
      if (op == OP_PREA || op == OP_REF || op == OP_MRS) sd_ba <= 2'b00;
    end
  end

  // ---------------- sequencing state ----------------
  logic fin;
  assign fin = col_cmd && (rem == 9'd1);
  logic [29:0] q_head;
  assign q_head = q_mem[q_rp];
  logic push_req, pop_req;
  assign push_req = req_valid && req_ready;
  assign pop_req  = (q_cnt != 2'd0) && (!act_valid || fin) && run;

  always_ff @(posedge clk) begin
    pf_page_r <= pf_page;
    pf_trig_r <= pf_trig && !pop_req && !fin && !rst;
  end

  always_ff @(posedge clk) begin
    if (push_req) q_mem[q_wp] <= {req_write, req_len_m1, req_addr};
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      ist <= I_WAIT; icnt <= inited ? IW'(2) : IW'(C_INIT - 1); arn <= '0;
      b_open <= '0; t_rrd <= '0; t_rfc <= '0; t_r2w <= '0; ref_cnt <= RW'(C_REFI - 1); debt <= '0;
      for (int b = 0; b < 4; b++) begin t_col[b] <= '0; t_act[b] <= '0; t_pre[b] <= '0; b_row[b] <= '0; end
      act_valid <= 1'b0; act_wr <= 1'b0; cur_addr <= '0; rem <= '0;
      q_wp <= 1'b0; q_rp <= 1'b0; q_cnt <= '0;
    end else begin
      // ---- start-up ----
      if (!run) begin
        if (icnt != '0) icnt <= icnt - 1'b1;
        else begin
          case (ist)
            I_WAIT: begin icnt <= IW'(C_RP - 1); ist <= I_AR; arn <= '0; end
            I_AR:   begin icnt <= IW'(C_RFC - 1); arn <= arn + 4'd1; if (arn == 4'(NAR_INIT - 1)) ist <= I_MRS; end
            I_MRS:  begin icnt <= IW'(C_MRD - 1); ist <= I_MRD; end
            I_MRD:  begin ist <= I_RUN; end
            default: ;
          endcase
        end
      end
      // ---- timers ----
      t_rrd <= dec(t_rrd); t_rfc <= dec(t_rfc); t_r2w <= dec(t_r2w);
      for (int b = 0; b < 4; b++) begin
        t_col[b] <= dec(t_col[b]); t_act[b] <= dec(t_act[b]); t_pre[b] <= dec(t_pre[b]);
      end
      // ---- refresh timer ----
      if (run) begin
        if (ref_cnt == '0) ref_cnt <= RW'(C_REFI - 1); else ref_cnt <= ref_cnt - 1'b1;
      end
`ifdef BUG_NOREF
      debt <= '0;                                          // injected bug: refresh is never requested
`else
      debt <= debt + ((run && ref_cnt == '0 && debt != 4'd15) ? 4'd1 : 4'd0) - ((op == OP_REF && run) ? 4'd1 : 4'd0);
`endif
      // ---- command effects ----
      case (op)
        OP_ACT: begin
          b_open[o_bank] <= 1'b1; b_row[o_bank] <= o_row;
          t_col[o_bank] <= mx(t_col[o_bank], C_RCD);
          t_pre[o_bank] <= mx(t_pre[o_bank], C_RAS);
          t_act[o_bank] <= mx(t_act[o_bank], C_RC);
          t_rrd <= mx(t_rrd, C_RRD);
        end
        OP_PRE: begin
          b_open[o_bank] <= 1'b0; t_act[o_bank] <= mx(t_act[o_bank], C_RP);
        end
        OP_PREA: begin
          b_open <= '0;
          for (int b = 0; b < 4; b++) t_act[b] <= mx(t_act[b], C_RP);
        end
        OP_REF: t_rfc <= TW'(C_RFC - 1);
        OP_RD:  t_r2w <= TW'(C_R2W - 1);
        OP_WR:  t_pre[c_bank] <= mx(t_pre[c_bank], C_WR);
        default: ;
      endcase
      // ---- request stream ----
      if (col_cmd) begin
`ifdef BUG_COL_CROSS
        cur_addr <= (c_col == 8'hFF) ? {cur_addr[20:8] + 13'd1, 8'd1} : cur_addr + 21'd1;   // injected bug: wrong column after a page crossing
`else
        cur_addr <= cur_addr + 21'd1;
`endif
        rem <= rem - 9'd1;
      end
      if (pop_req) begin
        act_valid <= 1'b1; act_wr <= q_head[29]; cur_addr <= q_head[20:0]; rem <= {1'b0, q_head[28:21]} + 9'd1;
        q_rp <= ~q_rp;
      end else if (fin) act_valid <= 1'b0;
      if (push_req) q_wp <= ~q_wp;
      q_cnt <= q_cnt + {1'b0, push_req} - {1'b0, pop_req};
    end
  end
endmodule
