# Story engine, stage S4: the whole stories260K model in hardware

The FPGA (Tang Nano 20K, GW2AR-18) reads the model weights from SDRAM and writes a story token by token.
Every number is bit-exact with the integer Python model (`model_int.py`), in simulation and on the board.

## Block plan

    UART 115200 8N1 --> story_sys (frames, CRC-32, arbitration) --> story_engine (story loop) --> story_core --> engine (4 lanes)
                                 |                                     prompt RAM, end rule,        embedding, 5 layers,   shared with
                                 +--> sdram_ctrl --> SDRAM (weights)   clock counters, events      final norm, 512 logits  the layer test
                                                                                                    argmax (lowest index wins ties)

* `rtl/story_core.sv` is a renamed copy of `layer_core` with the token step added (embedding load, final norm, logits, argmax).
  The layer mode still works as before; the old layer traces pass with it. The engine and the norm unit are not copied.
* `rtl/story_engine.sv` feeds the prompt, then feeds back its own argmax. It sends one event per token with the clocks of the step.
* `rtl/story_sys.sv` is the UART protocol (ping, start story, single step, status, write/read block, abort, CRC-32).
  The frame format is in the header comment of that file. Abort is graceful: the story stops at the next token boundary
  (at most about 13 ms) with reason 4, the KV cache stays valid.
* Weights only from SDRAM (image of 64832 words, loaded by the host over UART). Clock 54 MHz, SDRAM phase 6.

## Commands

All from the main folder. The simulations need Linux or WSL with Verilator.

    bash story/sim/run_all.sh quick        # a few minutes, 16 checks
    bash story/sim/run_all.sh full         # about 20 to 30 minutes, 23 checks, writes story/build/results.txt
    BREAK=1 bash story/sim/run_all.sh quick   # one expected value is broken on purpose: must exit 1
    python story/host/test_host.py         # host program tests (tokenizer, protocol against the Python stand-in)
    python story/host/story.py --fake python --load --prompt "Once upon a time" --compare   # stand-in, NOT the board
    python story/host/story.py --port COM4 --load --prompt "Once upon a time"               # real board

`run_all.sh` counts the PASS lines and needs the exact number, so a job that never runs also fails the run.
`build_top.sh` is in `story/` (not in `story/sim/`); `run_all.sh` calls it from there.
Gowin: `PLACE_OPT=0 TAG=p0 gw_sh.exe story/build/build.tcl` (options 0 to 4), output in `story/build/out_<TAG>`.

## What is tested

Expected values come only from `model_int.py`. Engine + the real SDRAM controller + the C++ SDRAM model (board delays, protocol
checker): 200-token greedy story (equals `result.json`), prompts of 5, 17, 40, 9 tokens, two stories back to back, random wait
states, prompt of 297 tokens with end token, rule switched off, position 511, abort and a new story, 512 single steps with
logits. The top level is also tested bit by bit on the UART pins (full image load, CRC, busy replies, bad frames, cut frames).
Units: argmax (1556 vectors, 413 with ties), final norm (104), embedding load (512). Five negative controls (wrong tie rule,
position not incremented, final norm skipped, previous token fed back, logits shifted by one) are each caught by a comparison.

## Cycles (54 MHz, token step, SDRAM weights)

| position | clocks | tokens/s |
|---|---|---|
| 0 | 84,797 | 637 |
| 63 | 163,002 | 331 |
| 255 | 403,131 | 134 |
| 511 | 723,429 | 75 |
| average of the first 256 | 243,783 | 221 |

Time lost waiting for the UART at 115200 baud: 0 clocks in a 40-token run (a 17-byte event takes 1.48 ms, a step takes at least 1.57 ms).

## Resources (build k0, the one in `bitstream/`)

6,207 logic cells of 20,736, 3,094 registers, 19 of 46 block RAMs, 10 DSP of 24, Fmax 54.81 MHz at the 54 MHz constraint.
Two other placements reach 54.43 MHz; the margin is small.

## Board result

First load (build p0, results/board1): image and CRC correct, every logit wrong. Cause: the synthesis tool merged the product of the
norm unit, the shift by 4 and the rounding adder of `rs_pipe` into one DSP block and lost the shift of the product, so the normalised
vector was 16 times too small. The RTL simulation could not show this. Evidence: the K and V values read back from the SDRAM equal the
model with a shift of 18 instead of 14 (512 of 512 values), and the netlist shows the product connected without the shift. Rewriting
the shift expression alone did not help (results/board2). Fix: `syn_keep` on that signal in `layer/rtl/rs_pipe.sv`.

Second result (build k0, 54.81 MHz, `host/board_test.py`, results/board3): 14 of 14 checks. 200-token story and all 102,400 logits equal,
three prompts, 511 tokens, abort, 50 repeated stories identical. 41,756,781 clocks for 200 tokens (258.6 tokens/s), 0.78 s wall time,
image load 37.5 s. Use build k0; builds p0 to p4 and fix0 contain the fault.

## Running on the board

SRAM load, no flash. Load `bitstream/story_top.fs`, run `story.py --port <COM> --load`, check that
the CRC line says OK, then run a story with `--compare`. Close any other program that holds the serial port.

## Limits

Simulated UART tests use a faster baud rate for the 64832-word image load (the real rate is tested
with short frames). In simulation the K/V cache area is filled with garbage on purpose; the result does not depend on it.
Greedy only in hardware; sampling is done on the host from the logits (slow, 2 KB per step). Timing margin at 54 MHz is thin.
