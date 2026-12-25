// rs_pipe against model_int.rs: every line of rs.txt is "a s e0 e1 e2 e3 e4". Pipeline results must come in order, 3 clocks after the input.
#include "Vtb_rs.h"
#include "tbutil.h"
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto L = read_lines(argc > 1 ? argv[1] : "layer/build/vec/rs.txt");
  Vtb_rs* d = new Vtb_rs;
  auto tick = [&]() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); };
  d->rst = 1; d->v_in = 0; d->a = 0; d->s = 0; for (int i = 0; i < 4; i++) tick(); d->rst = 0;
  size_t i = 0, got = 0; long bad = 0;
  for (long c = 0; got < L.size(); c++) {
    bool feed = i < L.size() && (rnd64() % 8 != 0);                  // random bubbles
    if (feed) { d->v_in = 1; d->a = (uint64_t)L[i][0] & ((1ULL << 40) - 1); d->s = (int)L[i][1] & 0x7F; i++; } else { d->v_in = 0; d->a = rnd64(); d->s = rnd64() & 0x7F; }
    tick();
    if (d->v_out) {
      auto& e = L[got];
      ll y[5] = {sext(d->y0, 16), sext(d->y1, 17), sext(d->y2, 15), (ll)d->y3, (ll)d->y4};
      for (int k = 0; k < 5; k++) if (y[k] != e[2 + k]) { bad++; CHECK(0, "line %zu a=%lld s=%lld cfg %d: got %lld expected %lld", got, e[0], e[1], k, y[k], e[2 + k]); }
      got++;
    }
    if (c > 100000000) { printf("FAIL: timeout\n"); return 1; }
  }
  printf("rs_pipe: %zu inputs x 5 configurations, %ld mismatches\n", L.size(), bad);
  return g_fails ? 1 : 0;
}
