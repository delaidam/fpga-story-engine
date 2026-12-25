#!/bin/bash
# run_all.sh [quick]   builds and runs every test of the layer; exits non-zero when anything fails.
# Needs Verilator (oss-cad-suite) and a Python with numpy (PY, default "python"). Scratch builds go to $TMPB (default /tmp/lay_all).
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
PY=${PY:-python}
if ! $PY -c "import numpy" 2>/dev/null; then PY=python.exe; fi
TMPB=${TMPB:-/tmp/lay_all}; mkdir -p "$TMPB"
Q=0; [ "$1" = quick ] && Q=1
# many steps run in the background, where a shell variable would be lost, so results are counted from a file
RES=$TMPB/results.txt; : > "$RES"
ok()  { echo "PASS  $1" | tee -a "$RES"; }
bad() { echo "FAIL  $1" | tee -a "$RES"; }
# step <name> <command...>: runs, logs, counts
step() { local name=$1; shift; if "$@" > "$TMPB/$name.log" 2>&1; then ok "$name: $(grep -m1 -i 'mismatch\|pass\|ok' "$TMPB/$name.log" | cut -c1-170)"; else bad "$name (see $TMPB/$name.log)"; tail -3 "$TMPB/$name.log"; fi; }
mustfail() { local name=$1; shift; if "$@" > "$TMPB/$name.log" 2>&1; then bad "$name was NOT caught"; elif ! grep -q FAIL "$TMPB/$name.log"; then bad "$name did not run (no comparison in the log)"; else ok "$name caught: $(grep -m1 FAIL "$TMPB/$name.log" | cut -c1-120)"; fi; }
V=layer/build/vec
if [ $Q = 1 ]; then NP=40; NPL=12; else NP=512; NPL=64; fi
GOOD=' 0 mismatches, 0 missing, 0 bad positions'
chk() { grep -q "$GOOD" "$1" && ! grep -q 'FAIL' "$1"; }   # chk <file>

echo "== generate tables, text and vectors"
step gen_tables $PY layer/gen/gen.py tables
step gen_text   $PY layer/gen/gen.py text
if [ $Q = 1 ]; then step gen_units $PY layer/gen/gen.py units quick; else step gen_units $PY layer/gen/gen.py units; fi
for l in 0 1 2 3 4; do step gen_trace$l $PY layer/gen/gen.py trace $l $NP & done; wait
step gen_stress $PY layer/gen/gen.py stress

echo "== lint"
if bash layer/sim/lint.sh > "$TMPB/lint.log" 2>&1 && [ ! -s "$TMPB/lint.log" ]; then ok "lint -Wall clean (only UNUSEDPARAM waived: the shared package holds constants for the whole design)"; else bad "lint"; head -20 "$TMPB/lint.log"; fi

echo "== unit tests"
for u in rs div norm softmax rope silu ew; do
  ( bash layer/sim/build_unit.sh $u $TMPB/u_$u && $TMPB/u_$u/tb_$u > $TMPB/u_$u.run 2>&1; echo $? > $TMPB/u_$u.rc ) > /dev/null 2>&1 &
done; wait
for u in rs div norm softmax rope silu ew; do
  if [ "$(cat $TMPB/u_$u.rc)" = 0 ]; then ok "unit $u: $(tail -1 $TMPB/u_$u.run | cut -c1-170)"; else bad "unit $u"; tail -3 $TMPB/u_$u.run 2>/dev/null; fi
done

echo "== layer tests, ideal memory"
bash layer/sim/build_layer.sh $TMPB/ideal > /dev/null 2>&1 || bad "build ideal"
IT() { local name=$1; shift; $TMPB/ideal/tb_layer "$@" > $TMPB/$name.out 2>&1; if chk $TMPB/$name.out; then ok "$name: $(head -1 $TMPB/$name.out | cut -c1-150)"; else bad "$name"; head -3 $TMPB/$name.out; fi; }
for l in 0 1 2 3 4; do IT ideal_L${l}_${NP}pos layer=$l npos=$NP & done; wait
IT stalls layer=2 npos=$NPL stall=140 seed=5
for r in 50 400 1500 2700 5000 9000 20000; do IT reset_at_$r layer=0 npos=8 reset_pos=5 reset_at=$r stall=30; done

echo "== extreme (saturation) tests"
MEMDIR=layer/build/stress_mem  bash layer/sim/build_layer.sh $TMPB/stress  > /dev/null 2>&1 || bad "build stress"
MEMDIR=layer/build/stress2_mem bash layer/sim/build_layer.sh $TMPB/stress2 > /dev/null 2>&1 || bad "build stress2"
XT() { local name=$1 exe=$2; shift 2; $exe "$@" > $TMPB/$name.out 2>&1; if chk $TMPB/$name.out; then ok "$name: $(head -1 $TMPB/$name.out | cut -c1-150)"; else bad "$name"; head -3 $TMPB/$name.out; fi; }
for l in 0 1; do XT stress_L$l $TMPB/stress/tb_layer layer=$l npos=24 file=$V/trace_stress_L$l.bin image=layer/build/stress_mem/sdram_image.bin; done
XT stress2_L0 $TMPB/stress2/tb_layer layer=0 npos=16 file=$V/trace_stress2_L0.bin image=layer/build/stress2_mem/sdram_image.bin

echo "== negative controls (each must be caught)"
for b in RS_ROUND ROPE_SIGN KV_OFF SM_NOROUND STALE_KV_ODD; do bash layer/sim/build_layer.sh $TMPB/bug_$b -DBUG_$b > /dev/null 2>&1 & done
MEMDIR=layer/build/stress_mem bash layer/sim/build_layer.sh $TMPB/bug_NOSAT_RES -DBUG_NOSAT_RES > /dev/null 2>&1 &
wait
for b in RS_ROUND ROPE_SIGN KV_OFF SM_NOROUND STALE_KV_ODD; do mustfail bug_$b $TMPB/bug_$b/tb_layer layer=0 npos=40; done
# the residual saturation only matters when the sum leaves 16 bits, so this control runs on the extreme input
mustfail bug_NOSAT_RES $TMPB/bug_NOSAT_RES/tb_layer layer=0 npos=24 file=$V/trace_stress_L0.bin image=layer/build/stress_mem/sdram_image.bin

echo "== layer tests with the real SDRAM controller and the memory model (phase 6, board delays)"
bash layer/sim/build_layer_sdram.sh $TMPB/sdram > /dev/null 2>&1 || bad "build sdram"
ST() { local name=$1; shift; $TMPB/sdram/tb_layer "$@" > $TMPB/$name.out 2>&1; if chk $TMPB/$name.out && grep -q ' 0 violations' $TMPB/$name.out; then ok "$name: $(grep -m1 'positions' $TMPB/$name.out | cut -c1-150)"; else bad "$name"; head -3 $TMPB/$name.out; fi; }
ST sdram_L0_${NP}pos layer=0 npos=$NP &
for l in 1 2 3 4; do ST sdram_L${l}_${NPL}pos layer=$l npos=$NPL & done
ST sdram_stalls layer=0 npos=24 stall=120 seed=2 &
wait
echo "== cycles per layer (real SDRAM, layer 0)"; grep CYCLES $TMPB/sdram_L0_${NP}pos.out | cut -c1-200

echo
PASSES=$(grep -c '^PASS' "$RES"); FAILS=$(grep -c '^FAIL' "$RES"); EXPECT=45
echo "RESULT: $PASSES passed, $FAILS failed, $EXPECT expected"
[ "$FAILS" = 0 ] && [ "$PASSES" = $EXPECT ]
