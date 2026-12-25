#!/bin/bash
# lint.sh - verilator --lint-only -Wall on the story modules and the board top. Prints warnings only; exit 1 if there are any.
# Waiver: -Wno-UNUSEDPARAM (the shared packages hold constants for the whole design) and -Wno-DECLFILENAME (module names differ from file names
# only for the test benches and the reused files).
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
R=layer/rtl; S=story/rtl
PK="$R/layer_pkg.sv $R/layer_params_pkg.sv $S/story_params_pkg.sv"
UN="$R/rom_sync.sv $R/rs_pipe.sv $R/div_seq.sv $R/norm_unit.sv $R/rope_unit.sv $R/silu_unit.sv $R/resid_add.sv $R/ew_prod.sv $R/softmax_unit.sv $R/aram.sv $R/xram.sv rtl/rescale.sv rtl/engine.sv"
rc=0
lint() { local top=$1; shift; out=$(verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM --top-module $top "$@" 2>&1)
  if echo "$out" | grep -q "%Warning\|%Error"; then echo "== $top"; echo "$out" | head -${LINES_MAX:-40}; rc=1; fi; }
lint argmax_unit $S/argmax_unit.sv
lint crc32_word $S/crc32_word.sv
lint story_core $PK $UN $S/argmax_unit.sv $S/story_core.sv
lint story_engine $PK $UN $S/argmax_unit.sv $S/story_core.sv $S/story_engine.sv
lint story_sys $PK $UN $S/argmax_unit.sv $S/story_core.sv $S/story_engine.sv $S/crc32_word.sv sdram/rtl/sdram_ctrl.sv board/rtl/uart_rx.sv board/rtl/uart_tx.sv $S/story_sys.sv
lint story_top sdram/sim/sdram_pll_sim.sv $PK $UN $S/argmax_unit.sv $S/story_core.sv $S/story_engine.sv $S/crc32_word.sv sdram/rtl/sdram_ctrl.sv board/rtl/uart_rx.sv board/rtl/uart_tx.sv $S/story_sys.sv $S/story_top.sv
exit $rc
