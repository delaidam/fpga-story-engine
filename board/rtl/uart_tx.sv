// UART transmitter, 8N1. Pulse start with data while busy is low.
module uart_tx #(
    parameter int CPB = 234
) (
    input  logic       clk,
    input  logic       rst,
    input  logic       start,
    input  logic [7:0] data,
    output logic       busy,
    output logic       txd
);
  logic [9:0] sh;                // {stop, data[7:0], start}, LSB first
  logic [3:0] nbit;
  logic [8:0] cnt;
  assign busy = (nbit != 4'd0);
  assign txd  = sh[0];
  always_ff @(posedge clk) begin
    if (rst) begin sh <= 10'h3FF; nbit <= 4'd0; cnt <= '0; end
    else if (!busy) begin
      if (start) begin sh <= {1'b1, data, 1'b0}; nbit <= 4'd10; cnt <= 9'(CPB - 1); end
    end else if (cnt == 9'd0) begin
      sh <= {1'b1, sh[9:1]}; nbit <= nbit - 4'd1; cnt <= 9'(CPB - 1);
    end else cnt <= cnt - 9'd1;
  end
endmodule
