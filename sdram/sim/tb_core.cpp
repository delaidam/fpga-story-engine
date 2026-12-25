// Test bench for the SDRAM controller, the memory test and the engine connection.
// Usage: tb_core <test> [key=value ...]
//   tests: quick, random, boundaries, reset, refresh, bandwidth, memtest, engine, all
//   keys:  hz (system clock, default 54e6), cl, phase (0..15, 22.5 degree steps), ins (clock insertion delay at the memory pin, ns),
//          delays (board = pad and access delays fitted to the phase sweep measured on the board, insertion delay 0),
//          seed, nblk, pat, wait, fault (none|stuck|alias), words (random test size), expect (fail = the run must report a failure)
// Exit code 0 = every check passed (and, with expect=fail, at least one check failed).
#include "Vtb_core.h"
#include "verilated.h"
#include "sdram_model.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <deque>
#include <string>
#include <vector>
#include <fstream>
#include <sstream>
#include <chrono>
#include <algorithm>

static Vtb_core* d;
static SdramModel M;
static double F_SYS = 54e6, TICK_PS = 0, INS_PS = 2500.0;
static int CLV = 2, PHASE = 4;
static uint64_t tickn = 0;
static double now_ps = 0;
static std::deque<double> pend;
static bool prev_sd = false, prev_sys = false, sys_edge = false, have_prev = false;
static Pins prevp;
static long sys_cycles = 0;
static int fails = 0;
static uint64_t rs_ = 0x9E3779B97F4A7C15ull;
static uint64_t rnd() { rs_ ^= rs_ << 13; rs_ ^= rs_ >> 7; rs_ ^= rs_ << 17; return rs_; }
static double rnd01() { return (rnd() >> 11) * (1.0 / 9007199254740992.0); }
#define CHECK(c, ...) do { if (!(c)) { fails++; if (fails <= 25) { printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); } } } while (0)

static Pins read_pins() {
  Pins p; p.cke = d->sd_cke; p.cs_n = d->sd_cs_n; p.ras_n = d->sd_ras_n; p.cas_n = d->sd_cas_n; p.we_n = d->sd_we_n;
  p.dqm = d->sd_dqm; p.ba = d->sd_ba; p.addr = d->sd_addr; p.oe = d->dq_oe; p.dq = p.oe ? d->dq_out : 0;
  return p;
}
static void tick() {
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
  if (sys_edge) sys_cycles++;
}
static void step() { do tick(); while (!sys_edge); }
static void steps(long n) { while (n-- > 0) step(); }

// ---------------------------------------------------------------- reference memory (word address = controller address)
static std::vector<uint32_t> refd(1u << 21);
static std::vector<uint8_t> refv(1u << 21, 0);
static const uint32_t NW = 1u << 21;

