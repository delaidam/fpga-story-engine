# S1: matrix engine and digit demo

A 4-lane matrix engine in SystemVerilog, bit-exact against the Python integer model (`model_int.py`, function `rs`), plus a 64-32-10 digit network that runs on one engine. This page covers simulation and synthesis; the board run is in `board/README.md`.

## Files

- `rtl/engine.sv`, `rtl/rescale.sv`: the engine and its rescale unit. `rtl/digit_top.sv`: sequencer, ROM and RAM for the digit network.
- `sim/gen_vectors.py` (vectors from the Python model), `sim/tb_engine.cpp`, `sim/tb_digit.cpp` (Verilator testbenches), `sim/run_all.sh` (everything).
- `digits/train.py`, `digits/digit_model.py` (integer model, numpy, no floats), generated `weights.mem`, `digit_params.svh`, `digit_vectors.txt`, `report.json`.
- `synth/run_synth.sh`, `synth/harness_*.sv`; results go to `synth/out/summary.txt`.

## Engine interface

One input beat carries 4 operand pairs (17-bit two's complement each): `in_a`, `in_b`, a lane mask `in_en`, `in_last` for the final beat of a dot product, and `in_shift` (7-bit signed) and `in_sel` (0..3 = saturate to 8, 15, 16, 17 bits), both read from the last beat. INT8 and INT16 operands are sign-extended, UINT16 is zero-extended, so the same hardware does INT8 x INT16, INT16 x INT16 (use -32767..32767) and UINT16 x INT16. Beats use `in_valid`/`in_ready`. Output (`out_valid`/`out_ready`): `out_sum` (40-bit exact sum) and `out_res` (17-bit rescaled), one per dot product, in order. A dot product may have any length; the last beat may have 1 to 4 enabled lanes (masked lanes add 0 and their data are ignored). The exact sum must fit 40 bits signed, so the sum of |products| of a UINT16 x INT16 vector of length 256 is already at the limit; with INT16 x INT16, length 512 fits.

Rescale (identical to `rs`): shift > 0 adds 2^(shift-1) and shifts right arithmetically (ties go towards plus infinity); shift <= 0 is an exact left shift; then symmetric saturation to +-(2^(bits-1)-1). **Legal shift range: -8 to 40.** Outside it the result is undefined.

## Pipeline and latency

Stage 0 input registers; 1 multiply (four inferred 17x17 multipliers, lane mask applied here); 2 and 3 adder tree (two pair sums, then one sum); 4 accumulator (40 bit, restarts on the beat after a last beat); 5 add rounding constant; 6 arithmetic shift; 7 saturate and output register. `out_valid` goes high 8 clocks after the clock in which the last beat was accepted (measured). Throughput is one beat (4 products) per clock, also across back-to-back dot products. Flow control is one global stall: the pipeline advances when the output register is empty or being read, so `in_ready` depends combinationally on `out_ready`. Reset is synchronous and clears control bits only (data registers have no reset).

## Digit demo

`digit_top`: write 64 input values (pixel << 10) with `img_we/img_addr/img_data`, pulse `start`, wait for `done`, read `result`. Weights (INT8, no biases) sit in one ROM of 592 words (2 block RAMs); activations are INT16 in four 16-bit banks. ReLU after the rescale; argmax with ties to the lowest index. `obs_*` shows every hidden and logit value for testing. The sequencer ignores `in_ready` because its sink is always ready. Training uses PyTorch on scikit-learn `load_digits` (797 training and 1,000 fixed test images); scales are powers of two chosen from the training images only.

## How to run (WSL, from any folder)

    bash sim/run_all.sh       # train, vectors, lint, build, all tests, negative control; exit code 0 = all pass
    bash synth/run_synth.sh   # Yosys + nextpnr, 3 seeds each, about 4 minutes

`run_all.sh` needs a Python with numpy, torch and scikit-learn (it looks for the Windows `python.exe`, or set `PYTHON`). Scratch files go to `/tmp/story_engine_build`. Output is copied to `sim/results.txt`.

## Results

| Check | Result |
|---|---|
| Engine, synthetic vectors | 27,299 dot products (12,000 random, extremes, ties, saturation, every shift -8..40 and width), 0 mismatches in each of 6 stall modes |
| Engine, real S0 products | first token 3,872 dot products, 8 tokens 32,096; sum and rescaled result, 0 mismatches |
| Digits, 1,000 test images | RTL equals the integer model in predicted digit and all 42,000 hidden/logit values; 0 mismatches |
| Accuracy on the 1,000 test images | float 96.4 %, integer (model and RTL) 96.5 % |
| Cycles per image | 611 from `start` to `done` (+64 to load the image) |
| Negative control | 6 engine bugs (rounding constant, lane mask, accumulator clear, asymmetric saturation, output stall ignored, left shift ignored) and one digit run: all caught |
| Lint | `verilator --lint-only -Wall`: clean, no waivers (bug builds add `-Wno-UNUSEDSIGNAL` because a bug leaves a signal unused) |

Synthesis, GW2AR-LV18QN88C8/I7, target 150 MHz, 3 seeds. The device has too few pins, so both designs are wrapped by a shift-register harness (about 212 flip-flops and 60 LUTs for the engine harness); the totals below include it. The multiplier and RAM counts are not affected by the harness.

| Design | LUT4 | ALU | FF | Block RAM | MULT18X18 | Fmax min .. max (MHz) |
|---|---|---|---|---|---|---|
| engine + harness | 817 | 304 | 970 | 0 | 4 | 121.5 .. 133.5 |
| digit_top + harness | 901 | 260 | 909 | 2 (+32 RAM16SDP4 for the activation banks) | 4 | 164.6 .. 171.6 |

Engine alone in Yosys (no harness): 758 FF, 289 ALU, 4 MULT18X18, about 450 LUT1..4 and 44 LUT5 muxes. The slowest path of the engine is the rounding-constant stage (shift decode, add); the digit design is faster because its shift and mask inputs are constants. The 27 MHz crystal is far below both.

## Limits

- Rescale shift is limited to -8..40; the exact sum must fit 40 bits (see above); -32768 is not a legal INT16 operand.
- No bias input: the digit network has no biases. No reset-in-the-middle test, no formal proof, no timing check beyond nextpnr.
- Digit sequencer is not stall-tolerant on the input side (the sink is always ready). Weights come from a ROM, not from SDRAM; the 4 bytes per clock weight rate is met by the 32-bit ROM word.
- Harness numbers include shift registers; the engine-alone LUT and FF figures from Yosys are the cleaner measure.
