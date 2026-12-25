"""Host side of the SDRAM test on the Tang Nano 20K (frame format: see the header of sdram/rtl/sdram_sys.sv).

Decoding check without a board:
    python sdram_host.py selftest --out ../results/selftest
Board run (only after the SDRAM design is loaded into SRAM):
    python sdram_host.py board --port COM4 --out ../results/run1 [--phase N] [--stages ping,block,short,full]
        [--short-blocks 1024] [--full-waits 0,20,0] [--wait-seconds 20] [--skip-first-ping-check]

Every byte sent and received is written with its time to <out>/txrx.log (and raw copies to tx.bin / rx.bin);
a summary.json is written at the end, also after a failure. Exit code 0 only if the verdict is PASS.
"""
import argparse, json, os, random, sys, time

SYNC_TX, SYNC_RX = 0xA5, 0x5A
CLK_HZ = 54_000_000
WORDS = 1 << 21
PATTERN_NAMES = ["address", "inverted address", "walking ones", "walking zeros", "random"]


# ---------------------------------------------------------------- protocol (no I/O)
def frame(cmd, args=b"", bad_checksum=False):
    body = bytes([cmd]) + bytes(args)
    cs = (sum(body) + (1 if bad_checksum else 0)) & 0xFF
    return bytes([SYNC_TX]) + body + bytes([cs])


def reply_length(cmd, status, count=1):
    """Total length of a reply (including 5A and checksum) from its first three bytes."""
    if status != 0:
        return 4
    return {1: 8, 2: 4, 3: 16, 4: 28, 5: 4, 6: 4 + 4 * count, 7: 4}.get(cmd, 4)


def parse_reply(raw):
    """raw = one complete reply. Returns a dict (never raises); 'valid' tells whether framing and checksum are right."""
    raw = bytes(raw)
    if len(raw) < 4 or raw[0] != SYNC_RX:
        return dict(valid=False, why="short or no sync", raw=raw)
    r = dict(status=raw[1], cmd=raw[2], cs_ok=(sum(raw[1:-1]) & 0xFF) == raw[-1], raw=raw)
    r["valid"] = r["cs_ok"]
    p = raw[3:-1]
    be = lambda b: int.from_bytes(b, "big")
    if r["status"] == 0 and r["cmd"] == 1 and len(raw) == 8:
        r["id"] = bytes(p)
    elif r["status"] == 0 and r["cmd"] == 3 and len(raw) == 16:
        r.update(ready=bool(p[0] & 1), running=bool(p[0] & 2), done=bool(p[0] & 4), pass_cnt=be(p[1:5]), pat=p[5], phase=p[6],
                 errors=be(p[7:11]))
    elif r["status"] == 0 and r["cmd"] == 4 and len(raw) == 28:
        r.update(errors=be(p[0:4]), first_addr=be(p[4:8]), first_exp=be(p[8:12]), first_got=be(p[12:16]),
                 cyc_w=be(p[16:20]), cyc_r=be(p[20:24]))
    elif r["status"] == 0 and r["cmd"] == 6:
        r["words"] = [int.from_bytes(p[i:i + 4], "little") for i in range(0, len(p) - len(p) % 4, 4)]
    return r


def evaluate_test(st, res, nblk, pmask, wait_units, min_eff=0.5):
    """Decide PASS/FAIL of one finished memory test from the status and result replies.
    Zero errors alone are not enough: the cycle counters must show that the full number of words was written and read
    (at most one word per clock, so cycles >= words; at least min_eff words per clock)."""
    npat = bin(pmask & 0x1F).count("1")
    words = nblk * 256 * npat
    out = dict(nblk=nblk, patterns=npat, words_expected_per_direction=words, wait_units=wait_units, problems=[])
    pr = out["problems"]
    if not (st and st.get("valid") and st.get("status") == 0 and "done" in st):
        pr.append("no valid status reply")
    if not (res and res.get("valid") and res.get("status") == 0 and "cyc_w" in res):
        pr.append("no valid result reply")
    if pr:
        out["verdict"] = "FAIL"
        return out
    out.update(done=st["done"], running=st["running"], pass_cnt=st["pass_cnt"], errors=res["errors"], errors_status=st["errors"],
               first_addr=res["first_addr"], first_exp=res["first_exp"], first_got=res["first_got"],
               cyc_w=res["cyc_w"], cyc_r=res["cyc_r"])
    if not st["done"] or st["running"]:
        pr.append("test not finished")
    if st["pass_cnt"] != 1:
        pr.append("pass count %d" % st["pass_cnt"])
    if res["errors"] != st["errors"]:
        pr.append("error counter differs between status and result")
    if res["errors"] != 0:
        pr.append("ERRORS: %d (first at 0x%06X expected %08X read %08X, xor %08X)" %
                  (res["errors"], res["first_addr"], res["first_exp"], res["first_got"], res["first_exp"] ^ res["first_got"]))
    for name in ("cyc_w", "cyc_r"):
        c = res[name]
        if c < words or c > words / min_eff:
            pr.append("%s = %d does not match %d words per direction" % (name, c, words))
        else:
            out["wpc_" + name[-1]] = words / c
    out["verdict"] = "PASS" if not pr else "FAIL"
    return out


