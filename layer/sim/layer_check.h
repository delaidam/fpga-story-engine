// Expected values of one layer (written by gen/gen.py from model_int.py) and the comparison with the trace events of the RTL.
#pragma once
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <vector>
#include <string>
typedef long long ll;
struct LayerExpect {
  static const int NID = 25;
  std::vector<int64_t> d;
  std::vector<size_t> off;            // start of every position record
  int64_t npos = 0, layer = 0;
  // current position
  int pos = 0;
  const int64_t* arr[NID]; int64_t asz[NID];
  std::vector<uint8_t> seen[NID];
  ll compared = 0, bad = 0, missing = 0, extra = 0;
  ll per_id[NID] = {0};
  bool load(const char* path) {
    FILE* f = fopen(path, "rb"); if (!f) { printf("FAIL: cannot open %s\n", path); return false; }
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    d.resize(n / 8); if (fread(d.data(), 8, d.size(), f) != d.size()) { fclose(f); return false; } fclose(f);
    npos = d[0]; layer = d[1]; size_t p = 2;
    for (int i = 0; i < npos; i++) {
      off.push_back(p); p += 1 + 64;
      for (int k = 0; k < NID; k++) p += 1 + d[p];
    }
    return p == d.size();
  }
  const int64_t* x_in(int p) const { return &d[off[p] + 1]; }
  void begin(int p) {
    pos = p; size_t q = off[p] + 1 + 64;
    for (int k = 0; k < NID; k++) { asz[k] = d[q]; arr[k] = &d[q + 1]; q += 1 + d[q]; seen[k].assign(asz[k], 0); }
  }
  const int64_t* x_out() const { return arr[24]; }
  void event(int id, int idx, ll val) {
    if (id >= NID) { bad++; return; }
    ll flat = idx;
    if (id == 8 || id == 9 || id == 11) { int h = idx >> 9, t = idx & 511; flat = (ll)h * (pos + 1) + t; if (t > pos) { bad++; if (bad < 10) printf("FAIL: pos %d id %d idx %d beyond the position\n", pos, id, idx); return; } }
    if (id == 0 || id == 16) flat = 0;
    if (flat < 0 || flat >= asz[id]) { bad++; if (bad < 10) printf("FAIL: pos %d id %d idx %d out of range (size %lld)\n", pos, id, idx, (ll)asz[id]); return; }
    if (seen[id][flat]) { bad++; if (bad < 10) printf("FAIL: pos %d id %d flat %lld seen twice\n", pos, id, flat); return; }
    seen[id][flat] = 1; compared++; per_id[id]++;
    if (arr[id][flat] != val) { bad++; if (bad < 10) printf("FAIL: layer %lld pos %d id %d (%s) element %lld: RTL %lld model %lld\n", (ll)layer, pos, id, name(id), flat, val, (ll)arr[id][flat]); }
  }
  bool end() {         // every expected element was seen exactly once
    bool ok = true;
    for (int k = 0; k < NID; k++) if (k != 24)       // xf is checked from the x RAM, the trace also has it
      for (int64_t i = 0; i < asz[k]; i++) if (!seen[k][i]) { missing++; ok = false; if (missing < 10) printf("FAIL: pos %d id %d (%s) element %lld never seen\n", pos, k, name(k), (ll)i); break; }
    for (int64_t i = 0; i < asz[24]; i++) if (!seen[24][i]) { missing++; ok = false; if (missing < 10) printf("FAIL: pos %d xf element %lld never seen\n", pos, (ll)i); break; }
    return ok;
  }
  static const char* name(int id) {
    static const char* n[NID] = {"ss1", "n1", "h1", "qp", "q", "kp", "k", "v", "score", "e", "z", "p", "o.acc", "o", "wo", "xa", "ss2", "n2", "h2", "g", "u", "silu", "hu", "w2", "xf"};
    return id < NID ? n[id] : "?";
  }
};
static inline ll sext40(uint64_t v) { v &= (1ULL << 40) - 1; return (ll)((v ^ (1ULL << 39)) - (1ULL << 39)); }
