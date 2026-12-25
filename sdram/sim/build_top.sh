#!/bin/bash
# build_top.sh <builddir> [extra verilator flags]   builds the bit-level test of sdram_top (dynamic phase on, so the phase command can be tested)
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
B=$1; shift
verilator --cc --exe --build -j "$(nproc)" -O3 -Wall -Wno-DECLFILENAME --pins-inout-enables -GDYN_PHASE=1 -CFLAGS "-O2" -Mdir "$B" --top-module sdram_top "$@" \
  sdram/sim/sdram_pll_sim.sv sdram/rtl/sdram_top.sv sdram/rtl/sdram_sys.sv sdram/rtl/sdram_ctrl.sv sdram/rtl/mem_test.sv board/rtl/uart_rx.sv board/rtl/uart_tx.sv \
  sdram/sim/tb_top.cpp -o tb_top > "$B.log" 2>&1 || { tail -30 "$B.log"; exit 1; }
