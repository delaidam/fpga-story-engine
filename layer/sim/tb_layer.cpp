// Layer test with the ideal memory. Usage: tb_layer layer=0 npos=512 [first=0] [file=...] [stall=0..255] [seed=1] [reset_pos=P reset_at=C]
//   [image=...] [cycles=1] [x=file]
// For positions 0..npos-1 of the text: x in from the model, start, compare every trace event and x out with the model.
#ifdef SDRAM
#include "Vtb_layer_sdram.h"
#include "sdram_model.h"
typedef Vtb_layer_sdram Vtop;
#else
#include "Vtb_layer.h"
typedef Vtb_layer Vtop;
#endif
#include "verilated.h"
#include "tbutil.h"
#include "layer_check.h"
#include <cstring>
#include <string>
#include <map>
#include <chrono>
static Vtop* d;
static long cyc = 0;
#ifdef SDRAM
// master clock = 16 x system clock; the memory model sits on the SDRAM pins (same scheme as sdram/sim/tb_core.cpp)
static SdramModel M;
static double TICK_PS = 0, INS_PS = 0, now_ps = 0; static uint64_t tickn = 0;
static std::deque<double> pend; static bool prev_sd = false, prev_sys = false, sys_edge = false, have_prev = false; static Pins prevp;
static Pins read_pins() {
  Pins p; p.cke = d->sd_cke; p.cs_n = d->sd_cs_n; p.ras_n = d->sd_ras_n; p.cas_n = d->sd_cas_n; p.we_n = d->sd_we_n;
  p.dqm = d->sd_dqm; p.ba = d->sd_ba; p.addr = d->sd_addr; p.oe = d->dq_oe; p.dq = p.oe ? d->dq_out : 0;
  return p;
}
static void master_tick() {
  tickn++; now_ps = tickn * TICK_PS;
  d->clk_in ^= 1;
  d->dq_in = M.dq_at(now_ps);
  d->eval();
  Pins p = read_pins();
  if (!have_prev || !(p == prevp)) { M.launch(now_ps, p); prevp = p; have_prev = true; }
  bool sd = d->clk_sdram_o;
  if (sd && !prev_sd) pend.push_back(now_ps + INS_PS);
  prev_sd = sd;
  while (!pend.empty() && pend.front() <= now_ps) { M.edge(pend.front()); pend.pop_front(); }
  bool sys = d->clk_sys_o;
  sys_edge = sys && !prev_sys; prev_sys = sys;
}
static void tick() { do master_tick(); while (!sys_edge); cyc++; }
#else
static void tick() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); cyc++; }
#endif
static LayerExpect E;
static long ev_total = 0;
static void monitor() {
  uint64_t c[5] = {d->tr_c0, d->tr_c1, d->tr_c2, d->tr_c3, d->tr_c4};
  for (int k = 0; k < 5; k++) if ((d->tr_v >> k) & 1) {
    int id = (c[k] >> 53) & 31, idx = (c[k] >> 40) & 0x1FFF; ll val = sext40(c[k]);
    E.event(id, idx, val); ev_total++;
  }
}
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  int verbose = 0; int layer = 0, npos = 16, first = 0, stall = 0, reset_pos = -1; long reset_at = 0; long seed = 1;
  std::string file, image = "layer/build/mem/sdram_image.bin";
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i]; size_t e = a.find('='); if (e == std::string::npos) continue;
    std::string k = a.substr(0, e), v = a.substr(e + 1);
    if (k == "layer") layer = atoi(v.c_str()); else if (k == "npos") npos = atoi(v.c_str()); else if (k == "first") first = atoi(v.c_str());
    else if (k == "file") file = v; else if (k == "stall") stall = atoi(v.c_str()); else if (k == "seed") seed = atol(v.c_str());
    else if (k == "verbose") verbose = atoi(v.c_str()); else if (k == "reset_pos") reset_pos = atoi(v.c_str()); else if (k == "reset_at") reset_at = atol(v.c_str()); else if (k == "image") image = v;
  }
  if (file.empty()) file = "layer/build/vec/trace_L" + std::to_string(layer) + ".bin";
  g_rs ^= (uint64_t)seed * 0x2545F4914F6CDD1Dull;
  if (!E.load(file.c_str())) return 2;
  if (npos > E.npos) npos = (int)E.npos;
  d = new Vtop;
#ifdef SDRAM
  TICK_PS = 1e12 / (54e6 * 16.0); M.period_ps = 16 * TICK_PS; M.exp_cl = 2;
  M.tco_min = 0.2; M.tco_max = 0.5; M.tSU = 0.5; M.tH = 0.3; M.tOH = 5.75; M.tLZ = 5.75; M.tAC = 5.8; M.tHZ = 5.8; M.din_min = 0.4; M.din_max = 0.6; INS_PS = 0;
  d->clk_in = 0; d->dq_in = 0;
#else
  d->clk = 0; d->ld_we = 0;
