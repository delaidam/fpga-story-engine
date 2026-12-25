"""Plain asserts; run with `python -X utf8 test_model.py` (or pytest). `--make-golden` rewrites golden.npz."""
import ast, math, pathlib, sys
import numpy as np
import model_int as M
from model_int import IntModel, rs, sat

R = pathlib.Path(__file__).parent; PKG = R / 'model_int.npz'; GOLD = R / 'golden.npz'; TOK = [1, 12, 300, 77]


def model(): return IntModel(PKG)


def test_rounding_rule():
    # ties go towards +infinity
    assert [int(rs(a, 1, 16)) for a in (5, 3, 1, -1, -3, -5)] == [3, 2, 1, 0, -1, -2]
    assert int(rs(-2, 2, 16)) == 0 and int(rs(-6, 2, 16)) == -1 and int(rs(6, 2, 16)) == 2     # -0.5 -> 0, -1.5 -> -1, 1.5 -> 2
    for s in range(0, 8):
        a = np.arange(-3000, 3000, dtype=np.int64); ref = np.array([math.floor(v / 2 ** s + 0.5) for v in a.tolist()])
        assert (rs(a, s, 32) == ref).all(), s
    assert int(rs(7, 0, 16)) == 7 and int(rs(7, -3, 16)) == 56            # s <= 0 is an exact left shift


def test_saturation():
    assert int(rs(1 << 20, 0, 16)) == 32767 and int(rs(-(1 << 20), 0, 16)) == -32767
    assert int(rs(40000, 0, 16)) == 32767 and int(rs(-40000, 0, 16)) == -32767
    assert int(rs(1 << 30, 4, 8)) == 127 and int(rs(-5, 0, 16, True)) == 0 and int(rs(70000, 0, 16, True)) == 65535
    assert int(sat(np.int64(100), 8)) == 100 and int(sat(np.int64(-128), 8)) == -127


def test_rsqrt_table():
    tab = model().P['rsqrt']
    ss = np.unique(np.concatenate([np.arange(1, 70000), np.round(np.logspace(0, math.log10(2 ** 37), 20000)).astype(np.int64)])); err = 0.0
    for v in ss.tolist():
        m, k = M.rsqrt_lookup(tab, v); err = max(err, abs(m * 2.0 ** -(15 + k) * math.sqrt(v) - 1))
    print('rsqrt table max relative error %.5f' % err); assert err < 0.0012


def test_exp_table():
    for pkg in (PKG, R / 'model_int_kv8.npz'):
        m = IntModel(pkg); d = np.arange(0, (16 << m.fe) + 40, dtype=np.int64); e = m.exp_neg(d)
        err = np.abs(e - 2 ** 15 * np.exp(-d / 2.0 ** m.fe)); err[d >= (16 << m.fe)] = 0
        print('exp table fe=%d max error %.2f of 32768' % (m.fe, err.max())); assert err.max() <= 1.5 and (e[d >= (16 << m.fe)] == 0).all()


def test_silu_table():
    m = model(); g = np.arange(-32767, 32768, dtype=np.int64); y = m.silu(g, 10, 't'); x = np.clip(g / 1024.0, -16, 16)
    ref = np.clip(2 ** 11 * x / (1 + np.exp(-x)), -32767, 32767); err = np.abs(y - ref)
    inner = err[np.abs(g) < 16000].max()      # the last ~0.4 of the +-16 input range is clamped, which costs 1 more lsb at the very edge
    print('silu table max error %.2f lsb inside the range, %.2f at the clamped edge (lsb = 2^-11)' % (inner, err.max())); assert inner <= 1.1 and err.max() <= 2.0


def test_rope_table():
    p = model().P; fr = np.arange(512)[:, None] / 10000.0 ** (np.arange(0, 8, 2) / 8)[None]
    e = max(np.abs(p['rope_cos'] - 2 ** 14 * np.cos(fr)).max(), np.abs(p['rope_sin'] - 2 ** 14 * np.sin(fr)).max())
    print('rope table max error %.3f lsb' % e); assert e <= 0.5 + 1e-9


