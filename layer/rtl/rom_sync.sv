// Read-only memory with a registered output (one clock from address to data), contents from a hex file (one word per line).
module rom_sync #(
    parameter int W = 16,
    parameter int N = 1024,
    parameter string FILE = ""
) (
    input  logic                  clk,
    input  logic [$clog2(N)-1:0]  addr,
    output logic [W-1:0]          q
);
  logic [W-1:0] mem [N];
  initial $readmemh(FILE, mem);
  always_ff @(posedge clk) q <= mem[addr];
endmodule
