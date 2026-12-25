// Verilator testbench for board_top at UART bit level. Usage: tb_board <digit_vectors.txt> [images=30]
#include "Vboard_top.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <deque>
#include <vector>
#include <random>

static Vboard_top* d;
static const int BIT = 234;                 // host bit time in clocks
static std::deque<uint8_t> rxq;             // bytes decoded from the board's tx line
static long tclk = 0;
static int fails = 0;
#define CHECK(c, ...) do { if (!(c)) { fails++; if (fails <= 20) { printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); } } } while (0)

// bit-level decoder of the board's tx line (samples in the middle of each bit)
static int dstate = 0, dcnt = 0, dbit = 0; static uint8_t dsh = 0; static long framing_errors = 0;
static void tick() {
    d->clk_27 = 0; d->eval(); d->clk_27 = 1; d->eval(); tclk++;
    int t = d->uart_tx;
    switch (dstate) {
        case 0: if (!t) { dstate = 1; dcnt = BIT / 2; } break;
        case 1: if (--dcnt == 0) { if (!t) { dstate = 2; dcnt = BIT; dbit = 0; dsh = 0; } else dstate = 0; } break;
        case 2: if (--dcnt == 0) { dsh = (uint8_t)((dsh >> 1) | (t << 7)); dcnt = BIT; if (++dbit == 8) dstate = 3; } break;
        case 3: if (--dcnt == 0) { if (t) rxq.push_back(dsh); else framing_errors++; dstate = 0; } break;
    }
}
static void idle(long n) { while (n--) tick(); }
static void send_byte(uint8_t b, int bit = BIT, int stop = 1) {
    d->uart_rx = 0; for (int i = 0; i < bit; i++) tick();
    for (int k = 0; k < 8; k++) { d->uart_rx = (b >> k) & 1; for (int i = 0; i < bit; i++) tick(); }
    d->uart_rx = stop; for (int i = 0; i < bit; i++) tick();
}
static void send_frame(const std::vector<uint8_t>& body, int bit = BIT) {   // body = cmd + payload; adds sync and checksum
    send_byte(0xA5, bit); unsigned s = 0;
    for (uint8_t b : body) { send_byte(b, bit); s += b; }
    send_byte((uint8_t)s, bit);
}
struct Reply { bool ok = false; int status = -1, cmd = -1, pred = -1, cycles = -1; std::vector<int> hid, lg; std::vector<uint8_t> raw; bool cs_ok = false; };
static Reply get_reply(long limit = 400000) {
    Reply r; long t0 = tclk;
    auto need = [&](size_t n) { while (rxq.size() < n && tclk - t0 < limit) tick(); return rxq.size() >= n; };
    if (!need(3)) return r;
    int status = rxq[1];
    size_t total = (status != 0) ? 4 : (rxq[2] == 1 ? 8 : 91);
    if (!need(total)) return r;
    for (size_t i = 0; i < total; i++) { r.raw.push_back(rxq.front()); rxq.pop_front(); }
    unsigned s = 0; for (size_t i = 1; i + 1 < total; i++) s += r.raw[i];
    r.cs_ok = ((s & 0xFF) == r.raw[total - 1]) && r.raw[0] == 0x5A;
    if (!r.cs_ok && getenv("DBG")) { for (auto b : r.raw) printf("%02x ", b); printf(" sum %02x\n", s & 0xFF); }
    r.status = r.raw[1]; r.cmd = r.raw[2]; r.ok = true;
    if (total == 91) {
        r.pred = r.raw[3]; r.cycles = (r.raw[4] << 8) | r.raw[5];
        for (int i = 0; i < 42; i++) { int v = (int16_t)((r.raw[6 + 2 * i] << 8) | r.raw[7 + 2 * i]); (i < 32 ? r.hid : r.lg).push_back(v); }
    }
    return r;
}
struct Img { int idx, label, pred, px[64], pre[32], h[32], lg[10]; };

