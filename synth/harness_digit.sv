// Synthesis harness for digit_top, same idea as harness_engine.sv: inputs from a shift register, outputs captured and shifted out.
module harness_digit (
    input  logic clk,
    input  logic din,
    input  logic sel,
    output logic dout
);
  localparam int WIN = 1 + 1 + 6 + 16 + 1;                   // rst, img_we, img_addr, img_data, start
  localparam int WOUT = 1 + 1 + 4 + 1 + 1 + 5 + 16 + 16;     // busy, done, result, obs_valid, obs_is_logit, obs_idx, obs_pre, obs_val
  logic [WIN-1:0]  sin;
  logic [WOUT-1:0] cap;
  logic busy, done, ov, ol;
  logic [3:0] res;
  logic [4:0] oi;
  logic [15:0] op, ovl;
  always_ff @(posedge clk) begin
    sin <= {sin[WIN-2:0], din};
    if (sel) cap <= {busy, done, res, ov, ol, oi, op, ovl};
    else     cap <= {1'b0, cap[WOUT-1:1]};
  end
  assign dout = cap[0];
  digit_top u (
      .clk(clk), .rst(sin[0]), .img_we(sin[1]), .img_addr(sin[7:2]), .img_data(sin[23:8]), .start(sin[24]),
      .busy(busy), .done(done), .result(res), .obs_valid(ov), .obs_is_logit(ol), .obs_idx(oi), .obs_pre(op), .obs_val(ovl)
  );
endmodule