struct Req { uint32_t addr; bool wr; int len; };
struct Host {
  std::deque<Req> reqs;
  std::deque<std::pair<uint32_t, uint8_t>> wq;
  std::deque<uint32_t> expq;
  std::deque<Req> wreqs;                // write requests with words still to be taken
  long consumed_in_front = 0;
  double pw = 1.0, pr = 1.0;
  bool w_hold = false;
  bool req_hs = false, w_hs = false, r_hs = false; uint32_t rd = 0;
  long words_w = 0, words_r = 0, mism = 0, extra = 0;
  void drive() {
    if (!reqs.empty()) { d->h_req_valid = 1; d->h_req_addr = reqs.front().addr; d->h_req_write = reqs.front().wr; d->h_req_len_m1 = reqs.front().len - 1; }
    else { d->h_req_valid = 0; d->h_req_addr = (uint32_t)rnd() & (NW - 1); d->h_req_write = rnd() & 1; d->h_req_len_m1 = (uint8_t)rnd(); }
    if (!wq.empty()) {
      if (!w_hold) w_hold = rnd01() < pw;
      d->h_wvalid = w_hold; d->h_wdata = wq.front().first; d->h_wmask = wq.front().second;
    } else { d->h_wvalid = 0; d->h_wdata = (uint32_t)rnd(); d->h_wmask = rnd() & 15; }
    d->h_rready = rnd01() < pr;
    d->eval();
    req_hs = d->h_req_valid && d->h_req_ready;
    w_hs = d->h_wvalid && d->h_wready;
    r_hs = d->h_rvalid && d->h_rready; rd = d->h_rdata;
  }
  void update() {
    if (req_hs) reqs.pop_front();
    if (w_hs) {
      wq.pop_front(); w_hold = false; words_w++;
      if (++consumed_in_front >= wreqs.front().len) { wreqs.pop_front(); consumed_in_front = 0; }
    }
    if (r_hs) {
      if (expq.empty()) { extra++; if (extra < 5) printf("FAIL: read data without a request\n"); }
      else { if (rd != expq.front()) { mism++; if (mism <= 5) printf("FAIL: read data %08x expected %08x (word %ld)\n", rd, expq.front(), words_r); } expq.pop_front(); words_r++; }
    }
  }
  void cycle() { drive(); step(); update(); }
  bool done() const { return reqs.empty() && wq.empty() && expq.empty() && d->idle; }
  void run_until_done(long maxc) {
    long c = 0;
    while (!done() && c < maxc) { cycle(); c++; }
    if (!done()) { fails++; printf("FAIL: timeout, %zu reqs %zu wq %zu exp left\n", reqs.size(), wq.size(), expq.size()); }
    for (int i = 0; i < 4; i++) cycle();
  }
  bool add_write(uint32_t addr, int len, int maskmode) {   // maskmode 0 full, 1 random per word, 2 mostly full
    addr &= NW - 1;
    reqs.push_back({addr, true, len}); wreqs.push_back({addr, true, len});
    for (int i = 0; i < len; i++) {
      uint32_t a = (addr + i) & (NW - 1), v = (uint32_t)rnd();
      uint8_t m = 0xF;
      if (maskmode == 1) m = rnd() & 15; else if (maskmode == 2 && (rnd() & 3) == 0) m = rnd() & 15;
      for (int b = 0; b < 4; b++) if ((m >> b) & 1) { refd[a] = (refd[a] & ~(0xFFu << (8 * b))) | (v & (0xFFu << (8 * b))); refv[a] |= (1u << b); }
      wq.push_back({v, m});
    }
    return true;
  }
  bool add_read(uint32_t addr, int len) {
    addr &= NW - 1;
    for (int i = 0; i < len; i++) if (refv[(addr + i) & (NW - 1)] != 0xF) return false;
    reqs.push_back({addr, false, len});
    for (int i = 0; i < len; i++) expq.push_back(refd[(addr + i) & (NW - 1)]);
    return true;
  }
  // a reset drops everything not yet executed; words of incomplete write requests become undefined
  void reset_drop() {
    for (size_t k = 0; k < wreqs.size(); k++)
      for (int i = 0; i < wreqs[k].len; i++) refv[(wreqs[k].addr + i) & (NW - 1)] = 0;
    reqs.clear(); wq.clear(); expq.clear(); wreqs.clear(); consumed_in_front = 0; w_hold = false;
  }
};

static void set_idle_inputs() {
  d->use_mt = 0; d->use_eng = 0; d->mt_start = 0; d->e_aw_en = 0; d->e_oready = 1; d->h_req_valid = 0; d->h_wvalid = 0; d->h_rready = 0;
  d->mt_nblk = 1; d->mt_pat = 1; d->mt_endless = 0; d->mt_wait = 0;
}
static void do_reset(int cycles = 6) { d->rst = 1; steps(cycles); d->rst = 0; }
static void wait_init(long maxc = 40000) {
  long c = 0; while (!d->init_done && c < maxc) { step(); c++; }
  CHECK(d->init_done, "controller did not finish its start-up");
  steps(4);
}
static void fill(Host& h, uint32_t base, uint32_t words) {      // fully written, in 256-word requests
  double pw = h.pw; h.pw = 1.0;
  for (uint32_t a = 0; a < words; a += 256) h.add_write(base + a, (int)std::min<uint32_t>(256, words - a), 0);
  h.run_until_done(words * 4 + 100000);
  h.pw = pw;
}
static void model_check(const char* tag) {
  M.report(tag);
  CHECK(M.total_viol == 0, "%s: the memory model counted %ld violations", tag, M.total_viol);
}

