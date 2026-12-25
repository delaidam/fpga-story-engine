// Everything of the board except the PLL, the reset stretch and the tri-state pad: UART command handler, host access to the memory,
// CRC of the weight image, the story engine and the SDRAM controller. One clock domain.
//
// Frame (host to board):  A5 | cmd | args | checksum            checksum = (cmd + all args) mod 256
// Reply (board to host):  5A | status | cmd | payload | checksum  checksum = sum of all bytes after the 5A, mod 256
//   status 00 ok, 01 bad checksum, 02 unknown command, 03 bad argument, 04 busy (a story or step runs), 05 SDRAM not ready
//   01 ping         no args.      payload 53 54 52 01
//   02 start story  args: n_prompt (2 bytes, 1..511), max_new (2 bytes, 1..511), flags (1 byte: bit 0 stop at the end token), then
//                   n_prompt tokens of 2 bytes each (high byte first, value 0..511). Reply: ok without payload. Then one event frame
//                   per new token (below). The prompt is the tokens of the text, starting with token 1 (start of text).
//   03 single step  args: token (2), position (2), flags (1: bit 0 = send the 512 logits too). The reply comes when the step is done:
//                   payload argmax (2), position (2), clocks of the step (4), then, if asked, 512 x 4 bytes of logits, lowest byte first.
//   04 status       payload 16: flags (bit0 SDRAM ready, bit1 story running, bit2 step running), position (2), new tokens (2),
//                   last token (2), last stop reason (1), clocks since the start of the story at the last token (4),
//                   clocks the story waited for the UART (4)
//   05 write block  4 args: word address (3 bytes), count - 1 (1 byte, up to 64 words), then 4 x count data bytes, lowest byte first
//   06 read block   4 args: word address (3 bytes), count - 1; payload 4 x count bytes
//   07 abort        no args. The story stops after the token step that runs now (at most about 13 ms); the last token carries
//                   reason 4. Nothing else is touched, the next command works at once.
//   08 crc          6 args: first word (3 bytes), number of words (3 bytes). Payload: CRC-32 (zlib) of the bytes of these words, high byte first
//   Event frames (board to host, sent on their own):
//     82 token: payload token (2), position (2), clocks of this token (4), clocks since the start of the story (4), reason (1)
//     83 end without token (abort during the prompt): same payload, token 0
//     reason 0 more tokens follow, 1 end token, 2 maximum length, 3 position 511 reached, 4 aborted
// While a story or step runs only ping, status and abort are answered, everything else gets status 04.
// A frame that stops for more than 10 ms is dropped without a reply. Bytes before the A5 are ignored.
module story_sys #(
    parameter int CLK_HZ    = 54_000_000,
    parameter int CL        = 2,
    parameter int CAP_LATE  = 0,
    parameter int R2W_EXTRA = 0,
    parameter int RD_EXTRA  = 0,
    parameter int INIT_US   = 200,
    parameter int BAUD      = 115200
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        rxd,
    output logic        txd,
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
  localparam int CPB     = (CLK_HZ + BAUD / 2) / BAUD;
  localparam int TIMEOUT = CLK_HZ / 100;

  // ---------------- UART ----------------
  logic       rx_valid, tx_start, tx_busy;
  logic [7:0] rx_data, tx_data;
  uart_rx #(.CPB(CPB)) u_rx (.clk(clk), .rst(rst), .rxd(rxd), .valid(rx_valid), .data(rx_data));
  uart_tx #(.CPB(CPB)) u_tx (.clk(clk), .rst(rst), .start(tx_start), .data(tx_data), .busy(tx_busy), .txd(txd));

  // ---------------- controller ----------------
  logic        c_req_valid, c_req_ready, c_req_write, c_wvalid, c_wready, c_rvalid, c_rready, c_init, c_idle;
  logic [20:0] c_req_addr;
  logic [7:0]  c_req_len;
  logic [31:0] c_wdata, c_rdata;
  logic [3:0]  c_wmask;
  sdram_ctrl #(.CLK_HZ(CLK_HZ), .CL(CL), .CAP_LATE(CAP_LATE), .R2W_EXTRA(R2W_EXTRA), .RD_EXTRA(RD_EXTRA), .INIT_US(INIT_US)) u_ctrl (
      .clk(clk), .rst(rst),
      .req_valid(c_req_valid), .req_ready(c_req_ready), .req_addr(c_req_addr), .req_write(c_req_write), .req_len_m1(c_req_len),
      .wdata_valid(c_wvalid), .wdata_ready(c_wready), .wdata(c_wdata), .wmask(c_wmask),
      .rdata_valid(c_rvalid), .rdata_ready(c_rready), .rdata(c_rdata),
      .init_done(c_init), .idle(c_idle),
      .sd_cke(sd_cke), .sd_cs_n(sd_cs_n), .sd_ras_n(sd_ras_n), .sd_cas_n(sd_cas_n), .sd_we_n(sd_we_n), .sd_dqm(sd_dqm),
      .sd_addr(sd_addr), .sd_ba(sd_ba), .dq_out(dq_out), .dq_oe(dq_oe), .dq_in(dq_in)
  );

  // ---------------- story engine ----------------
  logic        cmd_story, cmd_step, cmd_abort, pw_we, e_running, ev_valid, ev_done, st_is_step, stop_end;
  logic [8:0]  n_prompt, max_new, step_tok, step_pos, pw_addr, pw_data, st_pos, st_gen, ev_tok, ev_pos, lg_raddr;
  logic [1:0]  ev_kind;
  logic [2:0]  ev_reason;
  logic [31:0] ev_clk, ev_tot, lg_rdata, st_stall;
  logic        e_req_valid, e_req_write, e_wvalid, e_rready;
  logic [20:0] e_req_addr;
  logic [7:0]  e_req_len;
  logic [31:0] e_wdata;
  logic [3:0]  e_wmask;
  logic        own_host;
  story_engine u_eng (
      .clk(clk), .rst(rst), .cmd_story(cmd_story), .n_prompt(n_prompt), .max_new(max_new), .stop_end(stop_end),
      .cmd_step(cmd_step), .step_tok(step_tok), .step_pos(step_pos), .cmd_abort(cmd_abort),
      .pw_we(pw_we), .pw_addr(pw_addr), .pw_data(pw_data), .running(e_running),
      .ev_valid(ev_valid), .ev_done(ev_done), .ev_kind(ev_kind), .ev_tok(ev_tok), .ev_pos(ev_pos), .ev_clk(ev_clk), .ev_tot(ev_tot),
      .ev_reason(ev_reason), .st_pos(st_pos), .st_gen(st_gen), .st_is_step(st_is_step), .st_stall(st_stall), .lg_raddr(lg_raddr), .lg_rdata(lg_rdata),
      .req_valid(e_req_valid), .req_ready(c_req_ready & ~own_host), .req_addr(e_req_addr), .req_write(e_req_write), .req_len_m1(e_req_len),
      .wdata_valid(e_wvalid), .wdata_ready(c_wready & ~own_host), .wdata(e_wdata), .wmask(e_wmask),
      .rdata_valid(c_rvalid & ~own_host), .rdata_ready(e_rready), .rdata(c_rdata));

  // host side of the memory
  logic        h_req_valid, h_req_write, h_wvalid, h_rready;
  logic [20:0] h_req_addr;
  logic [7:0]  h_req_len;
  logic [31:0] buf_mem [64];
  logic [5:0]  bidx;
  logic [31:0] bword;
  assign bword = buf_mem[bidx];
  assign c_req_valid = own_host ? h_req_valid : e_req_valid;
  assign c_req_addr  = own_host ? h_req_addr  : e_req_addr;
  assign c_req_write = own_host ? h_req_write : e_req_write;
  assign c_req_len   = own_host ? h_req_len   : e_req_len;
  assign c_wvalid    = own_host ? h_wvalid    : e_wvalid;
  assign c_wdata     = own_host ? bword       : e_wdata;
  assign c_wmask     = own_host ? 4'hF        : e_wmask;
  assign c_rready    = own_host ? h_rready    : e_rready;

  // ---------------- CRC ----------------
  logic [31:0] crc, crc_nx;
  crc32_word u_crc (.crc_i(crc), .word(c_rdata), .crc_o(crc_nx));

  // ---------------- command handler ----------------
  typedef enum logic [3:0] {S_IDLE, S_CMD, S_BODY, S_CS, S_WRQ, S_WRD, S_WRW, S_RRQ, S_RRD, S_CRQ, S_CRD, S_WREP} st_t;
  st_t         st;
  logic [7:0]  cmd, sum, status;
  logic [7:0]  arg [8];
  logic [10:0] bi, nbody;
  logic [31:8] wsh;
  logic        bad_arg;
  logic [20:0] gap;
  logic [7:0]  pl [24];
  logic [6:0]  bcnt;
  logic [21:0] crc_rem;
  logic [20:0] crc_addr;
  logic [8:0]  crc_cnt;
  logic        step_lg;
  logic [7:0]  thi;
  logic        rep_req, rep_done;
  logic [11:0] rep_last;
  logic [8:0]  last_tok;
  logic [2:0]  last_reason;
  logic [31:0] last_tot;

  logic [20:0] blk_addr;
  assign blk_addr = {arg[0][4:0], arg[1], arg[2]};
  assign own_host = (st == S_WRQ) || (st == S_WRD) || (st == S_WRW) || (st == S_RRQ) || (st == S_RRD) || (st == S_CRQ) || (st == S_CRD);

  logic [10:0] nb_w;
  always_comb begin
    nb_w = nbody;
    if (cmd == 8'h05 && bi == 11'd3) nb_w = (rx_data > 8'd63) ? 11'd4 : 11'd8 + 11'({rx_data[5:0], 2'b00});
    if (cmd == 8'h02 && bi == 11'd1) nb_w = ({arg[0], rx_data} == 16'd0 || {arg[0], rx_data} > 16'd512) ? 11'd5 : 11'd5 + 11'({arg[0][0], rx_data, 1'b0});
  end

  logic [5:0] bidx_cmd;
  logic [5:0] bidx_send;
  logic [11:0] rbi;
  logic        src_ev;
  assign bidx_send = 6'((rbi - 12'd3) >> 2);
  assign bidx = (st == S_RRD || st == S_WRD) ? bidx_cmd : bidx_send;

  always_ff @(posedge clk) begin
    if (st == S_BODY && rx_valid && cmd == 8'h05 && bi >= 11'd4 && bi[1:0] == 2'd3 && !bad_arg)
      buf_mem[6'((bi - 11'd4) >> 2)] <= {rx_data, wsh[31:8]};
    if (st == S_RRD && c_rvalid && h_rready) buf_mem[bidx_cmd] <= c_rdata;
  end

  // ---------------- sender (replies and events share one UART) ----------------
  typedef enum logic [1:0] {T_IDLE, T_B, T_C} tst_t;
  tst_t        tst;
  logic [7:0]  rep_sum, txb;
  logic [11:0] ev_last;
  assign ev_last = (ev_kind == 2'd3) ? (step_lg ? 12'd2059 : 12'd11) : 12'd16;
  logic [11:0] last_i;
  logic        frame_end;
  assign frame_end = (tst == T_C) && tx_busy && (rbi == last_i);
  assign ev_done   = frame_end && src_ev;
  assign rep_done  = frame_end && !src_ev;
  assign lg_raddr  = 9'((rbi - 12'd11) >> 2);

  logic [11:0] p12;
  logic [7:0]  evb;
  assign p12 = rbi - 12'd3;
  always_comb begin
    evb = 8'h00;
    if (ev_kind == 2'd3) begin
      case (p12)
        12'd0: evb = {7'd0, ev_tok[8]};
        12'd1: evb = ev_tok[7:0];
        12'd2: evb = {7'd0, ev_pos[8]};
        12'd3: evb = ev_pos[7:0];
        12'd4: evb = ev_clk[31:24];
        12'd5: evb = ev_clk[23:16];
        12'd6: evb = ev_clk[15:8];
        12'd7: evb = ev_clk[7:0];
        default: begin
          case (p12[1:0])                 // logit byte p - 8: lane = (p - 8) mod 4 = p mod 4
            2'd0: evb = lg_rdata[7:0];
            2'd1: evb = lg_rdata[15:8];
            2'd2: evb = lg_rdata[23:16];
            default: evb = lg_rdata[31:24];
          endcase
        end
      endcase
    end else begin
      case (p12[3:0])
        4'd0: evb = {7'd0, ev_tok[8]};
        4'd1: evb = ev_tok[7:0];
        4'd2: evb = {7'd0, ev_pos[8]};
        4'd3: evb = ev_pos[7:0];
        4'd4: evb = ev_clk[31:24];
        4'd5: evb = ev_clk[23:16];
        4'd6: evb = ev_clk[15:8];
        4'd7: evb = ev_clk[7:0];
        4'd8: evb = ev_tot[31:24];
        4'd9: evb = ev_tot[23:16];
        4'd10: evb = ev_tot[15:8];
        4'd11: evb = ev_tot[7:0];
        default: evb = {5'd0, ev_reason};
      endcase
    end
  end
  always_comb begin
    txb = 8'h00;
    if (rbi == 12'd0) txb = 8'h5A;
    else if (rbi == 12'd1) txb = src_ev ? 8'h00 : status;
    else if (rbi == 12'd2) txb = src_ev ? ((ev_kind == 2'd3) ? 8'h03 : ((ev_kind == 2'd1) ? 8'h82 : 8'h83)) : cmd;
    else if (rbi == last_i) txb = rep_sum;
    else if (src_ev) txb = evb;
    else if (cmd == 8'h01) begin
      case (rbi[2:0]) 3'd3: txb = 8'h53; 3'd4: txb = 8'h54; 3'd5: txb = 8'h52; default: txb = 8'h01; endcase
    end else if (cmd == 8'h06) begin
      case (rbi[1:0] - 2'd3)
        2'd0: txb = bword[7:0];
        2'd1: txb = bword[15:8];
        2'd2: txb = bword[23:16];
        default: txb = bword[31:24];
      endcase
    end else txb = pl[5'(rbi - 12'd3)];
  end
  assign tx_data = txb;

  always_ff @(posedge clk) begin
    tx_start <= 1'b0;
    if (rst) begin
      tst <= T_IDLE; rbi <= '0; src_ev <= 1'b0; last_i <= '0; rep_sum <= '0;
    end else begin
      case (tst)
        T_IDLE: begin
          rbi <= '0; rep_sum <= '0;
          if (ev_valid) begin src_ev <= 1'b1; last_i <= ev_last; tst <= T_B; end
          else if (rep_req) begin src_ev <= 1'b0; last_i <= rep_last; tst <= T_B; end
        end
        T_B: if (!tx_busy) begin tx_start <= 1'b1; tst <= T_C; end
        T_C: if (tx_busy) begin
          if (rbi != 12'd0 && rbi != last_i) rep_sum <= rep_sum + txb;
          if (rbi == last_i) tst <= T_IDLE; else begin rbi <= rbi + 12'd1; tst <= T_B; end
        end
        default: tst <= T_IDLE;
      endcase
    end
  end

  // last result, for the status command
  always_ff @(posedge clk) begin
    if (ev_done) begin last_tok <= ev_tok; last_reason <= ev_reason; last_tot <= ev_tot; end
  end

  // ---------------- receiver and command execution ----------------
  logic [8:0] crq_len;
  assign crq_len = (crc_rem > 22'd256) ? 9'd256 : crc_rem[8:0];
  logic [8:0] a_n, a_max, a_tok, a_pos;
  assign a_n   = {arg[0][0], arg[1]};
  assign a_max = {arg[2][0], arg[3]};
  assign a_tok = {arg[0][0], arg[1]};
  assign a_pos = {arg[2][0], arg[3]};

  always_ff @(posedge clk) begin
    cmd_story <= 1'b0; cmd_step <= 1'b0; cmd_abort <= 1'b0; pw_we <= 1'b0;
    if (rst) begin
      st <= S_IDLE; gap <= '0; h_req_valid <= 1'b0; h_wvalid <= 1'b0; h_rready <= 1'b0; bidx_cmd <= '0; rep_req <= 1'b0;
      h_req_write <= 1'b0; h_req_addr <= '0; h_req_len <= '0; bad_arg <= 1'b0; step_lg <= 1'b0; stop_end <= 1'b0;
    end else begin
      if (rep_done) rep_req <= 1'b0;
      if (rx_valid || st == S_IDLE) gap <= '0; else if (gap != 21'h1FFFFF) gap <= gap + 21'd1;
      if ((st == S_CMD || st == S_BODY || st == S_CS) && gap >= 21'(TIMEOUT)) st <= S_IDLE;
      case (st)
        S_IDLE: if (rx_valid && rx_data == 8'hA5) st <= S_CMD;
        S_CMD: if (rx_valid) begin
          cmd <= rx_data; sum <= rx_data; bi <= '0; bad_arg <= 1'b0;
          case (rx_data)
            8'h01, 8'h04, 8'h07: begin nbody <= 11'd0; st <= S_CS; end
            8'h02, 8'h03: begin nbody <= 11'd5; st <= S_BODY; end
            8'h05, 8'h06: begin nbody <= 11'd4; st <= S_BODY; end
            8'h08: begin nbody <= 11'd6; st <= S_BODY; end
            default: begin status <= 8'h02; rep_last <= 12'd3; rep_req <= 1'b1; st <= S_WREP; end
          endcase
        end
        S_BODY: if (rx_valid) begin
          sum <= sum + rx_data;
          if (cmd == 8'h05 && bi >= 11'd4) wsh <= {rx_data, wsh[31:16]};
          else if (cmd == 8'h02 && bi >= 11'd5) begin
            if (bi[0]) thi <= rx_data;
            else begin
              if (thi > 8'd1) bad_arg <= 1'b1;
              else if (!e_running && !bad_arg) begin pw_we <= 1'b1; pw_addr <= 9'((bi - 11'd6) >> 1); pw_data <= {thi[0], rx_data}; end
            end
          end else if (bi < 11'd8) arg[bi[2:0]] <= rx_data;
          if ((cmd == 8'h05 || cmd == 8'h06) && bi == 11'd3 && rx_data > 8'd63) bad_arg <= 1'b1;
          if (cmd == 8'h02 && bi == 11'd1 && ({arg[0], rx_data} == 16'd0 || {arg[0], rx_data} > 16'd511)) bad_arg <= 1'b1;
          nbody <= nb_w;
          bi <= bi + 11'd1;
          if (bi == nb_w - 11'd1) st <= S_CS;
        end
        S_CS: if (rx_valid) begin
          rep_last <= 12'd3; status <= 8'h00; rep_req <= 1'b1; st <= S_WREP;
          if (rx_data != sum) status <= 8'h01;
          else begin
            case (cmd)
              8'h01: rep_last <= 12'd7;
              8'h02: begin
                if (bad_arg || a_max == 9'd0 || arg[2][7:1] != 7'd0 || arg[4] > 8'd1 || arg[0][7:1] != 7'd0) status <= 8'h03;
                else if (e_running) status <= 8'h04;
                else if (!c_init) status <= 8'h05;
                else begin n_prompt <= a_n; max_new <= a_max; stop_end <= arg[4][0]; cmd_story <= 1'b1; end
              end
              8'h03: begin
                if (arg[0][7:1] != 7'd0 || arg[2][7:1] != 7'd0 || arg[4] > 8'd1) status <= 8'h03;
                else if (e_running) status <= 8'h04;
                else if (!c_init) status <= 8'h05;
                else begin step_tok <= a_tok; step_pos <= a_pos; step_lg <= arg[4][0]; cmd_step <= 1'b1; rep_req <= 1'b0; st <= S_IDLE; end
              end
              8'h04: begin
                rep_last <= 12'd19;
                pl[0] <= {5'd0, e_running && st_is_step, e_running && !st_is_step, c_init};
                pl[1] <= {7'd0, st_pos[8]}; pl[2] <= st_pos[7:0]; pl[3] <= {7'd0, st_gen[8]}; pl[4] <= st_gen[7:0];
                pl[5] <= {7'd0, last_tok[8]}; pl[6] <= last_tok[7:0]; pl[7] <= {5'd0, last_reason};
                pl[8] <= last_tot[31:24]; pl[9] <= last_tot[23:16]; pl[10] <= last_tot[15:8]; pl[11] <= last_tot[7:0];
                pl[12] <= st_stall[31:24]; pl[13] <= st_stall[23:16]; pl[14] <= st_stall[15:8]; pl[15] <= st_stall[7:0];
              end
              8'h05, 8'h06: begin
                if (bad_arg || arg[0][7:5] != 3'd0 || ({1'b0, blk_addr} + {14'd0, arg[3]} + 22'd1) > 22'h200000) status <= 8'h03;
                else if (e_running) status <= 8'h04;
                else if (!c_init) status <= 8'h05;
                else begin
                  h_req_addr <= blk_addr; h_req_len <= arg[3]; h_req_write <= (cmd == 8'h05); h_req_valid <= 1'b1;
                  bcnt <= {1'b0, arg[3][5:0]} + 7'd1; bidx_cmd <= '0; rep_req <= 1'b0;
                  st <= (cmd == 8'h05) ? S_WRQ : S_RRQ;
                  if (cmd == 8'h06) rep_last <= 12'd3 + {4'd0, arg[3][5:0], 2'b00} + 12'd4;
                end
              end
              8'h07: cmd_abort <= 1'b1;
              8'h08: begin
                if ({arg[3], arg[4], arg[5]} == 24'd0 || {1'b0, arg[0], arg[1], arg[2]} + {1'b0, arg[3], arg[4], arg[5]} > 25'h200000 || arg[0][7:5] != 3'd0)
                  status <= 8'h03;
                else if (e_running) status <= 8'h04;
                else if (!c_init) status <= 8'h05;
                else begin
                  crc <= 32'hFFFF_FFFF; crc_addr <= {arg[0][4:0], arg[1], arg[2]}; crc_rem <= 22'({arg[3], arg[4], arg[5]});
                  rep_req <= 1'b0; st <= S_CRQ;
                end
              end
              default: ;
            endcase
          end
        end
        S_WREP: if (!rep_req) st <= S_IDLE;
        // ----- write block: request, then data from the buffer -----
        S_WRQ: begin
          h_wvalid <= 1'b1;
          if (h_req_valid && c_req_ready) begin h_req_valid <= 1'b0; st <= S_WRD; end
        end
        S_WRD: begin
          if (c_wready) begin
            if (bcnt == 7'd1) begin h_wvalid <= 1'b0; st <= S_WRW; end
            bcnt <= bcnt - 7'd1; bidx_cmd <= bidx_cmd + 6'd1;
          end
        end
        S_WRW: if (c_idle) begin rep_req <= 1'b1; st <= S_WREP; end
        // ----- read block -----
        S_RRQ: begin
          h_rready <= 1'b1;
          if (h_req_valid && c_req_ready) begin h_req_valid <= 1'b0; st <= S_RRD; end
        end
        S_RRD: if (c_rvalid) begin
          bidx_cmd <= bidx_cmd + 6'd1; bcnt <= bcnt - 7'd1;
          if (bcnt == 7'd1) begin h_rready <= 1'b0; rep_req <= 1'b1; st <= S_WREP; end
        end
        // ----- CRC over a range of words: bursts of up to 256 words -----
        S_CRQ: begin
          h_req_write <= 1'b0;
          if (!h_req_valid) begin
            h_req_valid <= 1'b1; h_req_addr <= crc_addr; h_req_len <= 8'(crq_len - 9'd1); crc_cnt <= crq_len;
          end else if (c_req_ready) begin
            h_req_valid <= 1'b0; h_rready <= 1'b1; crc_addr <= crc_addr + 21'(crc_cnt); crc_rem <= crc_rem - 22'(crc_cnt); st <= S_CRD;
          end
        end
        S_CRD: if (c_rvalid) begin
          crc <= crc_nx; crc_cnt <= crc_cnt - 9'd1;
          if (crc_cnt == 9'd1) begin
            h_rready <= 1'b0;
            if (crc_rem == 22'd0) begin
              pl[0] <= ~crc_nx[31:24]; pl[1] <= ~crc_nx[23:16]; pl[2] <= ~crc_nx[15:8]; pl[3] <= ~crc_nx[7:0];
              rep_last <= 12'd7; status <= 8'h00; rep_req <= 1'b1; st <= S_WREP;
            end else st <= S_CRQ;
          end
        end
        default: st <= S_IDLE;
      endcase
    end
  end
endmodule
