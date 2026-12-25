// CRC-32 (IEEE 802.3, the one of zlib) over one 32-bit word, four bytes taken lowest byte first. crc_o = f(crc_i ^ word):
// 32 shift steps of the reflected polynomial written out as a fixed XOR matrix (generated, checked against zlib in the tests).
module crc32_word (
    input  logic [31:0] crc_i,
    input  logic [31:0] word,
    output logic [31:0] crc_o
);
  localparam logic [31:0] ROWS [32] = '{
    32'h04d101df,
    32'h09a203be,
    32'h1344077d,
    32'h26880efa,
    32'h4d101df4,
    32'h9a203be9,
    32'h3091760d,
    32'h6122ec1a,
    32'hc245d835,
    32'h805ab1b5,
    32'h046462b5,
    32'h08c8c56a,
    32'h11918ad4,
    32'h232315a9,
    32'h46462b53,
    32'h8c8c56a6,
    32'h1dc9ac92,
    32'h3b935924,
    32'h7726b249,
    32'hee4d6493,
    32'hd84bc8f9,
    32'hb446902d,
    32'h6c5c2184,
    32'hd8b84309,
    32'hb5a187cc,
    32'h6f920e46,
    32'hdf241c8c,
    32'hba9938c7,
    32'h71e37051,
    32'he3c6e0a3,
    32'hc35cc098,
    32'h826880ef
  };
  logic [31:0] x;
  assign x = crc_i ^ word;
  always_comb begin
    for (int j = 0; j < 32; j++) crc_o[j] = ^(x & ROWS[j]);
  end
endmodule
