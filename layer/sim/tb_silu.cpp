// silu_unit against IntModel.silu over the whole 16-bit input range (-32767..32767) for shifts 0..4 (the model uses 1). Lines: sh g expected.
#include "Vtb_silu.h"
#include "tbutil.h"
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto L = read_lines(argc > 1 ? argv[1] : "layer/build/vec/silu.txt");
  Vtb_silu* d = new Vtb_silu;
  auto tick = [&]() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); };
  d->rst = 1; d->in_v = 0; for (int i = 0; i < 4; i++) tick(); d->rst = 0;
  size_t i = 0, got = 0; long bad = 0;
  for (long c = 0; got < L.size(); c++) {
    bool feed = i < L.size() && (rnd64() % 16 != 0);
    if (feed) { d->in_v = 1; d->g = L[i][1] & 0xFFFF; d->sh = (int)L[i][0]; i++; } else { d->in_v = 0; d->g = rnd64(); d->sh = 1; }
    tick();
    if (d->out_v) {
      auto& e = L[got];
      ll oa = sext(d->out_a, 16);
      if (oa != e[2]) { bad++; CHECK(0, "sh %lld g %lld: got %d expected %lld", e[0], e[1], (int)oa, e[2]); }
      got++;
    }
    if (c > 100000000) { printf("FAIL: timeout\n"); return 1; }
  }
  printf("silu_unit: %zu inputs (65535 values x 5 shifts), %ld mismatches\n", L.size(), bad);
  return g_fails ? 1 : 0;
}
