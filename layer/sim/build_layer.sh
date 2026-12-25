#!/bin/bash
# build_layer.sh <builddir> [extra verilator flags]   ideal-memory layer test bench (e.g. -DBUG_KV_OFF for a negative control)
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
B=$1; shift
R=layer/rtl
PKG=$R/layer_pkg.sv
if [ -n "$MEMDIR" ]; then mkdir -p "$B.pkg"; sed "s#layer/build/mem/#$MEMDIR/#" $R/layer_pkg.sv > "$B.pkg/layer_pkg.sv"; PKG="$B.pkg/layer_pkg.sv"; fi
RTL="$PKG $R/layer_params_pkg.sv $R/rom_sync.sv $R/rs_pipe.sv $R/div_seq.sv $R/norm_unit.sv $R/rope_unit.sv $R/silu_unit.sv $R/resid_add.sv $R/ew_prod.sv $R/softmax_unit.sv $R/aram.sv $R/xram.sv rtl/rescale.sv rtl/engine.sv $R/layer_core.sv"

verilator --cc --exe --build -j 4 -O2 -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM -Wno-fatal -CFLAGS "-O2" -Mdir "$B" --top-module tb_layer "$@" \
  $RTL layer/sim/mem_ideal.sv layer/sim/tb_layer.sv layer/sim/tb_layer.cpp -o tb_layer > "$B.log" 2>&1 || { tail -30 "$B.log"; exit 1; }
