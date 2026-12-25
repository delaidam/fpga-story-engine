#!/bin/bash
# Lint and simulate board_top at UART bit level. Run in WSL from anywhere:  bash board/sim/run_sim.sh [images]
set -u -o pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
BUILD=${BUILD:-/tmp/story_board_build}; mkdir -p "$BUILD"; mkdir -p board/results
SRC="rtl/rescale.sv rtl/engine.sv rtl/digit_top.sv board/rtl/uart_rx.sv board/rtl/uart_tx.sv board/rtl/board_top.sv"
verilator --lint-only -Wall -Irtl -Idigits --top-module board_top $SRC > board/results/lint.log 2>&1 && echo "lint board_top: clean" | tee board/results/sim_summary.txt || { cat board/results/lint.log; echo "LINT FAILED"; exit 1; }
verilator --cc --exe --build -j "$(nproc)" -O2 -Wall -Irtl -Idigits -GCPB=234 -Mdir "$BUILD/m" --top-module board_top $SRC board/sim/tb_board.cpp -o tb_board > "$BUILD/build.log" 2>&1 || { tail -20 "$BUILD/build.log"; exit 1; }
"$BUILD/m/tb_board" digits/digit_vectors.txt "${1:-30}" | tee -a board/results/sim_summary.txt
exit "${PIPESTATUS[0]}"