// ---------------------------------------------------------------- random traffic
static uint32_t region_pick(int r) {
  if (r == 0) return rnd() % 65536;
  if (r == 1) return NW - 65536 + rnd() % 65536;
  return (1u << 20) - 32768 + rnd() % 65536;
}
static int len_pick() {
  double u = rnd01();
  if (u < 0.10) return 1;
  if (u < 0.30) return 2 + rnd() % 7;
  if (u < 0.40) { static const int f[] = {8, 64, 256, 255, 257 - 1, 128}; return f[rnd() % 6]; }
  if (u < 0.65) return 9 + rnd() % 56;
  return 65 + rnd() % 192;
}
static uint32_t addr_pick() {
  uint32_t a = region_pick((int)(rnd() % 3));
  double u = rnd01();
  if (u < 0.35) { static const int off[] = {0, 1, 2, 3, 250, 251, 252, 253, 254, 255}; a = (a & ~255u) + off[rnd() % 10]; }
  else if (u < 0.45) a = (a & ~1023u) + (1020 + rnd() % 4);           // end of a row (bank 3, last columns) into the next row
  else if (u < 0.50) a = NW - 1 - rnd() % 4;                            // last addresses, request may wrap to 0
  return a & (NW - 1);
}
static void random_traffic(Host& h, long target_words, int maskmode_w) {
  long wgen = 0, rgen = 0;
  long start_w = h.words_w, start_r = h.words_r; (void)start_w; (void)start_r;
  while (wgen < target_words || rgen < target_words) {
    while (h.reqs.size() < 3) {
      bool want_w = (rnd() & 1) != 0;
      if (wgen >= target_words) want_w = false;
      if (rgen >= target_words) want_w = true;
      uint32_t a = addr_pick(); int l = len_pick();
      if (!want_w) { if (h.add_read(a, l)) { rgen += l; continue; } want_w = true; }
      if (want_w && wgen < target_words) { h.add_write(a, l, maskmode_w); wgen += l; }
      else if (wgen >= target_words) break;
    }
    h.cycle();
  }
  h.run_until_done(2000000);
}

static void t_basic() {
  Host h; h.pw = h.pr = 1.0;
  h.add_write(5, 1, 0); h.add_read(5, 1);
  h.add_write(1000, 3, 0); h.add_read(1000, 3);
  h.run_until_done(20000);
  CHECK(h.mism == 0 && h.extra == 0, "basic read mismatch");
  printf("basic: %ld words written, %ld read, %ld mismatches\n", h.words_w, h.words_r, h.mism);
}

static void t_random(long words, double pw, double pr, const char* tag, int maskmode) {
  Host h; h.pw = pw; h.pr = pr;
  fill(h, 0, 65536); fill(h, NW - 65536, 65536); fill(h, (1u << 20) - 32768, 65536);
  long w0 = h.words_w, r0 = h.words_r;
  random_traffic(h, words, maskmode);
  CHECK(h.mism == 0 && h.extra == 0, "%s: %ld read mismatches", tag, h.mism);
  printf("random %s (valid %.2f, ready %.2f, mask mode %d): %ld words written, %ld words read, %ld mismatches\n", tag, pw, pr, maskmode,
         h.words_w - w0, h.words_r - r0, h.mism);
  CHECK(h.words_w - w0 >= words && h.words_r - r0 >= words, "%s: fewer words moved than planned", tag);
}

static void t_boundaries() {
  Host h;
  // single words and short bursts around every kind of boundary, then read back
  const uint32_t pts[] = {0, 255, 256, 511, 767, 1023, 1024, 2047, 2048, (1u << 19) - 1, 1u << 19, (1u << 20) - 1, 1u << 20, NW - 2, NW - 1};
  int n = 0;
  for (uint32_t a : pts) for (int len : {1, 2, 3, 8, 256}) { h.add_write(a, len, 0); h.add_read(a, len); n++; }
  h.run_until_done(500000);
  // bank crossing, row crossing, whole-memory wrap: a 256-word request starting 3 words before the end of memory
  h.add_write(NW - 3, 256, 0); h.add_read(NW - 3, 256); h.add_read(0, 253);
  h.add_write(1024 - 4, 20, 0); h.add_read(1020, 20);
  h.run_until_done(500000);
  CHECK(h.mism == 0 && h.extra == 0, "boundary mismatches");
  printf("boundaries: %d cases (every boundary kind, last address and wrap), %ld words written, %ld read, %ld mismatches\n", n + 3, h.words_w, h.words_r, h.mism);
}

