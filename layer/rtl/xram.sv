// Residual vector RAM: 64 x 16 bit, one write port, one read port with a one clock read.
module xram (
    input  logic        clk,
    input  logic        we,
    input  logic [5:0]  waddr,
    input  logic [15:0] wdata,
    input  logic [5:0]  raddr,
    output logic [15:0] q
);
  logic [15:0] mem [64];
  always_ff @(posedge clk) begin
    if (we) mem[waddr] <= wdata;
    q <= mem[raddr];
  end
endmodule
