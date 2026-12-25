"""Long run of the memory test (endless mode) with a log line per poll.
usage: python soak.py --out ../results/soak24 --hours 24 --phase 6
Stops at the end of the time, or when a file named STOP appears in the output folder. Exit code 0 only for PASS.
PASS needs: no error counted, no restart of the test, the pass counter moving at the expected speed over the whole run.
Keeps the PC awake only while it runs."""
import argparse, csv, ctypes, json, os, sys, time
import serial
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sdram_host as H

PASS_S = (10768143 + 10740211) / H.CLK_HZ      # clocks of one pass of all five patterns, measured on the board (run6)

ap = argparse.ArgumentParser()
ap.add_argument("--port", default="COM4"); ap.add_argument("--out", required=True)
ap.add_argument("--hours", type=float, default=24.0); ap.add_argument("--poll", type=float, default=60.0)
ap.add_argument("--phase", type=int, default=6)
a = ap.parse_args()
os.makedirs(a.out, exist_ok=False)
awake = getattr(ctypes, "windll", None)
if awake: awake.kernel32.SetThreadExecutionState(0x80000001)
S = dict(phase=a.phase, hours_planned=a.hours, problems=[], link_errors=0, polls=0, max_gap_s=0.0)


def save():
    tmp = os.path.join(a.out, "summary.tmp")
    json.dump(S, open(tmp, "w"), indent=1); os.replace(tmp, os.path.join(a.out, "summary.json"))


def note(m):
    if m not in S["problems"]: S["problems"].append(m); print("PROBLEM", m, flush=True)


def link():
    s = serial.Serial(a.port, 115200, timeout=0.05); s.reset_input_buffer(); return s


lk = H.Link(link(), a.out)
p = lk.ping(); assert p.get("valid") and p.get("id") == b"SDR\x01", p
r = lk.txn(7, bytes([a.phase])); assert r.get("status") == 0, r
st = H.wait_ready(lk); assert st and st["phase"] == a.phase, st
r = lk.start_test(8192, 31, 1, 0); assert r.get("status") == 0, r
t0 = time.time(); last_ok = t0; last_pass = 0
S["started"] = time.strftime("%Y-%m-%d %H:%M:%S"); save()
f = open(os.path.join(a.out, "log.csv"), "w", newline=""); w = csv.writer(f)
w.writerow(["time", "elapsed_s", "passes", "errors", "first_addr", "first_exp", "first_got", "write_clocks", "read_clocks"])
while True:
    end = min(time.time() + a.poll, t0 + a.hours * 3600)
    stop = False
    while time.time() < end and not stop:
        time.sleep(min(1.0, max(0.0, end - time.time()))); stop = os.path.exists(os.path.join(a.out, "STOP"))
    try:
        st, res = lk.status(), lk.result()
        now = time.time()
        if not (st.get("valid") and "errors" in st and res.get("valid") and "cyc_w" in res): raise IOError("bad reply")
    except (OSError, serial.SerialException) as e:
        S["link_errors"] += 1; print("link", repr(e)[:120], flush=True)
        try: lk.ser.close()
        except Exception: pass
        try: lk.ser = link()
        except Exception: pass
        now = None
    if now:
        S["polls"] += 1; S["max_gap_s"] = max(S["max_gap_s"], now - last_ok); last_ok = now
        if not st["running"] or st["phase"] != a.phase or st["pass_cnt"] < last_pass: note("test restarted or stopped on the board")
        last_pass = st["pass_cnt"]
        exp = (now - t0) / PASS_S
        S.update(elapsed_s=now - t0, passes=last_pass, passes_expected=exp, errors=max(S.get("errors", 0), st["errors"], res["errors"]),
                 terabytes_each_way=last_pass * 5 * 8388608 / 1e12)
        if abs(last_pass - exp) > 3 + 0.002 * exp: note("pass counter does not fit the elapsed time")
        if S["errors"]:
            note("memory errors")
            S.setdefault("first_error", dict(seen_at_s=now - t0, addr=res["first_addr"], exp="%08X" % res["first_exp"], got="%08X" % res["first_got"]))
        w.writerow([time.strftime("%Y-%m-%d %H:%M:%S"), "%.1f" % (now - t0), st["pass_cnt"], st["errors"], "%06X" % res["first_addr"],
                    "%08X" % res["first_exp"], "%08X" % res["first_got"], res["cyc_w"], res["cyc_r"]]); f.flush()
        save()
    if stop or time.time() >= t0 + a.hours * 3600: break
S["stopped_early"] = stop; S["ended"] = time.strftime("%Y-%m-%d %H:%M:%S")
if time.time() - last_ok > 5 or not S["polls"]: note("no answer from the board at the end")
S["verdict"] = "PASS" if not S["problems"] and S.get("passes", 0) > 0 else "FAIL"
save(); print(json.dumps(S, indent=1), flush=True)
sys.exit(0 if S["verdict"] == "PASS" else 1)