# ---------------------------------------------------------------- link with full logging
class Link:
    def __init__(self, ser, outdir):
        self.ser, self.t0 = ser, time.time()
        self.log = open(os.path.join(outdir, "txrx.log"), "a")
        self.txbin = open(os.path.join(outdir, "tx.bin"), "ab")
        self.rxbin = open(os.path.join(outdir, "rx.bin"), "ab")

    def _l(self, d, b):
        if b:
            self.log.write("%.4f %s %s\n" % (time.time() - self.t0, d, b.hex()))
            self.log.flush()

    def send(self, b):
        self.ser.write(b); self.ser.flush(); self._l("TX", b); self.txbin.write(b); self.txbin.flush()

    def recv(self, n, timeout=2.0):
        t_end, raw = time.time() + timeout, bytearray()
        while len(raw) < n and time.time() < t_end:
            raw.extend(self.ser.read(n - len(raw)))
        raw = bytes(raw); self._l("RX", raw); self.rxbin.write(raw); self.rxbin.flush()
        return raw

    def drain(self, wait=0.2):
        time.sleep(wait)
        raw = self.ser.read(4096)
        self._l("RX-stray", raw)
        return raw

    def txn(self, cmd, args=b"", count=1, bad_checksum=False, timeout=2.0):
        self.send(frame(cmd, args, bad_checksum))
        head = self.recv(3, timeout)
        if len(head) < 3:
            return parse_reply(head)
        rest = self.recv(reply_length(head[2], head[1], count) - 3, timeout)
        return parse_reply(head + rest)

    def ping(self):
        return self.txn(1)

    def status(self):
        return self.txn(3)

    def result(self):
        return self.txn(4)

    def start_test(self, nblk, pmask, endless, wait_units):
        a = bytes([nblk >> 8, nblk & 255, pmask, endless]) + wait_units.to_bytes(3, "big")
        return self.txn(2, a)

    def write_block(self, addr, words):
        a = addr.to_bytes(3, "big") + bytes([len(words) - 1])
        return self.txn(5, a + b"".join(w.to_bytes(4, "little") for w in words))

    def read_block(self, addr, n):
        return self.txn(6, addr.to_bytes(3, "big") + bytes([n - 1]), count=n)


def wait_ready(lk, timeout=5.0):
    t_end = time.time() + timeout
    while time.time() < t_end:
        s = lk.status()
        if s.get("valid") and s.get("ready"):
            return s
        time.sleep(0.1)
    return None


def run_test(lk, nblk, pmask, wait_units, poll=0.25, max_s=900):
    """Start one test, wait for done, return (evaluation, timing info)."""
    r = lk.start_test(nblk, pmask, 0, wait_units)
    t_start = time.time()
    if not (r.get("valid") and r["status"] == 0):
        return dict(verdict="FAIL", problems=["start refused: %r" % r.get("raw", b"").hex()]), {}
    busy_ok = None
    st = None
    while time.time() - t_start < max_s:
        time.sleep(poll)
        st = lk.status()
        if busy_ok is None and st.get("valid") and st.get("running") and wait_units > 0:
            b = lk.read_block(0, 1)            # a host block access during a test must be refused with status 4
            busy_ok = (b.get("status") == 4)
        if st.get("valid") and st.get("done"):
            break
    t_done = time.time()
    res = lk.result()
    ev = evaluate_test(st, res, nblk, pmask, wait_units)
    ev["block_access_refused_while_running"] = busy_ok
    ev["pc_seconds_start_to_done_seen"] = t_done - t_start
    return ev, dict(t_start=t_start, t_done=t_done)


