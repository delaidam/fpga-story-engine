// UART receiver, 8N1. Two-flop input synchroniser, sampling in the middle of each bit. A byte with a bad stop bit is dropped.
module uart_rx #(
    parameter int CPB = 234                // clocks per bit (27 MHz / 115200 = 234.4)
) (
    input  logic       clk,
    input  logic       rst,
    input  logic       rxd,
    output logic       valid,              // one-clock pulse
    output logic [7:0] data
);
  logic s1, s2;
  always_ff @(posedge clk) begin s1 <= rxd; s2 <= s1; end

  typedef enum logic [1:0] {R_IDLE, R_START, R_BITS, R_STOP} st_t;
  st_t st;
  logic [8:0] cnt;
  logic [2:0] nbit;
  logic [7:0] sh;

  always_ff @(posedge clk) begin
    valid <= 1'b0;
    if (rst) begin st <= R_IDLE; cnt <= '0; nbit <= '0; sh <= '0; data <= '0; end
    else case (st)
      R_IDLE: if (!s2) begin st <= R_START; cnt <= 9'(CPB / 2 - 1); end
      R_START: begin                       // check the start bit again in its middle
        if (cnt == 9'd0) begin
          if (!s2) begin st <= R_BITS; cnt <= 9'(CPB - 1); nbit <= 3'd0; end
          else st <= R_IDLE;
        end else cnt <= cnt - 9'd1;
      end
      R_BITS: begin
        if (cnt == 9'd0) begin
          sh <= {s2, sh[7:1]}; cnt <= 9'(CPB - 1);
          if (nbit == 3'd7) st <= R_STOP; else nbit <= nbit + 3'd1;
        end else cnt <= cnt - 9'd1;
      end
      R_STOP: begin
        if (cnt == 9'd0) begin
          if (s2) begin valid <= 1'b1; data <= sh; end
          st <= R_IDLE;
        end else cnt <= cnt - 9'd1;
      end
      default: st <= R_IDLE;
    endcase
  end
endmodule
