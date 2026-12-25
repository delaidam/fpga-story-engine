// Bit-level test of sdram_top: the host sends and receives UART bits (115200 8N1), the SDRAM pins are connected to the model.
// Usage: tb_top [key=value ...]   keys: fault (none|stuck), nblk (size of the memory test), loadwords (words loaded as weights)
// The PLL is replaced by the simulation model: the clock input of the top runs at 16 x the system clock (see sdram_pll_sim.sv).
#include "Vsdram_top.h"
#include "verilated.h"
#include "sdram_model.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <deque>
#include <string>
#include <vector>
#include <chrono>

static Vsdram_top* d;
static SdramModel M;
static const double F_SYS = 54e6;
static const double TICK_PS = 1e12 / (F_SYS * 16.0);
static const int CPB = 469;                       // system clocks per UART bit
static const int BIT_TICKS = CPB * 16;            // master clock ticks per UART bit
static uint64_t tickn = 0; static double now_ps = 0;
static std::deque<double> pend; static bool prev_sd = false, have_prev = false; static Pins prevp;
static std::deque<uint8_t> rxq; static long framing_errors = 0;
static int fails = 0;
static uint64_t rs_ = 0x1234567899AAull;
static uint64_t rnd() { rs_ ^= rs_ << 13; rs_ ^= rs_ >> 7; rs_ ^= rs_ << 17; return rs_; }
#define CHECK(c, ...) do { if (!(c)) { fails++; if (fails <= 25) { printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); } } } while (0)

static int dstate = 0, dcnt = 0, dbit = 0; static uint8_t dsh = 0;
static void tick() {
  tickn++; now_ps = tickn * TICK_PS;
  d->clk_27 ^= 1;
  d->IO_sdram_dq = M.dq_at(now_ps);
  d->eval();
  Pins p; p.cke = d->O_sdram_cke; p.cs_n = d->O_sdram_cs_n; p.ras_n = d->O_sdram_ras_n; p.cas_n = d->O_sdram_cas_n; p.we_n = d->O_sdram_wen_n;
  p.dqm = d->O_sdram_dqm; p.ba = d->O_sdram_ba; p.addr = d->O_sdram_addr;
  p.oe = (d->IO_sdram_dq__en == 0xFFFFFFFFu); p.dq = p.oe ? d->IO_sdram_dq__out : 0;
  if (!have_prev || !(p == prevp)) { M.launch(now_ps, p); prevp = p; have_prev = true; }
  bool sd = d->O_sdram_clk;
  if (sd && !prev_sd) pend.push_back(now_ps + 2500.0);
  prev_sd = sd;
  while (!pend.empty() && pend.front() <= now_ps) { M.edge(pend.front()); pend.pop_front(); }
  int t = d->uart_tx;                              // bit decoder of the board's tx line, sampled in the middle of each bit
  switch (dstate) {
    case 0: if (!t) { dstate = 1; dcnt = BIT_TICKS / 2; } break;
    case 1: if (--dcnt == 0) { if (!t) { dstate = 2; dcnt = BIT_TICKS; dbit = 0; dsh = 0; } else dstate = 0; } break;
    case 2: if (--dcnt == 0) { dsh = (uint8_t)((dsh >> 1) | (t << 7)); dcnt = BIT_TICKS; if (++dbit == 8) dstate = 3; } break;
    case 3: if (--dcnt == 0) { if (t) rxq.push_back(dsh); else framing_errors++; dstate = 0; } break;
  }
}
static void idle(long ticks) { while (ticks-- > 0) tick(); }
static void send_byte(uint8_t b, int bit = BIT_TICKS) {
  d->uart_rx = 0; idle(bit);
  for (int k = 0; k < 8; k++) { d->uart_rx = (b >> k) & 1; idle(bit); }
  d->uart_rx = 1; idle(bit);
}
static void send_frame(const std::vector<uint8_t>& body, int badsum = 0) {
  send_byte(0xA5); unsigned s = 0;
  for (uint8_t b : body) { send_byte(b); s += b; }
  send_byte((uint8_t)(s + badsum));
}
struct Reply { bool ok = false, cs_ok = false; int status = -1, cmd = -1; std::vector<uint8_t> pay; };
static Reply get_reply(size_t expect_total_ok, long limit_ticks = 60000000) {
  Reply r; long t0 = (long)tickn;
  auto need = [&](size_t n) { while (rxq.size() < n && (long)tickn - t0 < limit_ticks) tick(); return rxq.size() >= n; };
  if (!need(4)) return r;
  size_t total = (rxq[1] != 0) ? 4 : expect_total_ok;
  if (!need(total)) return r;
  std::vector<uint8_t> raw; for (size_t i = 0; i < total; i++) { raw.push_back(rxq.front()); rxq.pop_front(); }
  unsigned s = 0; for (size_t i = 1; i + 1 < total; i++) s += raw[i];
  r.cs_ok = ((s & 0xFF) == raw[total - 1]) && raw[0] == 0x5A;
  r.status = raw[1]; r.cmd = raw[2]; r.ok = true;
  r.pay.assign(raw.begin() + 3, raw.end() - 1);
  return r;
}
static uint32_t be32(const std::vector<uint8_t>& p, size_t o) { return ((uint32_t)p[o] << 24) | (p[o + 1] << 16) | (p[o + 2] << 8) | p[o + 3]; }

