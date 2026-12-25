#!/usr/bin/env python3
"""Host program of the story engine on the Tang Nano 20K (frame format: see the header of story/rtl/story_sys.sv).

  python story.py --port COM4 --load --prompt "Once upon a time"            load the model image, check its CRC, write a story
  python story.py --port COM4 --prompt "One day" --temperature 0.8 --seed 3  random sampling on the PC from the logits of the board
  python story.py --port COM4 --prompt "One day" --compare                   run model_int.py in parallel, check tokens and logits
  python story.py --fake python --prompt "Once upon a time"                  no board: a Python stand-in answers (it says so)
  python story.py --fake sim --sim-exe /tmp/st_pipe/tb_story_top --prompt "Hi"   no board: the Verilator simulation of the RTL answers

Never opens a port by itself: --port or --fake is required. The image is only written with --load (the memory keeps it while the
board has power, so it is loaded once). The CRC of the image in the memory is always checked before a story is started.
"""
import argparse, sys, time, struct, subprocess, threading, queue, pathlib, zlib
import numpy as np

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE)); sys.path.insert(0, str(ROOT))
from tokenizer import Tokenizer, Streamer  # noqa: E402

CLK_HZ = 54_000_000
SYNC_TX, SYNC_RX = 0xA5, 0x5A
CMD_PING, CMD_STORY, CMD_STEP, CMD_STATUS, CMD_WRITE, CMD_READ, CMD_ABORT, CMD_CRC = 1, 2, 3, 4, 5, 6, 7, 8
EV_TOKEN, EV_END = 0x82, 0x83
REASONS = {0: 'more', 1: 'end token', 2: 'maximum length', 3: 'position 511', 4: 'aborted'}
LOGIT_FRAC = 15            # f_hf + we of the model package: logit = integer * 2^-15
IMAGE_WORDS = 64832        # 5 layers x 11328 + embedding 8192


# ---------------------------------------------------------------- frames (no I/O)
def frame(cmd, args=b"", bad_checksum=False):
    body = bytes([cmd]) + bytes(args)
    return bytes([SYNC_TX]) + body + bytes([(sum(body) + (1 if bad_checksum else 0)) & 0xFF])


def reply_length(cmd, status, nwords=1, logits=False):
    """Total length of a reply (5A and checksum included) from its first three bytes."""
    if status != 0: return 4
    if cmd in (EV_TOKEN, EV_END): return 17
    return {CMD_PING: 8, CMD_STORY: 4, CMD_STEP: 2060 if logits else 12, CMD_STATUS: 20, CMD_WRITE: 4, CMD_READ: 4 + 4 * nwords,
            CMD_ABORT: 4, CMD_CRC: 8}.get(cmd, 4)


class Reply:
    def __init__(self, raw):
        self.raw = bytes(raw); self.status = self.raw[1]; self.cmd = self.raw[2]; self.payload = self.raw[3:-1]
        self.cs_ok = (sum(self.raw[1:-1]) & 0xFF) == self.raw[-1]


class Event:
    def __init__(self, r):
        p = r.payload; self.kind = r.cmd; self.token = (p[0] << 8) | p[1]; self.pos = (p[2] << 8) | p[3]
        self.clk = int.from_bytes(p[4:8], 'big'); self.tot = int.from_bytes(p[8:12], 'big'); self.reason = p[12]


# ---------------------------------------------------------------- links
class SerialLink:
    def __init__(self, port, baud=115200):
        import serial
        self.ser = serial.Serial(port, baud, timeout=0.05)
        self.name = 'serial ' + port

    def write(self, b): self.ser.write(b); self.ser.flush()

    def read(self, n, timeout):
        end = time.time() + timeout; buf = bytearray()
        while len(buf) < n and time.time() < end: buf.extend(self.ser.read(n - len(buf)))
        return bytes(buf)

    def close(self): self.ser.close()


class ProcLink:
    """The Verilator simulation of the whole board (tb_story_top mode=pipe): bytes in on stdin, bytes out on stdout."""
    def __init__(self, cmd):
        self.p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0)
        self.q = queue.Queue(); self.name = 'Verilator simulation of the RTL (%s)' % ' '.join(cmd[-3:])
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self):
        while True:
            b = self.p.stdout.read(1)
            if not b: return
            self.q.put(b[0])

    def write(self, b): self.p.stdin.write(b); self.p.stdin.flush()

    def read(self, n, timeout):
        end = time.time() + timeout; buf = bytearray()
        while len(buf) < n and time.time() < end:
            try: buf.append(self.q.get(timeout=0.05))
            except queue.Empty: pass
        return bytes(buf)

    def close(self):
        try: self.p.stdin.close()
        except Exception: pass
        try: self.p.wait(timeout=10)
        except Exception: self.p.kill()