static void t_reset() {
  Host h; h.pw = 0.7; h.pr = 0.7;
  fill(h, 0, 65536); fill(h, NW - 65536, 65536); fill(h, (1u << 20) - 32768, 65536);
  long total_w = 0, total_r = 0; int resets = 0;
  for (int round = 0; round < 12; round++) {
    long cyc = 300 + rnd() % 4000, c = 0;
    while (c < cyc) {
      while (h.reqs.size() < 3) {
        uint32_t a = addr_pick(); int l = len_pick();
        if ((rnd() & 1) || !h.add_read(a, l)) h.add_write(a, l, 2);
      }
      h.cycle(); c++;
    }
    // reset in the middle of traffic
    h.drive(); d->rst = 1; step();                   // the clock edge with reset high accepts nothing
    h.reset_drop();
    d->h_req_valid = 0; d->h_wvalid = 0; d->h_rready = 0;
    steps(5); d->rst = 0;
    resets++;
    wait_init(60000);
    h.run_until_done(1000);
  }
  total_w = h.words_w; total_r = h.words_r;
  // after the last reset: read back everything that is still defined and compare
  long checked = 0;
  for (uint32_t base : {0u, NW - 65536u, (1u << 20) - 32768u})
    for (uint32_t a = base; a < base + 65536; a += 256) { if (h.add_read(a, 256)) checked += 256; if (h.reqs.size() > 4) h.run_until_done(200000); }
  h.run_until_done(800000);
  CHECK(h.mism == 0 && h.extra == 0, "reset test: %ld mismatches", h.mism);
  printf("reset in the middle of traffic: %d resets, %ld words written, %ld read, %ld read back at the end, %ld mismatches\n", resets, total_w,
         total_r, checked, h.mism);
}

static void t_refresh(double ms) {
  Host h; h.pw = h.pr = 1.0;
  fill(h, 0, 65536);
  long long cycles = (long long)(ms * 1e-3 * F_SYS);
  printf("refresh test: idle for %.1f ms of simulated time (%lld clocks)\n", ms, cycles);
  steps(cycles);
  // long bursts while refresh is due: every request is 256 words, written and read many times
  for (int i = 0; i < 400; i++) { h.add_write((rnd() % 256) * 256, 256, 0); h.add_read((rnd() % 256) * 256, 256); }
  h.run_until_done(2000000);
  for (uint32_t a = 0; a < 65536; a += 256) h.add_read(a, 256);
  h.run_until_done(500000);
  CHECK(h.mism == 0 && h.extra == 0, "refresh test mismatches %ld", h.mism);
  printf("refresh test: %ld words read back, %ld mismatches, %ld auto refreshes seen by the model\n", h.words_r, h.mism, M.n_ref);
}

static void t_bandwidth() {
  Host h; h.pw = h.pr = 1.0;
  const uint32_t W = 65008;                                  // 260,032 bytes
  fill(h, 0, 262144);
  printf("sequential read bandwidth (always-ready consumer, requests queued ahead), %u words = %u bytes\n", W, W * 4);
  printf("  %-10s %-12s %-14s %-14s %-12s\n", "burst", "clocks", "words/clock", "time (us)", "MB/s");
  for (int bl : {8, 64, 256}) {
    h.run_until_done(1000000);
    long long c0 = sys_cycles; long w0 = h.words_r; long long first = -1, last = 0;
    uint32_t a = 0; uint32_t left = W;
    while (left > 0 || !h.done()) {
      while (left > 0 && h.reqs.size() < 3) { int l = (int)std::min<uint32_t>(bl, left); h.add_read(a, l); a += l; left -= l; }
      h.drive();
      if (first < 0 && h.req_hs) first = sys_cycles;
      long before = h.words_r;
      step(); h.update();
      if (h.words_r != before) last = sys_cycles;
      if (sys_cycles - c0 > 3000000) break;
    }
    long long clocks = last - first + 1;
    double wpc = (double)W / clocks;
    printf("  %-10d %-12lld %-14.4f %-14.1f %-12.1f\n", bl, clocks, wpc, clocks / F_SYS * 1e6, W * 4.0 / (clocks / F_SYS) / 1e6);
    CHECK(h.words_r - w0 == W && h.mism == 0, "bandwidth run lost data");
    CHECK(wpc > 0.85, "bandwidth for burst %d is only %.3f words/clock", bl, wpc);
  }
}

