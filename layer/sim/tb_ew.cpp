// resid_add and ew_prod against sat() and rs() of model_int.py. Lines: R x t expected | P a b sh expected.
#include "Vtb_ew.h"
#include "tbutil.h"
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  const char* path = argc > 1 ? argv[1] : "layer/build/vec/ew.txt";
  FILE* f = fopen(path, "r"); if (!f) { printf("FAIL: %s\n", path); return 2; }
  struct Row { char k; ll v[4]; }; std::vector<Row> R, Pp; char buf[256];
  while (fgets(buf, 256, f)) { Row r; r.k = buf[0]; char* p = buf + 2; int n = 0; for (;;) { char* e; ll x = strtoll(p, &e, 10); if (e == p) break; r.v[n++] = x; p = e; } (r.k == 'R' ? R : Pp).push_back(r); }
  fclose(f);
  Vtb_ew* d = new Vtb_ew;
  auto tick = [&]() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); };
  d->rst = 1; d->r_v = 0; d->p_v = 0; for (int i = 0; i < 4; i++) tick(); d->rst = 0;
  size_t ir = 0, ip = 0, gr = 0, gp = 0; long bad = 0;
  while (gr < R.size() || gp < Pp.size()) {
    bool fr = ir < R.size() && (rnd64() % 4 != 0), fp = ip < Pp.size() && (rnd64() % 4 != 0);
    d->r_v = fr; d->p_v = fp;
    if (fr) { d->r_x = R[ir].v[0] & 0xFFFF; d->r_t = R[ir].v[1] & 0x1FFFF; ir++; } else { d->r_x = rnd64(); d->r_t = rnd64(); }
    if (fp) { d->p_a = Pp[ip].v[0] & 0xFFFF; d->p_b = Pp[ip].v[1] & 0xFFFF; d->p_sh = (int)Pp[ip].v[2]; ip++; } else { d->p_a = rnd64(); d->p_b = rnd64(); d->p_sh = 12; }
    tick();
    if (d->r_ov) { if (sext(d->r_y, 16) != R[gr].v[2]) { bad++; CHECK(0, "resid x %lld t %lld: got %d expected %lld", R[gr].v[0], R[gr].v[1], (int)sext(d->r_y,16), R[gr].v[2]); } gr++; }
    if (d->p_ov) { if (sext(d->p_y, 16) != Pp[gp].v[3]) { bad++; CHECK(0, "prod a %lld b %lld sh %lld: got %d expected %lld", Pp[gp].v[0], Pp[gp].v[1], Pp[gp].v[2], (int)sext(d->p_y,16), Pp[gp].v[3]); } gp++; }
  }
  printf("resid_add: %zu, ew_prod: %zu vectors, %ld mismatches\n", R.size(), Pp.size(), bad);
  return g_fails ? 1 : 0;
}
