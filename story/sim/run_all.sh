#!/bin/bash
# run_all.sh [quick|full]   all simulation checks of the story engine, run in parallel (at most JOBS, default 6).
# Every job appends one line "PASS name" or "FAIL name" to story/build/results.txt. At the end the lines are counted: the run is
# good only if the number of PASS lines is exactly the number of jobs of this mode and there is no FAIL line. A job that does not run
# or crashes writes nothing, so it makes the count too small and the run fails.
#   quick : short versions (a few minutes)      full : everything, including the 512-position runs (about 20 minutes)
#   BREAK=1 ./run_all.sh quick : one expected value of the argmax test is changed on purpose; the run must then exit non-zero.
# Run it from WSL (Verilator is there). Needs numpy in python3, or python.exe through WSL interop.
MODE=${1:-full}; JOBS=${JOBS:-6}
ROOT=$(cd "$(dirname "$0")/../.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
W=/tmp/story_ra; mkdir -p "$W" story/build/vec; RES=story/build/results.txt; : > "$RES"
S=story/sim; V=story/build/vec
export PYTHONUTF8=1 WSLENV=PYTHONUTF8:$WSLENV
PY=${PY:-python3}; $PY -c "import numpy" 2> /dev/null || PY=python.exe
[ -f story/build/mem/sdram_image.bin ] || $PY story/gen/gen.py tables > "$W/gen_tables.log" 2>&1
for s in greedy200 pA pB pC pD pE pF pG; do [ -f $V/story_$s.bin ] || $PY story/gen/gen.py story $s > "$W/gen_$s.log" 2>&1; done
[ -f $V/steps.bin ] || $PY story/gen/gen.py steps > "$W/gen_steps.log" 2>&1
[ -f $V/argmax.txt ] || $PY story/gen/gen.py units > "$W/gen_units.log" 2>&1

# job NAME REGEX CMD...   : run CMD, log to $W/NAME.log, PASS only if exit code 0 and REGEX is found in the log
job() { local n=$1 re=$2; shift; shift
  if "$@" > "$W/$n.log" 2>&1 && grep -Eq "$re" "$W/$n.log"; then echo "PASS $n" >> "$RES"; else echo "FAIL $n" >> "$RES"; fi; }
# neg NAME BUILDCMD RUNCMD : a negative control. It passes only if the build with the bug in it is caught by a real comparison:
# the run must exit non-zero and print a FAIL line that names a mismatch (not a missing program).
neg() { local n=$1 b=$2 r=$3
  if ! eval "$b" > "$W/$n.build.log" 2>&1; then echo "FAIL $n (build)" >> "$RES"; return; fi
  eval "$r" > "$W/$n.log" 2>&1; local rc=$?
  if [ $rc -ne 0 ] && grep -Eq "^FAIL: .*(RTL|expected)" "$W/$n.log"; then echo "PASS $n (bug caught)" >> "$RES"; else echo "FAIL $n (bug NOT caught, rc=$rc)" >> "$RES"; fi; }

E1='RESULT: events=[0-9]+ tokens=[0-9]+ logit_values=[0-9]+ checks=[0-9]+ mismatches=0 violations=0'
eng() { bash $S/build_eng.sh /tmp/story_ra/eng_$1 "${@:2}"; }

j_lint()     { LINES_MAX=20 bash $S/lint.sh && echo 'lint clean'; }
j_argmax()   { bash $S/build_unit.sh $W/ua argmax && f=$V/argmax.txt
  if [ -n "$BREAK" ]; then sed '1s/ [0-9-]*\r\?$/ 999/' $V/argmax.txt > $W/argmax_broken.txt; f=$W/argmax_broken.txt; fi
  $W/ua/tb_argmax $f; }
j_unitcore() { bash $S/build_unit.sh $W/uc core && $W/uc/tb_unit mode=fnorm file=$V/fnorm.txt && $W/uc/tb_unit mode=emb file=$V/emb.txt; }
j_layers()   { bash $S/build_layer_story.sh $W/li ideal && for l in 0 1 2 3 4; do $W/li/tb_layer layer=$l npos=$1 image=story/build/mem/sdram_image.bin > $W/ll_$1.txt 2>&1 || { cat $W/ll_$1.txt; return 1; }; cat $W/ll_$1.txt; grep -Eq ": $1 positions .* 0 mismatches, 0 missing, 0 bad positions" $W/ll_$1.txt || return 1; ! grep -E "[1-9][0-9]* violations" $W/ll_$1.txt || return 1; done; echo "all layers good"; }
j_layers_s() { bash $S/build_layer_story.sh $W/ls sdram && for l in $2; do $W/ls/tb_layer layer=$l npos=$1 image=story/build/mem/sdram_image.bin > $W/ll_$1.txt 2>&1 || { cat $W/ll_$1.txt; return 1; }; cat $W/ll_$1.txt; grep -Eq ": $1 positions .* 0 mismatches, 0 missing, 0 bad positions" $W/ll_$1.txt || return 1; ! grep -E "[1-9][0-9]* violations" $W/ll_$1.txt || return 1; done; echo "all layers good"; }
j_story()    { bash $S/build_eng.sh $W/eng && $W/eng/tb_story_eng mode=story file=$1 "${@:2}"; }
j_steps()    { bash $S/build_eng.sh $W/eng_s && $W/eng_s/tb_story_eng mode=steps file=$V/steps.bin cycfile=$W/steps.cyc; }
j_top()      { bash story/build_top.sh $W/top$2 $1 && $W/top$2/tb_story_top mode=$3 cpb=$4 tokfile=$W/top_tok$2.txt; }
j_host()     { $PY story/host/test_host.py; }

export -f job neg eng j_lint j_argmax j_unitcore j_layers j_layers_s j_story j_steps j_top j_host
export PYTHONUTF8 W RES S V PY BREAK ROOT E1 OSS_ENV

L=()   # list of command lines, one job each
add() { L+=("$*"); }
if [ "$MODE" = quick ]; then
  add "job lint 'lint clean' j_lint"
  add "job unit_argmax 'argmax: [0-9]+ vectors .* 0 mismatches' j_argmax"
  add "job unit_final_norm_and_embedding 'emb: 512 vectors.* 0 mismatches' j_unitcore"
  add "job layers_ideal_0to4 'all layers good' j_layers 12"
  add "job layer0_sdram 'all layers good' j_layers_s 6 0"
  add "job story_pA \"events=60 tokens=60 .* mismatches=0 violations=0\" j_story $V/story_pA.bin"
  add "job story_pD_then_pB \"events=100 tokens=100 .* mismatches=0 violations=0\" j_story $V/story_pD.bin,$V/story_pB.bin"
  add "job story_pA_random_waits \"events=60 tokens=60 .* mismatches=0 violations=0\" j_story $V/story_pA.bin stall=60"
  add "job story_abort_then_new \"abort: story stopped with reason 4\" j_story $V/story_pA.bin,$V/story_pD.bin abort_after=5"
  add "job top_uart_115200_short \"RESULT: sections=4 checks=14 failures=0 framing_errors=0 violations=0\" j_top 115200 115 short 469"
  add "job host_python_standin \"host tests: [0-9]+ passed, 0 failed\" j_host"
else
  add "job lint 'lint clean' j_lint"
  add "job unit_argmax 'argmax: [0-9]+ vectors .* 0 mismatches' j_argmax"
  add "job unit_final_norm_and_embedding 'emb: 512 vectors.* 0 mismatches' j_unitcore"
  add "job layers_ideal_0to4 'all layers good' j_layers 512"
  add "job layers_sdram_0to4 'all layers good' j_layers_s 40 '0 1 2 3 4'"
  add "job story_greedy200 \"events=200 tokens=200 .* mismatches=0 violations=0\" j_story $V/story_greedy200.bin tokfile=$W/g200.tok"
  add "job story_pA \"events=60 tokens=60 .* mismatches=0 violations=0\" j_story $V/story_pA.bin"
  add "job story_pB \"events=60 tokens=60 .* mismatches=0 violations=0\" j_story $V/story_pB.bin"
  add "job story_pC_pD_back_to_back \"events=100 tokens=100 .* mismatches=0 violations=0\" j_story $V/story_pC.bin,$V/story_pD.bin"
  add "job story_pA_random_waits \"events=60 tokens=60 .* mismatches=0 violations=0\" j_story $V/story_pA.bin stall=60"
  add "job story_pE_end_token \"events=1 tokens=1 .* mismatches=0 violations=0\" j_story $V/story_pE.bin"
  add "job story_pF_rule_off \"events=4 tokens=4 .* mismatches=0 violations=0\" j_story $V/story_pF.bin"
  add "job story_pG_position_511 \"events=5 tokens=5 .* mismatches=0 violations=0\" j_story $V/story_pG.bin"
  add "job story_abort_then_new \"abort: story stopped with reason 4\" j_story $V/story_pA.bin,$V/story_pD.bin abort_after=5"
  add "job steps_512_positions \"events=512 tokens=512 .* mismatches=0 violations=0\" j_steps"
  add "job top_uart_115200_short \"RESULT: sections=4 checks=14 failures=0 framing_errors=0 violations=0\" j_top 115200 115 short 469"
  add "job top_uart_full_image \"RESULT: sections=11 checks=[0-9]+ failures=0 framing_errors=0 violations=0\" j_top 6750000 full full 8"
  add "job host_python_standin \"host tests: [0-9]+ passed, 0 failed\" j_host"
fi
# negative controls: each bug is built in on its own and must be caught by a comparison
add "neg bug_tie_rule_last 'bash $S/build_unit.sh \$W/ub argmax -DBUG_TIE_LAST' '\$W/ub/tb_argmax $V/argmax.txt'"
for b in POS_NOINC NO_FINAL_NORM PREV_TOKEN LOGIT_SHIFT; do
  add "neg bug_$b 'bash $S/build_eng.sh \$W/bug_$b -DBUG_$b' 'timeout 600 \$W/bug_$b/tb_story_eng mode=story file=$V/story_pA.bin'"
done

printf '%s\n' "${L[@]}" > "$W/joblist.txt"
N=${#L[@]}
echo "run_all: mode $MODE, $N jobs, up to $JOBS at a time"
printf '%s\n' "${L[@]}" | xargs -d '\n' -P "$JOBS" -I{} bash -c {}
P=$(grep -c '^PASS' "$RES"); F=$(grep -c '^FAIL' "$RES")
sort "$RES" | sed 's/^/  /'
echo "run_all: $P passed, $F failed, $N expected"
if [ "$P" -eq "$N" ] && [ "$F" -eq 0 ]; then echo "run_all: ALL GOOD"; exit 0; fi
echo "run_all: NOT GOOD"; exit 1
