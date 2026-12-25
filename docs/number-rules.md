# Number rules of the integer model

Model: dim 64, 5 layers, 8 heads, 4 KV heads, head size 8, hidden 172, vocab 512, 512 positions. Inference uses only integers.
A value `v` stored as integer `i` with `f` fractional bits means `v = i * 2^-f`. All scales are powers of two, so a rescale is a shift.

## Formats

| Thing | Format | Scale |
|---|---|---|
| Weight matrices (q, k, v, o, w1, w2, w3, embedding = output matrix) | INT8, range -127..127 | one `f` per matrix (6 to 9 bits) |
| Norm gains | INT16 | one `f` per layer and norm (12 to 15 bits) |
| Activations (residual, norm outputs, q, k, v, attention output, w1/w3 outputs, SiLU product) | INT16 | static `f` per tensor and layer, from calibration |
| Residual stream | INT16 | one `f` for all layers (10 bits) |
| KV cache | INT16 (main) or INT8 (variant) | static `f` per layer |
| Softmax probabilities | UINT16 | 15 fractional bits |
| Accumulators | integers with a declared width, see below | product of the input scales |

Static scale rule: `f` is the largest integer with `absmax * headroom * 2^f <= 32767` (127 for an INT8 KV cache), where `absmax` is the
largest absolute value seen on the calibration texts. Nothing is chosen at run time. Values above the range saturate.

## Rounding and saturation (one function, `rs`)

`rs(a, s, bits)`: add `2^(s-1)`, arithmetic shift right by `s`, then saturate. This is round half up: ties go towards plus infinity
(2.5 -> 3, -2.5 -> -2). If `s <= 0` the value is shifted left exactly. Saturation is symmetric, `+-(2^(bits-1)-1)` (so -32768 never occurs),
or `0..2^bits-1` for unsigned values. Every rescale in the model calls this function.

## Widths of accumulators

Bound on paper, inputs at most 32767 in size, weights at most 127: `32767 * max over rows of sum|w|`.

| Sum | Terms | Worst case (signed bits) | Observed (eval texts) | Declared |
|---|---|---|---|---|
| q, k, v, o, w1, w3 products | 64 | 27 to 28 | 23 | 31 |
| w2 product | 172 | 29 | 22 | 31 |
| logits (embedding times norm output) | 64 | 27 | 21 | 31 |
| q.k score | 8 | 34 | 28 | 35 (INT16 KV), 27 (INT8 KV) |
| probability times v | up to 512 | 32 (sum of probabilities is about 2^15, so about 2^30) | 30 | 32 |
| sum of squares in the norm | 64 | 37 unsigned | 29 | 37 |
| sum of exponentials | up to 512 | 25 unsigned | 22 | 25 |
| division numerator (E << 15) | | 40 unsigned | 31 | 40 |

All matrix sums are well under the 40-bit limit. `model_int.py` raises an error if any value exceeds its declared width.

## Tables (generated offline, only read at run time)

| Table | Entries | Bytes (16 bit each) | Use |
|---|---|---|---|
| inverse square root | 2 x 512 | 2048 | norm; index = parity of leading-one position and the 9 bits below it; midpoint values |
| exp, integer part | 16 | 32 | `exp(-k)`, k = 0..15 |
| exp, fraction | 1024 (256 in the INT8-KV package) | 2048 | `exp(-f/1024)` |
| SiLU | 1025 | 2050 | input range -16..16, step 1/32, linear interpolation, output 11 fractional bits |
| RoPE cos and sin | 2 x 512 x 4 | 8192 | 14 fractional bits |
| Total | | 14370 | |

## Layer steps in order (one token)

1. Embedding: `x = rs(emb[token], we - f_x, 16)`.
2. For each layer:
   1. Norm: `ss = sum(x*x) + eps` (eps is the float 1e-5 turned into an integer at scale `f_x`). Find `p` = position of the leading one, look up
      `m` in the table, `n = rs(x*m, p>>1, 16)`. `n` has 12 fractional bits and `|n| <= 8`. Output `h = rs(n*gain, 12 + f_gain - f_h, 16)`.
   2. `q, k, v` = INT8 matrix times `h`, rescaled to INT16 (v and k go to the cache width).
   3. RoPE on q and k: `rs(a*cos - b*sin, 14 + f_in - f_out)` and `rs(a*sin + b*cos, ...)` per pair of values.
   4. Store k and v in the cache. For each head (heads 2i and 2i+1 share KV head i): score = sum of `q*k` for all positions so far.
   5. Softmax: `D = max - score` (so D >= 0), `d1 = rs(D, f_q + f_k - 10, 21)`, `dfp = rs(d1 * 23170, 26 - fe)` which is `D / sqrt(8)` with `fe`
      fractional bits (23170 = 2^16/sqrt(8)). `E = exp(-dfp)` from the two exp tables (zero when `dfp >= 16`).
      Probability `p = ((E << 15) + Z/2) // Z` with `Z = sum E` (integer division, one division per position).
   6. Attention output `o = rs(sum p*v, 15 + f_v - f_o, 16)`; INT8 matrix times `o`; rescale to the residual scale and add: `x = sat(x + t, 16)`.
   7. Second norm, `g = w1 h`, `u = w3 h` (rescaled to INT16), `a = silu(g)`: `rs(g, f_g - 10, 15)`, table index and 5-bit interpolation fraction.
   8. `hu = rs(a*u, 11 + f_u - f_hu, 16)`; `x = sat(x + rs(w2 hu, ...), 16)`.
3. Final norm, then the embedding matrix times the result gives the logits as integer sums (scale `f_hf + we`). The next token is the argmax.