def clock_estimate(ev, timing, nblk, pmask, wait_units):
    """Total clocks of the test = write + read clocks + waits (wait_units x 1024 clocks per pattern, +~2) vs. PC time."""
    npat = bin(pmask & 0x1F).count("1")
    clocks = ev["cyc_w"] + ev["cyc_r"] + npat * (wait_units * 1024 + 2)
    dt = ev["pc_seconds_start_to_done_seen"]
    return dict(total_clocks=clocks, pc_seconds=dt, f_est_hz=clocks / dt, ratio_to_54MHz=clocks / dt / CLK_HZ,
                note="PC time = start reply received to done seen (poll 0.25 s, status reply 1.4 ms): about +-0.3 s")


# ---------------------------------------------------------------- self test of the decoding (no board)
def selftest(out):
    os.makedirs(out, exist_ok=True)
    chk = lambda b: bytes([sum(b) & 0xFF])
    mk = lambda cmd, status, payload: bytes([SYNC_RX]) + bytes([status, cmd]) + payload + chk(bytes([status, cmd]) + payload)
    cases = {}
    def add(name, cond):
        cases[name] = bool(cond)
    # frames
    add("frame ping", frame(1) == bytes([0xA5, 1, 1]))
    add("frame start", frame(2, bytes([0x20, 0, 0x1F, 0, 0, 0, 0])) == bytes([0xA5, 2, 0x20, 0, 0x1F, 0, 0, 0, 0, 0x41]))
    add("frame bad checksum", frame(1, bad_checksum=True) == bytes([0xA5, 1, 2]))
    # ping reply
    p = parse_reply(mk(1, 0, bytes([0x53, 0x44, 0x52, 1])))
    add("ping reply", p["valid"] and p["id"] == b"SDR\x01" and len(mk(1, 0, bytes(4))) == reply_length(1, 0))
    # status reply: ready, done, pass 1, pattern 4, phase 4, errors 0
    def st_reply(flags, passes, pat, phase, err):
        return mk(3, 0, bytes([flags]) + passes.to_bytes(4, "big") + bytes([pat, phase]) + err.to_bytes(4, "big") + b"\0")
    def res_reply(err, fa, fe, fg, cw, cr):
        return mk(4, 0, err.to_bytes(4, "big") + fa.to_bytes(4, "big") + fe.to_bytes(4, "big") + fg.to_bytes(4, "big") +
                  cw.to_bytes(4, "big") + cr.to_bytes(4, "big"))
    add("status length", len(st_reply(5, 1, 0, 4, 0)) == reply_length(3, 0) and len(res_reply(0, 0, 0, 0, 0, 0)) == reply_length(4, 0))
    words = 8192 * 256 * 5
    good_st = parse_reply(st_reply(5, 1, 0, 4, 0))
    good_res = parse_reply(res_reply(0, 0, 0, 0, int(words / 0.974), int(words / 0.976)))
    ev = evaluate_test(good_st, good_res, 8192, 0x1F, 0)
    add("clean test is PASS", ev["verdict"] == "PASS" and abs(ev["wpc_w"] - 0.974) < 1e-3)
    # non-zero error counter must be FAIL (in the status reply, the result reply, or both)
    bad_st = parse_reply(st_reply(5, 1, 0, 4, 3))
    bad_res = parse_reply(res_reply(3, 0x2000, 0x2000, 0, int(words / 0.974), int(words / 0.976)))
    ev = evaluate_test(bad_st, bad_res, 8192, 0x1F, 0)
    add("error counter 3 is FAIL", ev["verdict"] == "FAIL" and any("ERRORS: 3" in x for x in ev["problems"]))
    add("error counter 1 in result only is FAIL",
        evaluate_test(good_st, parse_reply(res_reply(1, 5, 5, 4, int(words / .974), int(words / .976))), 8192, 0x1F, 0)["verdict"] == "FAIL")
    add("error counter 1 in status only is FAIL",
        evaluate_test(parse_reply(st_reply(5, 1, 0, 4, 1)), good_res, 8192, 0x1F, 0)["verdict"] == "FAIL")
    # zero errors but too few cycles (only 1/8 of the memory tested) must be FAIL
    small = parse_reply(res_reply(0, 0, 0, 0, int(words / 8 / 0.974), int(words / 8 / 0.976)))
    ev = evaluate_test(good_st, small, 8192, 0x1F, 0)
    add("zero errors but 1/8 of the words is FAIL", ev["verdict"] == "FAIL" and any("does not match" in x for x in ev["problems"]))
    # not done / wrong pass count / corrupted checksum / refused
    add("not done is FAIL", evaluate_test(parse_reply(st_reply(3, 0, 1, 4, 0)), good_res, 8192, 0x1F, 0)["verdict"] == "FAIL")
    broken = bytearray(st_reply(5, 1, 0, 4, 0)); broken[-1] ^= 1
    add("bad checksum is FAIL", evaluate_test(parse_reply(bytes(broken)), good_res, 8192, 0x1F, 0)["verdict"] == "FAIL")
    add("busy status reply is not valid test data",
        evaluate_test(parse_reply(mk(3, 4, b"")), good_res, 8192, 0x1F, 0)["verdict"] == "FAIL")
    # read block reply
    ws = [0x11223344, 0xDEADBEEF]
    rb = mk(6, 0, b"".join(w.to_bytes(4, "little") for w in ws))
    add("read block", parse_reply(rb)["words"] == ws and len(rb) == reply_length(6, 0, 2))
    add("error status length", len(mk(5, 3, b"")) == reply_length(5, 3))
    # wait units, max 24 bit
    add("start args", frame(2, bytes([0x20, 0, 0x1F, 0]) + (1054687).to_bytes(3, "big"))[6:9] == bytes([0x10, 0x17, 0xDF]))
    r = dict(cases=cases, ok=all(cases.values()))
    json.dump(r, open(os.path.join(out, "selftest.json"), "w"), indent=1)
    for k, v in cases.items():
        print("PASS" if v else "FAIL", k)
    return 0 if r["ok"] else 1


