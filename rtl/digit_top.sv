// Digit network 64-32-10 (ReLU, no biases) on one engine. Weights in a ROM (block RAM), activations in four 16-bit banks.
//
// Use: write the 64 input activations with img_we / img_addr / img_data (INT16 values, pixel << 10), pulse start while idle,
// wait for done = 1, read result (0..9). done stays high until the next start. Ties in the argmax go to the lowest index.
// obs_* shows every hidden value (before and after ReLU) and every logit as it is produced; it is for tests, costs no storage.
//
// Memory layout. Weights: word = 4 INT8 weights (lane 0 in bits 7:0). Layer 1 row r, beat b is word 16*r+b; layer 2 row r,
// beat b is word 512+8*r+b. Activation value i lives in bank i mod 4, address i div 4 (inputs at 0..15, hidden at 16..23).
module digit_top #(
    parameter string WFILE = "digits/weights.mem"
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        img_we,
    input  logic [5:0]  img_addr,
    input  logic [15:0] img_data,
    input  logic        start,
    output logic        busy,
    output logic        done,
    output logic [3:0]  result,
    output logic        obs_valid,
    output logic        obs_is_logit,
    output logic [4:0]  obs_idx,
    output logic [15:0] obs_pre,
    output logic [15:0] obs_val
);
  `include "digit_params.svh"            // DIGIT_S1, DIGIT_S2: rescale shifts of the two layers

  // ---------------- memories ----------------
  logic [31:0] wrom [0:591];
  initial $readmemh(WFILE, wrom);
  logic [9:0]  waddr;
  logic [31:0] wdata;
  always_ff @(posedge clk) wdata <= wrom[waddr];

  logic [15:0] bank0 [0:31], bank1 [0:31], bank2 [0:31], bank3 [0:31];
  logic [4:0]  raddr;
  logic [15:0] r0, r1, r2, r3;
  logic        wr_en;                    // one activation write per clock
  logic [6:0]  wr_idx;                   // {hidden flag, 6-bit index}
  logic [15:0] wr_val;
  logic [4:0]  wr_addr;
  assign wr_addr = wr_idx[6] ? {2'b10, wr_idx[4:2]} : {1'b0, wr_idx[5:2]};   // hidden values go to 16..23
  always_ff @(posedge clk) begin
    if (wr_en && wr_idx[1:0] == 2'd0) bank0[wr_addr] <= wr_val;
    if (wr_en && wr_idx[1:0] == 2'd1) bank1[wr_addr] <= wr_val;
    if (wr_en && wr_idx[1:0] == 2'd2) bank2[wr_addr] <= wr_val;
    if (wr_en && wr_idx[1:0] == 2'd3) bank3[wr_addr] <= wr_val;
    r0 <= bank0[raddr]; r1 <= bank1[raddr]; r2 <= bank2[raddr]; r3 <= bank3[raddr];
  end

  // ---------------- engine ----------------
  logic         e_valid, e_last, e_ready, o_valid;
  logic [67:0]  e_a, e_b;
  logic [6:0]   e_shift;
  logic signed [39:0] o_sum;
  logic signed [16:0] o_res;
  engine u_eng (
      .clk(clk), .rst(rst), .in_valid(e_valid), .in_ready(e_ready),
      .in_a(e_a), .in_b(e_b), .in_en(4'hF), .in_last(e_last),
      .in_shift(e_shift), .in_sel(2'd2),                     // 16-bit saturation for both layers
      .out_valid(o_valid), .out_ready(1'b1), .out_sum(o_sum), .out_res(o_res)
  );
  // Operands: weights are INT8 (sign-extended to 17 bits), activations INT16.
  function automatic logic [16:0] sx8(input logic [7:0] v);  return {{9{v[7]}}, v};  endfunction
  function automatic logic [16:0] sx16(input logic [15:0] v); return {{1{v[15]}}, v}; endfunction
  assign e_a = {sx8(wdata[31:24]), sx8(wdata[23:16]), sx8(wdata[15:8]), sx8(wdata[7:0])};
  assign e_b = {sx16(r3), sx16(r2), sx16(r1), sx16(r0)};

  // ---------------- sequencer ----------------
  typedef enum logic [2:0] {S_IDLE, S_L1, S_W1, S_L2, S_W2, S_DONE} state_t;
  state_t state;
  logic [4:0] row;
  logic [3:0] beat;
  logic       issuing, layer2_d;
  logic [5:0] rcnt;                      // results received in the current layer

  logic       l2;                        // issuing layer 2
  assign l2      = (state == S_L2);
  assign issuing = (state == S_L1) || (state == S_L2);
  assign waddr   = l2 ? 10'd512 + {3'b0, row[3:0], beat[2:0]} : {1'b0, row, beat};
  assign raddr   = l2 ? {2'b10, beat[2:0]} : {1'b0, beat};
  assign busy    = (state != S_IDLE) && (state != S_DONE);

  logic last_beat;                       // last beat of the row being issued
  assign last_beat = l2 ? (beat[2:0] == 3'd7) : (beat == 4'd15);

  // Memory data arrive one clock after the address, so valid / last / layer are delayed by one clock to match.
  always_ff @(posedge clk) begin
    if (rst) e_valid <= 1'b0; else e_valid <= issuing;
    e_last   <= last_beat;
    layer2_d <= l2;
  end
  assign e_shift = layer2_d ? 7'(DIGIT_S2) : 7'(DIGIT_S1);

  // Results: rescaled INT16 values, in row order
  logic signed [15:0] pre, act;
  assign pre = o_res[15:0];              // 16-bit saturation: fits
  assign act = pre[15] ? 16'sd0 : pre;   // ReLU
  logic signed [15:0] best;
  logic [3:0]  arg;
  logic [3:0]  arg_n;
  logic        better;
  assign better = (rcnt == 6'd0) || (pre > best);
  assign arg_n  = better ? rcnt[3:0] : arg;

  always_comb begin
    wr_en = 1'b0; wr_idx = '0; wr_val = '0;
    if (img_we && !busy) begin
      wr_en = 1'b1; wr_idx = {1'b0, img_addr}; wr_val = img_data;
    end else if (o_valid && (state == S_W1 || state == S_L1)) begin
      wr_en = 1'b1; wr_idx = {1'b1, 1'b0, rcnt[4:0]}; wr_val = act;
    end
  end

  always_ff @(posedge clk) begin
    obs_valid <= 1'b0;
    if (rst) begin
      state <= S_IDLE; row <= '0; beat <= '0; rcnt <= '0; done <= 1'b0; result <= '0; best <= '0; arg <= '0;
    end else begin
      case (state)
        S_IDLE, S_DONE: begin
          if (start) begin state <= S_L1; row <= '0; beat <= '0; rcnt <= '0; done <= 1'b0; end
        end
        S_L1, S_L2: begin                  // issue one beat per clock
          if (last_beat) begin
            beat <= '0;
            if (l2 ? (row[3:0] == 4'd9) : (row == 5'd31)) state <= l2 ? S_W2 : S_W1;
            else row <= row + 5'd1;
          end else beat <= beat + 4'd1;
        end
        default: ;
      endcase
      if (o_valid && (state == S_L1 || state == S_W1 || state == S_L2 || state == S_W2)) begin
        obs_valid <= 1'b1; obs_idx <= rcnt[4:0]; obs_pre <= pre;
        if (state == S_L1 || state == S_W1) begin
          obs_is_logit <= 1'b0; obs_val <= act;
          if (rcnt == 6'd31) begin state <= S_L2; row <= '0; beat <= '0; rcnt <= '0; end
          else rcnt <= rcnt + 6'd1;
        end else begin
          obs_is_logit <= 1'b1; obs_val <= pre;
          if (better) best <= pre;
          arg <= arg_n;
          if (rcnt == 6'd9) begin state <= S_DONE; done <= 1'b1; result <= arg_n; rcnt <= '0; end
          else rcnt <= rcnt + 6'd1;
        end
      end
    end
  end

  logic unused;
  assign unused = &{1'b0, e_ready, o_sum, o_res[16]};
endmodule
