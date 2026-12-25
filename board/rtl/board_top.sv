// Digit network on a Tang Nano 20K, framed over the USB UART (115200 8N1, 27 MHz clock).
//
// Host to board:  A5 | cmd | [64 pixel bytes, 0..16, only for cmd 02] | checksum, checksum = sum of cmd and pixels, mod 256.
//   cmd 01 = ping, cmd 02 = run one image.
// Board to host:  5A | status | cmd | payload | checksum, checksum = sum of all bytes after the 5A, mod 256.
//   status 00 ok, 01 bad checksum, 02 unknown command, 03 pixel above 16. Error replies have no payload.
//   ping payload: 4 id bytes 53 44 47 01.
//   run payload: predicted digit (1 byte), cycles (2 bytes), 32 hidden values after ReLU (INT16, 2 bytes each, high first),
//                10 logits (INT16, 2 bytes each). 87 bytes.
// A frame that stops for longer than about 10 ms is dropped without any reply. Bytes before the A5 are ignored.
module board_top #(
    parameter int CPB = 234,
    parameter int TIMEOUT = 270000,        // clocks without a byte inside a frame (10 ms at 27 MHz)
    parameter string WFILE = "digits/weights.mem"
) (
    input  logic clk_27,
    input  logic uart_rx,
    output logic uart_tx
);
  // ---------------- power-on reset ----------------
  // por has no initial value on purpose: FPGA flip-flops start at 0 after configuration, which gives 16 clocks of reset.
  logic [4:0] por;
  logic       rst;
  always_ff @(posedge clk_27) if (!por[4]) por <= por + 5'd1;
  assign rst = !por[4];

  // ---------------- UART ----------------
  logic       rx_valid, tx_start, tx_busy;
  logic [7:0] rx_data, tx_data;
  uart_rx #(.CPB(CPB)) u_rx (.clk(clk_27), .rst(rst), .rxd(uart_rx), .valid(rx_valid), .data(rx_data));
  uart_tx #(.CPB(CPB)) u_tx (.clk(clk_27), .rst(rst), .start(tx_start), .data(tx_data), .busy(tx_busy), .txd(uart_tx));

  // ---------------- digit network ----------------
  logic        img_we, start, busy, done, obs_valid, obs_is_logit;
  logic [5:0]  img_addr;
  logic [15:0] img_data, obs_pre, obs_val;
  logic [3:0]  result;
  logic [4:0]  obs_idx;
  digit_top #(.WFILE(WFILE)) u_net (
      .clk(clk_27), .rst(rst), .img_we(img_we), .img_addr(img_addr), .img_data(img_data), .start(start),
      .busy(busy), .done(done), .result(result), .obs_valid(obs_valid), .obs_is_logit(obs_is_logit),
      .obs_idx(obs_idx), .obs_pre(obs_pre), .obs_val(obs_val)
  );

  // observation RAM: words 0..31 hidden, 32..41 logits
  logic [15:0] mem [0:63];
  logic [5:0]  raddr;
  logic [15:0] rdata;
  always_ff @(posedge clk_27) begin
    if (obs_valid) mem[obs_is_logit ? {2'b10, obs_idx[3:0]} : {1'b0, obs_idx}] <= obs_val;
    rdata <= mem[raddr];
  end

  // ---------------- main state machine ----------------
  typedef enum logic [3:0] {S_IDLE, S_CMD, S_PIX, S_CS, S_RUN, S_DRAIN, S_SEND_A, S_SEND_B, S_SEND_C} st_t;
  st_t         st;
  logic [7:0]  cmd, sum, status, txb;
  logic [5:0]  npix;
  logic        pix_bad;
  logic [18:0] gap;
  logic [15:0] cyc;
  logic [1:0]  drain;
  logic [6:0]  bi;                         // reply byte index
  logic [6:0]  last_i;                     // index of the checksum byte
  logic [7:0]  rep_sum;
  logic [3:0]  pred;

  assign img_we   = (st == S_PIX) && rx_valid;
  assign img_addr = npix;
  assign img_data = {rx_data[5:0], 10'd0}; // pixel << 10 (pixels above 16 are refused, see pix_bad)
  assign start    = (st == S_CS) && rx_valid && (rx_data == sum) && (cmd == 8'h02) && !pix_bad;

  // reply byte index map: 0 sync, 1 status, 2 cmd, then payload; run payload: 3 pred, 4..5 cycles, 6.. words (hi, lo)
  logic [5:0] widx;
  assign widx  = 6'((bi - 7'd6) >> 1);
  assign raddr = widx;

  always_comb begin
    txb = 8'h00;
    if (bi == 7'd0) txb = 8'h5A;
    else if (bi == 7'd1) txb = status;
    else if (bi == 7'd2) txb = cmd;
    else if (bi == last_i) txb = rep_sum;
    else if (cmd == 8'h01) begin
      case (bi)
        7'd3: txb = 8'h53; 7'd4: txb = 8'h44; 7'd5: txb = 8'h47; default: txb = 8'h01;
      endcase
    end else begin
      if (bi == 7'd3) txb = {4'd0, pred};
      else if (bi == 7'd4) txb = cyc[15:8];
      else if (bi == 7'd5) txb = cyc[7:0];
      else txb = bi[0] ? rdata[7:0] : rdata[15:8];
    end
  end

  always_ff @(posedge clk_27) begin
    tx_start <= 1'b0;
    if (rst) begin
      st <= S_IDLE; gap <= '0; tx_start <= 1'b0;
    end else begin
      // frame timeout: no byte for TIMEOUT clocks while a frame is open
      if (rx_valid || st == S_IDLE) gap <= '0; else if (gap != 19'h7FFFF) gap <= gap + 19'd1;
      if ((st == S_CMD || st == S_PIX || st == S_CS) && gap >= 19'(TIMEOUT)) st <= S_IDLE;

      case (st)
        S_IDLE: if (rx_valid && rx_data == 8'hA5) st <= S_CMD;
        S_CMD: if (rx_valid) begin
          cmd <= rx_data; sum <= rx_data; npix <= '0; pix_bad <= 1'b0;
          if (rx_data == 8'h01) st <= S_CS;
          else if (rx_data == 8'h02) st <= S_PIX;
          else begin status <= 8'h02; bi <= '0; last_i <= 7'd3; rep_sum <= '0; st <= S_SEND_A; end
        end
        S_PIX: if (rx_valid) begin
          sum <= sum + rx_data;
          if (rx_data > 8'd16) pix_bad <= 1'b1;
          npix <= npix + 6'd1;
          if (npix == 6'd63) st <= S_CS;
        end
        S_CS: if (rx_valid) begin
          bi <= '0; rep_sum <= '0;
          if (rx_data != sum) begin status <= 8'h01; last_i <= 7'd3; st <= S_SEND_A; end
          else if (pix_bad)   begin status <= 8'h03; last_i <= 7'd3; st <= S_SEND_A; end
          else if (cmd == 8'h01) begin status <= 8'h00; last_i <= 7'd7; st <= S_SEND_A; end
          else begin status <= 8'h00; cyc <= 16'd1; st <= S_RUN; end
        end
        S_RUN: if (!done) cyc <= cyc + 16'd1; else begin st <= S_DRAIN; drain <= 2'd3; end
        S_DRAIN: begin                      // the last logit appears one clock after done; wait, then send
          if (drain == 2'd0) begin pred <= result; last_i <= 7'd90; st <= S_SEND_A; end
          else drain <= drain - 2'd1;
        end
        S_SEND_A: st <= S_SEND_B;           // address is stable, RAM data valid after this clock
        S_SEND_B: if (!tx_busy) begin
          tx_start <= 1'b1;
          if (bi != 7'd0 && bi != last_i) rep_sum <= rep_sum + txb;
          st <= S_SEND_C;
        end
        S_SEND_C: if (tx_busy) begin
          if (bi == last_i) st <= S_IDLE; else begin bi <= bi + 7'd1; st <= S_SEND_A; end
        end
        default: st <= S_IDLE;
      endcase
    end
  end
  assign tx_data = txb;

  logic unused;
  assign unused = &{1'b0, busy, obs_pre};
endmodule
