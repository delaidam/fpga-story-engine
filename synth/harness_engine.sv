// Synthesis harness: the engine has about 230 I/O bits, the package has far fewer pins. All engine inputs come from one shift
// register loaded from a single pin; all outputs are captured in a register that is shifted out on a single pin. This keeps every
// engine input and output alive, so nothing can be optimised away. The harness adds about 210 flip-flops (see docs/engine.md).
module harness_engine (
    input  logic clk,
    input  logic din,
    input  logic sel,      // 1 = capture outputs, 0 = shift the capture register
    output logic dout
);
  localparam int WIN = 1 + 68 + 68 + 4 + 1 + 7 + 2 + 1;     // in_valid, a, b, en, last, shift, sel, out_ready
  localparam int WOUT = 1 + 1 + 40 + 17;                     // in_ready, out_valid, sum, res
  logic [WIN-1:0]  sin;
  logic [WOUT-1:0] cap;
  logic            rst_q;
  logic            in_ready, out_valid;
  logic [39:0]     osum;
  logic [16:0]     ores;
  always_ff @(posedge clk) begin
    sin   <= {sin[WIN-2:0], din};
    rst_q <= sin[WIN-1] & sin[WIN-2];                         // reset comes from the same stream (rarely high)
    if (sel) cap <= {in_ready, out_valid, osum, ores};
    else     cap <= {1'b0, cap[WOUT-1:1]};
  end
  assign dout = cap[0];
  engine u (
      .clk(clk), .rst(rst_q),
      .in_valid(sin[0]), .in_ready(in_ready), .in_a(sin[68:1]), .in_b(sin[136:69]), .in_en(sin[140:137]), .in_last(sin[141]),
      .in_shift(sin[148:142]), .in_sel(sin[150:149]), .out_valid(out_valid), .out_ready(sin[151]), .out_sum(osum), .out_res(ores)
  );
endmodule