// ---------------------------------------------------------------- memory test through the real mem_test module
static int run_memtest(uint32_t nblk, int pat, uint32_t wait_units, bool endless, int endless_passes, long maxcycles) {
  d->use_mt = 1; d->mt_nblk = nblk; d->mt_pat = pat; d->mt_endless = endless; d->mt_wait = wait_units;
  d->mt_start = 1; step(); d->mt_start = 0;
  long c = 0;
  while (c < maxcycles) {
    step(); c++;
    if (endless) { if (d->mt_pass >= (uint32_t)endless_passes) break; }
    else if (d->mt_done) break;
  }
  bool ok = endless ? (d->mt_pass >= (uint32_t)endless_passes) : d->mt_done;
  CHECK(ok, "memory test did not finish in %ld clocks", maxcycles);
  return ok ? 0 : 1;
}
static void t_memtest(uint32_t nblk, int pat, uint32_t wait_units, int expect_errors, int passes) {
  long long t0 = sys_cycles;
  bool endless = passes > 1;
  run_memtest(nblk, pat, wait_units, endless, passes, 400000000L);
  uint32_t err = d->mt_err, pass = d->mt_pass;
  int np = 0; for (int i = 0; i < 5; i++) if ((pat >> i) & 1) np++;
  uint64_t words = (uint64_t)nblk * 256 * np;
  printf("memory test: %u blocks (%u words = %.2f MB), patterns mask %02x, retention wait %u x 1024 clocks, passes %u, errors %u, %lld clocks\n", nblk,
         nblk * 256, nblk * 1024.0 / 1048576, pat, wait_units, pass, err, sys_cycles - t0);
  printf("  last pass: write %u clocks, read %u clocks for %llu words each -> write %.4f, read %.4f words/clock (including refresh and the wait)\n", d->mt_cyc_w,
         d->mt_cyc_r, (unsigned long long)words, (double)words / std::max<uint32_t>(1, d->mt_cyc_w), (double)words / std::max<uint32_t>(1, d->mt_cyc_r));
  if (err) printf("  first failing word address %06x, expected %08x, read %08x\n", d->mt_first_addr, d->mt_first_exp, d->mt_first_got);
  if (expect_errors) {
    CHECK(err > 0, "the memory fault was NOT reported by the memory test");
    if (M.fault == FAULT_STUCK_BIT && err > 0) CHECK(((d->mt_first_exp ^ d->mt_first_got) & ~(1u << M.stuck_bit)) == 0 && ((d->mt_first_exp ^ d->mt_first_got) != 0), "first failing word does not show the stuck bit");
  }
  else CHECK(err == 0, "memory test reported %u errors", err);
  CHECK(pass >= (uint32_t)passes, "pass counter %u", pass);
}