class StandInLink:
    """PYTHON STAND-IN, NOT THE BOARD AND NOT THE RTL: speaks the same frames, computes with model_int.py, keeps a Python dict as the
    SDRAM. Its clock counters are 0 (it has no clock). Used to test the host program without the board."""
    name = 'PYTHON STAND-IN (not the board, not the RTL)'

    def __init__(self):
        from model_int import IntModel
        self.m = IntModel(ROOT / 'model_int.npz'); self.mem = {}; self.out = bytearray(); self.rx = bytearray()
        self.story = None; self.abort = False; self.last = (0, 0, 0)

    def close(self): pass

    def _reply(self, status, cmd, payload=b''):
        body = bytes([status, cmd]) + payload; self.out += bytes([SYNC_RX]) + body + bytes([sum(body) & 0xFF])

    def write(self, b):
        self.rx += b
        while True:
            i = self.rx.find(bytes([SYNC_TX]))
            if i < 0: self.rx.clear(); return
            del self.rx[:i]
            if len(self.rx) < 2: return
            cmd = self.rx[1]
            n = {1: 0, 4: 0, 7: 0, 3: 5, 5: 4, 6: 4, 8: 6}.get(cmd)
            if cmd == 2:
                if len(self.rx) < 4: return
                n = 5 + 2 * ((self.rx[2] << 8) | self.rx[3])
            if cmd == 5 and len(self.rx) >= 6: n = 4 + 4 * (self.rx[5] + 1)
            if n is None: self._reply(2, cmd); del self.rx[:1]; continue
            if len(self.rx) < 3 + n: return
            body = bytes(self.rx[1:2 + n]); cs = self.rx[2 + n]; del self.rx[:3 + n]
            self._exec(cmd, body[1:], (sum(body) & 0xFF) == cs)

    def _exec(self, cmd, a, cs_ok):
        running = self.story is not None
        if not cs_ok: return self._reply(1, cmd)
        if cmd == CMD_PING: return self._reply(0, cmd, b'\x53\x54\x52\x01')
        if cmd == CMD_ABORT:
            if running: self.abort = True
            return self._reply(0, cmd)
        if cmd == CMD_STATUS:
            fl = 1 | (2 if running and self.story['kind'] == 'story' else 0) | (4 if running and self.story['kind'] == 'step' else 0)
            pos = self.story['pos'] if running else 0; gen = self.story['gen'] if running else 0
            return self._reply(0, cmd, bytes([fl, pos >> 8, pos & 255, gen >> 8, gen & 255, self.last[0] >> 8, self.last[0] & 255, self.last[1]])
                               + (0).to_bytes(4, 'big') + (0).to_bytes(4, 'big'))
        if running: return self._reply(4, cmd)
        if cmd == CMD_WRITE:
            addr = int.from_bytes(a[0:3], 'big'); cnt = a[3] + 1
            if cnt > 64 or addr + cnt > (1 << 21): return self._reply(3, cmd)
            for i in range(cnt): self.mem[addr + i] = int.from_bytes(a[4 + 4 * i:8 + 4 * i], 'little')
            return self._reply(0, cmd)
        if cmd == CMD_READ:
            addr = int.from_bytes(a[0:3], 'big'); cnt = a[3] + 1
            if cnt > 64 or addr + cnt > (1 << 21): return self._reply(3, cmd)
            return self._reply(0, cmd, b''.join(self.mem.get(addr + i, 0).to_bytes(4, 'little') for i in range(cnt)))
        if cmd == CMD_CRC:
            st = int.from_bytes(a[0:3], 'big'); n = int.from_bytes(a[3:6], 'big')
            if n == 0 or st + n > (1 << 21): return self._reply(3, cmd)
            c = zlib.crc32(b''.join(self.mem.get(st + i, 0).to_bytes(4, 'little') for i in range(n)))
            return self._reply(0, cmd, c.to_bytes(4, 'big'))
        if cmd == CMD_STEP:
            tok = (a[0] << 8) | a[1]; pos = (a[2] << 8) | a[3]
            if tok > 511 or pos > 511 or a[4] > 1: return self._reply(3, cmd)
            lg = np.asarray(self.m.step(tok, pos), dtype=np.int64); am = int(np.argmax(lg))
            pay = bytes([am >> 8, am & 255, pos >> 8, pos & 255]) + (0).to_bytes(4, 'big')
            if a[4]: pay += b''.join(int(v).to_bytes(4, 'little', signed=True) for v in lg)
            return self._reply(0, cmd, pay)
        if cmd == CMD_STORY:
            n = (a[0] << 8) | a[1]; mx = (a[2] << 8) | a[3]; fl = a[4]
            toks = [(a[5 + 2 * i] << 8) | a[6 + 2 * i] for i in range(n)]
            if n == 0 or n > 511 or mx == 0 or mx > 511 or fl > 1 or any(t > 511 for t in toks): return self._reply(3, cmd)
            self.m.reset(); self.abort = False
            self.story = dict(kind='story', prompt=toks, max=mx, stop=fl & 1, pos=0, gen=0, tok=toks[0])
            return self._reply(0, cmd)

    def _advance(self):
        s = self.story; m = self.m
        while True:
            lg = m.step(s['tok'], s['pos']); am = int(np.argmax(lg))
            if s['pos'] < len(s['prompt']) - 1:
                s['pos'] += 1; s['tok'] = s['prompt'][s['pos']]
                if self.abort:
                    self._event(EV_END, 0, s['pos'], 4); self.story = None; return
                continue
            s['gen'] += 1
            rs = 1 if (s['stop'] and am == 1) else 2 if s['gen'] >= s['max'] else 3 if s['pos'] == 511 else 4 if self.abort else 0
            self._event(EV_TOKEN, am, s['pos'], rs); self.last = (am, rs, 0)
            if rs: self.story = None
            else: s['pos'] += 1; s['tok'] = am
            return

    def _event(self, kind, tok, pos, reason):
        pay = bytes([tok >> 8, tok & 255, pos >> 8, pos & 255]) + (0).to_bytes(4, 'big') + (0).to_bytes(4, 'big') + bytes([reason])
        body = bytes([0, kind]) + pay; self.out += bytes([SYNC_RX]) + body + bytes([sum(body) & 0xFF])

    def read(self, n, timeout):
        while len(self.out) < n and self.story is not None: self._advance()
        r = bytes(self.out[:n]); del self.out[:n]; return r