#endif
  d->rst = 1; d->x_we = 0; d->start = 0; d->stall_p = 0; d->x_raddr = 0; d->layer = layer; d->pos = 0;
  d->eval();
  for (int i = 0; i < 8; i++) tick();
  d->rst = 0; tick();
  { // memory image
    FILE* f = fopen(image.c_str(), "rb"); if (!f) { printf("FAIL: no image %s\n", image.c_str()); return 2; }
    std::vector<uint32_t> w(1 << 20); size_t n = fread(w.data(), 4, w.size(), f); fclose(f);
#ifdef SDRAM
    for (size_t i = 0; i < n; i++) M.backdoor_write((uint32_t)i, w[i]);
    for (uint32_t a = 65536; a < 147456; a++) M.backdoor_write(a, 0);       // the K/V area is cleared once by the host (any value would do)
    while (!d->init_done) tick();
    printf("memory initialised after %ld clocks\n", cyc);
#else
    for (size_t i = 0; i < n; i++) { d->ld_we = 1; d->ld_addr = i; d->ld_data = w[i]; tick(); }
    d->ld_we = 0;
#endif
  }
  d->stall_p = stall;
  std::map<int, long> cyc_pos; long st_cyc[32] = {0}, st_beat[32] = {0}, st_wait[32] = {0};
  std::map<int, std::vector<long>> st_by_pos;
  auto T0 = std::chrono::steady_clock::now();
  int fails_pos = 0; bool did_reset = false;
  for (int pos = 0; pos < npos; pos++) {
    bool reset_this = (pos == reset_pos && !did_reset);
    for (int attempt = 0; attempt < 2; attempt++) {
      E.begin(pos);
      for (int i = 0; i < 64; i++) { d->x_we = 1; d->x_waddr = i; d->x_wdata = E.x_in(pos)[i] & 0xFFFF; tick(); }
      d->x_we = 0; d->layer = layer; d->pos = pos; d->start = 1; tick(); d->start = 0;
      long c0 = cyc; bool fin = false; bool aborted = false;
      long stc[32] = {0}, stb[32] = {0}, stw[32] = {0};
      while (!fin) {
        tick();
        monitor();
        int st = d->st_o; if (verbose) { static int ls = -1, lj = -1; if (st != ls || (int)d->js_o != lj) { printf("  cyc %ld state %d job %d busy %d\n", cyc - c0, st, (int)d->js_o, (int)d->busy); ls = st; lj = d->js_o; } }
        stc[st]++; if (d->beat_o) stb[st]++; if (d->memwait_o) stw[st]++;
        if (d->done) fin = true;
        if (reset_this && attempt == 0 && cyc - c0 == reset_at) { aborted = true; break; }
        if (cyc - c0 > 4000000) { printf("FAIL: timeout at position %d\n", pos); return 1; }
      }
      if (aborted) {              // reset in the middle of the layer, then run the same position again from scratch
        d->rst = 1; for (int i = 0; i < 3; i++) tick(); d->rst = 0; for (int i = 0; i < 3; i++) tick();
#ifdef SDRAM
        while (!d->init_done) tick();
#endif
        did_reset = true; reset_this = false;
        if (d->busy) { printf("FAIL: busy after reset\n"); return 1; }
        continue;
      }
      for (int i = 0; i < 3; i++) { tick(); monitor(); }
      // read x
      ll xo[64];
      for (int i = 0; i < 64; i++) { d->x_raddr = i; tick(); tick(); xo[i] = sext(d->x_rdata, 16); }
      bool ok = E.end();
      for (int i = 0; i < 64; i++) if (xo[i] != E.x_out()[i]) { ok = false; E.bad++; if (E.bad < 10) printf("FAIL: pos %d x out[%d] RTL %lld model %lld\n", pos, i, xo[i], (ll)E.x_out()[i]); }
      if (!ok) fails_pos++;
      cyc_pos[pos] = cyc - c0;
      std::vector<long> v(stc, stc + 32); st_by_pos[pos] = v;
      for (int s = 0; s < 32; s++) { st_cyc[s] += stc[s]; st_beat[s] += stb[s]; st_wait[s] += stw[s]; }
      break;
    }
    if (E.bad > 50) break;
  }
  double sec = std::chrono::duration<double>(std::chrono::steady_clock::now() - T0).count();
  printf("layer %d: %d positions (from 0), %lld values compared (all intermediate arrays), %lld mismatches, %lld missing, %d bad positions, %ld clocks, %.1f s\n",
         layer, npos, E.compared, E.bad, E.missing, fails_pos, cyc, sec);
  for (int p : {0, 63, 255, 511}) if (cyc_pos.count(p)) {
    printf("CYCLES pos %d total %ld", p, cyc_pos[p]);
    for (int s = 0; s < 32; s++) if (st_by_pos[p][s]) printf(" s%d=%ld", s, st_by_pos[p][s]);
    printf("\n");
  }
  printf("STATE totals (state: clocks, beats, memory wait):");
  for (int s = 0; s < 32; s++) if (st_cyc[s]) printf(" [%d: %ld %ld %ld]", s, st_cyc[s], st_beat[s], st_wait[s]);
  printf("\n");
#ifdef SDRAM
  M.report("layer test");
  if (M.total_viol) { printf("FAIL: the memory model counted %ld violations\n", M.total_viol); E.bad++; }
#endif
  delete d;
  return (E.bad || E.missing || fails_pos) ? 1 : 0;
}