static Reply cmd_ping() { send_frame({0x01}); return get_reply(8); }
static Reply cmd_status() { send_frame({0x03}); return get_reply(16); }
static Reply cmd_result() { send_frame({0x04}); return get_reply(28); }
static Reply cmd_start(int nblk, int pat, int flags, int wait) {
  send_frame({0x02, (uint8_t)(nblk >> 8), (uint8_t)nblk, (uint8_t)pat, (uint8_t)flags, (uint8_t)(wait >> 16), (uint8_t)(wait >> 8), (uint8_t)wait});
  return get_reply(4);
}
static Reply cmd_wblock(uint32_t addr, const std::vector<uint32_t>& w, int badsum = 0) {
  std::vector<uint8_t> b = {0x05, (uint8_t)(addr >> 16), (uint8_t)(addr >> 8), (uint8_t)addr, (uint8_t)(w.size() - 1)};
  for (uint32_t x : w) for (int k = 0; k < 4; k++) b.push_back((uint8_t)(x >> (8 * k)));
  send_frame(b, badsum); return get_reply(4);
}
static Reply cmd_rblock(uint32_t addr, int n) {
  send_frame({0x06, (uint8_t)(addr >> 16), (uint8_t)(addr >> 8), (uint8_t)addr, (uint8_t)(n - 1)});
  return get_reply(4 + 4 * n);
}
static bool rblock_eq(uint32_t addr, const std::vector<uint32_t>& w, const char* tag) {
  Reply r = cmd_rblock(addr, (int)w.size());
  bool ok = r.ok && r.cs_ok && r.status == 0 && r.pay.size() == 4 * w.size();
  if (ok) for (size_t i = 0; i < w.size(); i++) { uint32_t g = r.pay[4 * i] | (r.pay[4 * i + 1] << 8) | (r.pay[4 * i + 2] << 16) | ((uint32_t)r.pay[4 * i + 3] << 24); if (g != w[i]) { ok = false; printf("  %s: word %zu read %08x expected %08x\n", tag, i, g, w[i]); break; } }
  CHECK(ok, "%s: block read back does not match (status %d)", tag, r.status);
  return ok;
}
static std::vector<uint32_t> rand_words(int n) { std::vector<uint32_t> v(n); for (auto& x : v) x = (uint32_t)rnd(); return v; }

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string fault = "none"; int nblk = 4; int loadwords = 256;
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i]; size_t e = a.find('='); if (e == std::string::npos) continue;
    std::string k = a.substr(0, e), v = a.substr(e + 1);
    if (k == "fault") fault = v; else if (k == "nblk") nblk = atoi(v.c_str()); else if (k == "loadwords") loadwords = atoi(v.c_str());
  }
  if (fault == "stuck") M.fault = FAULT_STUCK_BIT;
  M.period_ps = 16 * TICK_PS;
  d = new Vsdram_top; d->clk_27 = 0; d->uart_rx = 1; d->IO_sdram_dq = 0; d->eval();
  auto T0 = std::chrono::steady_clock::now();
  idle(16 * 20000);                                       // PLL lock, 2.4 ms stretch, reset release
  int pass_pings = 0;
  // ---- 1. ping and status, wait for the SDRAM to be ready ----
  Reply r = cmd_ping();
  CHECK(r.ok && r.cs_ok && r.status == 0 && r.pay.size() == 4 && r.pay[0] == 0x53 && r.pay[1] == 0x44 && r.pay[2] == 0x52 && r.pay[3] == 1, "ping reply");
  pass_pings += r.ok;
  bool ready = false;
  for (int i = 0; i < 40 && !ready; i++) { r = cmd_status(); ready = r.ok && r.pay.size() == 12 && (r.pay[0] & 1); }
  CHECK(ready, "SDRAM never reported ready");
  printf("top: ping ok, SDRAM ready (after %ld ms of simulated time)\n", (long)(tickn / 16 / 54000));
  const bool F = (fault != "none");                      // with a memory fault only the memory test result is checked
  if (!F) {
  // ---- 2. error replies and recovery ----
  send_frame({0x77}); r = get_reply(4); CHECK(r.ok && r.status == 2 && r.cs_ok, "unknown command: status %d", r.status);
  send_frame({0x01}, 1); r = get_reply(4); CHECK(r.ok && r.status == 1 && r.cs_ok, "bad checksum: status %d", r.status);
  { std::vector<uint32_t> w = rand_words(4); std::vector<uint32_t> z(4, 0x5A5A5A5A);
    cmd_wblock(100, z); r = cmd_wblock(100, w, 1); CHECK(r.ok && r.status == 1, "write with bad checksum: status %d", r.status);
    rblock_eq(100, z, "bad-checksum write must not change the memory"); }
  send_byte(0xA5); send_byte(0x05); send_byte(0x00); idle(16L * 54000 * 12); // a frame that stops: dropped after 10 ms without a reply
  CHECK(rxq.empty(), "cut frame produced a reply");
  r = cmd_ping(); CHECK(r.ok && r.status == 0, "no recovery after a cut frame");
  { std::vector<uint32_t> w = rand_words(2); r = cmd_wblock((1u << 21) - 1, w); CHECK(r.ok && r.status == 3, "write past the end: status %d", r.status); }
  send_frame({0x05, 0, 0, 0, 64}); r = get_reply(4); CHECK(r.ok && r.status == 3, "count above 64 words: status %d", r.status);
  // ---- 3. block write and read, a part of the weights of the first layer ----
  {
    std::vector<uint32_t> all(loadwords);
    for (int i = 0; i < loadwords; i++) all[i] = (uint32_t)rnd();
    for (int o = 0; o < loadwords; o += 64) {
      std::vector<uint32_t> part(all.begin() + o, all.begin() + std::min(o + 64, loadwords));
      r = cmd_wblock(0x40000 + o, part); CHECK(r.ok && r.status == 0 && r.cs_ok, "block write status %d", r.status);
    }
    for (int i = 0; i < loadwords; i++) CHECK(M.backdoor_read(0x40000 + i) == all[i], "memory content differs at word %d", i);
    rblock_eq(0x40000, std::vector<uint32_t>(all.begin(), all.begin() + std::min(64, loadwords)), "first block");
    rblock_eq(0x40000 + loadwords - 1, std::vector<uint32_t>(all.end() - 1, all.end()), "last word");
    rblock_eq(0x40000 + 37, std::vector<uint32_t>(all.begin() + 37, all.begin() + 37 + 17), "17 words from an odd address");
    printf("top: %d words (%d bytes) written by block commands, compared in the memory model and read back by block commands\n", loadwords, 4 * loadwords);
  }
  }
  // ---- 4. memory test through the UART ----
  r = cmd_start(nblk, 0x1F, 0, 300); CHECK(r.ok && r.status == 0, "start test status %d", r.status);
  r = cmd_start(nblk, 0x1F, 0, 300); CHECK(r.ok && r.status == 4, "start while running: status %d (expected 4)", r.status);
  r = cmd_wblock(0, rand_words(1)); CHECK(r.ok && r.status == 4, "block write while running: status %d (expected 4)", r.status);
  bool done = false;
  for (int i = 0; i < 400 && !done; i++) { r = cmd_status(); done = r.ok && r.pay.size() == 12 && (r.pay[0] & 4); }
  CHECK(done, "memory test did not finish");
  Reply res = cmd_result();
  CHECK(res.ok && res.pay.size() == 24, "result reply");
  uint32_t err = res.pay.size() == 24 ? be32(res.pay, 0) : 99, first = res.pay.size() == 24 ? be32(res.pay, 4) : 0, ex = res.pay.size() == 24 ? be32(res.pay, 8) : 0;
  uint32_t got = res.pay.size() == 24 ? be32(res.pay, 12) : 0, cw = res.pay.size() == 24 ? be32(res.pay, 16) : 0, cr = res.pay.size() == 24 ? be32(res.pay, 20) : 0;
  if (fault == "none") CHECK(err == 0, "memory test errors: %u", err);
  else { CHECK(err > 0, "the stuck data bit was not reported"); CHECK(((ex ^ got) & ~(1u << M.stuck_bit)) == 0 && (ex ^ got) != 0, "first failing word does not show the stuck bit"); }
  printf("top: memory test %d blocks, 5 patterns: errors %u, first fail %06x expected %08x read %08x, write %u clocks, read %u clocks\n", nblk, err, first, ex, got, cw, cr);
  // ---- 5. set phase (only in a build with a dynamic phase) ----
  send_frame({0x07, 5}); r = get_reply(4);
  CHECK(r.ok && r.status == 0, "set phase status %d", r.status);
  ready = false; for (int i = 0; i < 60 && !ready; i++) { r = cmd_status(); ready = r.ok && r.pay.size() == 12 && (r.pay[0] & 1) && r.pay[6] == 5; }
  CHECK(ready, "SDRAM not ready again after the phase change");
  { std::vector<uint32_t> w = rand_words(8); r = cmd_wblock(777, w); CHECK(r.ok && r.status == 0, "write after phase change"); if (fault == "none") rblock_eq(777, w, "after phase change"); }
  send_frame({0x07, 16}); r = get_reply(4); CHECK(r.ok && r.status == 3, "phase 16: status %d", r.status);
  CHECK(framing_errors == 0, "framing errors on the board's tx line: %ld", framing_errors);
  M.report("top");
  CHECK(M.total_viol == 0, "model violations %ld", M.total_viol);
  double sec = std::chrono::duration<double>(std::chrono::steady_clock::now() - T0).count();
  printf("top: %s (%.1f ms of simulated time, %.1f s)\n", fails ? "FAILED" : "passed", tickn / 16 / 54000.0, sec);
  delete d;
  return fails ? 1 : 0;
}
