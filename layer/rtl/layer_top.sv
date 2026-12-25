// Board top for the synthesis and place-and-route runs: the layer, the SDRAM controller and a small self-running harness that keeps
// everything alive with only the pins clk 4, rx 70, tx 69 and the SDRAM ports. The harness loads a pseudo-random x (seeded from rx),
// starts layer 0..4 at successive positions, reads x back and folds it into a hash that is sent out on tx. The weights in the SDRAM
// are whatever the memory holds; this is a resource and timing vehicle, not a functional test.
module layer_top #(
    parameter logic [3:0] PHASE = 4'd6
) (
    input  logic        clk_27,
    input  logic        uart_rx,
    output logic        uart_tx,
    output logic        O_sdram_clk,
    output logic        O_sdram_cke,
    output logic        O_sdram_cs_n,
    output logic        O_sdram_cas_n,
    output logic        O_sdram_ras_n,
    output logic        O_sdram_wen_n,
    output logic [3:0]  O_sdram_dqm,
    output logic [10:0] O_sdram_addr,
    output logic [1:0]  O_sdram_ba,
    inout  wire  [31:0] IO_sdram_dq
);
  logic       clk_sys, clk_sdram, lock;
  sdram_pll #(.DYN(1'b0), .PHASE_STATIC(PHASE)) u_pll (
      .clk_in(clk_27), .psda(4'd0), .clk_sys(clk_sys), .clk_sdram(clk_sdram), .lock(lock));
  assign O_sdram_clk = clk_sdram;

  // the lock signal is watched for 2.4 ms (65536 clocks of 27 MHz) before the logic is released
  logic [16:0] lcnt;
  logic        lock_ok;
  always_ff @(posedge clk_27) begin
    if (!lock) begin lcnt <= '0; lock_ok <= 1'b0; end
    else begin
      if (!lcnt[16]) lcnt <= lcnt + 17'd1;
      lock_ok <= lcnt[16];
    end
  end
  logic [2:0] rs;
  always_ff @(posedge clk_sys or negedge lock_ok) begin
    if (!lock_ok) rs <= 3'b000; else rs <= {rs[1:0], 1'b1};
  end
  logic rst;
  assign rst = !rs[2];

  // ---- controller and layer ----
  logic        req_valid, req_ready, req_write, wv, wr_, rv, rr, init_done, idle_u;
  logic [20:0] req_addr;
  logic [7:0]  len;
  logic [31:0] wd, rd, dq_out, dq_in;
  logic [3:0]  wm;
  logic        dq_oe;
  sdram_ctrl u_ctrl (
      .clk(clk_sys), .rst(rst), .req_valid(req_valid), .req_ready(req_ready), .req_addr(req_addr), .req_write(req_write), .req_len_m1(len),
      .wdata_valid(wv), .wdata_ready(wr_), .wdata(wd), .wmask(wm), .rdata_valid(rv), .rdata_ready(rr), .rdata(rd),
      .init_done(init_done), .idle(idle_u),
      .sd_cke(O_sdram_cke), .sd_cs_n(O_sdram_cs_n), .sd_ras_n(O_sdram_ras_n), .sd_cas_n(O_sdram_cas_n), .sd_we_n(O_sdram_wen_n),
      .sd_dqm(O_sdram_dqm), .sd_addr(O_sdram_addr), .sd_ba(O_sdram_ba), .dq_out(dq_out), .dq_oe(dq_oe), .dq_in(dq_in));
  assign IO_sdram_dq = dq_oe ? dq_out : 32'bz;
  assign dq_in = IO_sdram_dq;

  logic        x_we, start, busy, done;
  logic [5:0]  x_waddr, x_raddr;
  logic [15:0] x_wdata, x_rdata;
  logic [2:0]  layer;
  logic [4:0]  tr_v, st_o;
  logic [57:0] tr_c0, tr_c1, tr_c2, tr_c3, tr_c4;
  logic [1:0]  js_o;
  logic        beat_o, memwait_o;
  logic [8:0]  pos;
  layer_core u_core (
      .clk(clk_sys), .rst(rst), .x_we(x_we), .x_waddr(x_waddr), .x_wdata(x_wdata), .x_raddr(x_raddr), .x_rdata(x_rdata),
      .start(start), .layer(layer), .pos(pos), .busy(busy), .done(done),
      .req_valid(req_valid), .req_ready(req_ready), .req_addr(req_addr), .req_write(req_write), .req_len_m1(len),
      .wdata_valid(wv), .wdata_ready(wr_), .wdata(wd), .wmask(wm), .rdata_valid(rv), .rdata_ready(rr), .rdata(rd),
      .tr_v(tr_v), .tr_c0(tr_c0), .tr_c1(tr_c1), .tr_c2(tr_c2), .tr_c3(tr_c3), .tr_c4(tr_c4), .st_o(st_o), .js_o(js_o), .beat_o(beat_o), .memwait_o(memwait_o));

  // ---- harness ----
  typedef enum logic [2:0] {H_INIT, H_LOAD, H_START, H_WAIT, H_READ, H_NEXT} hst_t;
  hst_t        hst;
  logic [6:0]  hcnt;
  logic [31:0] lfsr, hash;
  logic [1:0]  rxs;
  logic [9:0]  txc;
  logic [31:0] txsr;
  assign x_waddr = hcnt[5:0];
  assign x_wdata = lfsr[15:0];
  assign x_raddr = hcnt[5:0];
  assign x_we    = (hst == H_LOAD);
  assign start   = (hst == H_START);
  always_ff @(posedge clk_sys) begin
    rxs <= {rxs[0], uart_rx};
    if (rst) begin
      hst <= H_INIT; hcnt <= '0; lfsr <= 32'h1234_5678; hash <= '0; layer <= '0; pos <= '0; txc <= '0; txsr <= '0;
    end else begin
      lfsr <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0] ^ rxs[1]};
      txc <= txc + 10'd1;
      if (txc == 10'd0) txsr <= (txsr == 32'd0) ? hash : {1'b0, txsr[31:1]};
      case (hst)
        H_INIT:  if (init_done) begin hst <= H_LOAD; hcnt <= '0; end
        H_LOAD:  begin hcnt <= hcnt + 7'd1; if (hcnt == 7'd63) hst <= H_START; end
        H_START: hst <= H_WAIT;
        H_WAIT:  if (done) begin hst <= H_READ; hcnt <= '0; end
        H_READ:  begin hash <= {hash[30:0], hash[31]} ^ {16'd0, x_rdata}; hcnt <= hcnt + 7'd1; if (hcnt == 7'd65) hst <= H_NEXT; end
        H_NEXT:  begin
          hst <= H_LOAD; hcnt <= '0; pos <= pos + 9'd1;
          if (pos == 9'd511) layer <= (layer == 3'd4) ? 3'd0 : layer + 3'd1;
        end
        default: hst <= H_INIT;
      endcase
    end
  end
  assign uart_tx = txsr[0] ^ busy;
  logic unused;
  assign unused = &{1'b0, idle_u, tr_v, tr_c0, tr_c1, tr_c2, tr_c3, tr_c4, st_o, js_o, beat_o, memwait_o};   // test outputs, not used on the board
endmodule
