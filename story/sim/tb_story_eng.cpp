// Bit-exact test of the story engine with the real SDRAM controller and the C++ memory model (phase 6, board delays).
// Usage: tb_story_eng mode=story file=a.bin[,b.bin...]   run the stories one after another without reset, compare tokens, positions,
//                                                         stop reasons and all 512 logits of every token with the model
//        tb_story_eng mode=steps file=steps.bin           single steps for positions 0..511: argmax every step, logits where logged
//   options: stall=0..255 (random wait states), image=..., cycfile=out.txt (clocks of every step), tokfile=out.txt (tokens),
//            abort_after=N (story mode: send abort after N events, then check that a new story still runs)
// Expected files are written by story/gen/gen.py from model_int.py.
#include "Vtb_story_eng.h"
#include "verilated.h"
#include "sdram_model.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <deque>
#include <string>
#include <vector>
#include <chrono>
typedef long long ll;
static Vtb_story_eng* d;
static SdramModel M;
static double TICK_PS = 0, INS_PS = 0, now_ps = 0; static uint64_t tickn = 0; static long cyc = 0;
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
static ll sx(ll v, int bits) { ll m = 1LL << (bits - 1); v &= (1LL << bits) - 1; return (v ^ m) - m; }
static ll bad = 0, cmp_tok = 0, cmp_logit = 0, cmp_misc = 0, nev_total = 0;
static std::vector<std::string> split(const std::string& s) { std::vector<std::string> o; size_t p = 0; while (p <= s.size()) { size_t q = s.find(',', p); if (q == std::string::npos) q = s.size(); o.push_back(s.substr(p, q - p)); p = q + 1; } return o; }
static std::vector<int64_t> load(const std::string& f) {
  FILE* fp = fopen(f.c_str(), "rb"); if (!fp) { printf("FAIL: cannot open %s\n", f.c_str()); exit(2); }
  fseek(fp, 0, SEEK_END); long n = ftell(fp); fseek(fp, 0, SEEK_SET);
  std::vector<int64_t> v(n / 8); if (fread(v.data(), 8, v.size(), fp) != v.size()) exit(2); fclose(fp); return v;
}
#define CHK(c, ...) do { cmp_misc++; if (!(c)) { bad++; if (bad <= 20) { printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); } } } while (0)
static FILE* cycf = nullptr; static FILE* tokf = nullptr;
static void pulse_done() { d->ev_done = 1; tick(); d->ev_done = 0; }
static bool wait_event(long limit) {
  for (long i = 0; i < limit; i++) { tick(); if (d->ev_valid) return true; }
  return false;
}
static void read_logits(const int64_t* exp, const char* what, int tokn) {
  for (int i = 0; i < 512; i++) {
    d->lg_raddr = i; tick(); tick();
    ll v = sx(d->lg_rdata, 32); cmp_logit++;
    if (v != exp[i]) { bad++; if (bad <= 20) printf("FAIL: %s %d logit %d RTL %lld model %lld\n", what, tokn, i, v, (ll)exp[i]); }
  }
}
static void run_story(const std::string& file, int abort_after) {
  auto e = load(file); size_t p = 0;
  int np = (int)e[p++], mx = (int)e[p++], stop = (int)e[p++], nev = (int)e[p++];
  std::vector<int> prompt; for (int i = 0; i < np; i++) prompt.push_back((int)e[p++]);
  for (int i = 0; i < np; i++) { d->pw_we = 1; d->pw_addr = i; d->pw_data = prompt[i]; tick(); }
  d->pw_we = 0; d->n_prompt = np; d->max_new = mx; d->stop_end = stop;
  d->cmd_story = 1; tick(); d->cmd_story = 0;
  printf("story %s: prompt %d tokens, max_new %d, stop_end %d, %d events expected\n", file.c_str(), np, mx, stop, nev);
  int k = 0; bool finished = false;
  while (!finished) {
    if (!wait_event(3000000000L)) { printf("FAIL: timeout waiting for event %d\n", k); bad++; return; }
    ll kind = d->ev_kind, tok = d->ev_tok, pos = d->ev_pos, reason = d->ev_reason, ck = d->ev_clk, tt = d->ev_tot;
    if (k >= nev) { printf("FAIL: more events than expected\n"); bad++; return; }
    const int64_t* x = &e[p + (size_t)k * 515];
    CHK(kind == 1, "event %d kind %lld", k, kind);
    CHK(tok == x[0], "event %d token RTL %lld model %lld", k, tok, (ll)x[0]); cmp_tok++;
    CHK(pos == x[1], "event %d position RTL %lld model %lld", k, pos, (ll)x[1]);
    ll want_reason = (abort_after > 0 && k >= abort_after) ? 4 : (ll)x[2];     // after an abort the story ends at the next token boundary with reason 4
    CHK(reason == want_reason, "event %d reason RTL %lld expected %lld", k, reason, want_reason);
    CHK(ck > 1000 && tt >= ck, "event %d clock counters %lld %lld", k, ck, tt);
    if (cycf) fprintf(cycf, "%lld %lld %lld\n", (ll)x[1], ck, tt);
    if (tokf) fprintf(tokf, "%lld\n", tok);
    read_logits(x + 3, "token", k);
    nev_total++;
    pulse_done(); k++;
    if (bad > 20) { printf("FAIL: stopping after %lld mismatches\n", bad); return; }
    if (abort_after > 0 && k == abort_after) { d->cmd_abort = 1; tick(); d->cmd_abort = 0; }
    if (reason != 0) finished = true;
    if (abort_after > 0 && k == abort_after + 1 && reason == 4) { printf("abort: story stopped with reason 4 after %d events\n", k); finished = true; k = nev; }
  }
  CHK(k == nev, "events %d expected %d", k, nev);
  for (int i = 0; i < 20; i++) tick();
  CHK(!d->running, "engine still running after the story");
}
static void run_steps(const std::string& file) {
  auto e = load(file); size_t p = 0; int n = (int)e[p++];
  std::vector<int> tk(n), am(n); for (int i = 0; i < n; i++) tk[i] = (int)e[p++]; for (int i = 0; i < n; i++) am[i] = (int)e[p++];
  int nl = (int)e[p++]; std::vector<std::pair<int, const int64_t*>> lg;
  for (int i = 0; i < nl; i++) { int pos = (int)e[p]; lg.push_back({pos, &e[p + 1]}); p += 513; }
  size_t li = 0;
  for (int pos = 0; pos < n; pos++) {
    d->step_tok = tk[pos]; d->step_pos = pos; d->cmd_step = 1; tick(); d->cmd_step = 0;
    if (!wait_event(6000000)) { printf("FAIL: timeout at position %d\n", pos); bad++; return; }
    ll kind = d->ev_kind, tok = d->ev_tok, ps = d->ev_pos, ck = d->ev_clk;
    CHK(kind == 3, "pos %d kind %lld", pos, kind);
    CHK(tok == am[pos], "pos %d argmax RTL %lld model %d", pos, tok, am[pos]); cmp_tok++;
    CHK(ps == pos, "pos %d event position %lld", pos, ps);
    if (cycf) fprintf(cycf, "%d %lld %lld\n", pos, ck, (ll)d->ev_tot);
    if (li < lg.size() && lg[li].first == pos) { read_logits(lg[li].second, "step", pos); li++; }
    nev_total++;
    pulse_done();
    if (pos % 64 == 0) { printf("  step %d done (%ld clocks so far, %lld mismatches)\n", pos, cyc, bad); fflush(stdout); }
    if (bad > 50) return;
  }
  CHK(li == lg.size(), "not all logged positions were compared");
}
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string mode = "story", file, image = "story/build/mem/sdram_image.bin", cycfile, tokfile; int stall = 0, abort_after = 0;
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i]; size_t q = a.find('='); if (q == std::string::npos) continue;
    std::string k = a.substr(0, q), v = a.substr(q + 1);
    if (k == "mode") mode = v; else if (k == "file") file = v; else if (k == "image") image = v; else if (k == "stall") stall = atoi(v.c_str());
    else if (k == "cycfile") cycfile = v; else if (k == "tokfile") tokfile = v; else if (k == "abort_after") abort_after = atoi(v.c_str());
  }
  d = new Vtb_story_eng;
  TICK_PS = 1e12 / (54e6 * 16.0); M.period_ps = 16 * TICK_PS; M.exp_cl = 2;
  M.tco_min = 0.2; M.tco_max = 0.5; M.tSU = 0.5; M.tH = 0.3; M.tOH = 5.75; M.tLZ = 5.75; M.tAC = 5.8; M.tHZ = 5.8; M.din_min = 0.4; M.din_max = 0.6; INS_PS = 0;
  d->clk_in = 0; d->dq_in = 0; d->rst = 1; d->cmd_story = 0; d->cmd_step = 0; d->cmd_abort = 0; d->pw_we = 0; d->ev_done = 0; d->lg_raddr = 0;
  d->n_prompt = 1; d->max_new = 1; d->stop_end = 1; d->step_tok = 0; d->step_pos = 0; d->stall_p = 0;
  d->eval();
  if (!cycfile.empty()) cycf = fopen(cycfile.c_str(), "w");
  if (!tokfile.empty()) tokf = fopen(tokfile.c_str(), "w");
  for (int i = 0; i < 8; i++) tick();
  d->rst = 0; tick();
  {
    FILE* f = fopen(image.c_str(), "rb"); if (!f) { printf("FAIL: no image %s\n", image.c_str()); return 2; }
    std::vector<uint32_t> w(1 << 20); size_t n = fread(w.data(), 4, w.size(), f); fclose(f);
    for (size_t i = 0; i < n; i++) M.backdoor_write((uint32_t)i, w[i]);
    for (uint32_t a = 65536; a < 147456; a++) M.backdoor_write(a, 0xA5A5A5A5u ^ (a * 2654435761u));   // K/V area: garbage on purpose, must not matter
    while (!d->init_done) tick();
    printf("memory initialised after %ld clocks, %zu image words\n", cyc, n);
  }
  d->stall_p = stall;
  auto T0 = std::chrono::steady_clock::now();
  if (mode == "story") { for (auto& f : split(file)) run_story(f, abort_after); }
  else if (mode == "steps") run_steps(file);
  double sec = std::chrono::duration<double>(std::chrono::steady_clock::now() - T0).count();
  M.report("story engine");
  if (M.total_viol) { printf("FAIL: the memory model counted %ld violations\n", M.total_viol); bad++; }
  printf("RESULT: events=%lld tokens=%lld logit_values=%lld checks=%lld mismatches=%lld violations=%ld clocks=%ld time=%.0fs\n",
         nev_total, cmp_tok, cmp_logit, cmp_misc, bad, M.total_viol, cyc, sec);
  if (cycf) fclose(cycf); if (tokf) fclose(tokf);
  delete d;
  return bad ? 1 : 0;
}
