// div_seq against exact integer division (lines of div.txt: num den quotient).
#include "Vtb_div.h"
#include "tbutil.h"
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto L = read_lines(argc > 1 ? argv[1] : "layer/build/vec/div.txt");
  Vtb_div* d = new Vtb_div;
  auto tick = [&]() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); };
  d->rst = 1; d->start = 0; d->num = 0; d->den = 1; for (int i = 0; i < 4; i++) tick(); d->rst = 0; tick();
  long bad = 0, maxlat = 0, minlat = 99;
  for (auto& e : L) {
    d->num = (uint64_t)e[0]; d->den = (uint32_t)e[1]; d->start = 1; tick(); d->start = 0;
    long lat = 1; bool got = false;
    d->num = rnd64() & 0xFFFFFFFFFFULL; d->den = rnd64() | 1;               // inputs after start are ignored
    for (int k = 0; k < 40 && !got; k++) { tick(); lat++; if (d->done) { got = true; CHECK((ll)d->q == e[2], "num=%lld den=%lld got %u expected %lld", e[0], e[1], (unsigned)d->q, e[2]); if ((ll)d->q != e[2]) bad++; } }
    CHECK(got, "no done for num=%lld den=%lld", e[0], e[1]);
    if (lat > maxlat) maxlat = lat; if (lat < minlat) minlat = lat;
    tick();
  }
  printf("div_seq: %zu divisions, %ld mismatches, latency %ld..%ld clocks\n", L.size(), bad, minlat, maxlat);
  return g_fails ? 1 : 0;
}
