// Bit-level test of story_top: the host side sends and receives UART bits, the SDRAM pins sit on the C++ memory model
// (phase 6, board delays, protocol checker). The whole model image is loaded through the UART.
// Usage: tb_story_top [cpb=8] [mode=full|short] [image=...] [story=...] [steps=...] [tokfile=...]
//   mode=pipe [preload=1]: the board is a process, UART bytes in on stdin and out on stdout (used by the host program, --fake sim);
//   preload=1 writes the image into the memory model at once (the host program still checks its CRC)
//   cpb: system clocks per UART bit. The design is built with -GBAUD=<54e6/cpb>; the full test uses cpb=8 (6.75 Mbit/s) to keep the
//   simulation short, mode=short at cpb=469 (115200 baud, the board value) checks ping, status, block write/read, CRC and a frame cut.
#include "Vstory_top.h"
#include "verilated.h"
#include "sdram_model.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <deque>
#include <string>
#include <vector>
#include <functional>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
typedef long long ll;
static Vstory_top* d; static SdramModel M;
static const double TICK_PS = 1e12 / (54e6 * 16.0);
static int CPB = 8; static long BIT_TICKS = 128;
static uint64_t tickn = 0; static double now_ps = 0;
static std::deque<double> pend; static bool prev_sd = false, have_prev = false; static Pins prevp;
static std::deque<uint8_t> rxq, txq_levels; static long tx_cnt = 0; static long framing_errors = 0;
static int dstate = 0, dcnt = 0, dbit = 0; static uint8_t dsh = 0;
static ll fails = 0, checks = 0; static int sections = 0;
#define CHK(c, ...) do { checks++; if (!(c)) { fails++; if (fails <= 30) { printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); } } } while (0)
static void tick() {
  tickn++; now_ps = tickn * TICK_PS;
  if (tx_cnt == 0) { if (!txq_levels.empty()) { d->uart_rx = txq_levels.front(); txq_levels.pop_front(); tx_cnt = BIT_TICKS; } else d->uart_rx = 1; }
  if (tx_cnt > 0) tx_cnt--;
  d->clk_27 ^= 1;
  d->IO_sdram_dq = M.dq_at(now_ps);
  d->eval();
  Pins p; p.cke = d->O_sdram_cke; p.cs_n = d->O_sdram_cs_n; p.ras_n = d->O_sdram_ras_n; p.cas_n = d->O_sdram_cas_n; p.we_n = d->O_sdram_wen_n;
  p.dqm = d->O_sdram_dqm; p.ba = d->O_sdram_ba; p.addr = d->O_sdram_addr;
  p.oe = (d->IO_sdram_dq__en == 0xFFFFFFFFu); p.dq = p.oe ? d->IO_sdram_dq__out : 0;
  if (!have_prev || !(p == prevp)) { M.launch(now_ps, p); prevp = p; have_prev = true; }
  bool sd = d->O_sdram_clk;
  if (sd && !prev_sd) pend.push_back(now_ps);
  prev_sd = sd;
  while (!pend.empty() && pend.front() <= now_ps) { M.edge(pend.front()); pend.pop_front(); }
  int t = d->uart_tx;
  switch (dstate) {
    case 0: if (!t) { dstate = 1; dcnt = BIT_TICKS / 2; } break;
    case 1: if (--dcnt == 0) { if (!t) { dstate = 2; dcnt = BIT_TICKS; dbit = 0; dsh = 0; } else dstate = 0; } break;
    case 2: if (--dcnt == 0) { dsh = (uint8_t)((dsh >> 1) | (t << 7)); dcnt = BIT_TICKS; if (++dbit == 8) dstate = 3; } break;
    case 3: if (--dcnt == 0) { if (t) rxq.push_back(dsh); else framing_errors++; dstate = 0; } break;
  }
}
static void run_ticks(long n) { for (long i = 0; i < n; i++) tick(); }
static void run_clocks(long n) { run_ticks(n * 16); }
static void send_bytes(const std::vector<uint8_t>& v) {
  for (uint8_t b : v) { txq_levels.push_back(0); for (int i = 0; i < 8; i++) txq_levels.push_back((b >> i) & 1); txq_levels.push_back(1); }
}
static void send_idle_wait() { while (!txq_levels.empty() || tx_cnt > 0) tick(); }
static std::vector<uint8_t> frame(int cmd, const std::vector<uint8_t>& args, int cs_add = 0) {
  std::vector<uint8_t> f = {0xA5, (uint8_t)cmd}; int s = cmd; for (uint8_t a : args) { f.push_back(a); s += a; }
  f.push_back((uint8_t)(s + cs_add)); return f;
}
struct Frame { bool ok = false; int status = -1, cmd = -1; std::vector<uint8_t> pay; bool cs_ok = false; };
static int frame_len(int status, int cmd, int nwords, bool lg) {
  if (status != 0) return 4;
  switch (cmd) { case 1: return 8; case 2: return 4; case 3: return lg ? 2060 : 12; case 4: return 20; case 5: return 4; case 6: return 4 + 4 * nwords;
    case 7: return 4; case 8: return 8; case 0x82: case 0x83: return 17; default: return 4; }
}
static bool wait_bytes(size_t n, long limit) { for (long i = 0; i < limit && rxq.size() < n; i++) tick(); return rxq.size() >= n; }
static Frame read_frame(long limit, int nwords = 1, bool lg = false) {
  Frame f; if (!wait_bytes(3, limit)) return f;
  if (rxq[0] != 0x5A) { CHK(false, "frame does not start with 5A (%02x)", rxq[0]); rxq.pop_front(); return f; }
  int len = frame_len(rxq[1], rxq[2], nwords, lg);
  if (!wait_bytes(len, limit)) return f;
  std::vector<uint8_t> raw(rxq.begin(), rxq.begin() + len); rxq.erase(rxq.begin(), rxq.begin() + len);
  int s = 0; for (int i = 1; i < len - 1; i++) s += raw[i];
  f.ok = true; f.status = raw[1]; f.cmd = raw[2]; f.cs_ok = ((s & 255) == raw[len - 1]); f.pay.assign(raw.begin() + 3, raw.end() - 1);
  CHK(f.cs_ok, "reply checksum, cmd %02x", f.cmd);
  return f;
}
struct Ev { int cmd, tok, pos, reason; ll clk, tot; };
static std::deque<Ev> evq;
static bool is_event(const Frame& f) { return f.cmd == 0x82 || f.cmd == 0x83; }
static void push_event(const Frame& f) {
  Ev e; e.cmd = f.cmd; e.tok = (f.pay[0] << 8) | f.pay[1]; e.pos = (f.pay[2] << 8) | f.pay[3];
  e.clk = ((ll)f.pay[4] << 24) | (f.pay[5] << 16) | (f.pay[6] << 8) | f.pay[7]; e.tot = ((ll)f.pay[8] << 24) | (f.pay[9] << 16) | (f.pay[10] << 8) | f.pay[11];
  e.reason = f.pay[12]; evq.push_back(e);
}
static const long LIM = 4000000000L;
// send a command and return its reply; event frames that arrive meanwhile go to evq
static Frame txn(int cmd, const std::vector<uint8_t>& args, int cs_add = 0, int nwords = 1, bool lg = false, long limit = 400000000L) {
  send_bytes(frame(cmd, args, cs_add));
  for (;;) {
    Frame f = read_frame(limit, nwords, lg);
    if (!f.ok) { CHK(false, "no reply to command %02x", cmd); return f; }
    if (is_event(f)) { push_event(f); continue; }
    return f;
  }
}
static Frame next_event_frame(long limit) {
  Frame f = read_frame(limit); if (f.ok && is_event(f)) push_event(f); else if (f.ok) CHK(false, "unexpected frame %02x while waiting for events", f.cmd);
  return f;
}
static bool get_event(Ev& e, long limit = 400000000L) {
  if (evq.empty()) next_event_frame(limit);
  if (evq.empty()) return false; e = evq.front(); evq.pop_front(); return true;
}
static std::vector<uint32_t> IMG;
static uint32_t crc_bytes(const std::vector<uint32_t>& w, size_t a, size_t n) {
  static uint32_t T[256]; static bool init = false;
  if (!init) { for (uint32_t i = 0; i < 256; i++) { uint32_t c = i; for (int k = 0; k < 8; k++) c = (c & 1) ? (c >> 1) ^ 0xEDB88320u : c >> 1; T[i] = c; } init = true; }
  uint32_t c = 0xFFFFFFFFu;
  for (size_t i = a; i < a + n; i++) for (int b = 0; b < 4; b++) c = T[(c ^ (w[i] >> (8 * b))) & 255] ^ (c >> 8);
  return ~c;
}
static std::vector<int64_t> load64(const std::string& f) {
  FILE* fp = fopen(f.c_str(), "rb"); if (!fp) { printf("FAIL: cannot open %s\n", f.c_str()); exit(2); }
  fseek(fp, 0, SEEK_END); long n = ftell(fp); fseek(fp, 0, SEEK_SET);
  std::vector<int64_t> v(n / 8); if (fread(v.data(), 8, v.size(), fp) != v.size()) exit(2); fclose(fp); return v;
}
static std::vector<uint8_t> be16(int a) { return {(uint8_t)(a >> 8), (uint8_t)a}; }
static std::vector<uint8_t> be24(int a) { return {(uint8_t)(a >> 16), (uint8_t)(a >> 8), (uint8_t)a}; }
static void app(std::vector<uint8_t>& a, const std::vector<uint8_t>& b) { a.insert(a.end(), b.begin(), b.end()); }
static Frame write_block(int addr, const std::vector<uint32_t>& w) {
  std::vector<uint8_t> a = be24(addr); a.push_back((uint8_t)(w.size() - 1));
  for (uint32_t x : w) for (int b = 0; b < 4; b++) a.push_back((x >> (8 * b)) & 255);
  return txn(5, a);
}
static std::vector<uint32_t> read_block(int addr, int n, bool& ok) {
  std::vector<uint8_t> a = be24(addr); a.push_back((uint8_t)(n - 1));
  Frame f = txn(6, a, 0, n); std::vector<uint32_t> w; ok = f.ok && f.status == 0 && (int)f.pay.size() == 4 * n;
  if (ok) for (int i = 0; i < n; i++) w.push_back(f.pay[4 * i] | (f.pay[4 * i + 1] << 8) | (f.pay[4 * i + 2] << 16) | ((uint32_t)f.pay[4 * i + 3] << 24));
  return w;
}
static Frame crc_cmd(int start, int count) { std::vector<uint8_t> a = be24(start); app(a, be24(count)); return txn(8, a); }
static uint32_t crc_of(const Frame& f) { return f.pay.size() == 4 ? ((uint32_t)f.pay[0] << 24 | f.pay[1] << 16 | f.pay[2] << 8 | f.pay[3]) : 0; }
static Frame ping() { return txn(1, {}); }
static void section(const char* n) { sections++; printf("-- %s\n", n); fflush(stdout); }
static Frame story_cmd(const std::vector<int>& prompt, int max_new, int flags, int n_override = -1, int tok_override_idx = -1, int tok_override = 0) {
  std::vector<uint8_t> a; app(a, be16(n_override >= 0 ? n_override : (int)prompt.size())); app(a, be16(max_new)); a.push_back((uint8_t)flags);
  for (size_t i = 0; i < prompt.size(); i++) app(a, be16((int)i == tok_override_idx ? tok_override : prompt[i]));
  return txn(2, a);
}
static Frame step_cmd(int tok, int pos, int lgflag) { std::vector<uint8_t> a = be16(tok); app(a, be16(pos)); a.push_back((uint8_t)lgflag); return txn(3, a, 0, 1, lgflag != 0); }
static void expect_status(const Frame& f, int st, const char* what) { CHK(f.ok && f.status == st, "%s: status %d expected %d", what, f.ok ? f.status : -1, st); }
int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string mode = "full", image = "story/build/mem/sdram_image.bin", story = "story/build/vec/story_greedy200.bin", steps = "story/build/vec/steps.bin", tokfile; int preload = 0;
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i]; size_t q = a.find('='); if (q == std::string::npos) continue;
    std::string k = a.substr(0, q), v = a.substr(q + 1);
    if (k == "cpb") CPB = atoi(v.c_str()); else if (k == "mode") mode = v; else if (k == "image") image = v; else if (k == "story") story = v;
    else if (k == "steps") steps = v; else if (k == "tokfile") tokfile = v; else if (k == "preload") preload = atoi(v.c_str());
  }
  BIT_TICKS = (long)CPB * 16;
  { FILE* f = fopen(image.c_str(), "rb"); if (!f) { printf("FAIL: no image\n"); return 2; } IMG.resize(1 << 20); size_t n = fread(IMG.data(), 4, IMG.size(), f); fclose(f); IMG.resize(n); }
  d = new Vstory_top;
  M.period_ps = 16 * TICK_PS; M.exp_cl = 2;
  M.tco_min = 0.2; M.tco_max = 0.5; M.tSU = 0.5; M.tH = 0.3; M.tOH = 5.75; M.tLZ = 5.75; M.tAC = 5.8; M.tHZ = 5.8; M.din_min = 0.4; M.din_max = 0.6;
  d->clk_27 = 0; d->uart_rx = 1; d->IO_sdram_dq = 0; d->eval();
  for (uint32_t a = 65536; a < 147456; a++) M.backdoor_write(a, 0xA5A5A5A5u ^ (a * 2654435761u));   // K/V area: garbage on purpose, must not matter
  if (mode == "pipe") {
    if (preload) for (size_t i = 0; i < IMG.size(); i++) M.backdoor_write((uint32_t)i, IMG[i]);
    run_clocks(60000);                       // reset stretch and SDRAM start-up are over before the first byte is looked at
    int fl = fcntl(0, F_GETFL); fcntl(0, F_SETFL, fl | O_NONBLOCK); unsigned char buf[4096];
    for (;;) {
      for (int i = 0; i < 4000; i++) tick();
      ssize_t n = read(0, buf, sizeof buf);
      if (n == 0) break;
      if (n > 0) { std::vector<uint8_t> v(buf, buf + n); send_bytes(v); }
      if (!rxq.empty()) { std::vector<unsigned char> o(rxq.begin(), rxq.end()); rxq.clear(); size_t w = 0; while (w < o.size()) { ssize_t k = write(1, o.data() + w, o.size() - w); if (k > 0) w += k; } }
    }
    return 0;
  }
  // ---------------------------------------------------------------------------------------------------------------
  section("start-up: wait until the board answers status with SDRAM ready");
  {
    run_ticks(400000);
    bool ready = false; Frame f;
    for (int i = 0; i < 400 && !ready; i++) { f = txn(4, {}); ready = f.ok && f.status == 0 && f.pay.size() == 16 && (f.pay[0] & 1); if (!ready) run_ticks(200000); }
    CHK(ready, "SDRAM never became ready");
  }
  section("ping");
  { Frame f = ping(); CHK(f.ok && f.status == 0 && f.pay.size() == 4 && f.pay[0] == 0x53 && f.pay[1] == 0x54 && f.pay[2] == 0x52 && f.pay[3] == 0x01, "ping payload"); }
  if (mode == "short") {
    section("block write and read, CRC (115200 baud)");
    std::vector<uint32_t> w; for (int i = 0; i < 8; i++) w.push_back(IMG[i]);
    Frame f = write_block(0, w); expect_status(f, 0, "write block");
    bool ok; auto r = read_block(0, 8, ok); CHK(ok && r == w, "read back");
    Frame c = crc_cmd(0, 8); CHK(c.ok && c.status == 0 && crc_of(c) == crc_bytes(IMG, 0, 8), "crc of 8 words");
    section("cut frame at 115200 baud: dropped after 10 ms, no reply, next command works");
    send_bytes({0xA5, 0x05, 0x00, 0x00}); send_idle_wait(); run_clocks(300000); CHK(rxq.empty(), "reply to a cut frame (before the timeout)");
    run_clocks(300000); CHK(rxq.empty(), "reply to a cut frame (after the timeout)"); Frame p = ping(); CHK(p.ok && p.status == 0, "ping after the cut frame");
    printf("RESULT: sections=%d checks=%lld failures=%lld framing_errors=%ld violations=%ld\n", sections, checks, fails, framing_errors, M.total_viol);
    return (fails || framing_errors || M.total_viol) ? 1 : 0;
  }
  // ---------------------------------------------------------------------------------------------------------------
  section("load the whole model image through the UART (64 words per frame)");
  {
    int nblk = 0; size_t n = IMG.size(); size_t a = 0; bool allok = true;
    while (a < n) { size_t m = std::min<size_t>(64, n - a); std::vector<uint32_t> w(IMG.begin() + a, IMG.begin() + a + m); Frame f = write_block((int)a, w); if (!(f.ok && f.status == 0)) allok = false; a += m; nblk++; }
    CHK(allok, "a write block was refused"); printf("   %d blocks, %zu words, %ld clocks of the design so far\n", nblk, n, (long)(tickn / 16));
  }
  section("read back samples of the image and compare");
  { int ok_n = 0; for (int a : {0, 64, 4096, 11328, 30000, 56640, 60000, 64768}) { bool ok; auto r = read_block(a, 64, ok); std::vector<uint32_t> e(IMG.begin() + a, IMG.begin() + a + 64); CHK(ok && r == e, "block at %d differs", a); ok_n += ok; } CHK(ok_n == 8, "read blocks"); }
  section("CRC over the whole image");
  {
    Frame c = crc_cmd(0, (int)IMG.size()); uint32_t e = crc_bytes(IMG, 0, IMG.size());
    CHK(c.ok && c.status == 0 && crc_of(c) == e, "crc RTL %08x expected %08x", crc_of(c), e);
    Frame c2 = crc_cmd(100, 3000); CHK(c2.ok && c2.status == 0 && crc_of(c2) == crc_bytes(IMG, 100, 3000), "crc of a part");
    Frame c3 = crc_cmd(64831, 1); CHK(c3.ok && c3.status == 0 && crc_of(c3) == crc_bytes(IMG, 64831, 1), "crc of the last word");
  }
  auto exp = load64(story); size_t ep = 0; int np = (int)exp[ep++]; ep++; ep++; int nev = (int)exp[ep++]; ep += np; (void)nev;
  auto exp_tok = [&](int k) { return (int)exp[ep + (size_t)k * 515]; };
  auto exp_pos = [&](int k) { return (int)exp[ep + (size_t)k * 515 + 1]; };
  // ---------------------------------------------------------------------------------------------------------------
  section("short story from the start token, and commands while it runs");
  {
    Frame a = story_cmd({1}, 8, 1); expect_status(a, 0, "story start");
    Frame b = txn(5, {0, 0, 0, 0, 1, 2, 3, 4}); expect_status(b, 4, "write block while running"); CHK(b.cmd == 5, "busy reply cmd");
    Frame c = txn(6, {0, 0, 0, 0}); expect_status(c, 4, "read block while running");
    Frame e = crc_cmd(0, 10); expect_status(e, 4, "crc while running");
    Frame f = story_cmd({1}, 3, 1); expect_status(f, 4, "second story while running");
    Frame g = step_cmd(1, 0, 0); expect_status(g, 4, "step while running");
    Frame p = ping(); CHK(p.ok && p.status == 0, "ping while running");
    Frame s = txn(4, {}); CHK(s.ok && s.status == 0 && s.pay.size() == 16 && (s.pay[0] & 3) == 3, "status while running: flags %02x", s.ok && s.pay.size() ? s.pay[0] : 0);
    int k = 0; Ev ev; bool fin = false; ll sumclk = 0;
    while (!fin) {
      if (!get_event(ev)) { CHK(false, "event %d missing", k); break; }
      CHK(ev.cmd == 0x82, "event kind"); CHK(ev.tok == exp_tok(k), "event %d token RTL %d model %d", k, ev.tok, exp_tok(k)); CHK(ev.pos == exp_pos(k), "event %d pos", k);
      CHK(ev.clk > 1000 && ev.tot >= ev.clk, "clock counters %lld %lld", ev.clk, ev.tot); sumclk += ev.clk;
      CHK(ev.reason == (k == 7 ? 2 : 0), "event %d reason %d", k, ev.reason); fin = ev.reason != 0; k++;
    }
    CHK(k == 8, "8 tokens expected, got %d", k);
    run_ticks(200000); Frame s2 = txn(4, {}); CHK(s2.ok && s2.status == 0 && (s2.pay[0] & 6) == 0 && s2.pay[7] == 2, "status after the story: flags %02x reason %d", s2.pay[0], s2.pay[7]);
    Frame s3 = txn(4, {}); (void)s3;
  }
  section("single step with logits (positions 0..8, KV cache kept between steps)");
  {
    auto st = load64(steps); size_t q = 0; int n = (int)st[q++]; std::vector<int> tk(n), am(n); for (int i = 0; i < n; i++) tk[i] = (int)st[q++]; for (int i = 0; i < n; i++) am[i] = (int)st[q++];
    int nl = (int)st[q++]; std::vector<const int64_t*> lg(n, nullptr); for (int i = 0; i < nl; i++) { int pos = (int)st[q]; lg[pos] = &st[q + 1]; q += 513; }
    for (int pos = 0; pos <= 8; pos++) {
      bool want = lg[pos] != nullptr || pos == 3;
      Frame f = step_cmd(tk[pos], pos, want ? 1 : 0);
      CHK(f.ok && f.status == 0 && f.cmd == 3, "step %d reply", pos); if (!(f.ok && f.status == 0)) continue;
      int a = (f.pay[0] << 8) | f.pay[1], p = (f.pay[2] << 8) | f.pay[3]; ll clk = ((ll)f.pay[4] << 24) | (f.pay[5] << 16) | (f.pay[6] << 8) | f.pay[7];
      CHK(a == am[pos], "step %d argmax RTL %d model %d", pos, a, am[pos]); CHK(p == pos, "step %d position", pos); CHK(clk > 1000, "step clocks");
      if (want) {
        CHK(f.pay.size() == 8 + 2048, "logit payload length %zu", f.pay.size());
        if (lg[pos] && f.pay.size() == 2056) { int bad = 0; for (int i = 0; i < 512; i++) { int32_t v = f.pay[8 + 4 * i] | (f.pay[9 + 4 * i] << 8) | (f.pay[10 + 4 * i] << 16) | (f.pay[11 + 4 * i] << 24); if (v != lg[pos][i]) bad++; }
          CHK(bad == 0, "step %d: %d logits differ", pos, bad); }
      }
    }
  }
  section("abort in the middle of a story, then a new story works");
  {
    Frame a = story_cmd({1}, 100, 1); expect_status(a, 0, "story start");
    Ev ev; int k = 0; for (; k < 3; k++) { CHK(get_event(ev) && ev.tok == exp_tok(k) && ev.reason == 0, "token %d before abort", k); }
    Frame ab = txn(7, {}); expect_status(ab, 0, "abort");
    bool fin = false; int extra = 0;
    while (!fin) { if (!get_event(ev)) { CHK(false, "no final event after abort"); break; } CHK(ev.tok == exp_tok(k), "token %d after abort", k); k++; extra++; fin = ev.reason != 0; if (fin) CHK(ev.reason == 4, "abort reason %d", ev.reason); }
    CHK(extra >= 1 && extra <= 3, "tokens after the abort: %d", extra);
    run_ticks(100000); Frame s = txn(4, {}); CHK(s.ok && s.status == 0 && (s.pay[0] & 6) == 0, "not running after the abort");
    Frame b = story_cmd({1}, 4, 1); expect_status(b, 0, "story after abort");
    for (int j = 0; j < 4; j++) { CHK(get_event(ev) && ev.tok == exp_tok(j), "token %d of the story after the abort", j); }
    Frame ab2 = txn(7, {}); expect_status(ab2, 0, "abort when idle"); Frame pp = ping(); CHK(pp.ok && pp.status == 0, "ping");
  }
  section("wrong checksum, unknown command, bad arguments, cut frame");
  {
    Frame f = txn(1, {}, 1); expect_status(f, 1, "ping with a wrong checksum");
    Frame u = txn(0x7E, {}); expect_status(u, 2, "unknown command");
    expect_status(story_cmd({1, 2, 3}, 0, 1), 3, "max_new 0");
    expect_status(story_cmd({1, 2, 3}, 5, 2), 3, "flags 2");
    expect_status(story_cmd({}, 5, 1, 0), 3, "n_prompt 0");
    expect_status(story_cmd({1, 2, 3}, 600, 1), 3, "max_new 600");
    expect_status(story_cmd({1, 2, 3}, 5, 1, 3, 1, 512), 3, "prompt token 512");
    expect_status(step_cmd(512, 0, 0), 3, "step token 512"); expect_status(step_cmd(1, 512, 0), 3, "step position 512");
    expect_status(step_cmd(1, 3, 2), 3, "step flags 2");
    expect_status(txn(6, {0x1F, 0xFF, 0xFF, 1}), 3, "read block beyond the memory");
    expect_status(txn(5, {0, 0, 0, 64}), 3, "write block of 65 words");
    expect_status(crc_cmd(0, 0), 3, "crc of 0 words"); expect_status(crc_cmd(0x1FFFFF, 2), 3, "crc beyond the memory");
    Frame pp = ping(); CHK(pp.ok && pp.status == 0, "ping after the bad frames");
    send_bytes({0xA5, 0x08, 0x00, 0x00}); send_idle_wait(); run_clocks(620000); CHK(rxq.empty(), "reply to a cut frame");
    Frame p2 = ping(); CHK(p2.ok && p2.status == 0, "ping after the cut frame");
    send_bytes({0xA5, 0x03, 0x00}); send_idle_wait(); run_clocks(620000);          // cut in the body, then a whole frame must be understood
    Frame p3 = ping(); CHK(p3.ok && p3.status == 0, "ping after the second cut frame");
  }
  section("CRC mismatch after one changed byte, and after the repair");
  {
    uint32_t good = crc_bytes(IMG, 0, IMG.size());
    std::vector<uint32_t> w = {IMG[5000] ^ 0x00004000u}; std::vector<uint32_t> img2 = IMG; img2[5000] = w[0];
    expect_status(write_block(5000, w), 0, "write the changed word");
    Frame c = crc_cmd(0, (int)IMG.size()); CHK(c.ok && c.status == 0 && crc_of(c) != good && crc_of(c) == crc_bytes(img2, 0, img2.size()), "crc after the change: %08x good %08x", crc_of(c), good);
    expect_status(write_block(5000, {IMG[5000]}), 0, "repair");
    Frame c2 = crc_cmd(0, (int)IMG.size()); CHK(c2.ok && c2.status == 0 && crc_of(c2) == good, "crc after the repair");
  }
  section("story after all that: tokens still identical to the model");
  {
    Frame a = story_cmd({1}, 5, 1); expect_status(a, 0, "story start"); Ev ev; FILE* tf = tokfile.empty() ? nullptr : fopen(tokfile.c_str(), "w");
    for (int j = 0; j < 5; j++) { bool ok = get_event(ev); CHK(ok && ev.tok == exp_tok(j), "token %d", j); if (tf && ok) fprintf(tf, "%d\n", ev.tok); }
    if (tf) fclose(tf);
  }
  printf("RESULT: sections=%d checks=%lld failures=%lld framing_errors=%ld violations=%ld clocks=%ld\n", sections, checks, fails, framing_errors, M.total_viol, (long)(tickn / 16));
  M.report("story top");
  delete d;
  return (fails || framing_errors || M.total_viol) ? 1 : 0;
}
