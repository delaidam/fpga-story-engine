// Behavioural model of the embedded 64 Mbit SDR SDRAM (4 banks x 2048 rows x 256 columns x 32 bit) with a protocol checker.
// Written from the usual SDR SDRAM rules (see sdram/README.md for the values and where they come from), not from the controller.
// Time is in picoseconds (double). The model sees the pins as the memory would: every controller output change is a "launch"
// that is uncertain between tco_min and tco_max after the system clock edge, the memory samples on its own clock edge, and the
// read data appear tAC (max) after the edge and stay until tOH (min) after the next edge.
//
// The model counts a violation for: command before the power-up wait or before the initialisation is complete, wrong first
// command, MRS before two refreshes, wrong mode (burst length, CAS latency), any timing violation (tRCD, tRP, tRAS min and max,
// tRC, tRRD, tRFC, tMRD, tWR), activate on an open bank, read or write on a closed bank, refresh with an open bank, missed refresh
// (fewer than 4096 auto refreshes in any 64 ms), data bus conflict, setup or hold violation of a pin at the memory clock edge,
// write without driven data, read of a byte that was never written, unsupported commands (burst terminate, auto precharge, CKE low).
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <string>
#include <vector>

struct Pins {
  uint8_t cke = 1, cs_n = 1, ras_n = 1, cas_n = 1, we_n = 1, dqm = 0xF, ba = 0;
  uint16_t addr = 0;
  uint32_t dq = 0;
  uint8_t oe = 0;
  bool operator==(const Pins& o) const {
    return cke == o.cke && cs_n == o.cs_n && ras_n == o.ras_n && cas_n == o.cas_n && we_n == o.we_n && dqm == o.dqm && ba == o.ba &&
           addr == o.addr && oe == o.oe && (oe ? dq == o.dq : true);
  }
};

enum Fault { FAULT_NONE = 0, FAULT_STUCK_BIT = 1, FAULT_ALIAS_BANK = 2 };

class SdramModel {
 public:
  // ---- values of the data sheet rules (ns); "assumed" ones are listed in the README ----
  double tRCD = 20, tRP = 20, tRAS = 45, tRASmax = 100000, tRC = 70, tRFC = 70, tWR = 15, tRRD = 15, tPOWER = 200000, tREF = 64e6;
  int    nREF = 4096;                              // auto refresh commands needed in tREF
  double tAC = 6.0, tOH = 2.5, tLZ = 1.0, tHZ = 6.0, tSU = 1.5, tH = 0.8;
  // pad level assumptions of the test bench (ns)
  double tco_min = 1.5, tco_max = 3.5;             // system clock edge to pad, controller output register in the IO cell
  double din_min = 0.5, din_max = 2.0, tsu_in = 0.6, th_in = 0.3;   // pad to input register of the controller
  int    exp_cl = 2, exp_bl = 1;
  double period_ps = 18518.5;
  Fault  fault = FAULT_NONE;
  int    stuck_bit = 13;
  bool   verbose = true;
  bool   allow_unwritten_read = false;

  std::vector<uint32_t> mem;                       // physical index = bank << 19 | row << 8 | column
  std::vector<uint8_t>  wr;                        // bytes written (bit i = byte i)

  std::map<std::string, long> viol;
  long total_viol = 0;
  long n_act = 0, n_rd = 0, n_wr = 0, n_pre = 0, n_ref = 0, n_edges = 0;
  double last_viol_t = 0;

  SdramModel() : mem(1u << 21), wr(1u << 21, 0), rng(88172645463325252ull) {
    for (auto& w : mem) w = (uint32_t)next();
  }

  static uint32_t phys(uint32_t waddr) {           // controller word address {row, bank, column} to physical index
    uint32_t row = (waddr >> 10) & 0x7FF, bank = (waddr >> 8) & 3, col = waddr & 0xFF;
    return (bank << 19) | (row << 8) | col;
  }
  void backdoor_write(uint32_t waddr, uint32_t v) { uint32_t i = phys(waddr); mem[i] = v; wr[i] = 0xF; }
  uint32_t backdoor_read(uint32_t waddr) const { return mem[phys(waddr)]; }