# ---------------------------------------------------------------- the board
class BoardError(Exception):
    pass


class Board:
    def __init__(self, link, timeout=3.0):
        self.link = link; self.timeout = timeout; self.events = []
        self.tx_bytes = 0; self.rx_bytes = 0

    def _send(self, f): self.tx_bytes += len(f); self.link.write(f)

    def _read_reply(self, nwords=1, logits=False, timeout=None):
        t = self.timeout if timeout is None else timeout
        head = self.link.read(3, t)
        if len(head) < 3: raise BoardError('no reply (timeout)')
        if head[0] != SYNC_RX: raise BoardError('bad sync byte %02x' % head[0])
        n = reply_length(head[2], head[1], nwords, logits)
        rest = self.link.read(n - 3, t)
        if len(rest) < n - 3: raise BoardError('short reply, cmd %02x' % head[2])
        self.rx_bytes += n
        r = Reply(head + rest)
        if not r.cs_ok: raise BoardError('bad checksum in the reply, cmd %02x' % r.cmd)
        return r

    def txn(self, cmd, args=b"", nwords=1, logits=False, bad_checksum=False, timeout=None):
        """One command with its reply. Event frames that arrive meanwhile are kept in self.events."""
        self._send(frame(cmd, args, bad_checksum))
        while True:
            r = self._read_reply(nwords, logits, timeout)
            if r.cmd in (EV_TOKEN, EV_END): self.events.append(Event(r)); continue
            return r

    def ping(self):
        r = self.txn(CMD_PING)
        if r.status != 0 or r.payload != b'STR\x01': raise BoardError('ping: not the story design (reply %s)' % r.raw.hex())
        return r

    def status(self):
        r = self.txn(CMD_STATUS)
        if r.status != 0: raise BoardError('status refused: %d' % r.status)
        p = r.payload
        return dict(sdram_ready=bool(p[0] & 1), story=bool(p[0] & 2), step=bool(p[0] & 4), pos=(p[1] << 8) | p[2], gen=(p[3] << 8) | p[4],
                    last_token=(p[5] << 8) | p[6], last_reason=p[7], tot_clk=int.from_bytes(p[8:12], 'big'), stall_clk=int.from_bytes(p[12:16], 'big'))

    def wait_ready(self, seconds=10):
        end = time.time() + seconds
        while time.time() < end:
            if self.status()['sdram_ready']: return
            time.sleep(0.05)
        raise BoardError('SDRAM not ready')

    def write_block(self, addr, words):
        a = addr.to_bytes(3, 'big') + bytes([len(words) - 1]) + b''.join(int(w).to_bytes(4, 'little') for w in words)
        r = self.txn(CMD_WRITE, a)
        if r.status != 0: raise BoardError('write block refused: status %d' % r.status)

    def read_block(self, addr, n):
        r = self.txn(CMD_READ, addr.to_bytes(3, 'big') + bytes([n - 1]), nwords=n)
        if r.status != 0: raise BoardError('read block refused: status %d' % r.status)
        return [int.from_bytes(r.payload[4 * i:4 * i + 4], 'little') for i in range(n)]

    def load_image(self, words, progress=None):
        t0 = time.time()
        for a in range(0, len(words), 64):
            self.write_block(a, words[a:a + 64])
            if progress and (a // 64) % 100 == 0: progress(a, len(words))
        return time.time() - t0

    def crc(self, start, count):
        r = self.txn(CMD_CRC, start.to_bytes(3, 'big') + count.to_bytes(3, 'big'), timeout=max(self.timeout, 5.0))
        if r.status != 0: raise BoardError('crc refused: status %d' % r.status)
        return int.from_bytes(r.payload, 'big')

    def start_story(self, prompt, max_new, stop_end=True):
        a = len(prompt).to_bytes(2, 'big') + max_new.to_bytes(2, 'big') + bytes([1 if stop_end else 0]) + b''.join(t.to_bytes(2, 'big') for t in prompt)
        r = self.txn(CMD_STORY, a)
        if r.status != 0: raise BoardError('story refused: status %d' % r.status)

    def next_event(self, timeout):
        if self.events: return self.events.pop(0)
        r = self._read_reply(timeout=timeout)
        if r.cmd not in (EV_TOKEN, EV_END): raise BoardError('unexpected frame %02x while waiting for a token' % r.cmd)
        return Event(r)

    def abort(self):
        r = self.txn(CMD_ABORT)
        if r.status != 0: raise BoardError('abort refused: status %d' % r.status)

    def step(self, tok, pos, want_logits=False, timeout=None):
        r = self.txn(CMD_STEP, tok.to_bytes(2, 'big') + pos.to_bytes(2, 'big') + bytes([1 if want_logits else 0]), logits=want_logits, timeout=timeout or max(self.timeout, 10.0))
        if r.status != 0: raise BoardError('step refused: status %d' % r.status)
        p = r.payload; am = (p[0] << 8) | p[1]; clk = int.from_bytes(p[4:8], 'big')
        lg = np.frombuffer(p[8:8 + 2048], dtype='<i4').astype(np.int64) if want_logits else None
        return am, lg, clk


# ---------------------------------------------------------------- the programme
def load_image_words(path):
    w = np.fromfile(path, dtype='<u4')
    if len(w) != IMAGE_WORDS: raise SystemExit('image %s has %d words, %d expected' % (path, len(w), IMAGE_WORDS))
    return [int(x) for x in w]


def crc_of_words(words): return zlib.crc32(np.asarray(words, dtype='<u4').tobytes())


def check_image(board, words):
    want = crc_of_words(words); got = board.crc(0, len(words))
    print('CRC-32 of the image in the memory: %08x, expected %08x -> %s' % (got, want, 'OK' if got == want else 'MISMATCH'))
    return got == want


def sample_token(lg, temperature, rng):
    if temperature <= 0: return int(np.argmax(lg))
    x = lg.astype(np.float64) * 2.0 ** -LOGIT_FRAC / temperature
    x -= x.max(); p = np.exp(x); p /= p.sum()
    return int(rng.choice(len(p), p=p))


def run_hw_story(board, tok, prompt, max_new, stop_end, out=sys.stdout, quiet=False):
    """Hardware greedy story: the board feeds back its own argmax. Prints words as the tokens arrive."""
    st = Streamer(tok, prev=prompt[-1] if len(prompt) else 1)
    board.start_story(prompt, max_new, stop_end)
    t_start = time.time(); t_first = None; evs = []
    while True:
        e = board.next_event(timeout=max(board.timeout, 60.0))
        if e.kind == EV_END: evs.append(e); break
        if t_first is None: t_first = time.time()
        evs.append(e)
        if not quiet: out.write(st.add(e.token)); out.flush()
        if e.reason != 0: break
    t_end = time.time()
    return evs, t_start, t_first, t_end


def report_speed(evs, t_start, t_first, t_end, board):
    toks = [e for e in evs if e.kind == EV_TOKEN]
    n = len(toks)
    if n == 0: print('\nno tokens'); return
    last = evs[-1]; reason = REASONS.get(last.reason, str(last.reason))
    sumclk = sum(e.clk for e in toks)
    print('\n[%d new tokens, stop reason: %s]' % (n, reason))
    if last.tot > 0 and sumclk > 0:
        print('hardware clocks: story %d (%.3f s at 54 MHz) -> %.1f tokens/s over the whole story; the token steps alone %d clocks -> %.1f tokens/s'
              % (last.tot, last.tot / CLK_HZ, n / (last.tot / CLK_HZ), sumclk, n / (sumclk / CLK_HZ)))
        try:
            s = board.status()
            if last.tot: print('time lost waiting for the UART: %d clocks (%.2f %% of the story)' % (s['stall_clk'], 100.0 * s['stall_clk'] / last.tot))
        except BoardError: pass
    else:
        print('hardware clocks: not available from this link')
    wall = t_end - t_start
    print('wall time: %.2f s from the start command to the last token -> %.2f tokens/s (includes the prompt and the UART at 115200 baud)' % (wall, n / wall if wall > 0 else 0))


def run_sampled(board, tok, prompt, max_new, stop_end, temperature, seed, compare_model=None):
    """Sampling on the PC: single steps; the logits come from the board, the random choice is made here."""
    rng = np.random.default_rng(seed); st = Streamer(tok, prev=prompt[-1]); toks = []
    t0 = time.time(); clks = 0; bad = 0; pos = 0; cur = prompt[0]
    for pos in range(len(prompt) - 1):
        am, lg, clk = board.step(prompt[pos], pos, want_logits=compare_model is not None); clks += clk
        if compare_model is not None: bad += compare_step(compare_model, prompt[pos], pos, am, lg)
    pos = len(prompt) - 1; cur = prompt[-1]
    while True:
        am, lg, clk = board.step(cur, pos, want_logits=True); clks += clk
        if compare_model is not None: bad += compare_step(compare_model, cur, pos, am, lg)
        t = sample_token(lg, temperature, rng); toks.append(t)
        sys.stdout.write(st.add(t)); sys.stdout.flush()
        if (stop_end and t == 1) or len(toks) >= max_new or pos == 511: break
        cur = t; pos += 1
    wall = time.time() - t0
    print('\n[%d new tokens, temperature %.2f, seed %d]' % (len(toks), temperature, seed))
    if clks: print('hardware clocks of the steps: %d (%.3f s at 54 MHz) -> %.1f tokens/s' % (clks, clks / CLK_HZ, (len(prompt) - 1 + len(toks)) / (clks / CLK_HZ)))
    print('wall time: %.2f s -> %.2f tokens/s (logits cross the UART: 2 KB per step)' % (wall, len(toks) / wall))
    return toks, bad


def compare_step(model, tok, pos, am, lg):
    """Run the model for the same step and compare argmax and all 512 logits. Returns the number of mismatches."""
    ref = np.asarray(model.step(tok, pos), dtype=np.int64); bad = 0
    if lg is not None and not np.array_equal(ref, lg): bad += int((ref != lg).sum()); print('MISMATCH pos %d: %d logits differ' % (pos, int((ref != lg).sum())))
    if int(np.argmax(ref)) != am: bad += 1; print('MISMATCH pos %d: argmax board %d model %d' % (pos, am, int(np.argmax(ref))))
    return bad


def model_greedy(prompt, max_new, stop_end, result):
    """Reference tokens from model_int.py (run in a thread while the board works)."""
    from model_int import IntModel
    m = IntModel(ROOT / 'model_int.npz'); toks = []
    for pos, t in enumerate(prompt[:-1]): m.step(t, pos)
    cur, pos = prompt[-1], len(prompt) - 1
    while True:
        a = int(np.argmax(m.step(cur, pos))); toks.append(a)
        if (stop_end and a == 1) or len(toks) >= max_new or pos == 511: break
        cur, pos = a, pos + 1
    result.extend(toks)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument('--port', help='serial port of the board, for example COM4')
    g.add_argument('--fake', choices=['python', 'sim'], help='no board: python = Python stand-in, sim = Verilator simulation of the RTL')
    ap.add_argument('--sim-cmd', help='with --fake sim: the command that starts the simulation, for example "wsl -d Ubuntu -- /tmp/st_pipe/tb_story_top mode=pipe cpb=8"')
    ap.add_argument('--baud', type=int, default=115200)
    ap.add_argument('--image', default=str(ROOT / 'story' / 'build' / 'mem' / 'sdram_image.bin'))
    ap.add_argument('--tok', default=str(ROOT / 'model' / 'tok512.bin'))
    ap.add_argument('--load', action='store_true', help='write the model image to the board memory first (about 30 s at 115200 baud)')
    ap.add_argument('--prompt', default='Once upon a time')
    ap.add_argument('--max-new', type=int, default=200)
    ap.add_argument('--no-stop-end', action='store_true', help='do not stop at the end token (token 1)')
    ap.add_argument('--temperature', type=float, default=None, help='sample on the PC with this temperature (single steps with logits)')
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--compare', action='store_true', help='run model_int.py alongside and check tokens and logits')
    ap.add_argument('--timeout', type=float, default=3.0)
    a = ap.parse_args(argv)

    tok = Tokenizer(a.tok); prompt = tok.encode(a.prompt, bos=True)
    if not 1 <= len(prompt) <= 511: raise SystemExit('the prompt has %d tokens, 1..511 allowed' % len(prompt))
    print('prompt: %r -> %d tokens %s' % (a.prompt, len(prompt), prompt[:20]))
    if a.port: link = SerialLink(a.port, a.baud)
    elif a.fake == 'python': link = StandInLink()
    else:
        if not a.sim_cmd: raise SystemExit('--fake sim needs --sim-cmd')
        import shlex
        link = ProcLink(shlex.split(a.sim_cmd))
    print('link:', link.name)
    board = Board(link, a.timeout if a.fake != 'sim' else max(a.timeout, 600.0))
    rc = 0
    try:
        board.ping(); board.wait_ready()
        words = load_image_words(a.image)
        if a.load:
            print('loading %d words ...' % len(words)); dt = board.load_image(words, lambda x, n: print('  %d / %d words' % (x, n), flush=True))
            print('loaded in %.1f s' % dt)
        if not check_image(board, words):
            print('The memory does not hold the model image. Use --load. Not starting.'); return 2
        stop_end = not a.no_stop_end
        sys.stdout.write('\n' + a.prompt); sys.stdout.flush()
        model = None
        if a.compare:
            from model_int import IntModel
            ref = []; th = threading.Thread(target=model_greedy, args=(prompt, a.max_new, stop_end, ref)); th.start()
        if a.temperature is not None:
            model = None
            if a.compare:
                from model_int import IntModel
                model = IntModel(ROOT / 'model_int.npz')
            toks, bad = run_sampled(board, tok, prompt, a.max_new, stop_end, a.temperature, a.seed, model)
            if a.compare: print('compare: %d mismatches in tokens and logits' % bad); rc = 1 if bad else 0; th.join()
        else:
            evs, t0, t1, t2 = run_hw_story(board, tok, prompt, a.max_new, stop_end)
            report_speed(evs, t0, t1, t2, board)
            if a.compare:
                th.join(); got = [e.token for e in evs if e.kind == EV_TOKEN]
                same = got == ref
                print('compare tokens: board %d tokens, model %d tokens -> %s' % (len(got), len(ref), 'IDENTICAL' if same else 'DIFFERENT'))
                if not same: rc = 1
                # logits of the same story, step by step (the story command returns tokens only)
                from model_int import IntModel
                m2 = IntModel(ROOT / 'model_int.npz'); seq = prompt + got[:-1]; bad = 0; nsteps = min(len(seq), 64)
                for pos in range(nsteps):
                    am, lg, _ = board.step(seq[pos], pos, want_logits=True); bad += compare_step(m2, seq[pos], pos, am, lg)
                print('compare logits: %d steps x 512 logits, %d mismatches' % (nsteps, bad))
                if bad: rc = 1
    except BoardError as e:
        print('board error:', e); rc = 3
    finally:
        link.close()
    return rc


if __name__ == '__main__':
    sys.exit(main())
