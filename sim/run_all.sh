#!/bin/bash
# Regenerates the digit network and all vectors, lints, builds, runs every simulation and the negative control.
# Exit code 0 only if everything passes (and every injected bug is caught). Run in WSL:  bash sim/run_all.sh
# Needs: the oss-cad-suite environment (verilator) and a Python with numpy, torch and scikit-learn (Windows python.exe is used if
# "python3" has no numpy; override with PYTHON=...). Scratch build files go to $BUILD (default /tmp/story_engine_build).
set -u -o pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
BUILD=${BUILD:-/tmp/story_engine_build}; mkdir -p "$BUILD"
RES=sim/results.txt; : > "$RES"
FAIL=0
say()  { echo "$*" | tee -a "$RES"; }
fail() { say "FAIL: $*"; FAIL=1; }

PY=${PYTHON:-}
if [ -z "$PY" ]; then
  for c in python.exe python.exe python3; do
    if command -v "$c" > /dev/null 2>&1 && "$c" -c "import numpy, torch, sklearn" > /dev/null 2>&1; then PY=$c; break; fi
  done
fi
[ -z "$PY" ] && { echo "no python with numpy, torch, scikit-learn found; set PYTHON=..."; exit 1; }

say "== 1. network and vectors (Python integer model)"
"$PY" -X utf8 digits/train.py > "$BUILD/train.log" 2>&1 || { tail -5 "$BUILD/train.log"; fail "train.py"; exit 1; }
say "digits: $(tail -1 "$BUILD/train.log")"
"$PY" -X utf8 sim/gen_vectors.py > "$BUILD/gen.log" 2>&1 || { tail -5 "$BUILD/gen.log"; fail "gen_vectors.py"; exit 1; }
tail -3 "$BUILD/gen.log" | while read -r l; do say "vectors: $l"; done

say "== 2. lint (verilator --lint-only -Wall, no waivers)"
for top in engine digit_top; do
  if verilator --lint-only -Wall -Irtl -Idigits --top-module $top rtl/rescale.sv rtl/engine.sv rtl/digit_top.sv > "$BUILD/lint_$top.log" 2>&1; then
    say "lint $top: clean"; else tail -15 "$BUILD/lint_$top.log"; fail "lint $top"; fi
done

JOBS=$(nproc)
build_engine() {   # $1 = build dir, rest = extra verilator flags
  local d=$1; shift
  verilator --cc --exe --build -j "$JOBS" -O2 -Wall "$@" -Mdir "$d" --top-module engine rtl/rescale.sv rtl/engine.sv sim/tb_engine.cpp -o tb_engine > "$d.log" 2>&1
}
build_digit() {
  local d=$1; shift
  verilator --cc --exe --build -j "$JOBS" -O2 -Wall -Irtl -Idigits "$@" -Mdir "$d" --top-module digit_top rtl/rescale.sv rtl/engine.sv rtl/digit_top.sv sim/tb_digit.cpp -o tb_digit > "$d.log" 2>&1
}

say "== 3. build"
build_engine "$BUILD/engine" || { tail -10 "$BUILD/engine.log"; fail "build engine"; exit 1; }
build_digit  "$BUILD/digit"  || { tail -10 "$BUILD/digit.log";  fail "build digit";  exit 1; }

say "== 4. engine against the Python vectors (modes: 0 no stalls, 1 70/70, 2 30/30, 3 sink slow, 4 source slow, 5 random bursts)"
run_eng() { "$BUILD/engine/tb_engine" "$@" 2>> "$BUILD/engine_run.err" | tee -a "$RES" | cut -c1-260; [ "${PIPESTATUS[0]}" -eq 0 ] || fail "engine $*"; }
: > "$BUILD/engine_run.err"
for m in 0 1 2 3 4 5; do run_eng sim/vec/engine_vec.txt $m $((11 + m)); done
say "== 5. real data: all matrix products of the S0 model (first token, then 8 tokens)"
for m in 0 1 5; do run_eng sim/vec/real_tok0.txt $m $((21 + m)); done
for m in 0 5; do run_eng sim/vec/real_seq8.txt $m $((31 + m)); done
tail -3 "$BUILD/engine_run.err"

say "== 6. digits: 1000 test images in RTL against the integer model"
"$BUILD/digit/tb_digit" digits/digit_vectors.txt 2> "$BUILD/digit_run.err" | tee -a "$RES"; [ "${PIPESTATUS[0]}" -eq 0 ] || { tail -3 "$BUILD/digit_run.err"; fail "digits"; }

say "== 7. negative control: every injected bug must make the testbench fail"
for bug in ROUND MASK ACC SATNEG STALL SHLEFT; do
  d="$BUILD/bug_$bug"
  if ! build_engine "$d" -DBUG_$bug -Wno-UNUSEDSIGNAL; then fail "build bug $bug"; continue; fi
  out=$("$d/tb_engine" sim/vec/engine_vec.txt 5 99 2> /dev/null); rc=$?
  line=$(echo "$out" | sed -n 's/.*dot products \([0-9]*\)\/\([0-9]*\).*mismatches \([0-9]*\), protocol errors \([0-9]*\).*/mismatches \3, protocol errors \4/p')
  if [ $rc -ne 0 ]; then say "BUG_$bug: caught ($line)"; else fail "BUG_$bug was NOT caught"; fi
done
d="$BUILD/bug_digit"
if build_digit "$d" -DBUG_ROUND -Wno-UNUSEDSIGNAL; then
  out=$("$d/tb_digit" digits/digit_vectors.txt 2> /dev/null); rc=$?
  [ $rc -ne 0 ] && say "BUG_ROUND in digit_top: caught ($(echo "$out" | sed -n 's/.*mismatch \([0-9]*\) .*/\1/p') images differ)" || fail "BUG_ROUND not caught by the digit test"
fi

say "== summary"
if [ $FAIL -eq 0 ]; then say "ALL PASSED"; else say "SOME TESTS FAILED"; fi
exit $FAIL
