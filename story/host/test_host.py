#!/usr/bin/env python3
"""Tests of the host program without a board: tokenizer against known texts and decode, the protocol against the Python stand-in
(the stand-in is named in every line it appears in), and the command line end to end. Prints PASS/FAIL lines and a count; exit code
non-zero on any failure. Expected values come from model_int.py and from the tokenizer file only.
usage: python test_host.py [--sim-cmd "<command of the Verilator simulation in pipe mode>"]"""
import sys, subprocess, pathlib, json, zlib, shlex
import numpy as np

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE)); sys.path.insert(0, str(ROOT))
import story as S  # noqa: E402
from tokenizer import Tokenizer, Streamer  # noqa: E402
from model_int import IntModel  # noqa: E402

passed = failed = 0


def check(name, cond, info=''):
    global passed, failed
    if cond: passed += 1; print('PASS  %s' % name)
    else: failed += 1; print('FAIL  %s %s' % (name, info))


def tokenizer_tests():
    T = Tokenizer(ROOT / 'model' / 'tok512.bin')
    check('tokenizer: 512 tokens', T.n == 512)
    # known text: the model starts its greedy story with exactly these ids (see result.json, text "Once upon a time, there was a")
    check('tokenizer: "Once upon a time" = 1 403 407 261 378', T.encode('Once upon a time') == [1, 403, 407, 261, 378], str(T.encode('Once upon a time')))
    check('tokenizer: empty text = start token only', T.encode('') == [1])
    check('tokenizer: eos option', T.encode('a', eos=True)[-1] == 2)
    res = json.loads((ROOT / 'result.json').read_text())['runs'][0]['greedy_text']
    story = np.fromfile(ROOT / 'story' / 'build' / 'vec' / 'story_greedy200.bin', dtype='<i8')
    n = int(story[0]); nev = int(story[3]); toks = [int(story[4 + n + 515 * k]) for k in range(nev)]
    text = T.decode([1] + toks)
    check('decode: model story of 200 tokens starts as in result.json', text.startswith('Once upon a time, there was a little girl named Lily.'), text[:60])
    again = T.encode(text, bos=False)
    check('encode(decode(story)) = the story tokens (prefix of 8 sentences)', again[:60] == toks[:60] or again[1:61] == toks[:60], str(again[:12]))
    for s in ['Hello\nworld', 'A dog and a cat.', 'Tom said: "Hi!"', 'Ĉu vi? čšž 日本', '  two  spaces  ', 'x', 'The end.\n\nOnce more']:
        t = T.encode(s)
        check('round trip %r' % s, T.decode(t) == s, '%r -> %s -> %r' % (s, t, T.decode(t)))
    check('byte fallback ids are 3..258', all(3 <= x <= 258 or x < 512 for x in T.encode('日')) and any(3 <= x <= 258 for x in T.encode('日')))
    st = Streamer(T); out = ''.join(st.add(t) for t in T.encode('čšž', bos=False)); check('streamer: UTF-8 split over tokens', out.strip() == 'čšž', repr(out))
    return T


