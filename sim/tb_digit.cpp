// Verilator testbench for digit_top: every test image is run through the RTL; predicted digit, all 32 hidden values (before and
// after ReLU) and all 10 logits are compared with the Python integer model (digits/digit_vectors.txt).
#include "Vdigit_top.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <vector>
#include <random>

int main(int argc, char** argv) {
    if (argc < 2) return 2;
    FILE* f = fopen(argv[1], "r"); if (!f) { fprintf(stderr, "cannot open %s\n", argv[1]); return 2; }
    std::mt19937_64 rng(7);
    Vdigit_top* d = new Vdigit_top;
    auto tick = [&]() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); };
    d->rst = 1; d->img_we = 0; d->start = 0; for (int i = 0; i < 5; i++) tick(); d->rst = 0; tick();
    int idx, label, pred, px[64], pre[32], h[32], lg[10];
    long images = 0, wrong_pred = 0, mism = 0, correct_vs_label = 0, cyc_min = 1 << 30, cyc_max = 0, cyc_sum = 0, perr = 0, values = 0;
    while (fscanf(f, "%d %d %d", &idx, &label, &pred) == 3) {
        for (int i = 0; i < 64; i++) if (fscanf(f, "%d", &px[i]) != 1) return 2;
        for (int i = 0; i < 32; i++) if (fscanf(f, "%d", &pre[i]) != 1) return 2;
        for (int i = 0; i < 32; i++) if (fscanf(f, "%d", &h[i]) != 1) return 2;
        for (int i = 0; i < 10; i++) if (fscanf(f, "%d", &lg[i]) != 1) return 2;
        // load image in random order with random gaps
        int order[64]; for (int i = 0; i < 64; i++) order[i] = i;
        for (int i = 63; i > 0; i--) { int j = rng() % (i + 1); int t = order[i]; order[i] = order[j]; order[j] = t; }
        for (int k = 0; k < 64; k++) {
            if (rng() % 4 == 0) { d->img_we = 0; tick(); }
            d->img_we = 1; d->img_addr = order[k]; d->img_data = (uint16_t)(px[order[k]] << 10); tick();
        }
        d->img_we = 0; tick();
        d->start = 1; tick(); d->start = 0;
        long cyc = 1; int nh = 0, nl = 0; bool bad = false;
        // the start edge has been taken; count clocks until done is seen
        while (!d->done && cyc < 5000) {
            d->clk = 0; d->eval(); d->clk = 1; d->eval(); cyc++;
            if (d->obs_valid) {
                int v = (int16_t)d->obs_val, p = (int16_t)d->obs_pre, i = d->obs_idx; values++;
                if (!d->obs_is_logit) { if (i != nh || p != pre[i] || v != h[i]) bad = true; nh++; }
                else { if (i != nl || p != lg[i] || v != lg[i]) bad = true; nl++; }
            }
        }
        if (d->done && d->obs_valid == 0) { /* obs of the last logit is registered, it appears one clock after done */ }
        // one more clock to capture the final registered observation
        d->clk = 0; d->eval(); d->clk = 1; d->eval();
        if (d->obs_valid) { int v = (int16_t)d->obs_val, p = (int16_t)d->obs_pre, i = d->obs_idx; values++; if (!d->obs_is_logit || i != nl || p != lg[i] || v != lg[i]) bad = true; nl++; }
        if (nh != 32 || nl != 10) bad = true;
        if (!d->done) bad = true;
        if ((int)d->result != pred) { wrong_pred++; bad = true; }
        if ((int)d->result == label) correct_vs_label++;
        if (d->busy) perr++;
        if (bad) { mism++; if (mism <= 5) fprintf(stderr, "MISMATCH image %d: rtl result %d model %d (hidden %d, logits %d seen)\n", idx, (int)d->result, pred, nh, nl); }
        images++; cyc_sum += cyc; if (cyc < cyc_min) cyc_min = cyc; if (cyc > cyc_max) cyc_max = cyc;
        tick(); tick();
    }
    printf("DIGITS images %ld, images with any mismatch %ld (prediction mismatches %ld), values compared %ld, RTL accuracy vs label %.1f %%, cycles per image min %ld max %ld mean %.1f, protocol errors %ld\n",
           images, mism, wrong_pred, values, 100.0 * correct_vs_label / images, cyc_min, cyc_max, (double)cyc_sum / images, perr);
    d->final(); delete d;
    return (mism == 0 && perr == 0 && images == 1000) ? 0 : 1;
}
