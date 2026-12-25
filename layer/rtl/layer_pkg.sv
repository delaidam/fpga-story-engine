// Constants shared by the layer design: ROM file names, memory map, trace identifiers.
// The ROM files are written by gen/gen.py from the model package. The folder part of every name is replaced by the build scripts
// (simulation uses the project-relative name, the Gowin build uses an absolute name).
package layer_pkg;
  localparam string F_RSQRT   = "layer/build/mem/rsqrt.mem";
  localparam string F_EXPFRAC = "layer/build/mem/exp_frac.mem";
  localparam string F_EXPINT  = "layer/build/mem/exp_int.mem";
  localparam string F_SILU    = "layer/build/mem/silu.mem";
  localparam string F_COS     = "layer/build/mem/rope_cos.mem";
  localparam string F_SIN     = "layer/build/mem/rope_sin.mem";
  localparam string F_GAINS   = "layer/build/mem/gains.mem";

  // SDRAM map in 32-bit words (see README)
  localparam int W_PER_LAYER = 11328;
  localparam int OFF_WQ = 0, OFF_WK = 1024, OFF_WV = 1536, OFF_WO = 2048, OFF_W13 = 3072, OFF_W2 = 8576;
  localparam int EMB_BASE = 5 * W_PER_LAYER;
  localparam int KBASE = 65536;      // K(l, kvh): 2048 words, 4 words per position
  localparam int VBASE = 106496;     // V(l, kvh, d): one 256-word page, two positions per word

  // activation RAM sections (address of the first 4-value word)
  localparam int SEC_H = 0, SEC_Q = 16, SEC_O = 32, SEC_HU = 48, SEC_K = 96, SEC_V = 104;

  // trace identifiers (one per intermediate array of the model trace)
  localparam logic [4:0] T_SS1 = 5'd0;
  localparam logic [4:0] T_N1 = 5'd1;
  localparam logic [4:0] T_H1 = 5'd2;
  localparam logic [4:0] T_QP = 5'd3;
  localparam logic [4:0] T_Q = 5'd4;
  localparam logic [4:0] T_KP = 5'd5;
  localparam logic [4:0] T_K = 5'd6;
  localparam logic [4:0] T_V = 5'd7;
  localparam logic [4:0] T_SCORE = 5'd8;
  localparam logic [4:0] T_E = 5'd9;
  localparam logic [4:0] T_Z = 5'd10;
  localparam logic [4:0] T_P = 5'd11;
  localparam logic [4:0] T_OACC = 5'd12;
  localparam logic [4:0] T_O = 5'd13;
  localparam logic [4:0] T_WO = 5'd14;
  localparam logic [4:0] T_XA = 5'd15;
  localparam logic [4:0] T_SS2 = 5'd16;
  localparam logic [4:0] T_N2 = 5'd17;
  localparam logic [4:0] T_H2 = 5'd18;
  localparam logic [4:0] T_G = 5'd19;
  localparam logic [4:0] T_U = 5'd20;
  localparam logic [4:0] T_SILU = 5'd21;
  localparam logic [4:0] T_HU = 5'd22;
  localparam logic [4:0] T_W2 = 5'd23;
  localparam logic [4:0] T_XF = 5'd24;
endpackage
