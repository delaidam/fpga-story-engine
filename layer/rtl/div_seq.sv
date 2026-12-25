// Sequential restoring divider: q = floor(num / den) for num < den * 2^16 (so q has at most 16 bits), den >= 1.
// 17 clocks from start to done. start is ignored while busy.
module div_seq (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,
    input  logic [39:0] num,
    input  logic [24:0] den,
    output logic        busy,
    output logic        done,        // one clock, q valid from this clock on
    output logic [15:0] q
);
  logic [24:0] rem;
  logic [15:0] nreg, qreg;
  logic [24:0] dreg;
  logic [4:0]  cnt;
  logic [25:0] rem2;
  logic [24:0] remn;
  logic        ge;
  assign rem2 = {rem[24:0], nreg[15]};
  assign ge   = (rem2 >= {1'b0, dreg});
  assign remn = 25'(ge ? (rem2 - {1'b0, dreg}) : rem2);   // below den (< 2^25) in both cases
  always_ff @(posedge clk) begin
    done <= 1'b0;
    if (rst) begin
      busy <= 1'b0;
    end else if (!busy) begin
      if (start) begin
        busy <= 1'b1; cnt <= 5'd16;
      end
    end else begin
      cnt <= cnt - 5'd1;
      if (cnt == 5'd1) begin busy <= 1'b0; done <= 1'b1; end
    end
    if (!busy) begin
      rem  <= {1'b0, num[39:16]};
      nreg <= num[15:0];
      dreg <= den;
      qreg <= '0;
    end else begin
      rem  <= remn;
      nreg <= {nreg[14:0], 1'b0};
      qreg <= {qreg[14:0], ge};
    end
  end
  assign q = qreg;
endmodule
