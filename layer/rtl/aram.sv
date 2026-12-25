// Activation RAM: four banks of 128 x 16 bit with one write port and one read port (one clock read). Element e of a vector lives in
// bank e % 4 at word e / 4 of its section, so four consecutive elements come out in one read. Writing and reading the same word in the
// same clock is never done.
module aram (
    input  logic        clk,
    input  logic        we,
    input  logic [6:0]  waddr,
    input  logic [1:0]  wbank,
    input  logic [15:0] wdata,
    input  logic [6:0]  raddr,
    output logic [63:0] q            // bank b in bits [16*b +: 16]
);
  logic [15:0] mem0 [128];
  logic [15:0] mem1 [128];
  logic [15:0] mem2 [128];
  logic [15:0] mem3 [128];
  always_ff @(posedge clk) begin
    if (we && wbank == 2'd0) mem0[waddr] <= wdata;
    if (we && wbank == 2'd1) mem1[waddr] <= wdata;
    if (we && wbank == 2'd2) mem2[waddr] <= wdata;
    if (we && wbank == 2'd3) mem3[waddr] <= wdata;
    q[15:0]  <= mem0[raddr];
    q[31:16] <= mem1[raddr];
    q[47:32] <= mem2[raddr];
    q[63:48] <= mem3[raddr];
  end
endmodule