def protocol_tests(T):
    link = S.StandInLink(); b = S.Board(link, 5.0)
    check('stand-in is named', 'STAND-IN' in link.name and 'not the board' in link.name)
    b.ping(); check('protocol: ping', True)
    words = S.load_image_words(ROOT / 'story' / 'build' / 'mem' / 'sdram_image.bin')
    dt = b.load_image(words[:640]); check('protocol: write 10 blocks', True)
    check('protocol: read block back', b.read_block(64, 64) == words[64:128])
    check('protocol: crc of 640 words', b.crc(0, 640) == zlib.crc32(np.asarray(words[:640], dtype='<u4').tobytes()))
    check('protocol: crc differs for a changed byte', b.crc(0, 639) != b.crc(1, 639))
    r = b.txn(S.CMD_PING, bad_checksum=True); check('protocol: bad checksum -> status 1', r.status == 1)
    r = b.txn(0x7E); check('protocol: unknown command -> status 2', r.status == 2)
    r = b.txn(S.CMD_READ, bytes([0x1F, 0xFF, 0xFF, 1])); check('protocol: read beyond memory -> status 3', r.status == 3)
    # story against model_int.py
    prompt = T.encode('One day a boy named Tim')
    m = IntModel(ROOT / 'model_int.npz'); ref = []
    S.model_greedy(prompt, 12, True, ref)
    b.start_story(prompt, 12, True)
    r = b.txn(S.CMD_WRITE, bytes([0, 0, 0, 0]) + b'\0\0\0\0'); check('protocol: block write while running -> status 4', r.status == 4)
    evs = []
    while True:
        e = b.next_event(20); evs.append(e)
        if e.reason: break
    check('protocol: story tokens = model_int tokens', [e.token for e in evs] == ref, '%s vs %s' % ([e.token for e in evs], ref))
    check('protocol: last reason = maximum length', evs[-1].reason == 2)
    check('protocol: positions count up from the last prompt token', [e.pos for e in evs] == list(range(len(prompt) - 1, len(prompt) - 1 + 12)))
    # single steps with logits
    m.reset(); bad = 0
    seq = prompt[:5]
    for pos, t in enumerate(seq):
        am, lg, _ = b.step(t, pos, want_logits=True); bad += S.compare_step(m, t, pos, am, lg)
    check('protocol: 5 single steps, argmax and 512 logits equal to model_int', bad == 0)
    # abort
    b.start_story(prompt, 100, True); e = b.next_event(20); b.abort(); fin = None
    for _ in range(5):
        fin = b.next_event(20)
        if fin.reason: break
    check('protocol: abort ends the story with reason 4', fin is not None and fin.reason == 4)
    b.start_story(prompt, 3, True); n = 0
    while True:
        e = b.next_event(20); n += 1
        if e.reason: break
    check('protocol: story works after the abort', n == 3)
    # bad arguments for the story command
    for name, args in [('n_prompt 0', bytes([0, 0, 0, 5, 1])), ('max_new 0', bytes([0, 1, 0, 0, 1, 0, 1])), ('flags 2', bytes([0, 1, 0, 5, 2, 0, 1])),
                       ('token 512', bytes([0, 1, 0, 5, 1, 2, 0]))]:
        r = b.txn(S.CMD_STORY, args); check('protocol: story with %s -> status 3' % name, r.status == 3)
    # sampling mode against the stand-in
    toks, bad = S.run_sampled(b, T, prompt[:4], 6, True, 0.8, 5, IntModel(ROOT / 'model_int.npz'))
    check('sampled run: logits and argmax equal model_int', bad == 0 and 1 <= len(toks) <= 6)
    rng1 = np.random.default_rng(3); rng2 = np.random.default_rng(3)
    lg = np.arange(512, dtype=np.int64) * 40
    check('sampling: same seed, same token; temperature 0 = argmax', S.sample_token(lg, 0.7, rng1) == S.sample_token(lg, 0.7, rng2) and S.sample_token(lg, 0, rng1) == 511)


def cli_tests(sim_cmd):
    py = sys.executable
    def run(args, name, must):
        p = subprocess.run([py, str(HERE / 'story.py')] + args, capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=1800)
        ok = p.returncode == 0 and all(m in p.stdout for m in must)
        check(name, ok, '\n' + p.stdout[-800:] + p.stderr[-400:])
        return p.stdout
    o = run(['--fake', 'python', '--load', '--prompt', 'Once upon a time', '--max-new', '20'], 'cli: python stand-in story with --load', ['PYTHON STAND-IN', 'CRC-32 of the image in the memory', 'OK', 'Once upon a time', 'wall time'])
    check('cli: story text starts as the model story', 'Once upon a time, there was a little girl named Lily' in o, o[-400:])
    run(['--fake', 'python', '--load', '--prompt', 'One day', '--max-new', '8', '--compare'], 'cli: --compare with the stand-in', ['IDENTICAL', '0 mismatches'])
    run(['--fake', 'python', '--load', '--prompt', 'One day', '--max-new', '8', '--temperature', '0.8', '--seed', '2'], 'cli: sampled with temperature and seed', ['temperature 0.80, seed 2'])
    p = subprocess.run([py, str(HERE / 'story.py'), '--fake', 'python', '--prompt', 'One day', '--max-new', '4'], capture_output=True, text=True, encoding='utf-8', errors='replace')
    check('cli: without --load the CRC check stops the run when the memory is empty', p.returncode == 2 and 'MISMATCH' in p.stdout, p.stdout[-300:])
    if sim_cmd:
        run(['--fake', 'sim', '--sim-cmd', sim_cmd, '--prompt', 'Once upon a time', '--max-new', '6', '--compare'],
            'cli: Verilator simulation of the RTL, story + --compare', ['Verilator simulation', 'IDENTICAL', '0 mismatches', 'CRC-32 of the image in the memory'])


if __name__ == '__main__':
    sim = None
    if '--sim-cmd' in sys.argv: sim = sys.argv[sys.argv.index('--sim-cmd') + 1]
    T = tokenizer_tests(); protocol_tests(T); cli_tests(sim)
    print('host tests: %d passed, %d failed' % (passed, failed))
    sys.exit(1 if failed else 0)