def test_softmax_and_norm_units():
    m = model(); rg = np.random.default_rng(5); worst = 0
    for _ in range(300):
        T = int(rg.integers(1, 400)); acc = (rg.normal(0, 1, (8, T)) * rg.choice([1, 4, 10]) * 2 ** 20).astype(np.int64)    # fqk = 20
        p = m.softmax(acc, 20, 'u') / 2 ** 15; sc = acc / 2 ** 20 / math.sqrt(8); e = np.exp(sc - sc.max(1, keepdims=True)); e /= e.sum(1, keepdims=True)
        worst = max(worst, np.abs(p - e).max())
    print('softmax unit max abs error %.5f' % worst); assert worst < 0.002
    worst = 0; eps = int(m.P['eps'])
    for _ in range(300):
        x = (rg.normal(0, rg.choice([20, 300, 3000]), 64)).astype(np.int64).clip(-32767, 32767)
        ss = int((x * x).sum()) + eps; rm, k = M.rsqrt_lookup(m.P['rsqrt'], ss); n = rs(x * rm, k, 16) / 2 ** 12
        worst = max(worst, np.abs(n - x * 8 / math.sqrt(ss)).max())
    print('normalisation unit max abs error %.5f' % worst); assert worst < 0.006


def test_no_float():
    tree = ast.parse((R / 'model_int.py').read_text(encoding='utf8'))
    bad = {'float', 'float32', 'float64', 'sqrt', 'exp', 'log', 'log2', 'cos', 'sin', 'mean', 'true_divide', 'random'}
    for n in ast.walk(tree):
        assert not (isinstance(n, ast.Constant) and isinstance(n.value, (float, complex))), 'float literal line %d' % n.lineno
        assert not (isinstance(n, ast.BinOp) and isinstance(n.op, ast.Div)), 'true division line %d' % n.lineno
        assert not (isinstance(n, ast.Name) and n.id in bad) and not (isinstance(n, ast.Attribute) and n.attr in bad), 'float function line %d' % n.lineno
    for f in (PKG, R / 'model_int_kv8.npz'):
        z = np.load(f)
        for k in z.files: assert z[k].dtype.kind in 'iu', (f, k, z[k].dtype)
    d = dict(np.load(PKG)); d['silu'] = d['silu'].astype(np.float32)           # the check must fire when a float table sneaks in
    try: IntModel(d)
    except TypeError: pass
    else: raise AssertionError('float table was not detected')
    m = model(); tr = {}
    for i, t in enumerate(TOK): y = m.step(t, i, tr)
    assert y.dtype.kind == 'i' and all(v.dtype.kind in 'iu' for v in tr.values()) and len(tr) > 100
    try: m.declare('x', np.array([1.5]), 16)
    except TypeError: pass
    else: raise AssertionError('float array was not detected')


def test_determinism_and_widths():
    toks = [1] + [int(v) for v in np.random.default_rng(1).integers(2, 512, 60)]; a, b = model(), model()
    ya = [a.step(t, i) for i, t in enumerate(toks)]; yb = [b.step(t, i) for i, t in enumerate(toks)]
    assert all((u == v).all() for u, v in zip(ya, yb))
    a.reset(); assert (a.step(toks[0], 0) == ya[0]).all()
    for k, w in a.paper_bounds().items(): assert w <= 40, (k, w)
    for k, (d, o) in a.seen.items(): assert o <= d, k


def trace_all():
    m = model(); out = {}
    for i, t in enumerate(TOK):
        tr = {}; m.step(t, i, tr); out.update({'t%d/%s' % (i, k): v.astype(np.int32) for k, v in tr.items()})
    return out


def test_golden_vector():
    assert GOLD.exists(), 'run: python -X utf8 test_model.py --make-golden'
    g = np.load(GOLD); cur = trace_all(); assert set(g.files) == set(cur), 'array names differ'
    for k in g.files: assert (g[k] == cur[k]).all(), k


if __name__ == '__main__':
    if '--make-golden' in sys.argv: np.savez_compressed(GOLD, **trace_all()); print('wrote', GOLD)
    else:
        fs = [(k, v) for k, v in sorted(globals().items()) if k.startswith('test_')]
        for k, f in fs: f(); print('ok', k)
        print('all %d tests passed' % len(fs))
