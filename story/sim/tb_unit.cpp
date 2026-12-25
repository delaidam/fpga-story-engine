// final norm alone (layer 5 entry) and embedding load alone (layer 6 entry) of story_core against model_int.py.
//   tb_unit mode=fnorm file=fnorm.txt : line = x[64] ss n[64] h[64]        tb_unit mode=emb file=emb.txt : line = token x0[64]
#include "Vtb_unit.h"
#include "verilated.h"
#include "tbutil.h"
static Vtb_unit* d;
static void tk() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); }
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string mode = "fnorm", file, image = "story/build/mem/sdram_image.bin";
  for (int i = 1; i < argc; i++) { std::string a = argv[i]; size_t q = a.find('='); if (q == std::string::npos) continue; std::string k = a.substr(0, q), v = a.substr(q + 1);
    if (k == "mode") mode = v; else if (k == "file") file = v; else if (k == "image") image = v; }
  auto L = read_lines(file.c_str());
  d = new Vtb_unit; d->clk = 0; d->rst = 1; d->ld_we = 0; d->x_we = 0; d->start = 0; d->layer = 0; d->tok = 0; d->x_raddr = 0; d->eval();
  for (int i = 0; i < 6; i++) tk(); d->rst = 0; tk();
  { FILE* f = fopen(image.c_str(), "rb"); if (!f) { printf("FAIL: no image\n"); return 2; } std::vector<uint32_t> w(1 << 20); size_t n = fread(w.data(), 4, w.size(), f); fclose(f);
    for (size_t i = 0; i < n; i++) { d->ld_we = 1; d->ld_addr = (uint32_t)i; d->ld_data = w[i]; tk(); } d->ld_we = 0; }
  long nv = 0, vals = 0, cycles = 0;
  for (auto& l : L) {
    if (mode == "fnorm") {
      for (int i = 0; i < 64; i++) { d->x_we = 1; d->x_waddr = i; d->x_wdata = l[i] & 0xFFFF; tk(); } d->x_we = 0;
      ll ss = l[64]; const ll* n = &l[65]; const ll* h = &l[65 + 64];
      std::vector<char> sn(64, 0), sh(64, 0); bool ssok = false;
      d->layer = 5; d->start = 1; tk(); d->start = 0; long c = 0;
      while (true) {
        tk(); c++;
        if ((d->tr_v >> 1) & 1) { uint64_t t = d->tr_c1; int id = (t >> 53) & 31, idx = (t >> 40) & 0x1FFF; ll val = sext((ll)(t & 0xFFFFFFFFFFull), 40);
          if (id == 16) { CHECK(val == ss, "vector %ld: ss RTL %lld model %lld", nv, val, ss); ssok = true; vals++; }
          else if (id == 17) { CHECK(idx < 64 && val == n[idx], "vector %ld: n[%d] RTL %lld model %lld", nv, idx, val, idx < 64 ? n[idx] : 0LL); if (idx < 64) sn[idx] = 1; vals++; } }
        if ((d->tr_v >> 2) & 1) { uint64_t t = d->tr_c2; int id = (t >> 53) & 31, idx = (t >> 40) & 0x1FFF; ll val = sext((ll)(t & 0xFFFFFFFFFFull), 40);
          CHECK(id == 18 && idx < 64 && val == h[idx], "vector %ld: h[%d] RTL %lld model %lld", nv, idx, val, idx < 64 ? h[idx] : 0LL); if (idx < 64) sh[idx] = 1; vals++; }
        if (d->done) break;
        if (c > 2000) { CHECK(false, "vector %ld: timeout", nv); break; }
      }
      cycles += c; for (int i = 0; i < 4; i++) tk();
      bool all = ssok; for (int i = 0; i < 64; i++) all = all && sn[i] && sh[i]; CHECK(all, "vector %ld: some outputs were never produced", nv);
    } else {
      d->tok = (int)l[0]; d->layer = 6; d->start = 1; tk(); d->start = 0; long c = 0;
      while (!d->done && c < 5000) { tk(); c++; } CHECK(d->done, "token %lld: timeout", l[0]); cycles += c;
      for (int i = 0; i < 4; i++) tk();
      for (int i = 0; i < 64; i++) { d->x_raddr = i; tk(); tk(); ll v = sext(d->x_rdata, 16); CHECK(v == l[1 + i], "token %lld x[%d] RTL %lld model %lld", l[0], i, v, l[1 + i]); vals++; }
    }
    nv++;
  }
  printf("%s: %ld vectors, %ld values compared, %ld mismatches, %.0f clocks per vector\n", mode.c_str(), nv, vals, g_fails, nv ? (double)cycles / nv : 0.0);
  delete d; return g_fails ? 1 : 0;
}
