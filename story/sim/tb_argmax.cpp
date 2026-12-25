// argmax_unit against numpy argmax: ties go to the lowest index. Vectors from story/gen/gen.py (line: n values, then the index).
#include "Vtb_argmax.h"
#include "verilated.h"
#include "tbutil.h"
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  const char* f = argc > 1 && argv[1][0] != '+' ? argv[1] : "story/build/vec/argmax.txt";
  auto L = read_lines(f); Vtb_argmax* d = new Vtb_argmax; d->clk = 0; d->clr = 0; d->v = 0; d->idx = 0; d->val = 0; d->eval();
  auto tk = [&]() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); };
  long nv = 0, elems = 0, ties = 0;
  for (auto& l : L) {
    size_t n = l.size() - 1; ll want = l[n];
    d->clr = 1; d->v = 0; tk(); d->clr = 0;
    ll best = l[0]; for (size_t i = 0; i < n; i++) best = l[i] > best ? l[i] : best;
    int cnt = 0; for (size_t i = 0; i < n; i++) cnt += (l[i] == best); if (cnt > 1) ties++;
    for (size_t i = 0; i < n; i++) { d->v = 1; d->idx = (int)i; d->val = (uint64_t)l[i] & 0xFFFFFFFFFFull; tk(); elems++; }
    d->v = 0; tk();
    CHECK((ll)d->best_idx == want, "vector %ld: RTL %d expected %lld (n=%zu)", nv, (int)d->best_idx, want, n);
    ll bv = sext((ll)d->best_val, 40); CHECK(bv == best, "vector %ld: best value %lld expected %lld", nv, bv, best);
    nv++;
  }
  printf("argmax: %ld vectors (%ld with ties for the maximum), %ld elements, %ld mismatches\n", nv, ties, elems, g_fails);
  delete d; return g_fails ? 1 : 0;
}
