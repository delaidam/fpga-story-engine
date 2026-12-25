# Stage S3: one transformer layer in SystemVerilog

`layer_core` runs one full layer of the stories260K model (dim 64, hidden 172, 8 heads, 4 KV heads, head size 8, 512 positions) and
gives the same numbers as `model_int.py`, bit for bit, for every intermediate array. It works for layers 0..4.

Interface: write x (64 INT16) through `x_we/x_waddr/x_wdata`, pulse `start` with `layer` and `pos`, wait for `done`, read x with `x_raddr`.
Memory side: the request/data interface of `sdram/rtl/sdram_ctrl.sv`.

## Block plan

- `engine` (existing `rtl/engine.sv`): one shared 4-lane multiplier block. Does every matrix product, q.k and p.v. Weights stream from SDRAM, 4 INT8 per word per clock.
- `aram`: 4 banks of 16-bit activations, so 4 operands per clock. `xram`: the residual x.
- `norm_unit`, `rope_unit`, `softmax_unit` (with its own divider `div_seq`), `silu_unit`, `ew_prod` (elementwise product), `resid_add` (add with saturation).
- `rs_pipe`: the one shared rounding/rescale (add half, shift, saturate). All units use it.
- `rom_sync` holds the tables (rsqrt, exp, silu, rope cos/sin, gains). They are written by `gen/gen.py` from the model, never by hand.
- `layer_params_pkg.sv` (generated): per-layer shifts and base addresses.
- `layer_core`: the state machine. No processor.

## SDRAM map (32-bit words, 4 INT8 per word, lowest byte first)

| Region | Start word | Size |
|---|---|---|
| Weights of layer l | l * 11328 | WQ +0 (1024), WK +1024 (512), WV +1536 (512), WO +2048 (1024), W1/W3 +3072 (5504, rows interleaved), W2 +8576 (2752) |
| Embedding (for S4 logits) | 56640 | 8192 |
| K cache (l, kv head) | 65536 + (l*4+kvh)*2048 | 4 words per position, INT16 |
| V cache (l, kv head, d) | 106496 + ((l*4+kvh)*8+d)*256 | transposed: one 256-word page per d, two positions per word |

## State list

IDLE, N1 (norm), MVQ, MVK, MVV (matrix-vector with rope/stage sinks), KVW (write K and V of this position), then per head: SC1 (max
of scores), SC2 (exp and sum), DIV (divide to probabilities), PV (p.v, 8 outputs); then MVO (output projection, residual), N2, MVG (W1 and W3 with
silu and product), MVW2 (W2, residual), FIN. Each matrix job runs through four sub-states: latch, prime, run, drain.
Causal cache: K and V of position `pos` are written first, scores read positions 0..pos.

## Tests (run `sim/run_all.sh`, or `sim/run_all.sh quick`)

Expected values come only from `model_int.py` (`gen/gen.py`, `gen/gen_units.py`). Verilator, 0 mismatches everywhere.

- Units: rs 69,334 x 5 configs; divider 60,146; norm 12,672 vectors (zero, max, length 1 and 512, ties, random); softmax 12,160 vectors, 2,995,710 elements; silu all 65,535 inputs x 5 shifts; rope 36,864 pairs (all 512 positions); elementwise product and residual 50,276.
- Layer, ideal memory: layers 0..4, all 512 positions of one real text, 3,951,616 values compared per layer (all 25 trace arrays plus x). The KV cache is built by the RTL itself.
- Layer, real `sdram_ctrl` with the C++ SDRAM model (phase 6, board delays): layer 0 at 512 positions, layers 1..4 at 64 positions, 0 model violations.
- Random stalls on request, write data and read data; reset in the middle of a layer at 7 different points, followed by a correct run.
- Extreme test: weights +-127, gains 32767, full-scale and one-hot inputs. Residual, norm and product saturate (counts printed by `gen.py stress`).
- Negative controls (macros, off by default; each build must fail): `BUG_RS_ROUND`, `BUG_ROPE_SIGN`, `BUG_KV_OFF`, `BUG_SM_NOROUND`, `BUG_NOSAT_RES` (caught on the extreme input), `BUG_STALE_KV_ODD`.
- Lint: `-Wall` clean. Only UNUSEDPARAM is waived, because the shared package holds constants for the whole design.

## Cycles per layer (real SDRAM, layer 0, 54 MHz clock)

| Position | Total | Fixed part (norms, matrix products, KV write) | SC1 | SC2 | DIV | PV |
|---|---|---|---|---|---|---|
| 0 | 15,362 | 12,627 | 257 | 372 | 160 | 1,946 |
| 63 | 31,018 | 12,619 | 2,310 | 2,424 | 9,736 | 3,929 |
| 255 | 79,038 | 12,618 | 8,587 | 8,728 | 38,920 | 10,185 |
| 511 | 143,090 | 12,626 | 16,987 | 17,129 | 77,832 | 18,516 |

Whole token = 5 layers + final norm + logits product (8192 words, about 8.7k cycles, estimated, S4 not built).

| Token position | Cycles | Tokens/s at 54 MHz |
|---|---|---|
| start (0) | about 85,500 | about 630 |
| 255 | about 404,000 | about 134 |
| 511 (full) | about 724,000 | about 75 |
| average over 256 tokens | about 245,000 | about 220 |

The goal of 50 tok/s is met at every length. Largest waste: the divide phase, 54 % of the layer at position 511 (one sequential divider, 17 clocks per element).
Simplest fix: a second divider, or a pipelined one, which would roughly halve that phase. Not done, because the goal is already met.

## Resources (Gowin GW2AR-LV18, `build/build.tcl`, harness `rtl/layer_top.sv` with the real controller)

LUT/ALU 4,154 of 20,736 (21 %), registers 2,072 (14 %), BSRAM 17 of 46 (37 %), SSRAM 40, DSP 13 of 24.
Constraint 54 MHz met with two placements: option 0 Fmax 56.9 MHz, option 1 Fmax 54.4 MHz. The critical path is inside the existing `sdram_ctrl` (page/row compare), not in the layer.
ROM contents were checked in the netlist (INIT values are non-zero).

## Limits

- Only simulation, synthesis and place-and-route were done. Nothing was loaded on a board.
- The harness weights are whatever the SDRAM holds, so the synthesis run is a size and timing vehicle only.
- The trace bus is for tests and is not connected in the board top.
- Logits (S4), sampling and the token loop are not part of this stage.