// ---------------------------------------------------------------- weights of the first layer through the controller into the engine
static void t_engine(const char* file, double po) {
  std::ifstream f(file);
  if (!f) { CHECK(false, "cannot open %s", file); return; }
  struct Mat { std::string name; int rows, n, shift, sel; uint32_t base; std::vector<int> x; std::vector<long long> sum, res; };
  std::vector<Mat> mats; std::vector<uint32_t> words; std::string line;
  while (std::getline(f, line)) {
    std::istringstream is(line); std::string tag; is >> tag;
    if (tag == "M") { Mat m; is >> m.name >> m.rows >> m.n >> m.shift >> m.sel >> m.base; mats.push_back(m); }
    else if (tag == "X") { int v; while (is >> v) mats.back().x.push_back(v); }
    else if (tag == "R") { long long s, r; is >> s >> r; mats.back().sum.push_back(s); mats.back().res.push_back(r); }
    else if (tag == "WORDS") { size_t n; is >> n; words.reserve(n); }
    else if (!tag.empty()) words.push_back((uint32_t)strtoul(tag.c_str(), nullptr, 16));
  }
  // the weights are placed in the memory model directly (the load through the UART is tested in the top level test)
  for (size_t i = 0; i < words.size(); i++) M.backdoor_write((uint32_t)i, words[i]);
  Host h; h.pr = 1.0;
  d->use_eng = 1;
  long dots = 0, bad = 0, total_rows = 0;
  size_t nout_expected = 0;
  for (auto& m : mats) {
    int nw = m.n / 4;
    // activation vector into the small RAM of the test wrapper
    for (int k = 0; k < m.n; k++) { d->e_aw_en = 1; d->e_aw_idx = k / 4; d->e_aw_lane = k % 4; d->e_aw_data = (uint16_t)m.x[k]; step(); }
    d->e_aw_en = 0;
    d->e_nw_m1 = nw - 1; d->e_shift = (uint8_t)(m.shift & 0x7F); d->e_sel = m.sel;
    // requests: whole rows, up to 256 words per request
    int rows_per = 256 / nw; int r = 0;
    std::deque<long long> expsum, expres; for (int i = 0; i < m.rows; i++) { expsum.push_back(m.sum[i]); expres.push_back(m.res[i]); }
    nout_expected += m.rows;
    size_t got = 0;
    long c = 0;
    while (got < (size_t)m.rows && c < 400000) {
      while (r < m.rows && h.reqs.size() < 2) { int nr = std::min(rows_per, m.rows - r); h.reqs.push_back({m.base + (uint32_t)r * nw, false, nr * nw}); r += nr; }
      // request side
      if (!h.reqs.empty()) { d->h_req_valid = 1; d->h_req_addr = h.reqs.front().addr; d->h_req_write = 0; d->h_req_len_m1 = h.reqs.front().len - 1; } else d->h_req_valid = 0;
      d->e_oready = rnd01() < po;
      d->eval();
      bool hs = d->h_req_valid && d->h_req_ready;
      bool ov = d->e_out_valid && d->e_oready;
      long long s = ((long long)d->e_sum << 24) >> 24; long long rr = ((long long)d->e_res << 47) >> 47;
      uint64_t sraw = d->e_sum; (void)sraw;
      step();
      if (hs) h.reqs.pop_front();
      if (ov) {
        if (s != expsum.front() || rr != expres.front()) { bad++; if (bad <= 5) printf("FAIL: %s row %zu sum %lld (expected %lld) result %lld (expected %lld)\n", m.name.c_str(), got, s, expsum.front(), rr, expres.front()); }
        expsum.pop_front(); expres.pop_front(); got++; dots++;
      }
      c++;
    }
    total_rows += m.rows;
    CHECK(got == (size_t)m.rows, "%s: %zu of %d results", m.name.c_str(), got, m.rows);
    printf("  %-6s %3d rows x %3d, shift %2d, sel %d: results checked\n", m.name.c_str(), m.rows, m.n, m.shift, m.sel);
    d->e_oready = 1; steps(30);
  }
  d->use_eng = 0;
  CHECK(bad == 0, "engine: %ld wrong results", bad);
  printf("engine test: %ld dot products (%zu expected) from weights streamed through the controller, %ld sum or result mismatches (output ready probability %.2f)\n",
         dots, nout_expected, bad, po);
  CHECK((size_t)dots == nout_expected, "engine result count");
  CHECK(M.total_viol == 0, "model violations during the engine test");
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string test = argc > 1 ? argv[1] : "quick";
  long words = 0; std::string fault = "none", file = "sdram/sim/vec/layer0.txt"; uint32_t nblk = 8; int pat = 0x1F; uint32_t waitu = 2; int expect_fail = 0; double ms = 70;
  long seed = 1; int passes = 1;
  for (int i = 2; i < argc; i++) {
    std::string a = argv[i]; size_t e = a.find('='); if (e == std::string::npos) continue;
    std::string k = a.substr(0, e), v = a.substr(e + 1);
    if (k == "hz") F_SYS = atof(v.c_str()); else if (k == "cl") CLV = atoi(v.c_str()); else if (k == "phase") PHASE = atoi(v.c_str());
    else if (k == "ins") INS_PS = atof(v.c_str()) * 1000.0;
    else if (k == "delays") { if (v == "board") { M.tco_min = 0.2; M.tco_max = 0.5; M.tSU = 0.5; M.tH = 0.3; M.tOH = 5.75; M.tLZ = 5.75; M.tAC = 5.8; M.tHZ = 5.8; M.din_min = 0.4; M.din_max = 0.6; INS_PS = 0; } }
     else if (k == "seed") seed = atol(v.c_str()); else if (k == "nblk") nblk = (uint32_t)atol(v.c_str());
    else if (k == "pat") pat = (int)strtol(v.c_str(), nullptr, 0); else if (k == "wait") waitu = (uint32_t)atol(v.c_str()); else if (k == "fault") fault = v;
    else if (k == "words") words = atol(v.c_str()); else if (k == "expect") expect_fail = (v == "fail"); else if (k == "file") file = v;
    else if (k == "ms") ms = atof(v.c_str()); else if (k == "passes") passes = atoi(v.c_str());
  }
  rs_ ^= (uint64_t)seed * 0x2545F4914F6CDD1Dull; for (int i = 0; i < 8; i++) rnd();
  TICK_PS = 1e12 / (F_SYS * 16.0);
  M.period_ps = 16 * TICK_PS; M.exp_cl = CLV;
  if (fault == "stuck") M.fault = FAULT_STUCK_BIT; else if (fault == "alias") M.fault = FAULT_ALIAS_BANK;
  for (auto& v : refd) v = 0;
  d = new Vtb_core;
  d->clk_in = 0; d->psda = PHASE; d->rst = 1; set_idle_inputs();
  d->dq_in = 0; d->eval();
  auto T0 = std::chrono::steady_clock::now();
  steps(8);
  d->rst = 0;
  wait_init(60000);
  printf("clock %.1f MHz, CL %d, memory clock phase step %d (%.1f deg), insertion delay %.2f ns; start-up done after %ld clocks\n", F_SYS / 1e6, CLV, PHASE,
         PHASE * 22.5, INS_PS / 1000, (long)sys_cycles);
  if (test == "quick") {
    t_basic(); t_boundaries(); t_random(words ? words : 20000, 1.0, 1.0, "quick", 2);
    if (fault == "none" && getenv("QUICK_REFRESH")) t_refresh(ms);
  } else if (test == "basic") t_basic();
  else if (test == "boundaries") t_boundaries();
  else if (test == "random") {
    long w = words ? words : 210000;
    t_random(w, 1.0, 1.0, "no stalls", 2); t_random(w / 4, 0.5, 0.5, "random stalls", 1); t_random(w / 4, 0.15, 0.9, "slow write source", 2); t_random(w / 4, 0.9, 0.12, "slow read consumer", 2);
  } else if (test == "reset") t_reset();
  else if (test == "refresh") t_refresh(ms);
  else if (test == "bandwidth") t_bandwidth();
  else if (test == "memtest") t_memtest(nblk, pat, waitu, fault != "none", passes);
  else if (test == "engine") { t_engine(file.c_str(), 1.0); t_engine(file.c_str(), 0.4); }
  else { printf("unknown test\n"); return 2; }
  model_check(test.c_str());
  double sec = std::chrono::duration<double>(std::chrono::steady_clock::now() - T0).count();
  printf("%s: %s (%ld clocks simulated, %.1f s)\n", test.c_str(), fails ? "FAILED" : "passed", (long)sys_cycles, sec);
  delete d;
  if (expect_fail) { if (fails) { printf("expected failure was detected\n"); return 0; } printf("FAIL: the injected bug was NOT detected\n"); return 1; }
  return fails ? 1 : 0;
}
