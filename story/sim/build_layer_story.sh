#!/bin/bash
# build_layer_story.sh <builddir> ideal|sdram [extra verilator flags]
# The existing layer test benches and trace comparison (layer/sim, read only), with story_core in place of layer_core. The token-mode
# ports of story_core are tied off, so this shows that the copy still computes every layer bit for bit as before.
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
B=$1; K=$2; shift; shift
mkdir -p "$B.pkg"
sed "s#layer/build/mem/#story/build/mem/#" layer/rtl/layer_pkg.sv > "$B.pkg/layer_pkg.sv"
T="layer_core u_core (\\n      .tstart(1'b0), .tok(9'd0), .lg_raddr(9'd0), .tdone(), .amax(), .lg_rdata(),"
R=layer/rtl; S=story/rtl
RTL="$B.pkg/layer_pkg.sv $R/layer_params_pkg.sv $S/story_params_pkg.sv $R/rom_sync.sv $R/rs_pipe.sv $R/div_seq.sv $R/norm_unit.sv $R/rope_unit.sv $R/silu_unit.sv $R/resid_add.sv $R/ew_prod.sv $R/softmax_unit.sv $R/aram.sv $R/xram.sv rtl/rescale.sv rtl/engine.sv $S/argmax_unit.sv $S/story_core.sv"
if [ "$K" = ideal ]; then
  sed "s#layer_core u_core (#story_core u_core (.tstart(1'b0), .tok(9'd0), .lg_raddr(9'd0), .tdone(), .amax(), .lg_rdata(),#" layer/sim/tb_layer.sv > "$B.pkg/tb_layer.sv"
  verilator --cc --exe --build -j 4 -O2 -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM -Wno-fatal -CFLAGS "-O2 -I$ROOT/layer/sim" -Mdir "$B" --top-module tb_layer "$@" \
    $RTL layer/sim/mem_ideal.sv "$B.pkg/tb_layer.sv" layer/sim/tb_layer.cpp -o tb_layer > "$B.log" 2>&1 || { tail -30 "$B.log"; exit 1; }
else
  sed "s#layer_core u_core (#story_core u_core (.tstart(1'b0), .tok(9'd0), .lg_raddr(9'd0), .tdone(), .amax(), .lg_rdata(),#" layer/sim/tb_layer_sdram.sv > "$B.pkg/tb_layer_sdram.sv"
  verilator --cc --exe --build -j 4 -O2 -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM -Wno-fatal -CFLAGS "-O2 -DSDRAM -I$ROOT/sdram/sim -I$ROOT/layer/sim" -Mdir "$B" --top-module tb_layer_sdram "$@" \
    sdram/sim/sdram_pll_sim.sv sdram/rtl/sdram_ctrl.sv $RTL "$B.pkg/tb_layer_sdram.sv" layer/sim/tb_layer.cpp -o tb_layer > "$B.log" 2>&1 || { tail -30 "$B.log"; exit 1; }
fi
