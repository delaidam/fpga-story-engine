#!/bin/bash
# build_unit.sh <name> <builddir> [extra verilator flags]   builds layer/sim/tb_<name>.sv + .cpp with the RTL it needs
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
N=$1; B=$2; shift 2
R=layer/rtl
RTL="$R/layer_pkg.sv $R/layer_params_pkg.sv $R/rom_sync.sv $R/rs_pipe.sv $R/div_seq.sv $R/norm_unit.sv $R/rope_unit.sv $R/silu_unit.sv $R/resid_add.sv $R/ew_prod.sv $R/softmax_unit.sv"
verilator --cc --exe --build -j 4 -O2 -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM -Wno-fatal -CFLAGS "-O2" -Mdir "$B" --top-module tb_$N "$@" \
  $RTL layer/sim/tb_$N.sv layer/sim/tb_$N.cpp -o tb_$N > "$B.log" 2>&1 || { tail -30 "$B.log"; exit 1; }
