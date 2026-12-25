"""Board test of the story engine: load and CRC, stories against model_int.py, all logits, protocol errors, abort, repeated stories.
python board_test.py --port COM4 [--repeat 50]      exit code 0 only when every check passed. Results in story/results/board1."""
import argparse, json, sys, time, pathlib
import numpy as np
HERE = pathlib.Path(__file__).resolve().parent; ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE)); sys.path.insert(0, str(ROOT))
import story as S
from model_int import IntModel

ap = argparse.ArgumentParser(); g = ap.add_mutually_exclusive_group(required=True)
g.add_argument('--port'); g.add_argument('--fake', action='store_true')
ap.add_argument('--repeat', type=int, default=50); ap.add_argument('--out', default=str(ROOT / 'story/results/board1')); a = ap.parse_args()
out = pathlib.Path(a.out); out.mkdir(parents=True, exist_ok=True)
res = {'link': 'python stand-in' if a.fake else a.port, 'checks': [], 'started': time.strftime('%Y-%m-%d %H:%M:%S')}
def check(name, ok, info=''):
    res['checks'].append([name, bool(ok), str(info)]); print(('PASS  ' if ok else 'FAIL  ') + name + '  ' + str(info), flush=True)
def ref(prompt, n, stop):
    r = []; S.model_greedy(prompt, n, stop, r); return r
def hw(b, prompt, n, stop):
    ev, t0, _, t1 = S.run_hw_story(b, tok, prompt, n, stop, quiet=True)
    return [e.token for e in ev if e.kind == S.EV_TOKEN], ev, t1 - t0

tok = S.Tokenizer(str(ROOT / 'model/tok512.bin'))
words = S.load_image_words(ROOT / 'story/build/mem/sdram_image.bin'); want = S.crc_of_words(words)
b = S.Board(S.StandInLink() if a.fake else S.SerialLink(a.port))
try:
    b.ping(); b.wait_ready(); check('ping and memory ready', True)
    dt = b.load_image(words); c = b.crc(0, len(words)); check('image load and CRC', c == want, '%.1f s, %08x' % (dt, c))
    if c != want: raise S.BoardError('image not correct, stories not started')
    # greedy story of 200 tokens
    r = ref([1], 200, False); t, ev, wall = hw(b, [1], 200, False); clk = ev[-1].tot
    check('story 200 tokens equal to the model', t == r, 'first difference %s' % next((i for i, (x, y) in enumerate(zip(t, r)) if x != y), None))
    res['story'] = tok.decode(t) if hasattr(tok, 'decode') else None; res['clocks_200'] = clk; res['wall_200_s'] = wall
    print('      %d clocks, %.1f tokens/s in hardware, %.2f s wall' % (clk, 200 * S.CLK_HZ / clk if clk else 0, wall))
    print('      ' + str(res['story']))
    # all logits of the same story
    m = IntModel(ROOT / 'model_int.npz'); seq = [1] + r[:-1]; bad = 0
    for p, x in enumerate(seq):
        am, lg, _ = b.step(x, p, want_logits=True); q = np.asarray(m.step(x, p)); bad += int((q != lg).sum()) + int(am != int(np.argmax(q)))
    check('all 512 logits at 200 steps', bad == 0, '%d values, %d mismatches' % (512 * len(seq), bad))
    for text in ('Once upon a time', 'One day, a little cat', 'Tom and his dog went to the big forest because'):
        p = tok.encode(text, bos=True); r2 = ref(p, 200, True); t, ev, _ = hw(b, p, 200, True)
        check('prompt "%s"' % text, t == r2, '%d tokens' % len(t))
    r3 = ref([1], 511, False); t, ev, _ = hw(b, [1], 511, False); check('long story to 511 tokens', t == r3, '%d tokens, last position %d, %d clocks' % (len(t), ev[-1].pos, ev[-1].tot))
    res['clocks_511'] = ev[-1].tot
    # protocol
    check('wrong checksum refused', b.txn(S.CMD_PING, bad_checksum=True).status == 1)
    if not a.fake:
        b.start_story([1], 400, False); n = [b.next_event(5) for _ in range(5)]
        check('block write refused while running', b.txn(S.CMD_WRITE, bytes([0, 0, 0, 0, 1, 2, 3, 4])).status == 4)
        b.abort()
        while True:
            e = b.next_event(5)
            if e.reason: break
        check('abort', e.reason == 4, 'reason %d' % e.reason)
    t, _, _ = hw(b, [1], 200, False); check('story after abort', t == r)
    ok = 0; clks = set()
    for i in range(a.repeat):
        t, ev, _ = hw(b, [1], 200, False); ok += t == r; clks.add(ev[-1].tot)
    check('repeated stories', ok == a.repeat, '%d of %d identical, clocks %s to %s' % (ok, a.repeat, min(clks), max(clks)))
    c = b.crc(0, len(words)); check('CRC of the image at the end', c == want, '%08x' % c)
except Exception as e:
    check('run completed', False, repr(e))
finally:
    b.link.close()
res['passed'] = all(x[1] for x in res['checks']); (out / 'summary.json').write_text(json.dumps(res, indent=1), encoding='utf8')
print('RESULT:', 'PASS' if res['passed'] else 'FAIL', sum(x[1] for x in res['checks']), 'of', len(res['checks'])); sys.exit(not res['passed'])
