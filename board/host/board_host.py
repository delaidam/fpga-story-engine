"""Host side of the digit demo on the Tang Nano 20K (see board/README.md for the frame format).

Run on the board (only after the design is loaded):
    python board_host.py --port COM4 --vectors ../../digits/digit_vectors.txt --out ../results/run1
Check the comparison logic without a board:
    python board_host.py --control-only --vectors ../../digits/digit_vectors.txt --out ../results/control_only

Order of a board run: ping, pass 1 (all images), recovery test (wrong checksum, cut frame, 10 images), pass 2 (all images),
control (one tampered expected value must be reported). Raw received bytes, a per-image CSV and a summary JSON are written.
"""
import argparse, copy, csv, json, os, sys, time

SYNC_TX, SYNC_RX = 0xA5, 0x5A
EXPECT_CYCLES = 611           # from the Verilator run of digit_top (docs/engine.md); the model file has no cycle count


def load_vectors(path):
    out = []
    for line in open(path):
        v = line.split()
        if not v:
            continue
        v = [int(x) for x in v]
        assert len(v) == 141, len(v)
        out.append(dict(idx=v[0], label=v[1], pred=v[2], px=v[3:67], pre=v[67:99], h=v[99:131], lg=v[131:141]))
    return out


def frame(cmd, payload=b"", bad_checksum=False):
    body = bytes([cmd]) + bytes(payload)
    cs = (sum(body) + (1 if bad_checksum else 0)) & 0xFF
    return bytes([SYNC_TX]) + body + bytes([cs])


def parse_reply(raw):
    """raw = bytes of one complete reply. Returns dict, or None if it is not a valid reply."""
    if len(raw) < 4 or raw[0] != SYNC_RX:
        return None
    ok_cs = (sum(raw[1:-1]) & 0xFF) == raw[-1]
    r = dict(status=raw[1], cmd=raw[2], cs_ok=ok_cs, raw=bytes(raw))
    if r["status"] == 0 and r["cmd"] == 2 and len(raw) == 91:
        r["pred"] = raw[3]
        r["cycles"] = (raw[4] << 8) | raw[5]
        words = [int.from_bytes(raw[6 + 2 * i:8 + 2 * i], "big", signed=True) for i in range(42)]
        r["h"], r["lg"] = words[:32], words[32:]
    elif r["status"] == 0 and r["cmd"] == 1 and len(raw) == 8:
        r["id"] = bytes(raw[3:7])
    return r


def read_reply(ser, timeout=1.0):
    """Read one reply (header, then the rest by status and command). Returns raw bytes (possibly short on timeout)."""
    t_end = time.time() + timeout
    raw = bytearray()
    def need(n):
        while len(raw) < n and time.time() < t_end:
            raw.extend(ser.read(n - len(raw)))
        return len(raw) >= n
    if not need(3):
        return bytes(raw)
    total = 4 if raw[1] != 0 else (8 if raw[2] == 1 else 91)
    need(total)
    return bytes(raw)


def compare(rep, exp, expect_cycles=EXPECT_CYCLES):
    """Returns the list of mismatch kinds for one image: 'frame', 'checksum', 'status', 'pred', 'hidden', 'logits', 'cycles'."""
    bad = []
    if rep is None or "pred" not in rep:
        return ["frame" if rep is None else "status"]
    if not rep["cs_ok"]:
        bad.append("checksum")
    if rep["pred"] != exp["pred"]:
        bad.append("pred")
    if rep["h"] != exp["h"]:
        bad.append("hidden")
    if rep["lg"] != exp["lg"]:
        bad.append("logits")
    if rep["cycles"] != expect_cycles:
        bad.append("cycles")
    return bad


def run_control(sample_rep, exp):
    """Host-only control: change one expected value in memory at a time; the checker must report each one."""
    res = {"untouched": compare(sample_rep, exp)}
    for name, edit in [("pred", lambda e: e.__setitem__("pred", (e["pred"] + 1) % 10)),
                       ("hidden", lambda e: e["h"].__setitem__(7, e["h"][7] + 1)),
                       ("logits", lambda e: e["lg"].__setitem__(3, e["lg"][3] - 1))]:
        e = copy.deepcopy(exp); edit(e); res["changed_" + name] = compare(sample_rep, e)
    res["changed_cycles"] = compare(sample_rep, exp, EXPECT_CYCLES + 1)
    res["ok"] = (res["untouched"] == [] and res["changed_pred"] == ["pred"] and res["changed_hidden"] == ["hidden"]
                 and res["changed_logits"] == ["logits"] and res["changed_cycles"] == ["cycles"])
    return res


