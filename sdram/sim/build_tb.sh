#!/bin/bash
# build_tb.sh <builddir> [extra verilator flags, e.g. -DBUG_TRCD -GCLK_HZ=81000000 -GCL=3]
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
B=$1; shift
verilator --cc --exe --build -j "$(nproc)" -O3 -Wall -Wno-DECLFILENAME -CFLAGS "-O2" -Mdir "$B" --top-module tb_core "$@" \
  sdram/sim/sdram_pll_sim.sv sdram/sim/tb_core.sv sdram/rtl/sdram_ctrl.sv sdram/rtl/mem_test.sv rtl/rescale.sv rtl/engine.sv sdram/sim/tb_core.cpp -o tb_core > "$B.log" 2>&1 || { tail -30 "$B.log"; exit 1; }
