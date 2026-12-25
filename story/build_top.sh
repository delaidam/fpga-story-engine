#!/bin/bash
# build_top.sh <builddir> <baud> [extra verilator flags]   bit-level test of story_top (UART pins and SDRAM pins on the model)
ROOT=$(cd "$(dirname "$0")/.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
B=$1; BAUD=$2; shift; shift
mkdir -p "$B.pkg"; sed "s#layer/build/mem/#story/build/mem/#" layer/rtl/layer_pkg.sv > "$B.pkg/layer_pkg.sv"
R=layer/rtl; S=story/rtl
RTL="$B.pkg/layer_pkg.sv $R/layer_params_pkg.sv $S/story_params_pkg.sv $R/rom_sync.sv $R/rs_pipe.sv $R/div_seq.sv $R/norm_unit.sv $R/rope_unit.sv $R/silu_unit.sv $R/resid_add.sv $R/ew_prod.sv $R/softmax_unit.sv $R/aram.sv $R/xram.sv rtl/rescale.sv rtl/engine.sv $S/argmax_unit.sv $S/crc32_word.sv $S/story_core.sv $S/story_engine.sv"
verilator --cc --exe --build -j 4 -O2 -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM -Wno-fatal --pins-inout-enables -GBAUD=$BAUD -CFLAGS "-O2 -I$ROOT/sdram/sim" -Mdir "$B" --top-module story_top "$@" \
  sdram/sim/sdram_pll_sim.sv sdram/rtl/sdram_ctrl.sv board/rtl/uart_rx.sv board/rtl/uart_tx.sv $RTL $S/story_sys.sv $S/story_top.sv story/sim/tb_story_top.cpp -o tb_story_top > "$B.log" 2>&1 || { tail -30 "$B.log"; exit 1; }
