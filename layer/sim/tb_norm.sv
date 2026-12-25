// Test wrapper: norm_unit with a loadable x RAM and gain RAM (one-clock reads).
module tb_norm (
    input  logic clk, input logic rst,
    input  logic ld_we, input logic [5:0] ld_addr, input logic [15:0] ld_x, input logic [15:0] ld_g,
    input  logic start, input logic signed [6:0] gsh,
    output logic h_we, output logic [5:0] h_idx, output logic signed [15:0] h_data,
    output logic n_v, output logic [5:0] n_idx, output logic signed [15:0] n_data,
    output logic ss_v, output logic [36:0] ss_val, output logic busy, output logic done
);
  logic [15:0] xmem [64];
  logic [15:0] gmem [64];
  logic [5:0]  xr_addr, g_addr;
  logic signed [15:0] xr_data, g_data;
  always_ff @(posedge clk) begin
    if (ld_we) begin xmem[ld_addr] <= ld_x; gmem[ld_addr] <= ld_g; end
    xr_data <= signed'(xmem[xr_addr]);
    g_data  <= signed'(gmem[g_addr]);
  end
  norm_unit u (.clk(clk), .rst(rst), .start(start), .gsh(gsh), .xr_addr(xr_addr), .xr_data(xr_data), .g_addr(g_addr), .g_data(g_data),
               .h_we(h_we), .h_idx(h_idx), .h_data(h_data), .n_v(n_v), .n_idx(n_idx), .n_data(n_data), .ss_v(ss_v), .ss_val(ss_val),
               .busy(busy), .done(done));
endmodule