# ---------------------------------------------------------------- board run
def block_test(lk, out_summary, seed=12345):
    rnd = random.Random(seed)
    bases = [(0, 64), (224, 64), (480, 64), (992, 64), (WORDS - 64, 64), (WORDS - 1, 1), (1000, 4), (0, 64)]
    while sum(n for _, n in bases) < 5200:
        n = rnd.choice([64, 64, 33, 7, 1])
        bases.append((rnd.randrange(0, WORDS - n + 1), n))
    shadow, writes = {}, []
    for a, n in bases:
        w = [rnd.getrandbits(32) for _ in range(n)]
        r = lk.write_block(a, w)
        if not (r.get("valid") and r["status"] == 0):
            return dict(verdict="FAIL", problems=["write at %d refused: %r" % (a, r.get("raw", b"").hex())])
        for i, x in enumerate(w):
            shadow[a + i] = x
        writes.append((a, n))
    def verify(blocks, label):
        bad = []
        for a, n in blocks:
            r = lk.read_block(a, n)
            got = r.get("words") if r.get("valid") and r.get("status") == 0 else None
            if got is None or len(got) != n:
                bad.append(dict(addr=a, n=n, why="no valid reply"))
                continue
            for i, g in enumerate(got):
                if g != shadow[a + i]:
                    bad.append(dict(addr=a + i, expected=shadow[a + i], got=g, xor=shadow[a + i] ^ g))
        return bad
    t0 = time.time()
    bad1 = verify(writes, "first")
    # negative controls of the protocol
    ctl = {}
    r = lk.read_block(WORDS - 1, 2); ctl["read past end status"] = r.get("status")
    r = lk.txn(6, bytes([0, 0, 0, 0]), count=1, bad_checksum=True); ctl["bad checksum status"] = r.get("status")
    r = lk.txn(0x7E); ctl["unknown command status"] = r.get("status")
    r = lk.txn(7, bytes([16])); ctl["set phase 16 status"] = r.get("status")
    ctl["ok"] = ctl["read past end status"] == 3 and ctl["bad checksum status"] == 1 and ctl["unknown command status"] == 2
    time.sleep(max(0.0, 12.0 - (time.time() - t0)))
    t_re = time.time()
    first = verify(writes[:1], "retention")
    bad2 = verify(writes, "second")
    words = sum(n for _, n in writes)
    res = dict(blocks=len(writes), words_written=words, distinct_words=len(shadow), mismatches_first_read=bad1[:20],
               n_mismatch_first=len(bad1), n_mismatch_retention_block0=len(first), n_mismatch_after_12s=len(bad2),
               mismatch_after_12s_detail=bad2[:20], retention_seconds_since_first_read=t_re - t0, protocol_controls=ctl,
               byte_masks="not offered by the host block commands (all four lanes always written)",
               boundaries=["addr 0", "224..287 crosses a 256-word page", "480..543 crosses bank 1 to 2", "992..1055 crosses bank 3 to row+1 bank 0",
                           "last 64 words", "last word"])
    res["verdict"] = "PASS" if (not bad1 and not first and not bad2 and ctl["ok"] and words >= 4096) else "FAIL"
    return res


