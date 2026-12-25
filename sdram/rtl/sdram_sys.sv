// Everything of the board except the PLL, the reset stretch and the tri-state pad: UART command handler, memory test, host block
// access and the SDRAM controller. One clock domain. Pins of the SDRAM are returned as separate in / out / enable signals.
//
// Frame (host to board):  A5 | cmd | args | checksum            checksum = (cmd + all args) mod 256
// Reply (board to host):  5A | status | cmd | payload | checksum  checksum = sum of all bytes after the 5A, mod 256
//   status 00 ok, 01 bad checksum, 02 unknown command, 03 bad argument, 04 busy (test running), 05 SDRAM not ready
//   01 ping        no args.      payload 53 44 52 01
//   02 start test  7 args: nblk (2 bytes, 256-word blocks, 1..8192), pattern mask (bit 0..4), flags (bit 0 endless), wait (3 bytes,
//                  units of 1024 clocks between the write and the read pass).  No payload; the test runs on its own.
//   03 status      payload 12: flags (bit0 SDRAM ready, bit1 test running, bit2 test done), pass count (4), pattern index, phase, errors (4)
//   04 result      payload 24: errors, first failing word address, expected, read, write clocks, read clocks (4 bytes each, high first)
//   05 write block 4 args: word address (3 bytes), count - 1 (1 byte, up to 64 words), then 4 x count data bytes, lowest byte first
//   06 read block  4 args: word address (3 bytes), count - 1; payload 4 x count bytes
//   07 set phase   1 arg 0..15 (SDRAM clock phase in 22.5 degree steps), only when DYN_PHASE = 1; restarts the controller
// A frame that stops for more than 10 ms is dropped without a reply. Bytes before the A5 are ignored.
module sdram_sys #(
    parameter int CLK_HZ    = 54_000_000,
    parameter int CL        = 2,
    parameter int CAP_LATE  = 0,
    parameter int R2W_EXTRA = 0,
    parameter int RD_EXTRA  = 0,
    parameter int INIT_US   = 200,
    parameter int BAUD      = 115200,
    parameter bit DYN_PHASE = 1'b0,
    parameter logic [3:0] PHASE_DEF = 4'd4
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        rxd,
    output logic        txd,
    output logic [3:0]  phase,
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

  // ---------------- controller and memory test ----------------
  logic        c_rst, phase_rst;
  assign c_rst = rst | phase_rst;
  logic        c_req_valid, c_req_ready, c_req_write, c_wvalid, c_wready, c_rvalid, c_rready, c_init, c_idle;
  logic [20:0] c_req_addr;
  logic [7:0]  c_req_len;
  logic [31:0] c_wdata, c_rdata;
  logic [3:0]  c_wmask;
  sdram_ctrl #(.CLK_HZ(CLK_HZ), .CL(CL), .CAP_LATE(CAP_LATE), .R2W_EXTRA(R2W_EXTRA), .RD_EXTRA(RD_EXTRA), .INIT_US(INIT_US)) u_ctrl (
      .clk(clk), .rst(c_rst),
      .req_valid(c_req_valid), .req_ready(c_req_ready), .req_addr(c_req_addr), .req_write(c_req_write), .req_len_m1(c_req_len),
      .wdata_valid(c_wvalid), .wdata_ready(c_wready), .wdata(c_wdata), .wmask(c_wmask),
      .rdata_valid(c_rvalid), .rdata_ready(c_rready), .rdata(c_rdata),
      .init_done(c_init), .idle(c_idle),
      .sd_cke(sd_cke), .sd_cs_n(sd_cs_n), .sd_ras_n(sd_ras_n), .sd_cas_n(sd_cas_n), .sd_we_n(sd_we_n), .sd_dqm(sd_dqm),
      .sd_addr(sd_addr), .sd_ba(sd_ba), .dq_out(dq_out), .dq_oe(dq_oe), .dq_in(dq_in)
  );

  logic        mt_start, mt_running, mt_done;
  logic [31:0] mt_pass, mt_err, mt_first_exp, mt_first_got, mt_cyc_w, mt_cyc_r;
  logic [2:0]  mt_pat;
  logic [20:0] mt_first_addr;
  logic        m_req_valid, m_req_write, m_wvalid, m_rready;
  logic [20:0] m_req_addr;
  logic [7:0]  m_req_len;
  logic [31:0] m_wdata;
  logic [3:0]  m_wmask;
  logic [15:0] cfg_nblk;
  logic [4:0]  cfg_pat;
  logic        cfg_endless;
  logic [23:0] cfg_wait;
  mem_test u_mt (
      .clk(clk), .rst(c_rst), .start(mt_start), .cfg_nblk(cfg_nblk), .cfg_pat(cfg_pat), .cfg_endless(cfg_endless), .cfg_wait(cfg_wait),
      .running(mt_running), .done(mt_done), .pass_cnt(mt_pass), .pat_idx(mt_pat), .err_cnt(mt_err), .first_addr(mt_first_addr),
      .first_exp(mt_first_exp), .first_got(mt_first_got), .cyc_w(mt_cyc_w), .cyc_r(mt_cyc_r),
      .init_done(c_init), .c_idle(c_idle),
      .req_valid(m_req_valid), .req_ready(c_req_ready), .req_addr(m_req_addr), .req_write(m_req_write), .req_len_m1(m_req_len),
      .wdata_valid(m_wvalid), .wdata_ready(c_wready), .wdata(m_wdata), .wmask(m_wmask),
      .rdata_valid(c_rvalid), .rdata_ready(m_rready), .rdata(c_rdata)
  );

  // host block access
  logic        h_req_valid, h_req_write, h_wvalid, h_rready;
  logic [20:0] h_req_addr;
  logic [7:0]  h_req_len;
  logic [31:0] buf_mem [64];
  logic [5:0]  bidx;
  logic [31:0] bword;
  assign bword = buf_mem[bidx];

  assign c_req_valid = mt_running ? m_req_valid : h_req_valid;
  assign c_req_addr  = mt_running ? m_req_addr  : h_req_addr;
  assign c_req_write = mt_running ? m_req_write : h_req_write;
  assign c_req_len   = mt_running ? m_req_len   : h_req_len;
  assign c_wvalid    = mt_running ? m_wvalid    : h_wvalid;
  assign c_wdata     = mt_running ? m_wdata     : bword;
  assign c_wmask     = mt_running ? m_wmask     : 4'hF;
  assign c_rready    = mt_running ? m_rready    : h_rready;

  // ---------------- command handler ----------------
  typedef enum logic [3:0] {S_IDLE, S_CMD, S_BODY, S_CS, S_WRQ, S_WRD, S_WRW, S_RRQ, S_RRD, S_SEND_B, S_SEND_C} st_t;
  st_t         st;
  logic [7:0]  cmd, sum, status, rep_sum;
  logic [7:0]  arg [8];
  logic [8:0]  bi, nbody;
  logic [8:0]  rbi, last_i;                 // reply byte index, index of the checksum byte
  logic [31:8] wsh;
  logic        bad_arg;
  logic [20:0] gap;
  logic [7:0]  pl [24];
  logic [6:0]  bcnt;                        // words of the block

  logic [20:0] blk_addr;
  assign blk_addr = {arg[0][4:0], arg[1], arg[2]};

  logic [7:0] txb;
  always_comb begin
    txb = 8'h00;
    if (rbi == 9'd0) txb = 8'h5A;
    else if (rbi == 9'd1) txb = status;
    else if (rbi == 9'd2) txb = cmd;
    else if (rbi == last_i) txb = rep_sum;
    else if (cmd == 8'h01) begin
      case (rbi[2:0]) 3'd3: txb = 8'h53; 3'd4: txb = 8'h44; 3'd5: txb = 8'h52; default: txb = 8'h01; endcase
    end else if (cmd == 8'h06) begin
      case (rbi[1:0] - 2'd3)                // payload byte p = rbi - 3, lane = p mod 4
        2'd0: txb = bword[7:0];
        2'd1: txb = bword[15:8];
        2'd2: txb = bword[23:16];
        default: txb = bword[31:24];
      endcase
    end else txb = pl[5'(rbi - 9'd3)];
  end
  assign tx_data = txb;

  logic [8:0]  nb_w;                        // body length including the data bytes of a block write
  assign nb_w = (cmd == 8'h05 && bi == 9'd3) ? ((rx_data > 8'd63) ? 9'd4 : 9'd8 + 9'({rx_data[5:0], 2'b00})) : nbody;

  // the buffer index for the reply follows the payload byte
  logic [5:0] bidx_send;
  assign bidx_send = 6'((rbi - 9'd3) >> 2);

  logic [5:0] bidx_cmd;                     // index driven by the command states
  assign bidx = (st == S_SEND_B || st == S_SEND_C) ? bidx_send : bidx_cmd;

  always_ff @(posedge clk) begin
    if (st == S_BODY && rx_valid && cmd == 8'h05 && bi >= 9'd4 && bi[1:0] == 2'd3 && !bad_arg)
      buf_mem[6'((bi - 9'd4) >> 2)] <= {rx_data, wsh[31:8]};
    if (st == S_RRD && c_rvalid && h_rready) buf_mem[bidx_cmd] <= c_rdata;
  end

  always_ff @(posedge clk) begin
    tx_start <= 1'b0; mt_start <= 1'b0; phase_rst <= 1'b0;
    if (rst) begin
      st <= S_IDLE; gap <= '0; phase <= PHASE_DEF; h_req_valid <= 1'b0; h_wvalid <= 1'b0; h_rready <= 1'b0; bidx_cmd <= '0;
      cfg_nblk <= 16'd1; cfg_pat <= 5'd1; cfg_endless <= 1'b0; cfg_wait <= '0;
      h_req_write <= 1'b0; h_req_addr <= '0; h_req_len <= '0; bad_arg <= 1'b0;
    end else begin
      if (rx_valid || st == S_IDLE) gap <= '0; else if (gap != 21'h1FFFFF) gap <= gap + 21'd1;
      if ((st == S_CMD || st == S_BODY || st == S_CS) && gap >= 21'(TIMEOUT)) st <= S_IDLE;
      case (st)
        S_IDLE: if (rx_valid && rx_data == 8'hA5) st <= S_CMD;
        S_CMD: if (rx_valid) begin
          cmd <= rx_data; sum <= rx_data; bi <= '0; bad_arg <= 1'b0;
          case (rx_data)
            8'h01, 8'h03, 8'h04: begin nbody <= 9'd0; st <= S_CS; end
            8'h02: begin nbody <= 9'd7; st <= S_BODY; end
            8'h05, 8'h06: begin nbody <= 9'd4; st <= S_BODY; end
            8'h07: begin nbody <= 9'd1; st <= S_BODY; end
            default: begin status <= 8'h02; rbi <= '0; last_i <= 9'd3; rep_sum <= '0; st <= S_SEND_B; end
          endcase
        end
        S_BODY: if (rx_valid) begin
          sum <= sum + rx_data;
          if (cmd == 8'h05 && bi >= 9'd4) wsh <= {rx_data, wsh[31:16]};
          else if (bi < 9'd8) arg[bi[2:0]] <= rx_data;
          if (cmd == 8'h05 && bi == 9'd3 && rx_data > 8'd63) bad_arg <= 1'b1;
          if (cmd == 8'h06 && bi == 9'd3 && rx_data > 8'd63) bad_arg <= 1'b1;
          nbody <= nb_w;
          bi <= bi + 9'd1;
          if (bi == nb_w - 9'd1) st <= S_CS;
        end
        S_CS: if (rx_valid) begin
          rbi <= '0; rep_sum <= '0; last_i <= 9'd3; status <= 8'h00; st <= S_SEND_B;
          if (rx_data != sum) status <= 8'h01;
          else begin
            case (cmd)
              8'h01: last_i <= 9'd7;
              8'h02: begin
                if (mt_running) status <= 8'h04;
                else if (!c_init) status <= 8'h05;
                else if ({arg[0], arg[1]} == 16'd0 || {arg[0], arg[1]} > 16'd8192) status <= 8'h03;
                else begin
                  cfg_nblk <= {arg[0], arg[1]}; cfg_pat <= arg[2][4:0]; cfg_endless <= arg[3][0]; cfg_wait <= {arg[4], arg[5], arg[6]};
                  mt_start <= 1'b1;
                end
              end
              8'h03: begin
                last_i <= 9'd15;
                pl[0] <= {5'd0, mt_done, mt_running, c_init};
                pl[1] <= mt_pass[31:24]; pl[2] <= mt_pass[23:16]; pl[3] <= mt_pass[15:8]; pl[4] <= mt_pass[7:0];
                pl[5] <= {5'd0, mt_pat}; pl[6] <= {4'd0, phase};
                pl[7] <= mt_err[31:24]; pl[8] <= mt_err[23:16]; pl[9] <= mt_err[15:8]; pl[10] <= mt_err[7:0];
                pl[11] <= 8'h00;
              end
              8'h04: begin
                last_i <= 9'd27;
                pl[0] <= mt_err[31:24]; pl[1] <= mt_err[23:16]; pl[2] <= mt_err[15:8]; pl[3] <= mt_err[7:0];
                pl[4] <= 8'h00; pl[5] <= {3'd0, mt_first_addr[20:16]}; pl[6] <= mt_first_addr[15:8]; pl[7] <= mt_first_addr[7:0];
                pl[8] <= mt_first_exp[31:24]; pl[9] <= mt_first_exp[23:16]; pl[10] <= mt_first_exp[15:8]; pl[11] <= mt_first_exp[7:0];
                pl[12] <= mt_first_got[31:24]; pl[13] <= mt_first_got[23:16]; pl[14] <= mt_first_got[15:8]; pl[15] <= mt_first_got[7:0];
                pl[16] <= mt_cyc_w[31:24]; pl[17] <= mt_cyc_w[23:16]; pl[18] <= mt_cyc_w[15:8]; pl[19] <= mt_cyc_w[7:0];
                pl[20] <= mt_cyc_r[31:24]; pl[21] <= mt_cyc_r[23:16]; pl[22] <= mt_cyc_r[15:8]; pl[23] <= mt_cyc_r[7:0];
              end
              8'h05, 8'h06: begin
                if (bad_arg || arg[0][7:5] != 3'd0 || ({1'b0, blk_addr} + {14'd0, arg[3]} + 22'd1) > 22'h200000) status <= 8'h03;
                else if (mt_running) status <= 8'h04;
                else if (!c_init) status <= 8'h05;
                else begin
                  h_req_addr <= blk_addr; h_req_len <= arg[3]; h_req_write <= (cmd == 8'h05); h_req_valid <= 1'b1;
                  bcnt <= {1'b0, arg[3][5:0]} + 7'd1; bidx_cmd <= '0;
                  st <= (cmd == 8'h05) ? S_WRQ : S_RRQ;
                  status <= 8'h00;
                  if (cmd == 8'h06) last_i <= 9'd3 + {arg[3][5:0], 2'b00} + 9'd4;
                end
              end
              8'h07: begin
                if (!DYN_PHASE || arg[0] > 8'd15) status <= 8'h03;
                else begin phase <= arg[0][3:0]; phase_rst <= 1'b1; end
              end
              default: ;
            endcase
          end
        end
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
        S_WRW: if (c_idle) begin rbi <= '0; rep_sum <= '0; last_i <= 9'd3; status <= 8'h00; st <= S_SEND_B; end
        // ----- read block -----
        S_RRQ: begin
          h_rready <= 1'b1;
          if (h_req_valid && c_req_ready) begin h_req_valid <= 1'b0; st <= S_RRD; end
        end
        S_RRD: if (c_rvalid) begin
          bidx_cmd <= bidx_cmd + 6'd1; bcnt <= bcnt - 7'd1;
          if (bcnt == 7'd1) begin h_rready <= 1'b0; rbi <= '0; rep_sum <= '0; st <= S_SEND_B; end
        end
        S_SEND_B: if (!tx_busy) begin
          tx_start <= 1'b1;
          if (rbi != 9'd0 && rbi != last_i) rep_sum <= rep_sum + txb;
          st <= S_SEND_C;
        end
        S_SEND_C: if (tx_busy) begin
          if (rbi == last_i) st <= S_IDLE; else begin rbi <= rbi + 9'd1; st <= S_SEND_B; end
        end
        default: st <= S_IDLE;
      endcase
    end
  end

  logic unused;
  assign unused = &{1'b0, mt_pass[0]};
endmodule
