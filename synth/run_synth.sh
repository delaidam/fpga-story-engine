#!/bin/bash
# Synthesis and place-and-route only (no bitstream). Run in WSL from anywhere:  bash synth/run_synth.sh
# For each design: Yosys synth_gowin (read_slang), then nextpnr-himbaechel, GW2AR-LV18QN88C8/I7, 3 seeds. Results in synth/out/summary.txt.
set -u -o pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); cd "$ROOT" || exit 1
source "${OSS_ENV:-$HOME/oss-cad-suite/environment}" > /dev/null 2>&1
OUT=synth/out; mkdir -p $OUT; SUM=$OUT/summary.txt; : > $SUM
FREQ=${FREQ:-150}
printf 'IO_LOC "clk" 4;\nIO_PORT "clk" IO_TYPE=LVCMOS33;\nIO_LOC "din" 25;\nIO_LOC "sel" 26;\nIO_LOC "dout" 27;\n' > $OUT/pins.cst
SRC="rtl/rescale.sv rtl/engine.sv rtl/digit_top.sv"
FAIL=0

# 1. module alone (no harness): cell counts after synthesis
for top in engine digit_top; do
  yosys -m slang -q -l $OUT/$top.alone.ys.log -p "read_slang -I rtl -I digits $SRC --top $top; synth_gowin -top $top -family gw2a -json $OUT/$top.alone.json; tee -o $OUT/$top.alone.stat stat" > /dev/null 2> $OUT/$top.alone.err || { echo "yosys failed for $top alone"; FAIL=1; }
done

# 2. with harness: synthesis, then 3 seeds of place and route
for d in engine digit; do
  yosys -m slang -q -l $OUT/$d.ys.log -p "read_slang -I rtl -I digits $SRC synth/harness_$d.sv --top harness_$d; synth_gowin -top harness_$d -family gw2a -json $OUT/$d.json; tee -o $OUT/$d.stat stat" > /dev/null 2> $OUT/$d.err || { echo "yosys failed for $d"; FAIL=1; continue; }
  for S in 1 2 3; do
    timeout 900 nextpnr-himbaechel --json $OUT/$d.json --write $OUT/$d.s$S.pnr.json --device GW2AR-LV18QN88C8/I7 --vopt family=GW2A-18C --vopt cst=$OUT/pins.cst --freq $FREQ --seed $S --timing-allow-fail > $OUT/$d.s$S.pnr.log 2>&1 || { echo "pnr failed $d seed $S"; FAIL=1; }
  done
done

# 3. summary
{
for top in engine digit_top; do
  echo "== $top alone (Yosys, before place and route)"; grep -E "^ +[0-9]+ +(LUT[1-4]|ALU|DFF[A-Z]*|MULT[0-9A-Z]*|SP[A-Z0-9]*|SDP[A-Z0-9]*|DPB|RAM16SDP4|pADD[0-9A-Z]*|IBUF|OBUF|MUX2_LUT[0-9]|\\$_[A-Z0-9_]+_) *$|cells$" $OUT/$top.alone.stat | head -30
done
for d in engine digit; do
  echo "== harness_$d (nextpnr, 3 seeds)"
  for S in 1 2 3; do
    L=$OUT/$d.s$S.pnr.log
    echo "seed $S: $(grep -E 'Max frequency for clock' $L | tail -1 | sed 's/.*Max frequency for clock//')"
  done
  grep -E "LUT4:|ALU:|DFF:|DFFE:|DFFR:|DFFC:|MULT|BSRAM|RAM16SDP4|IBUF|OBUF" $OUT/$d.s1.pnr.log | sed -n 1,16p
done
} >> $SUM
# 4. the design must not have been optimised away: multipliers, block RAM (digit) and a sensible LUT count must be present
chk() {  # $1 log, $2 label, $3 min LUT4, $4 min MULT18X18, $5 min BSRAM
  local l m b
  l=$(grep -E 'LUT4: ' $1 | tail -1 | sed 's/.*LUT4: *\([0-9]*\)\/.*/\1/'); m=$(grep -E ' MULT18X18: ' $1 | tail -1 | sed 's/.*MULT18X18: *\([0-9]*\)\/.*/\1/')
  b=$(grep -E ' BSRAM: ' $1 | tail -1 | sed 's/.*BSRAM: *\([0-9]*\)\/.*/\1/')
  if [ "${l:-0}" -ge $3 ] && [ "${m:-0}" -ge $4 ] && [ "${b:-0}" -ge $5 ]; then echo "check $2: LUT4 $l, MULT18X18 $m, BSRAM $b -> real design present" >> $SUM
  else echo "check $2: LUT4 ${l:-?}, MULT18X18 ${m:-?}, BSRAM ${b:-?} -> TOO SMALL, design may be optimised away" >> $SUM; FAIL=1; fi
}
chk $OUT/engine.s1.pnr.log engine 300 4 0
chk $OUT/digit.s1.pnr.log digit 300 4 1
cat $SUM; exit $FAIL
