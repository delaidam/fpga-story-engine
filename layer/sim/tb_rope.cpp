// rope_unit against IntModel.rope: lines of rope.txt are  pos pair sh a b a' b'  (all 512 positions, 4 pairs, random and extreme values).
#include "Vtb_rope.h"
#include "tbutil.h"
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto L = read_lines(argc > 1 ? argv[1] : "layer/build/vec/rope.txt");
  Vtb_rope* d = new Vtb_rope;
  auto tick = [&]() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); };
  d->rst = 1; d->in_v = 0; for (int i = 0; i < 4; i++) tick(); d->rst = 0;
  size_t i = 0, got = 0; long bad = 0; bool seen[512][4] = {};
  for (long c = 0; got < L.size(); c++) {
    bool feed = i < L.size() && (rnd64() % 6 != 0);
    if (feed) { auto& e = L[i]; d->in_v = 1; d->pos = e[0]; d->pair = e[1]; d->sh = (int)e[2] & 0x7F; d->a = e[3] & 0xFFFF; d->b = e[4] & 0xFFFF; seen[e[0]][e[1]] = true; i++; }
    else { d->in_v = 0; d->pos = rnd64() & 511; d->pair = rnd64() & 3; d->a = rnd64(); d->b = rnd64(); d->sh = 14; }
    tick();
    if (d->out_v) {
      auto& e = L[got];
      ll oa = sext(d->oa, 16), ob = sext(d->ob, 16);
      if (oa != e[5] || ob != e[6]) { bad++; CHECK(0, "line %zu pos %lld pair %lld a %lld b %lld: got %d %d expected %lld %lld", got, e[0], e[1], e[3], e[4], (int)oa, (int)ob, e[5], e[6]); }
      got++;
    }
    if (c > 100000000) { printf("FAIL: timeout\n"); return 1; }
  }
  long cov = 0; for (int p = 0; p < 512; p++) for (int j = 0; j < 4; j++) cov += seen[p][j];
  CHECK(cov == 2048, "only %ld of 2048 (position, pair) table entries were exercised", cov);
  printf("rope_unit: %zu pairs, %ld of 2048 table entries, %ld mismatches\n", L.size(), cov, bad);
  return g_fails ? 1 : 0;
}
