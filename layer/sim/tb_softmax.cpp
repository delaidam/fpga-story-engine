// softmax_unit against IntModel.softmax: lines of softmax.txt are  n sh_d score[n] E[n] Z p[n].
#include "Vtb_softmax.h"
#include "tbutil.h"
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto L = read_lines(argc > 1 ? argv[1] : "layer/build/vec/softmax.txt");
  Vtb_softmax* d = new Vtb_softmax;
  auto tick = [&]() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); };
  d->rst = 1; d->start = 0; d->s1_v = 0; d->s2_v = 0; d->div_start = 0; d->pr_addr = 0; d->s_data = 0; d->sh_d = 8;
  for (int i = 0; i < 4; i++) tick(); d->rst = 0; tick();
  long bad = 0, elems = 0, maxc = 0;
  std::vector<ll> E, P; ll Z;
  for (size_t t = 0; t < L.size(); t++) {
    auto& e = L[t]; int n = (int)e[0];
    E.assign(n, -1); P.assign(n, -1); Z = -1; std::vector<int> ec(n, 0), pc(n, 0);
    auto mon = [&]() {
      if (d->tr_v) {
        int k = d->tr_k, ix = d->tr_idx;
        if (k == 0 && ix < n) { E[ix] = d->tr_val; ec[ix]++; }
        else if (k == 1) Z = d->tr_val;
        else if (k == 2 && ix < n) { P[ix] = d->tr_val; pc[ix]++; }
      }
    };
    d->sh_d = (int)e[1]; d->start = 1; tick(); d->start = 0;
    long c = 0;
    for (int pass = 1; pass <= 2; pass++) {
      for (int i = 0; i < n;) {
        bool feed = (rnd64() % 5) != 0;
        d->s1_v = feed && pass == 1; d->s2_v = feed && pass == 2;
        d->s_data = feed ? ((uint64_t)e[2 + i] & ((1ULL << 40) - 1)) : (rnd64() & ((1ULL << 40) - 1));
        tick(); c++; mon();
        if (feed) i++;
      }
      d->s1_v = 0; d->s2_v = 0;
      if (pass == 1) { tick(); tick(); }
    }
    int w = 0; while (!d->pipe_idle && w < 100) { tick(); mon(); w++; c++; }
    for (int i = 0; i < 3; i++) { tick(); mon(); c++; }
    d->div_start = 1; tick(); c++; mon(); d->div_start = 0;
    bool done = false;
    for (int w2 = 0; w2 < 20 * n + 100 && !done; w2++) { tick(); c++; mon(); if (d->div_done) done = true; }
    tick(); mon();
    // read p through the read port
    std::vector<ll> pr(n, -1);
    for (int a = 0; a < (n + 1) / 2; a++) {
      d->pr_addr = a; tick(); tick();
      if (2 * a < n) pr[2 * a] = d->pr_e; if (2 * a + 1 < n) pr[2 * a + 1] = d->pr_o;
    }
    if (c > maxc) maxc = c;
    bool ok = done && Z == e[2 + 2 * n];
    for (int i = 0; i < n; i++) ok = ok && ec[i] == 1 && pc[i] == 1 && E[i] == e[2 + n + i] && P[i] == e[3 + 2 * n + i] && pr[i] == e[3 + 2 * n + i];
    if (!ok) {
      bad++;
      CHECK(0, "vector %zu (n %d sh %lld): done=%d Z got %lld expected %lld", t, n, e[1], (int)done, Z, e[2 + 2 * n]);
      for (int i = 0; i < n && g_fails < 20; i++) if (E[i] != e[2 + n + i] || P[i] != e[3 + 2 * n + i] || pr[i] != e[3 + 2 * n + i]) { printf("   idx %d E %lld/%lld p %lld/%lld port %lld\n", i, E[i], e[2 + n + i], P[i], e[3 + 2 * n + i], pr[i]); break; }
    }
    elems += n;
  }
  printf("softmax_unit: %zu vectors, %ld elements, %ld mismatching vectors, up to %ld clocks per vector\n", L.size(), elems, bad, maxc);
  return g_fails ? 1 : 0;
}
