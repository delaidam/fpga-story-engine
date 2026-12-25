// norm_unit against IntModel.norm: lines of norm.txt are  f_out gs x[64] g[64] ss n[64] h[64]  (gsh = 12 + gs - f_out).
#include "Vtb_norm.h"
#include "tbutil.h"
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto L = read_lines(argc > 1 ? argv[1] : "layer/build/vec/norm.txt");
  Vtb_norm* d = new Vtb_norm;
  auto tick = [&]() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); };
  d->rst = 1; d->ld_we = 0; d->start = 0; for (int i = 0; i < 4; i++) tick(); d->rst = 0; tick();
  long bad = 0, maxc = 0, mismatch_vec = 0;
  for (size_t t = 0; t < L.size(); t++) {
    auto& e = L[t];
    for (int i = 0; i < 64; i++) { d->ld_we = 1; d->ld_addr = i; d->ld_x = e[2 + i] & 0xFFFF; d->ld_g = e[66 + i] & 0xFFFF; tick(); }
    d->ld_we = 0; d->gsh = 12 + (int)e[1] - (int)e[0];
    d->start = 1; tick(); d->start = 0;
    ll ss = -1; ll nn[64], hh[64]; int nc[64] = {0}, hc[64] = {0};
    for (int i = 0; i < 64; i++) nn[i] = hh[i] = 0;
    long c = 0; bool done = false;
    for (; c < 2000 && !done; c++) {
      tick();
      if (d->ss_v) ss = (ll)d->ss_val;
      if (d->n_v) { nn[d->n_idx] = sext(d->n_data, 16); nc[d->n_idx]++; }
      if (d->h_we) { hh[d->h_idx] = sext(d->h_data, 16); hc[d->h_idx]++; }
      if (d->done) done = true;
    }
    if (c > maxc) maxc = c;
    bool ok = done && ss == e[130];
    for (int i = 0; i < 64; i++) ok = ok && nc[i] == 1 && hc[i] == 1 && nn[i] == e[131 + i] && hh[i] == e[195 + i];
    if (!ok) {
      bad++;
      CHECK(0, "vector %zu (f_out %lld gs %lld): done=%d ss got %lld expected %lld", t, e[0], e[1], (int)done, ss, e[130]);
      for (int i = 0; i < 64 && g_fails < 20; i++) if (nn[i] != e[131 + i] || hh[i] != e[195 + i]) { printf("   idx %d n %lld/%lld h %lld/%lld (x %lld g %lld)\n", i, nn[i], e[131 + i], hh[i], e[195 + i], e[2 + i], e[66 + i]); break; }
    }
    for (int k = 0; k < 3; k++) tick();
  }
  printf("norm_unit: %zu vectors (random, extreme, all-zero, all-max, single non-zero), %ld mismatches, %ld clocks per vector at most\n", L.size(), bad, maxc);
  return g_fails ? 1 : 0;
}