  // ---- pins launched by the controller (called at a system clock edge when a pin changed) ----
  void launch(double t, Pins p) {
    if (!p.oe) p.dq = 0;
    // bus ownership of the controller
    if (p.oe && !cur.oe) { c_start = t + tco_min * 1e3; c_open = true; check_open_vs_sd(); }
    if (!p.oe && cur.oe && c_open) {
      c_open = false;
      CDrv c{c_start, t + tco_max * 1e3};
      for (auto& s : sd_drv) if (s.start < c.end && c.start < s.hiz) viol_at("bus conflict", t);
      c_drv.push_back(c); if (c_drv.size() > 8) c_drv.pop_front();
    }
    hist.push_back({t, p});
    if (hist.size() > 6) hist.pop_front();
    cur = p;
  }

  // ---- memory clock edge (time at the memory pin) ----
  void edge(double te) {
    n_edges++;
    // sampled pins and setup/hold checks against changing launches
    Pins s = hist.empty() ? Pins() : hist.front().p;
    bool bad = false;
    for (size_t i = 0; i < hist.size(); i++) {
      double lo = hist[i].t + tco_min * 1e3, hi = hist[i].t + tco_max * 1e3;
      bool changed = (i == 0) ? false : !(hist[i].p == hist[i - 1].p);
      if (changed && te > lo - tH * 1e3 && te < hi + tSU * 1e3) bad = true;
      if (hi + tSU * 1e3 <= te) s = hist[i].p;
    }
    if (bad) viol_at("setup/hold at memory clock", te);
    have_edge = true; last_edge_t = te;
    if (s.cke && !cke_seen) { cke_seen = true; t0 = te; }   // the power-up wait counts from the first clock edge with CKE high
    uint64_t n = (uint64_t)(n_edges - 1);
    dqm_hist[n & 7] = s.dqm;

    // read data: launched by edge CL-1 after the READ (tAC later), so that they are valid at edge CL
    auto it = rd_q.find(n);
    if (it != rd_q.end()) { make_drive(te, n, it->second); rd_q.erase(it); }
    for (size_t k = 0; k < sd_drv.size();) { if (sd_drv[k].hiz < te - 3 * period_ps) sd_drv.erase(sd_drv.begin() + k); else k++; }

    // refresh bookkeeping (after the first auto refresh)
    if (n_ar >= 1) {
      double age = (n_ar >= (uint64_t)nREF) ? te - ar_ring[(n_ar - nREF) % nREF] : te - ar_first;
      if (age > tREF * 1e3) { if (!ref_flag) viol_at("missed refresh (fewer than 4096 auto refreshes in 64 ms)", te); ref_flag = true; }
      else ref_flag = false;
    }
    for (int b = 0; b < 4; b++)
      if (bank[b].open && te - bank[b].t_act > tRASmax * 1e3 / 1.0) { viol_at("tRAS max (row open too long)", te); bank[b].t_act = te; }

    if (!s.cke) { if (cke_seen) viol_at("CKE low after power-up (not supported)", te); return; }
    if (s.cs_n) return;                              // command inhibit
    int cmd = (s.ras_n << 2) | (s.cas_n << 1) | s.we_n;   // NOP 111, ACT 011, READ 101, WRITE 100, PRE 010, REF 001, MRS 000, BST 110
    if (cmd == 7) return;
    auto ns = [&](double a) { return a * 1e3; };
    bool a10 = (s.addr >> 10) & 1;
    // ---- initialisation rules ----
    if (mrs_n >= 0 && (long)n < mrs_n + 2) viol_at("command within tMRD of the mode register set", te);
    if (init_state < 2) {
      if (te - t0 < ns(tPOWER)) viol_at("command before the power-up wait", te);
      if (init_state == 0) {
        if (!(cmd == 2 && a10)) viol_at("first command is not precharge all", te);
        else init_state = 1;
        init_ar = 0;
        if (cmd == 2) { for (auto& b : bank) { b.open = false; b.t_pre = te; } n_pre++; return; }
      } else {
        if (cmd == 3 || cmd == 5 || cmd == 4) { viol_at("command before initialisation finished", te); return; }
      }
    }
    switch (cmd) {
      case 3: {                                      // ACTIVATE
        int b = s.ba; Bank& k = bank[b]; n_act++;
        if (k.open) viol_at("activate on an open bank", te);
        if (te - k.t_pre < ns(tRP)) viol_at("tRP (precharge to activate)", te);
        if (te - k.t_act < ns(tRC)) viol_at("tRC (activate to activate)", te);
        if (te - last_act < ns(tRRD)) viol_at("tRRD (activate to activate, other bank)", te);
        if (te - last_ref_t < ns(tRFC)) viol_at("tRFC (refresh to activate)", te);
        k.open = true; k.row = s.addr & 0x7FF; k.t_act = te; last_act = te;
        break;
      }
      case 5: case 4: {                              // READ / WRITE
        int b = s.ba; Bank& k = bank[b]; bool w = (cmd == 4);
        if (!k.open) { viol_at(w ? "write on a closed row" : "read on a closed row", te); break; }
        if (te - k.t_act < ns(tRCD)) viol_at("tRCD (activate to read/write)", te);
        if (a10) { viol_at("auto precharge (not supported)", te); break; }
        uint32_t col = s.addr & 0xFF;
        uint32_t bank_store = (fault == FAULT_ALIAS_BANK) ? (b & 1) : (uint32_t)b;
        uint32_t idx = (bank_store << 19) | ((uint32_t)k.row << 8) | col;
        if (w) {
          n_wr++;
          if (!s.oe) viol_at("write without data driven", te);
          for (int i = 0; i < 4; i++)
            if (!((s.dqm >> i) & 1)) {
              mem[idx] = (mem[idx] & ~(0xFFu << (8 * i))) | (s.dq & (0xFFu << (8 * i)));
              wr[idx] |= (uint8_t)(1u << i);
            }
          k.t_wr = te;
        } else {
          n_rd++;
          rd_q[n + exp_cl_prog - 1] = idx;
        }
        break;
      }
      case 2: {                                      // PRECHARGE
        n_pre++;
        for (int b = 0; b < 4; b++) {
          if (!(a10 || s.ba == b)) continue;
          Bank& k = bank[b];
          if (k.open) {
            if (te - k.t_act < ns(tRAS)) viol_at("tRAS (activate to precharge)", te);
            if (te - k.t_wr < ns(tWR)) viol_at("tWR (write to precharge)", te);
          }
          k.open = false; k.t_pre = te;
        }
        break;
      }
      case 0: {                                      // MODE REGISTER SET
        for (auto& b : bank) if (b.open) viol_at("mode register set with an open bank", te);
        if (init_state == 1 && init_ar < 2) viol_at("mode register set before two auto refreshes", te);
        int bl = s.addr & 7, cl = (s.addr >> 4) & 7;
        if (bl > 3) viol_at("burst length not supported", te);
        else if ((1 << bl) != exp_bl) viol_at("wrong burst length", te);
        if (cl != 2 && cl != 3) viol_at("CAS latency not supported", te);
        else if (cl != exp_cl) viol_at("wrong CAS latency", te);
        if ((s.addr >> 7) & 0x1F) viol_at("mode register: reserved bits set", te);
        exp_cl_prog = (cl == 2 || cl == 3) ? cl : exp_cl;
        init_state = 2; mrs_n = (long)n;                 // the next command must be at least 2 clocks later
        break;
      }
      case 1: {                                      // AUTO REFRESH
        n_ref++;
        for (auto& b : bank) {
          if (b.open) viol_at("auto refresh with an open bank", te);
          if (te - b.t_pre < ns(tRP)) viol_at("tRP (precharge to refresh)", te);
        }
        if (te - last_ref_t < ns(tRFC)) viol_at("tRFC (refresh to refresh)", te);
        last_ref_t = te;
        if (n_ar == 0) ar_first = te;
        ar_ring[n_ar % nREF] = te; n_ar++;
        if (init_state == 1) init_ar++;
        break;
      }
      case 6: viol_at("burst terminate (not supported)", te); break;
      default: break;
    }
  }