def synthetic_reply(exp):
    """A perfect reply built from the expected values (used only by --control-only)."""
    raw = bytearray([SYNC_RX, 0, 2, exp["pred"], EXPECT_CYCLES >> 8, EXPECT_CYCLES & 255])
    for v in exp["h"] + exp["lg"]:
        raw += int(v).to_bytes(2, "big", signed=True)
    raw.append(sum(raw[1:]) & 0xFF)
    return parse_reply(bytes(raw))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="COM4")
    ap.add_argument("--vectors", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--passes", type=int, default=2)
    ap.add_argument("--control-only", action="store_true")
    a = ap.parse_args()
    vec = load_vectors(a.vectors)
    os.makedirs(a.out, exist_ok=True)
    summary = dict(images_in_file=len(vec), expected_cycles=EXPECT_CYCLES)

    if a.control_only:
        summary["control"] = run_control(synthetic_reply(vec[0]), vec[0])
        json.dump(summary, open(os.path.join(a.out, "summary.json"), "w"), indent=1)
        print("control (host only):", json.dumps(summary["control"]))
        return 0 if summary["control"]["ok"] else 1

    import serial
    ser = serial.Serial(a.port, 115200, timeout=0.05)
    ser.reset_input_buffer()
    rawlog = open(os.path.join(a.out, "raw_rx.bin"), "wb")
    events = []
    def log_raw(tag, raw):
        rawlog.write(raw); rawlog.flush(); events.append((tag, len(raw)))

    # ping
    ser.write(frame(1)); ser.flush()
    raw = read_reply(ser); log_raw("ping", raw); p = parse_reply(raw)
    summary["ping"] = dict(ok=bool(p and p["status"] == 0 and p["cs_ok"]), id=p["id"].hex() if p and "id" in p else None, raw=raw.hex())
    print("ping:", summary["ping"])
    if not summary["ping"]["ok"]:
        summary["verdict"] = "NO PING ANSWER"; json.dump(summary, open(os.path.join(a.out, "summary.json"), "w"), indent=1); return 2

    csvf = open(os.path.join(a.out, "per_image.csv"), "w", newline="")
    cw = csv.writer(csvf); cw.writerow(["stage", "image_idx", "label", "expected_pred", "got_pred", "cycles", "hidden_mismatch", "logit_mismatch", "kinds", "round_trip_ms"])
    totals = {}
    first_good = {}

    def do_image(stage, exp):
        t0 = time.time()
        ser.write(frame(2, bytes(exp["px"]))); ser.flush()
        raw = read_reply(ser); dt = (time.time() - t0) * 1000
        log_raw(stage, raw)
        rep = parse_reply(raw)
        kinds = compare(rep, exp)
        if rep and "pred" in rep and not kinds and "rep" not in first_good:
            first_good["rep"], first_good["exp"] = rep, exp
        t = totals.setdefault(stage, dict(images=0, images_with_mismatch=0, frame=0, status=0, checksum=0, pred=0, hidden=0, logits=0, cycles=0, cyc_min=None, cyc_max=None))
        t["images"] += 1
        if kinds:
            t["images_with_mismatch"] += 1
        for k in kinds:
            t[k] += 1
        if rep and "cycles" in rep:
            c = rep["cycles"]; t["cyc_min"] = c if t["cyc_min"] is None else min(t["cyc_min"], c); t["cyc_max"] = c if t["cyc_max"] is None else max(t["cyc_max"], c)
        hm = sum(1 for x, y in zip(rep.get("h", []), exp["h"]) if x != y) if rep else ""
        lm = sum(1 for x, y in zip(rep.get("lg", []), exp["lg"]) if x != y) if rep else ""
        cw.writerow([stage, exp["idx"], exp["label"], exp["pred"], rep.get("pred", "") if rep else "", rep.get("cycles", "") if rep else "", hm, lm, "|".join(kinds), f"{dt:.1f}"])

    def one_pass(stage):
        for i, e in enumerate(vec):
            do_image(stage, e)
            if i % 200 == 199:
                print(stage, i + 1, "images, mismatching so far", totals[stage]["images_with_mismatch"], flush=True)

    one_pass("pass1")

    # recovery test
    rec = {}
    ser.reset_input_buffer()
    ser.write(frame(2, bytes(vec[0]["px"]), bad_checksum=True)); ser.flush()
    raw = read_reply(ser); log_raw("wrong_checksum", raw); p = parse_reply(raw)
    rec["wrong_checksum_status"] = p["status"] if p else None; rec["wrong_checksum_reply_valid"] = bool(p and p["cs_ok"])
    cut = frame(2, bytes(vec[1]["px"]))[:2 + 30]            # sync, command, first 30 pixels, nothing more
    ser.write(cut); ser.flush()
    time.sleep(0.5)                                         # far longer than the 10 ms frame timeout
    raw = ser.read(256); log_raw("cut_frame_reply", raw); rec["cut_frame_reply_bytes"] = len(raw)
    for e in vec[:10]:
        do_image("recovery", e)
    rec["after_recovery"] = totals["recovery"]
    rec["ok"] = (rec["wrong_checksum_status"] == 1 and rec["wrong_checksum_reply_valid"] and rec["cut_frame_reply_bytes"] == 0
                 and totals["recovery"]["images"] == 10 and totals["recovery"]["images_with_mismatch"] == 0)
    summary["recovery"] = rec

    for n in range(2, a.passes + 1):
        one_pass(f"pass{n}")

    summary["passes"] = totals
    if "rep" in first_good:
        summary["control"] = run_control(first_good["rep"], first_good["exp"])
    summary["bytes_received_total"] = sum(n for _, n in events)
    pass_ok = all(totals[f"pass{n}"]["images_with_mismatch"] == 0 and totals[f"pass{n}"]["images"] == len(vec) for n in range(1, a.passes + 1))
    summary["verdict"] = "PASS" if (pass_ok and rec["ok"] and summary.get("control", {}).get("ok")) else "FAIL"
    json.dump(summary, open(os.path.join(a.out, "summary.json"), "w"), indent=1)
    csvf.close(); rawlog.close(); ser.close()
    print(json.dumps(summary, indent=1))
    return 0 if summary["verdict"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
