#!/bin/bash
# lint.sh - verilator --lint-only -Wall on every module of the layer design. Prints warnings only; exit 1 if there are any.
# Waiver: -Wno-UNUSEDPARAM, because the package layer_pkg holds the constants of the whole design and every module uses only some.
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
R=layer/rtl
ALL="rs_pipe div_seq rom_sync norm_unit rope_unit silu_unit resid_add ew_prod softmax_unit aram xram layer_core"
rc=0
for t in ${@:-$ALL}; do
  [ "$t" = layer_top ] && continue
  [ -f $R/$t.sv ] || continue
  files="$R/layer_pkg.sv $R/layer_params_pkg.sv"
  for m in $ALL engine rescale; do
    if [ "$m" = engine ] || [ "$m" = rescale ]; then f=rtl/$m.sv; else f=$R/$m.sv; fi
    [ -f $f ] && files="$files $f"
  done
  out=$(verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM --top-module $t $files 2>&1)
  if echo "$out" | grep -q "%Warning\|%Error"; then echo "== $t"; echo "$out" | head -${LINES_MAX:-40}; rc=1; fi
done
# board top (needs the SDRAM controller and the simulation PLL)
if [ -z "$1" ] || [ "$1" = layer_top ]; then
  files="sdram/sim/sdram_pll_sim.sv sdram/rtl/sdram_ctrl.sv $R/layer_pkg.sv $R/layer_params_pkg.sv"
  for m in $ALL engine rescale; do if [ "$m" = engine ] || [ "$m" = rescale ]; then f=rtl/$m.sv; else f=$R/$m.sv; fi; [ -f $f ] && files="$files $f"; done
  out=$(verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM --top-module layer_top $files $R/layer_top.sv 2>&1)
  if echo "$out" | grep -q "%Warning\|%Error"; then echo "== layer_top"; echo "$out" | head -${LINES_MAX:-40}; rc=1; fi
fi
exit $rc
