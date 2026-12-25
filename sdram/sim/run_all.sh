#!/bin/bash
# run_all.sh - runs every check of the SDRAM controller and exits non-zero if anything fails.
# Usage: bash sdram/sim/run_all.sh [quick]        "quick" skips the 8 MB test and the Gowin builds (a few minutes saved)
# Needs: Verilator (OSS_ENV or the default path below), the Windows Python with numpy for the weight vectors, Gowin gw_sh for the build.
# Logs of every step go to $WORK (default /tmp/sdram_run), only summaries are printed.
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
WORK=${WORK:-/tmp/sdram_run}; mkdir -p "$WORK"
PYWIN=${PYWIN:-python.exe}
GWSH=${GWSH:-/mnt/c/Gowin/Gowin_V1.9.12.04_x64/IDE/bin/gw_sh.exe}
QUICK=0; [ "$1" = quick ] && QUICK=1
FAILS=0; PASSES=0
ok()  { PASSES=$((PASSES+1)); printf "  PASS  %s\n" "$1"; }
bad() { FAILS=$((FAILS+1));   printf "  FAIL  %s   (log: %s)\n" "$1" "$2"; }
# step <name> <expect: 0 pass | 1 must fail> <cmd...>   (output to $WORK/<name>.log)
step() { local n=$1 e=$2; shift 2; "$@" > "$WORK/$n.log" 2>&1; local r=$?
  if [ "$e" = 0 ]; then [ $r = 0 ] && ok "$n" || bad "$n" "$WORK/$n.log"; else [ $r != 0 ] && ok "$n (failure detected as required)" || bad "$n (the injected fault was NOT caught)" "$WORK/$n.log"; fi; }
BT=sdram/sim/build_tb.sh

echo "== lint"
bash sdram/lint.sh > "$WORK/lint.log" 2>&1
if grep -q "%Warning\|%Error" "$WORK/lint.log"; then bad "lint (warnings or errors)" "$WORK/lint.log"; else ok "lint: controller, memory test, UART handler and top are clean with -Wall"; fi

echo "== weight vectors from the integer model"
step gen_weights 0 "$PYWIN" sdram/sim/gen_weights.py

echo "== builds"
step build_base 0 bash $BT $WORK/base
step build_top  0 bash sdram/sim/build_top.sh $WORK/top
for b in TRCD NOREF COL_CROSS MASK EARLY; do step build_bug_$b 0 bash $BT $WORK/bug_$b -DBUG_$b -Wno-UNUSEDSIGNAL; done
TB=$WORK/base/tb_core

echo "== functional tests (54 MHz, CL 2)"
for t in quick basic boundaries random reset refresh bandwidth engine; do step t_$t 0 $TB $t; done
step t_random_seeds 0 bash -c "for s in 11 22 33 44 55; do $TB random seed=\$s words=60000 || exit 1; done"
step t_engine_stall 0 $TB engine

echo "== phase / clock-delay window (the pass band must contain the default phase 4 at 2.5 ns)"
step t_window 0 bash -c "for ins in 1 2 3 4 5; do $TB quick phase=4 ins=\$ins words=3000 || exit 1; done"

echo "== delays fitted to the board: the phase sweep measured there must be reproduced"
step build_late 0 bash $BT $WORK/late -GCAP_LATE=1
# old capture position (one clock later): fails at phases 1..9 and passes at 11..15, as measured; new position: passes at 1..9
step t_board_new 0 bash -c "for p in 1 2 3 4 5 6 7 8 9; do $TB quick phase=\$p delays=board words=3000 || exit 1; done"
step t_board_old_pass 0 bash -c "for p in 11 12 13 14 15; do $WORK/late/tb_core quick phase=\$p delays=board words=3000 || exit 1; done"
step t_board_old_fail 0 bash -c "for p in 1 2 3 4 5 6 7 8 9; do $WORK/late/tb_core quick phase=\$p delays=board words=3000 && exit 1; done; exit 0"
step t_board_random 0 $TB random phase=5 delays=board
step t_board_engine 0 $TB engine phase=5 delays=board

echo "== negative controls: every injected controller bug must be caught"
step nc_trcd      1 $WORK/bug_TRCD/tb_core quick
step nc_colcross  1 $WORK/bug_COL_CROSS/tb_core quick
step nc_mask      1 $WORK/bug_MASK/tb_core quick
step nc_early     1 $WORK/bug_EARLY/tb_core quick
step nc_noref     1 $WORK/bug_NOREF/tb_core refresh ms=70

echo "== memory faults: the memory test must report them (the run passes only when the error counter is non-zero)"
step f_stuck 0 $TB memtest nblk=1024 pat=31 fault=stuck
step f_alias 0 $TB memtest nblk=1024 pat=31 fault=alias
step f_clean 0 $TB memtest nblk=256 pat=31 wait=2

echo "== bit-level UART test of sdram_top"
step top_clean 0 $WORK/top/tb_top
step top_stuck 0 $WORK/top/tb_top fault=stuck

if [ $QUICK = 0 ]; then
  echo "== full 8 MB memory test, all five patterns, with retention wait (about half a minute)"
  step memtest_full 0 $TB memtest nblk=8192 pat=31 wait=100
fi

if [ $QUICK = 0 ] && [ -x "$GWSH" ]; then
  echo "== Gowin synthesis, place and route (no programmer, no serial port is touched)"
  for o in 1 2 3; do step gw_p$o 0 bash -c "cd $ROOT && PLACE_OPT=$o TAG=p$o $GWSH sdram/build/build.tcl"; done
  for o in 1 2 3; do
    TR=sdram/build/out_p$o/sdram_top/impl/pnr/sdram_top.tr
    if [ -f $TR ] && grep -q "Setup Violated Endpoints>:0" $TR; then ok "timing met with place option $o: $(grep 'CLKOUT.default_gen_clk   54' $TR | head -1 | awk '{print $(NF-2), $(NF-1)}') (54 MHz required)"; else bad "timing with place option $o" "$TR"; fi
  done
fi

echo
echo "summary: $PASSES passed, $FAILS failed   (logs in $WORK)"
[ $FAILS = 0 ]
