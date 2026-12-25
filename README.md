# FPGA story engine

A small language model that writes stories on a Tang Nano 20K FPGA board. The model (260,000 parameters, Llama 2 architecture)
runs completely in hardware written in SystemVerilog, with no processor in the design. The PC only sends the first words and
prints the answer.

> **One day, a little cat** named Tom went to the park with his mom. They saw a big box with a big box. Tom wanted to play with it.

The text is simple and sometimes strange. That is the size of the model, not a hardware error: the board gives exactly the same
numbers as the Python reference.

## Results on the board

| | |
|---|---|
| 200-token story compared with the Python model | identical, and all 102,400 output scores identical |
| Same story repeated 50 times | 50 of 50 identical |
| Longest text tested | 511 tokens, identical |
| Speed | 259 tokens per second for a 200-token story |
| Clock | 54 MHz (the tool reports a maximum of 54.8 MHz) |
| FPGA use (GW2AR-18) | 30 % logic, 19 of 46 block RAMs, 10 of 24 DSP blocks |
| Loss of the integer model | 1.313 (float model 1.304) on 4,990 positions |

## How it works

    PC  --UART-->  story_sys  -->  story_engine  -->  story_core  -->  4-lane multiply engine
                       |            (token loop)      (5 layers, norm, softmax,
                       v                               SiLU, RoPE, output choice)
                  SDRAM controller  <----- weights and KV cache ----->

- Weights are INT8, values between the steps are INT16. All scales are powers of two, so scaling is only a shift.
- There is one rounding rule everywhere, in Python and in hardware ([docs/number-rules.md](docs/number-rules.md)).
- Weights and the KV cache are in the SDRAM inside the FPGA package. Small tables are in block RAM.
- One engine does all matrix products. Division for the softmax is one bit per clock and is the slowest part for long texts.

## Try it

You need a Tang Nano 20K, Python 3 with `numpy` and `pyserial`, and the Gowin programmer.

    python -X utf8 layer/gen/gen.py tables
    python -X utf8 story/gen/gen.py tables

Load `bitstream/story_top.fs` into the SRAM of the FPGA (not the flash; unplugging the board removes it). Then:

    python -X utf8 story/host/story.py --port COM4 --load --prompt "Once upon a time"

`--load` sends the weights, which takes about 38 seconds. Leave it out for the next stories. Useful options: `--max-new 150`,
`--compare` (check every token against Python), `--temperature 0.8 --seed 3` (random choice on the PC, slower).

Without a board, `--fake python` uses a Python stand-in for the board.

## Tests

The simulations need Linux or WSL with Verilator (I used the OSS CAD Suite; set `OSS_ENV` to its `environment` file).
Run them one after another, from the main folder. The third uses files made by the second.

    python -X utf8 test_model.py
    bash layer/sim/run_all.sh quick
    bash story/sim/run_all.sh quick
    bash sdram/sim/run_all.sh quick
    bash sim/run_all.sh                  # engine and digit demo, needs torch and scikit-learn

Leave out `quick` on the layer and story tests for the full versions (all 512 positions). Expected values always come from the
Python model, and each test set also builds versions with bugs added on purpose, which it must catch.
The bitstream is built with `gw_sh story/build/build.tcl` (Gowin 1.9.12.03).

## The bug that simulation did not show

All simulations passed, but on the first try the board repeated the same token for ever. The numbers read back from the SDRAM were
exactly 16 times too small. The synthesis tool had merged a multiplication, a shift by 4 and an addition into one DSP block and
lost the shift. My first fix aimed at the wrong expression and changed nothing. Telling the tool to keep that signal
(`syn_keep` in [layer/rtl/rs_pipe.sv](layer/rtl/rs_pipe.sv)) solved it. More in [story/README.md](story/README.md).

## Folders

| Folder | Content |
|---|---|
| `model_int.py`, `export.py`, `model/` | integer reference model, how it was made, original weights ([docs](docs/reference-model.md)) |
| `rtl/`, `sim/`, `digits/`, `board/` | the multiply engine and a first digit-recognition demo ([docs](docs/engine.md)) |
| `sdram/` | SDRAM controller and memory test ([details](sdram/README.md)) |
| `layer/` | one transformer layer ([details](layer/README.md)) |
| `story/` | the complete model, UART protocol and PC program ([details](story/README.md)) |

## Limits

- The timing margin at 54 MHz is small, and only one board was tested, at room conditions.
- The longest memory test ran for about 2 hours without errors. There was no 24-hour test.
- The board always picks the most likely token. Random choice is done on the PC and is much slower.
- The simulations check the source code, not the output of the synthesis tool. Only the board test covers that.

## Licence and credits

My code is under the [MIT licence](LICENSE). The story model and tokenizer are by Andrej Karpathy (llama2.c, MIT); see
[THIRD_PARTY.md](THIRD_PARTY.md).
