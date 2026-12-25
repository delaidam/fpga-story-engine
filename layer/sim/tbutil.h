// Small helpers for the unit test benches: vector files are text, one test per line, integers separated by blanks.
#pragma once
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <string>
#include <vector>
#include <cstring>

typedef long long ll;
static std::vector<std::vector<ll>> read_lines(const char* path, const char* skip_prefix = nullptr) {
  std::vector<std::vector<ll>> out;
  FILE* f = fopen(path, "r");
  if (!f) { printf("FAIL: cannot open %s\n", path); exit(2); }
  std::vector<char> buf(1 << 20);
  while (fgets(buf.data(), (int)buf.size(), f)) {
    std::vector<ll> v; char* p = buf.data();
    if (skip_prefix && p[0] == skip_prefix[0]) p += 2;
    for (;;) { char* e; ll x = strtoll(p, &e, 10); if (e == p) break; v.push_back(x); p = e; }
    if (!v.empty()) out.push_back(v);
  }
  fclose(f);
  return out;
}
static inline ll sext(ll v, int bits) { ll m = 1LL << (bits - 1); v &= (1LL << bits) - 1; return (v ^ m) - m; }
static long g_fails = 0;
#define CHECK(c, ...) do { if (!(c)) { g_fails++; if (g_fails <= 20) { printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); } } } while (0)
static uint64_t g_rs = 0x9E3779B97F4A7C15ull;
static inline uint64_t rnd64() { g_rs ^= g_rs << 13; g_rs ^= g_rs >> 7; g_rs ^= g_rs << 17; return g_rs; }