def board(a):
    import serial
    os.makedirs(a.out, exist_ok=True)
    summary = dict(stages=a.stages, port=a.port, phase_requested=a.phase)
    ser = serial.Serial(a.port, 115200, timeout=0.05)
    lk = Link(ser, a.out)
    stages = a.stages.split(",")
    def save():
        json.dump(summary, open(os.path.join(a.out, "summary.json"), "w"), indent=1, default=str)
    try:
        ser.reset_input_buffer()
        p = lk.ping()
        summary["ping"] = dict(raw=p.get("raw", b"").hex(), ok=bool(p.get("valid") and p.get("id") == b"SDR\x01"))
        print("ping", summary["ping"])
        if not summary["ping"]["ok"]:
            summary["verdict"] = "FAIL: no ping answer"; save(); return 2
        if a.phase is not None:
            r = lk.txn(7, bytes([a.phase])); summary["set_phase_status"] = r.get("status")
            time.sleep(0.2)
        s = wait_ready(lk)
        summary["ready_status"] = dict(raw=s.get("raw", b"").hex(), phase=s.get("phase")) if s else None
        if not s:
            summary["verdict"] = "FAIL: SDRAM init not done"; save(); return 2
        print("ready, phase", s["phase"])
        verdicts = []
        if "block" in stages:
            summary["block"] = block_test(lk, summary); verdicts.append(summary["block"]["verdict"]); print("block", summary["block"]["verdict"]); save()
        if "sweep" in stages:
            sw = []
            for ph in range(16):
                r = lk.txn(7, bytes([ph])); time.sleep(0.3)
                s2 = wait_ready(lk, 5.0)
                row = dict(phase=ph, set_status=r.get("status"), ready=bool(s2), phase_reported=s2.get("phase") if s2 else None)
                if s2:
                    ev, _ = run_test(lk, a.short_blocks, 0x1F, 0)
                    row.update({k: ev.get(k) for k in ("errors", "first_addr", "first_exp", "first_got", "verdict", "problems")})
                sw.append(row); print("sweep", row, flush=True)
            summary["sweep"] = sw
            verdicts.append("PASS" if any(x.get("verdict") == "PASS" for x in sw) else "FAIL")
            save()
        if "short" in stages:
            ev, _ = run_test(lk, a.short_blocks, 0x1F, 0)
            summary["short"] = ev; verdicts.append(ev["verdict"]); print("short", ev); save()
        if "full" in stages:
            summary["full"] = []
            wait_units = int(a.wait_seconds * CLK_HZ / 1024)
            for i, w in enumerate(a.full_waits.split(",")):
                wu = wait_units if w != "0" else 0
                ev, tm = run_test(lk, 8192, 0x1F, wu)
                if "cyc_w" in ev:
                    ev["clock"] = clock_estimate(ev, tm, 8192, 0x1F, wu)
                    ev["MBps_write"] = ev.get("wpc_w", 0) * 4 * CLK_HZ / 1e6
                    ev["MBps_read"] = ev.get("wpc_r", 0) * 4 * CLK_HZ / 1e6
                ev["index"] = i
                summary["full"].append(ev); verdicts.append(ev["verdict"]); print("full", i, ev); save()
        summary["verdict"] = "PASS" if verdicts and all(v == "PASS" for v in verdicts) else "FAIL"
        save()
        return 0 if summary["verdict"] == "PASS" else 1
    except Exception as e:
        summary["exception"] = repr(e); summary["verdict"] = "FAIL: exception"; save(); raise
    finally:
        ser.close()


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="mode", required=True)
    s = sub.add_parser("selftest"); s.add_argument("--out", required=True)
    b = sub.add_parser("board")
    b.add_argument("--port", default="COM4"); b.add_argument("--out", required=True)
    b.add_argument("--phase", type=int, default=None)
    b.add_argument("--stages", default="ping,block,short,full")
    b.add_argument("--short-blocks", type=int, default=1024)
    b.add_argument("--full-waits", default="0,W,0")
    b.add_argument("--wait-seconds", type=float, default=20.0)
    a = ap.parse_args()
    if a.mode == "selftest":
        return selftest(a.out)
    return board(a)


if __name__ == "__main__":
    sys.exit(main())