int main(int argc, char** argv) {
    if (argc < 2) return 2;
    int nimg = argc > 2 ? atoi(argv[2]) : 30;
    FILE* f = fopen(argv[1], "r"); if (!f) return 2;
    std::vector<Img> imgs; Img m;
    while (fscanf(f, "%d %d %d", &m.idx, &m.label, &m.pred) == 3) {
        for (int i = 0; i < 64; i++) if (fscanf(f, "%d", &m.px[i]) != 1) return 2;
        for (int i = 0; i < 32; i++) if (fscanf(f, "%d", &m.pre[i]) != 1) return 2;
        for (int i = 0; i < 32; i++) if (fscanf(f, "%d", &m.h[i]) != 1) return 2;
        for (int i = 0; i < 10; i++) if (fscanf(f, "%d", &m.lg[i]) != 1) return 2;
        imgs.push_back(m);
    }
    if ((int)imgs.size() < nimg) nimg = (int)imgs.size();
    d = new Vboard_top; d->uart_rx = 1; d->clk_27 = 0;
    idle(100);
    long n_img = 0, bad_pred = 0, bad_h = 0, bad_lg = 0, bad_cs = 0, bad_cyc = 0, bad_status = 0; int cyc_min = 1 << 30, cyc_max = 0;
    auto run_image = [&](const Img& im, int bit = BIT) {
        std::vector<uint8_t> body{0x02}; for (int i = 0; i < 64; i++) body.push_back((uint8_t)im.px[i]);
        send_frame(body, bit); Reply r = get_reply(); n_img++;
        if (!r.ok || r.status != 0) { bad_status++; CHECK(false, "image %d: no good reply (ok %d status %d)", im.idx, r.ok, r.status); return; }
        if (!r.cs_ok) bad_cs++;
        if (r.pred != im.pred) bad_pred++;
        for (int i = 0; i < 32; i++) if (r.hid[i] != im.h[i]) { bad_h++; break; }
        for (int i = 0; i < 10; i++) if (r.lg[i] != im.lg[i]) { bad_lg++; break; }
        if (r.cycles < cyc_min) cyc_min = r.cycles; if (r.cycles > cyc_max) cyc_max = r.cycles;
    };

    // 1. ping
    send_frame({0x01}); Reply r = get_reply();
    CHECK(r.ok && r.status == 0 && r.cmd == 1 && r.cs_ok && r.raw.size() == 8 && r.raw[3] == 0x53 && r.raw[6] == 0x01, "ping reply");
    printf("ping: %s\n", r.ok ? "answered, id 53 44 47 01" : "NO ANSWER");
    // 2. images, one after the other (the host waits for each reply)
    for (int i = 0; i < nimg; i++) run_image(imgs[i]);
    printf("images %ld: bad status %ld, prediction %ld, hidden %ld, logits %ld, reply checksum %ld, cycles %d..%d\n", n_img, bad_status, bad_pred, bad_h, bad_lg, bad_cs, cyc_min, cyc_max);
    // 3. wrong checksum: error reply, then the next good frame works
    { std::vector<uint8_t> body{0x02}; for (int i = 0; i < 64; i++) body.push_back((uint8_t)imgs[3].px[i]);
      send_byte(0xA5); unsigned s = 0; for (uint8_t b : body) { send_byte(b); s += b; } send_byte((uint8_t)(s + 1));
      r = get_reply(); CHECK(r.ok && r.status == 1 && r.cs_ok && r.raw.size() == 4, "wrong checksum must give status 1");
      printf("wrong checksum: status %d (expect 1)\n", r.status); }
    long b0 = n_img; run_image(imgs[4]); CHECK(bad_status == 0, "recovery after bad checksum"); (void)b0;
    // 4. cut frame (sync, command, 30 of 64 pixels), silence longer than the timeout, then good frames
    { send_byte(0xA5); send_byte(0x02); for (int i = 0; i < 30; i++) send_byte((uint8_t)imgs[5].px[i]);
      idle(300000); CHECK(rxq.empty(), "a cut frame must not be answered");
      run_image(imgs[5]); run_image(imgs[6]); printf("cut frame: no reply, then 2 images %s\n", bad_status == 0 && bad_pred == 0 && bad_h == 0 ? "ok" : "BAD"); }
    // 5. garbage bytes (no 0xA5), a byte with a bad stop bit, then a good frame
    { std::mt19937 g(5); for (int i = 0; i < 40; i++) { uint8_t b = (uint8_t)g(); if (b == 0xA5) b = 0x11; send_byte(b); }
      send_byte(0xA5, BIT, 0); idle(3 * BIT); /* bad stop bit: dropped, line idles low->high */
      send_byte(0x00); send_byte(0xFF); run_image(imgs[7]); CHECK(rxq.empty(), "garbage gave a reply"); printf("garbage: ignored, image after it %s\n", bad_status == 0 && bad_pred == 0 ? "ok" : "BAD"); }
    // 6. unknown command, pixel above 16
    { send_frame({0x77}); r = get_reply(); CHECK(r.ok && r.status == 2 && r.cs_ok, "unknown command status 2"); printf("unknown command: status %d (expect 2)\n", r.status);
      std::vector<uint8_t> body{0x02}; for (int i = 0; i < 64; i++) body.push_back((uint8_t)imgs[8].px[i]); body[10] = 17; send_frame(body);
      r = get_reply(); CHECK(r.ok && r.status == 3 && r.cs_ok, "pixel 17 status 3"); printf("pixel 17: status %d (expect 3)\n", r.status);
      run_image(imgs[8]); }
    // 7. back to back: next frame starts right after the last reply byte; also with host bit time 1 clock short and long (tolerance)
    for (int i = 10; i < 20; i++) run_image(imgs[i]);
    for (int i = 20; i < 25 && i < nimg; i++) run_image(imgs[i], BIT - 1);
    for (int i = 25; i < 30 && i < nimg; i++) run_image(imgs[i], BIT + 1);
    // 8. ping between images
    send_frame({0x01}); r = get_reply(); CHECK(r.ok && r.status == 0, "ping between images");
    idle(2000);
    CHECK(rxq.empty(), "extra bytes from the board");
    CHECK(framing_errors == 0, "framing errors on the board's tx line: %ld", framing_errors);
    CHECK(n_img > 0 && bad_pred == 0 && bad_h == 0 && bad_lg == 0 && bad_cs == 0 && bad_status == 0, "image comparison");
    CHECK(cyc_min == cyc_max, "cycle count not constant");
    printf("TOTAL images sent %ld, bad status %ld, prediction %ld, hidden %ld, logits %ld, checksum %ld, cycles %d..%d, board tx framing errors %ld, check failures %d\n",
           n_img, bad_status, bad_pred, bad_h, bad_lg, bad_cs, cyc_min, cyc_max, framing_errors, fails);
    printf(fails == 0 ? "BOARD_TOP SIM PASSED\n" : "BOARD_TOP SIM FAILED\n");
    d->final(); delete d; return fails ? 1 : 0;
}