  // value of the 32 data pads as seen by the controller at time t (ps)
  uint32_t dq_at(double t) {
    uint32_t out = (uint32_t)next();
    uint32_t known = 0;
    for (auto& s : sd_drv) {
      double a = s.valid_from + (din_max + tsu_in) * 1e3, b = s.valid_until + (din_min - th_in) * 1e3;
      if (t >= a && t <= b) {
        for (int i = 0; i < 4; i++)
          if (((s.byte_en >> i) & 1) && !((known >> (8 * i)) & 0xFF)) { out = (out & ~(0xFFu << (8 * i))) | (s.data & (0xFFu << (8 * i))); known |= 0xFFu << (8 * i); }
      }
    }
    if (cur.oe && !hist.empty() && t >= hist.back().t + tco_max * 1e3 + din_max * 1e3) out = cur.dq;
    return out;
  }

  void report(const char* tag) {
    printf("%s: model counted %ld commands (act %ld, read %ld, write %ld, precharge %ld, refresh %ld), %ld violations\n", tag,
           n_edges, n_act, n_rd, n_wr, n_pre, n_ref, total_viol);
    for (auto& kv : viol) printf("    %s: %ld\n", kv.first.c_str(), kv.second);
  }

 private:
  struct Bank { bool open = false; int row = 0; double t_act = -1e18, t_pre = -1e18, t_wr = -1e18; };
  struct Launch { double t; Pins p; };
  struct Drv { double start, valid_from, valid_until, hiz; uint32_t data; uint8_t byte_en; };
  struct CDrv { double start, end; };
  Bank bank[4];
  std::deque<Launch> hist;
  Pins cur;
  bool have_edge = false;
  double last_edge_t = 0, t0 = 0, last_act = -1e18, last_ref_t = -1e18, ar_first = 0, c_start = 0;
  bool c_open = false, ref_flag = false, cke_seen = false;
  int init_state = 0, init_ar = 0, exp_cl_prog = 2;
  long mrs_n = -10;
  uint64_t n_ar = 0;
  double ar_ring[4096];
  uint8_t dqm_hist[8] = {0};
  std::map<uint64_t, uint32_t> rd_q;
  std::deque<Drv> sd_drv;
  std::deque<CDrv> c_drv;
  uint64_t rng;
  uint64_t next() { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }

  void viol_at(const char* what, double t) {
    viol[what]++; total_viol++; last_viol_t = t;
    if (verbose && total_viol <= 12) printf("  MODEL VIOLATION at %.3f us: %s\n", t / 1e6, what);
  }
  void check_open_vs_sd() {
    for (auto& s : sd_drv) if (s.hiz > c_start) viol_at("bus conflict", c_start);
  }
  void make_drive(double te, uint64_t n, uint32_t idx) {
    uint8_t dq_masked = (n >= 1) ? dqm_hist[(n - 1) & 7] : 0;
    uint8_t en = (uint8_t)(~dq_masked & 0xF);
    uint32_t v = mem[idx];
    if (fault == FAULT_STUCK_BIT) v &= ~(1u << stuck_bit);
    uint8_t unw = (uint8_t)(~wr[idx] & en & 0xF);
    if (unw && !allow_unwritten_read) viol_at("read of a byte that was never written", te);
    Drv d{te + tLZ * 1e3, te + tAC * 1e3, te + period_ps + tOH * 1e3, te + period_ps + tHZ * 1e3, v, en};
    for (auto& c : c_drv) if (d.start < c.end && c.start < d.hiz) viol_at("bus conflict", te);
    if (c_open && d.hiz > c_start) viol_at("bus conflict", te);
    sd_drv.push_back(d);
  }
};
