// Generated from the model package. Do not edit.
package layer_params;
  localparam int NP = 15;
  localparam logic [3:0] P_N1SH = 4'd0;
  localparam logic [3:0] P_QP = 4'd1;
  localparam logic [3:0] P_KP = 4'd2;
  localparam logic [3:0] P_V = 4'd3;
  localparam logic [3:0] P_ROPEQ = 4'd4;
  localparam logic [3:0] P_ROPEK = 4'd5;
  localparam logic [3:0] P_SMD = 4'd6;
  localparam logic [3:0] P_PV = 4'd7;
  localparam logic [3:0] P_WO = 4'd8;
  localparam logic [3:0] P_N2SH = 4'd9;
  localparam logic [3:0] P_G = 4'd10;
  localparam logic [3:0] P_U = 4'd11;
  localparam logic [3:0] P_SILU = 4'd12;
  localparam logic [3:0] P_HU = 4'd13;
  localparam logic [3:0] P_W2 = 4'd14;
  localparam logic [4:0] PT [5][NP] = '{
    '{5'd14, 5'd8, 5'd8, 5'd6, 5'd14, 5'd14, 5'd8, 5'd15, 5'd10, 5'd15, 5'd8, 5'd8, 5'd1, 5'd11, 5'd8},
    '{5'd15, 5'd8, 5'd7, 5'd6, 5'd14, 5'd14, 5'd7, 5'd15, 5'd11, 5'd14, 5'd8, 5'd7, 5'd1, 5'd12, 5'd8},
    '{5'd15, 5'd7, 5'd8, 5'd6, 5'd14, 5'd14, 5'd8, 5'd15, 5'd10, 5'd14, 5'd8, 5'd7, 5'd1, 5'd12, 5'd8},
    '{5'd15, 5'd8, 5'd7, 5'd6, 5'd14, 5'd14, 5'd7, 5'd15, 5'd10, 5'd14, 5'd8, 5'd8, 5'd1, 5'd12, 5'd7},
    '{5'd14, 5'd8, 5'd8, 5'd8, 5'd14, 5'd14, 5'd8, 5'd14, 5'd9, 5'd15, 5'd7, 5'd7, 5'd1, 5'd12, 5'd7}
  };
  localparam int EPS = 671;
  localparam int SCORE_C = 23170;
  localparam int FINAL_NSH = 15;
endpackage
