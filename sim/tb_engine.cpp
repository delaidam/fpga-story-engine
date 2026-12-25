// Verilator testbench for the engine. Usage: tb_engine <vector file> <stall mode> <seed>
// Expected sums and results come from the Python vector file. The testbench only streams the operands and compares.
#include "Vengine.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <random>
#include <vector>

struct Case { int n, shift, sel; int64_t sum, res; std::vector<int32_t> a, b; };

static std::vector<Case> load(const char* fn) {
    std::vector<Case> v; FILE* f = fopen(fn, "r");
    if (!f) { fprintf(stderr, "cannot open %s\n", fn); exit(2); }
    Case c; long long sum, res;
    while (fscanf(f, "%d %d %d %lld %lld", &c.n, &c.shift, &c.sel, &sum, &res) == 5) {
        c.sum = sum; c.res = res; c.a.resize(c.n); c.b.resize(c.n);
        for (int i = 0; i < c.n; i++) if (fscanf(f, "%d", &c.a[i]) != 1) exit(2);
        for (int i = 0; i < c.n; i++) if (fscanf(f, "%d", &c.b[i]) != 1) exit(2);
        v.push_back(c);
    }
    fclose(f); return v;
}

// stall modes: percent chance that the source offers data / the sink is ready, per clock
static const int PIN[]  = {100, 70, 30, 100, 15, 50};
static const int POUT[] = {100, 70, 30, 15, 100, 50};

int main(int argc, char** argv) {
    if (argc < 4) { fprintf(stderr, "usage: tb_engine vec mode seed\n"); return 2; }
    std::vector<Case> cs = load(argv[1]); int mode = atoi(argv[2]); std::mt19937_64 rng(atoll(argv[3]));
    Vengine* d = new Vengine;
    auto pct = [&](int p) { return (int)(rng() % 100) < p; };
    auto rnd17 = [&]() { return (uint32_t)(rng() & 0x1FFFF); };
    auto tick = [&]() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); };

    d->rst = 1; d->in_valid = 0; d->out_ready = 0; d->in_en = 0; d->in_last = 0; d->in_shift = 0; d->in_sel = 0;
    for (int i = 0; i < 5; i++) tick();
    d->rst = 0;

    size_t ci = 0, oi = 0; int bi = 0; bool presenting = false;
    uint64_t cyc = 0, beats = 0, checked = 0, mism = 0, perr = 0, idle = 0;
    bool prev_stall = false; int64_t pv_sum = 0, pv_res = 0; long lat_acc = -1, lat = -1;
    int pin = PIN[mode], pout = POUT[mode]; uint64_t phase = 0;
    // beat registers
    uint32_t A[4], B[4]; uint32_t en = 0, last = 0; int sh = 0, sel = 0;

    while (oi < cs.size()) {
        if (mode == 5 && (cyc % 97) == 0) { pin = (int)(rng() % 101); pout = (int)(rng() % 101); phase++; }
        if (!presenting && ci < cs.size() && pct(pin)) {      // build the next beat
            const Case& c = cs[ci]; int base = bi * 4, rem = c.n - base; int cnt = rem > 4 ? 4 : rem;
            last = (rem <= 4); en = (1u << cnt) - 1;
            for (int l = 0; l < 4; l++) {
                if (l < cnt) { A[l] = (uint32_t)c.a[base + l] & 0x1FFFF; B[l] = (uint32_t)c.b[base + l] & 0x1FFFF; }
                else { A[l] = rnd17(); B[l] = rnd17(); }    // masked lane: random garbage, must not matter
            }
            if (last) { sh = c.shift; sel = c.sel; } else { sh = (int)(rng() % 49) - 8; sel = (int)(rng() % 4); }   // only the last beat's values count
            presenting = true;
        }
        if (!presenting) { for (int l = 0; l < 4; l++) { A[l] = rnd17(); B[l] = rnd17(); } en = rng() & 15; last = rng() & 1; sh = (int)(rng() % 49) - 8; sel = rng() & 3; }
        d->in_valid = presenting;
        // pack the lanes into the 68-bit ports
        for (int w = 0; w < 3; w++) { d->in_a[w] = 0; d->in_b[w] = 0; }
        for (int l = 0; l < 4; l++) for (int k = 0; k < 17; k++) {
            int bit = l * 17 + k; if ((A[l] >> k) & 1) d->in_a[bit / 32] |= 1u << (bit % 32); if ((B[l] >> k) & 1) d->in_b[bit / 32] |= 1u << (bit % 32);
        }
        d->in_en = en; d->in_last = last; d->in_shift = sh & 0x7F; d->in_sel = sel;
        d->out_ready = pct(pout);
        d->clk = 0; d->eval();                                 // settle combinational outputs (in_ready depends on out_ready)

        bool acc = d->in_valid && d->in_ready, fire = d->out_valid && d->out_ready;
        int64_t osum = (int64_t)(((int64_t)d->out_sum << 24) >> 24);   // 40-bit signed
        int64_t ores = (int32_t)(d->out_res << 15) >> 15;               // 17-bit signed
        if (prev_stall && (!d->out_valid || osum != pv_sum || ores != pv_res)) { perr++; if (perr < 5) fprintf(stderr, "protocol: output changed while stalled at cycle %llu\n", (unsigned long long)cyc); }
        if (d->out_valid && lat < 0 && lat_acc >= 0 && mode == 0) lat = (long)cyc - lat_acc;
        if (fire) {
            if (oi >= ci) { perr++; fprintf(stderr, "output without a dot product\n"); break; }
            const Case& c = cs[oi]; checked++;
            if (osum != c.sum || ores != c.res) { mism++; if (mism <= 5) fprintf(stderr, "MISMATCH case %zu (n=%d shift=%d sel=%d): sum %lld expect %lld, res %lld expect %lld\n", oi, c.n, c.shift, c.sel, (long long)osum, (long long)c.sum, (long long)ores, (long long)c.res); }
            oi++;
        }
        prev_stall = d->out_valid && !d->out_ready; pv_sum = osum; pv_res = ores;
        if (acc) {
            beats++; presenting = false;
            if (last) { if (ci == 0) lat_acc = (long)cyc; ci++; bi = 0; } else bi++;
        }
        d->clk = 1; d->eval(); cyc++;
        idle = (acc || fire) ? 0 : idle + 1;
        if (idle > 20000) { fprintf(stderr, "deadlock at cycle %llu\n", (unsigned long long)cyc); perr++; break; }
    }
    // after the last result there must be nothing more
    for (int i = 0; i < 40; i++) { d->in_valid = 0; d->out_ready = 1; tick(); if (d->out_valid) { perr++; fprintf(stderr, "extra output\n"); break; } }
    printf("ENGINE %s mode %d: dot products %llu/%zu, beats %llu, cycles %llu, mismatches %llu, protocol errors %llu", argv[1], mode, (unsigned long long)checked, cs.size(), (unsigned long long)beats, (unsigned long long)cyc, (unsigned long long)mism, (unsigned long long)perr);
    if (mode == 0) printf(", latency last-beat-accepted to out_valid %ld clocks", lat);
    printf("\n");
    bool ok = (mism == 0 && perr == 0 && checked == cs.size());
    d->final(); delete d; return ok ? 0 : 1;
}
