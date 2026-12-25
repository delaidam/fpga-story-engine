#!/bin/bash
# build_unit.sh <builddir> argmax|core [extra verilator flags]   unit test benches: argmax_unit alone, or story_core with the ideal memory
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
B=$1; K=$2; shift; shift
mkdir -p "$B.pkg"; sed "s#layer/build/mem/#story/build/mem/#" layer/rtl/layer_pkg.sv > "$B.pkg/layer_pkg.sv"
R=layer/rtl; S=story/rtl
if [ "$K" = argmax ]; then
  verilator --cc --exe --build -j 4 -O2 -Wall -Wno-DECLFILENAME -Wno-fatal -CFLAGS "-O2 -I$ROOT/layer/sim" -Mdir "$B" --top-module tb_argmax "$@" \
    $S/argmax_unit.sv story/sim/tb_argmax.sv story/sim/tb_argmax.cpp -o tb_argmax > "$B.log" 2>&1 || { tail -30 "$B.log"; exit 1; }
else
  RTL="$B.pkg/layer_pkg.sv $R/layer_params_pkg.sv $S/story_params_pkg.sv $R/rom_sync.sv $R/rs_pipe.sv $R/div_seq.sv $R/norm_unit.sv $R/rope_unit.sv $R/silu_unit.sv $R/resid_add.sv $R/ew_prod.sv $R/softmax_unit.sv $R/aram.sv $R/xram.sv rtl/rescale.sv rtl/engine.sv $S/argmax_unit.sv $S/story_core.sv"
  verilator --cc --exe --build -j 4 -O2 -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM -Wno-fatal -CFLAGS "-O2 -I$ROOT/layer/sim" -Mdir "$B" --top-module tb_unit "$@" \
    $RTL layer/sim/mem_ideal.sv story/sim/tb_unit.sv story/sim/tb_unit.cpp -o tb_unit > "$B.log" 2>&1 || { tail -30 "$B.log"; exit 1; }
fi
