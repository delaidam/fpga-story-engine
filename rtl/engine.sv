// Matrix engine: 4 lanes, each a signed 17x17 multiplier, adder tree, 40-bit accumulator, rescale unit.
//
// One input beat = 4 operand pairs (a[i], b[i]) as 17-bit two's complement values:
//   INT8 x INT16   : sign-extend both
//   INT16 x INT16  : sign-extend (use -32767..32767)
//   UINT16 x INT16 : zero-extend the unsigned operand, sign-extend the other
// in_en masks lanes (a masked lane adds 0, its data are ignored); in_last marks the final beat of a dot product.
// in_shift / in_sel are read from the last beat only (see rescale.sv). The dot product must fit in 40 bits signed.
// Output: out_sum = exact sum, out_res = rs(sum, shift, bits). One output per dot product, in order.
//
// Flow control: one global stall. The pipeline moves when the output register is empty or being read, so in_ready depends
// combinationally on out_ready. Out_valid goes high 8 clocks after the clock in which the last beat was accepted.
module engine (
    input  logic                clk,
    input  logic                rst,        // synchronous, clears the control state
    input  logic                in_valid,
    output logic                in_ready,
    input  logic        [67:0]  in_a,       // lane i = bits [17*i +: 17]
    input  logic        [67:0]  in_b,
    input  logic        [3:0]   in_en,
    input  logic                in_last,
    input  logic signed [6:0]   in_shift,
    input  logic        [1:0]   in_sel,
    output logic                out_valid,
    input  logic                out_ready,
    output logic signed [39:0]  out_sum,
    output logic signed [16:0]  out_res
);
  logic adv;                               // pipeline advance
`ifdef BUG_STALL
  assign adv = 1'b1;                       // injected bug: output stall ignored, results are overwritten
`else
  assign adv = ~out_valid | out_ready;
`endif
  assign in_ready = adv;

  // Stage 0: input registers
  logic signed [16:0] a0 [4], b0 [4];
  logic        [3:0]  en0;
  logic               v0, l0;
  logic signed [6:0]  sh0;
  logic        [1:0]  sel0;
  always_ff @(posedge clk) begin
    if (rst) v0 <= 1'b0;
    else if (adv) v0 <= in_valid;
    if (adv) begin
      for (int i = 0; i < 4; i++) begin
        a0[i] <= in_a[17*i +: 17];
        b0[i] <= in_b[17*i +: 17];
      end
      en0 <= in_en; l0 <= in_last; sh0 <= in_shift; sel0 <= in_sel;
    end
  end

  // Stage 1: multiply. A masked lane gives 0. The multiplier is inferred; the 33-bit product holds every 17x17 case.
  logic signed [32:0] p1 [4];
  logic               v1, l1;
  logic signed [6:0]  sh1;
  logic        [1:0]  sel1;
  always_ff @(posedge clk) begin
    if (rst) v1 <= 1'b0;
    else if (adv) v1 <= v0;
    if (adv) begin
      for (int i = 0; i < 4; i++) begin
`ifdef BUG_MASK
        p1[i] <= a0[i] * b0[i];             // injected bug: lane mask ignored
`else
        p1[i] <= en0[i] ? a0[i] * b0[i] : 33'sd0;
`endif
      end
      l1 <= l0; sh1 <= sh0; sel1 <= sel0;
    end
  end

  // Stage 2 and 3: adder tree (two pair sums, then one sum)
  logic signed [33:0] s2a, s2b;
  logic signed [34:0] s3;
  logic               v2, l2, v3, l3;
  logic signed [6:0]  sh2, sh3;
  logic        [1:0]  sel2, sel3;
  always_ff @(posedge clk) begin
    if (rst) begin v2 <= 1'b0; v3 <= 1'b0; end
    else if (adv) begin v2 <= v1; v3 <= v2; end
    if (adv) begin
      s2a <= 34'(p1[0]) + 34'(p1[1]);
      s2b <= 34'(p1[2]) + 34'(p1[3]);
      l2 <= l1; sh2 <= sh1; sel2 <= sel1;
      s3 <= 35'(s2a) + 35'(s2b);
      l3 <= l2; sh3 <= sh2; sel3 <= sel2;
    end
  end

  // Stage 4: 40-bit accumulator. 'first' is set after a last beat so the next dot product starts from zero.
  logic signed [39:0] acc, nxt, base, tot;
  logic               first, v4;
  logic signed [6:0]  sh4;
  logic        [1:0]  sel4;
`ifdef BUG_ACC
  assign base = acc;                       // injected bug: accumulator never cleared
`else
  assign base = first ? 40'sd0 : acc;
`endif
  assign nxt = base + 40'(s3);
  always_ff @(posedge clk) begin
    if (rst) begin
      first <= 1'b1; v4 <= 1'b0;
    end else if (adv) begin
      if (v3) first <= l3;
      v4 <= v3 & l3;
    end
    if (adv) begin
      if (v3) acc <= nxt;
      tot <= nxt; sh4 <= sh3; sel4 <= sel3;
    end
  end

  // Stages 5..7: rescale (out_valid is high in the 8th clock after the last beat was accepted)
  rescale u_rs (
      .clk(clk), .rst(rst), .en(adv),
      .in_valid(v4), .in_sum(tot), .in_shift(sh4), .in_sel(sel4),
      .out_valid(out_valid), .out_sum(out_sum), .out_res(out_res)
  );
endmodule
