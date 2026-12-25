"""Vectors for the unit tests. Every expected value is computed with the functions of model_int.py (rs, sat, IntModel methods)."""
import sys, pathlib
import numpy as np
from gen import IntModel, rs, sat, ROOT, VEC, LAYER


def w(path, rows):
    with open(path, 'w') as f:
        for r in rows:
            f.write(' '.join(str(int(v)) for v in r) + '\n')


def gen_rs(rng):
    cfg = [(16, False), (17, False), (15, False), (21, True), (16, True)]
    rows = []
    def add(a, s):
        a = int(a)
        rows.append([a, s] + [int(rs(np.int64(a), s, b, u)) for b, u in cfg])
    lim = (1 << 39) - 1
    for s in range(-4, 21):
        for k in range(1, 40):                 # ties and neighbours of every size
            base = (1 << k)
            for sgn in (1, -1):
                for d in (-1, 0, 1):
                    a = sgn * (base + d)
                    if abs(a) <= lim: add(a, s)
        if s > 0:
            for q in (0, 1, 2, 7, 100, 32766, 32767, 32768, 65535, 65536, 131071, 2097151, 2097152):
                for off in (0, 1, -1, (1 << (s - 1)), (1 << (s - 1)) - 1, -(1 << (s - 1)), -(1 << (s - 1)) - 1):
                    for sg in (1, -1):
                        a = sg * q * (1 << s) + off
                        if abs(a) <= lim: add(a, s)
    for _ in range(60000):
        bits = int(rng.integers(1, 40)); s = int(rng.integers(-4, 21))
        add(int(rng.integers(-(1 << bits) + 1, (1 << bits))), s)
    add(lim, 20); add(-lim, 20); add(lim, -4); add(-lim, -4); add(0, 0); add(1, 1); add(-1, 1); add(-2, 2)
    w(VEC / 'rs.txt', rows)
    return len(rows)


def gen_div(rng):
    rows = []
    def add(num, den):
        if 0 <= num < (1 << 40) and num < den * 65536:
            rows.append([num, den, num // den])
    dens = [1, 2, 3, 255, 256, 65535, 65536, (1 << 24) - 1, 1 << 24, (1 << 25) - 1, 12345678, 33554431]
    for den in dens:
        top = den * 65536
        for num in (0, 1, den - 1, den, den + 1, top - 1, top - den, top // 2, top // 3, 32768 * den, 32768 * den + den // 2, 65535 * den, 65535 * den + den - 1):
            if 0 <= num < top: add(num, den)
    for _ in range(40000):
        den = int(rng.integers(1, 1 << int(rng.integers(1, 26))))
        top = den * 65536
        mode = int(rng.integers(0, 4))
        if mode == 0: num = int(rng.integers(0, min(top, 1 << 40)))
        elif mode == 1: num = (int(rng.integers(0, 32769)) << 15) + (den >> 1)       # the shapes used by softmax
        elif mode == 2: num = int(rng.integers(0, min(top, 1 << 40))) % (den * int(rng.integers(1, 65537)))
        else: num = min(top - 1, (1 << 40) - 1) - int(rng.integers(0, 4))
        if num >= top or num >= (1 << 40): num = top - 1 if top <= (1 << 40) else (1 << 40) - 1
        if num >= top: continue
        add(num, den)
    # softmax-like: E <= Z
    for _ in range(20000):
        z = int(rng.integers(1, 1 << 25)); e = int(rng.integers(0, min(z, 65535) + 1))
        add((e << 15) + (z >> 1), z)
    w(VEC / 'div.txt', rows)
    return len(rows)


def gen_norm(m, rng, n=12000):
    P = m.P; rows = []
    gains = [P['g_an'][l] for l in range(5)] + [P['g_fn'][l] for l in range(5)] + [P['g_nrm']]
    def add(x, g, gs, fo):
        tr = {}
        m.trace = tr
        h = m.norm(np.array(x, dtype=np.int64), np.array(g, dtype=np.int64), gs, fo, 'nm')
        m.trace = None
        rows.append([fo, gs] + [int(v) for v in x] + [int(v) for v in g] + [int(tr['nm.ss']), *[int(v) for v in tr['nm.n']], *[int(v) for v in h]])
    M = 32767
    ones = np.full(64, 1)
    special = []
    special.append(np.zeros(64, dtype=np.int64))
    special.append(np.full(64, M)); special.append(np.full(64, -M))
    special.append(np.array([M if i % 2 == 0 else -M for i in range(64)]))
    special.append(np.array([M] * 32 + [-M] * 32))
    for pos in (0, 1, 31, 63):
        for v in (M, -M, 1, -1, 100):
            z = np.zeros(64, dtype=np.int64); z[pos] = v; special.append(z)
    special.append(np.full(64, 1)); special.append(np.full(64, -1)); special.append(np.arange(64) - 32)
    gsel = [np.full(64, M), np.full(64, -M), np.full(64, 1), gains[0], gains[10], np.array([M if i % 2 else -M for i in range(64)])]
    for x in special:
        for g in gsel:
            for gs, fo in ((13, 11), (15, 12), (12, 9), (14, 10)):
                add(x, g, gs, fo)
    for i in range(n):
        kind = int(rng.integers(0, 6))
        if kind == 0: x = rng.integers(-M, M + 1, 64)
        elif kind == 1: x = rng.integers(-100, 101, 64)
        elif kind == 2: x = np.clip(np.round(rng.normal(0, 10 ** rng.uniform(0, 4.5), 64)), -M, M).astype(np.int64)
        elif kind == 3:
            x = np.zeros(64, dtype=np.int64); k = int(rng.integers(1, 5)); x[rng.integers(0, 64, k)] = rng.integers(-M, M + 1, k)
        elif kind == 4: x = np.where(rng.random(64) < 0.5, M, -M)
        else: x = np.clip(np.round(rng.normal(0, 1, 64) * 10 ** rng.uniform(0, 4.5) + rng.integers(-3000, 3000)), -M, M).astype(np.int64)
        g = gains[int(rng.integers(0, 11))] if rng.random() < 0.5 else rng.integers(-M, M + 1, 64)
        gs = int(rng.integers(10, 17)); fo = int(rng.integers(8, 14))
        add(x, g, gs, fo)
    w(VEC / 'norm.txt', rows)
    return len(rows)


def gen_softmax(m, rng, n=12000):
    rows = []
    def add(sc, sh):
        sc = np.array(sc, dtype=np.int64).reshape(1, -1)
        tr = {}; m.trace = tr
        p = m.softmax(sc, sh + 10, 'sm'); m.trace = None
        rows.append([sc.shape[1], sh] + [int(v) for v in sc[0]] + [int(v) for v in tr['sm.e'][0]] + [int(tr['sm.z'][0, 0])] + [int(v) for v in p[0]])
    B = (1 << 34) - 1
    for sh in (7, 8):
        for T in (1, 2, 3, 4, 5, 255, 256, 257, 511, 512):
            add(np.zeros(T, dtype=np.int64), sh)                              # all equal
            add(np.full(T, B), sh); add(np.full(T, -B), sh)
            r = np.zeros(T, dtype=np.int64); r[0] = B; r[-1] = -B; add(r, sh)  # maximum spread
            r = np.full(T, -B); r[T // 2] = B; add(r, sh)
            r = np.full(T, B); r[T // 2] = -B; add(r, sh)
            add(rng.integers(-B, B + 1, T), sh)
            add(rng.integers(-1000, 1000, T), sh)
    for i in range(n):
        T = int(rng.integers(1, 513)) if rng.random() < 0.7 else int(rng.choice([1, 2, 3, 511, 512, 256, 255]))
        sh = int(rng.choice([7, 8, 8, 7, 0, 3, 5, 6, 9, 10, 12]))
        kind = int(rng.integers(0, 6))
        spread = 10 ** rng.uniform(1, 10.4)
        if kind == 0: sc = rng.integers(-B, B + 1, T)
        elif kind == 1: sc = np.round(rng.normal(0, spread, T)).astype(np.int64)
        elif kind == 2: sc = rng.integers(-3, 4, T) * int(spread) + int(rng.integers(-5, 6))     # ties
        elif kind == 3:
            sc = np.full(T, int(rng.integers(-B // 2, B // 2))); k = int(rng.integers(1, 4)); sc[rng.integers(0, T, k)] += int(spread)
        elif kind == 4: sc = np.round(rng.normal(0, 1, T) * (1 << int(rng.integers(8, 28)))).astype(np.int64)
        else: sc = np.sort(np.round(rng.normal(0, spread, T)).astype(np.int64))
        sc = np.clip(sc, -B, B)
        add(sc, sh)
    w(VEC / 'softmax.txt', rows)
    return len(rows)


def gen_silu(m):
    rows = []
    g = np.arange(-32767, 32768, dtype=np.int64)
    for sh in (0, 1, 2, 3, 4):
        m.trace = None
        out = m.silu(g, sh + 10, 'silu')
        rows += [[sh, int(a), int(b)] for a, b in zip(g, out)]
    w(VEC / 'silu.txt', rows)
    return len(rows)


def gen_rope(m, rng):
    rows = []
    M = 32767
    for pos in range(512):
        for var in range(3):
            if var == 0: z = rng.integers(-M, M + 1, 64)
            elif var == 1: z = np.where(rng.random(64) < 0.5, M, -M)
            else: z = np.round(rng.normal(0, 10 ** rng.uniform(0, 4.5), 64)).astype(np.int64).clip(-M, M)
            fi = 9 + int(rng.integers(-2, 3)); fo = 9
            o = m.rope(z.astype(np.int64), pos, fi, fo, 16, 'rp').reshape(-1)
            sh = 14 + fi - fo
            for e in range(0, 64, 2 if var else 8):
                j = (e // 2) % 4
                rows.append([pos, j, sh, int(z[e]), int(z[e + 1]), int(o[e]), int(o[e + 1])])
    w(VEC / 'rope.txt', rows)
    return len(rows)


def gen_ew(rng):
    rows = []
    M = 32767
    ext = [M, -M, M - 1, -M + 1, 0, 1, -1, 65535, -65535, 65534, 40000, -40000]
    for x in [M, -M, 0, 1, -1, 16384, -16384, 100]:
        for t in ext:
            rows.append(['R', x, t, int(sat(np.int64(x + t), 16))])
    for _ in range(20000):
        x = int(rng.integers(-M, M + 1)); t = int(rng.integers(-65535, 65536))
        if rng.random() < 0.3: t = int(rng.integers(-M, M + 1))
        rows.append(['R', x, t, int(sat(np.int64(x + t), 16))])
    for sh in range(1, 21):
        for a, b in ((M, M), (-M, M), (M, -M), (-M, -M), (0, M), (1, 1), (-1, 1), (1000, 2000), (-3, 5)):
            rows.append(['P', a, b, sh, int(rs(np.int64(a * b), sh, 16))])
    for _ in range(30000):
        a = int(rng.integers(-M, M + 1)); b = int(rng.integers(-M, M + 1)); sh = int(rng.integers(1, 21))
        if rng.random() < 0.4: a >>= int(rng.integers(0, 14)); b >>= int(rng.integers(0, 14))
        rows.append(['P', a, b, sh, int(rs(np.int64(a * b), sh, 16))])
    with open(VEC / 'ew.txt', 'w') as f:
        for r in rows: f.write(' '.join(str(v) for v in r) + '\n')
    return len(rows)


def main(cmd, args):
    rng = np.random.default_rng(12345)
    m = IntModel(ROOT / 'model_int.npz')
    VEC.mkdir(parents=True, exist_ok=True)
    if cmd == 'units':
        quick = len(args) > 0 and args[0] == 'quick'
        print('rs', gen_rs(rng)); print('div', gen_div(rng))
        print('norm', gen_norm(m, rng, 1500 if quick else 12000)); print('softmax', gen_softmax(m, rng, 1500 if quick else 12000))
        print('silu', gen_silu(m)); print('rope', gen_rope(m, rng)); print('ew', gen_ew(rng))
    else:
        raise SystemExit('unknown command ' + cmd)


# ---------------------------------------------------------------------------------------------------------------------------
# Stress package: the same model with extreme gains and weights, and inputs that force saturation. The expected values are
# produced by calling the methods of IntModel in the order of IntModel.step (layer_ref), after checking that this order gives
# exactly the trace of IntModel.step on real text.
def layer_ref(m, l, x, pos, trace):
    from model_int import sat
    P = m.P; hs, nh, nkv = m.hs, m.nh, m.nkv; fx = int(P['f_x'])
    m.trace = trace
    L = lambda n: '%s.%d' % (n, l); f = lambda n: int(P['f_' + n][l]); sw = lambda n: int(P['s_' + n][l])
    h = m.norm(x, P['g_an'][l], int(P['s_g_an'][l]), f('h1'), L('h1'))
    qp = m.mat(P['wq'][l], sw('wq'), h, f('h1'), f('qp'), L('qp'))
    kp = m.mat(P['wk'][l], sw('wk'), h, f('h1'), f('kp'), L('kp'))
    v = m.mat(P['wv'][l], sw('wv'), h, f('h1'), f('v'), L('v'), m.kvb)
    q = m.rope(qp, pos, f('qp'), f('q'), 16, L('q')); k = m.rope(kp, pos, f('kp'), f('k'), m.kvb, L('k'))
    m.K[l, pos] = k.reshape(nkv, hs); m.V[l, pos] = v.reshape(nkv, hs)
    Kc = np.repeat(m.K[l, :pos + 1].astype(np.int64), nh // nkv, axis=1); Vc = np.repeat(m.V[l, :pos + 1].astype(np.int64), nh // nkv, axis=1)
    sc = m.declare(L('score'), np.einsum('thd,hd->ht', Kc, q), 16 + m.kvb + 3)
    p = m.softmax(sc, f('q') + f('k'), L('sm'))
    oa = m.declare(L('o.acc'), np.einsum('ht,thd->hd', p, Vc), 32)
    o = m.declare(L('o'), rs(oa, 15 + f('v') - f('o'), 16), 16).reshape(-1)
    t = m.mat(P['wo'][l], sw('wo'), o, f('o'), fx, L('wo'), 17)
    x = m.declare(L('xa'), sat(x + t, 16), 16)
    h = m.norm(x, P['g_fn'][l], int(P['s_g_fn'][l]), f('h2'), L('h2'))
    g = m.mat(P['w1'][l], sw('w1'), h, f('h2'), f('g'), L('g')); u = m.mat(P['w3'][l], sw('w3'), h, f('h2'), f('u'), L('u'))
    a = m.silu(g, f('g'), L('silu'))
    hu = m.declare(L('hu'), rs(a * u, 11 + f('u') - f('hu'), 16), 16)
    t = m.mat(P['w2'][l], sw('w2'), hu, f('hu'), fx, L('w2'), 17)
    x = m.declare(L('xf'), sat(x + t, 16), 16)
    m.trace = None
    return x


def check_layer_ref():
    """layer_ref must give the same trace as IntModel.step for every layer on real text."""
    from gen import run_trace
    toks = [int(v) for v in (VEC / 'text512.txt').read_text().split()]
    m = IntModel(ROOT / 'model_int.npz'); m2 = IntModel(ROOT / 'model_int.npz')
    n = 0
    for pos, tr in run_trace(m, toks, 24):
        x = np.asarray(tr['x0'], dtype=np.int64)
        for l in range(5):
            t2 = {}
            x = layer_ref(m2, l, x, pos, t2)
            for k, v in t2.items():
                assert np.array_equal(np.asarray(v), np.asarray(tr[k])), (pos, l, k)
                n += 1
    return n


def stress_package(seed=99, zero=()):
    rng = np.random.default_rng(seed)
    P = {k: np.array(v) for k, v in dict(np.load(ROOT / 'model_int.npz')).items()}
    for k in ('wq', 'wk', 'wv', 'wo', 'w1', 'w2', 'w3'):
        sh = P[k].shape
        sign = rng.choice([-1, 1], sh)
        mag = np.where(rng.random(sh) < 0.7, 127, rng.integers(0, 128, sh))
        P[k] = (sign * mag).astype(np.int8)
    for k in zero:
        P[k] = np.zeros_like(P[k])
    for k in ('g_an', 'g_fn'):
        P[k] = np.where(rng.random(P[k].shape) < 0.5, 32767, -32767).astype(np.int16)
    return P


def gen_stress(tag='stress', zero=(), nlayers=2, npos=24):
    from gen import gen_tables, write_mem, LAYER, pack_words
    import struct
    P = stress_package(zero=zero)
    out = LAYER / 'build' / (tag + '_mem')
    m, _ = gen_tables(P, out, rtl_pkg=False)
    rng = np.random.default_rng(5)
    M = 32767
    res = {}
    for l in range(nlayers):
        m.reset()
        sat_counts = {}
        path = VEC / ('trace_%s_L%d.bin' % (tag, l))
        with open(path, 'wb') as f:
            f.write(struct.pack('<qq', npos, l))
            for pos in range(npos):
                kind = pos % 8
                if kind == 0: x = np.full(64, M)
                elif kind == 1: x = np.full(64, -M)
                elif kind == 2: x = np.zeros(64, dtype=np.int64); x[int(rng.integers(0, 64))] = M * int(rng.choice([-1, 1]))
                elif kind == 3: x = np.array([M if i % 2 == 0 else -M for i in range(64)])
                elif kind == 4: x = rng.integers(-M, M + 1, 64)
                elif kind == 5: x = np.where(rng.random(64) < 0.5, M, -M)
                elif kind == 6: x = np.zeros(64, dtype=np.int64)
                else: x = rng.integers(-3, 4, 64)
                x = np.asarray(x, dtype=np.int64)
                tr = {}
                layer_ref(m, l, x, pos, tr)
                from gen import layer_arrays
                arrs = layer_arrays(tr, l, x)
                f.write(struct.pack('<q', pos)); f.write(x.astype('<i8').tobytes())
                for a in arrs:
                    f.write(struct.pack('<q', a.size)); f.write(a.astype('<i8').tobytes())
                for nm, a in (('n1', arrs[1]), ('h1', arrs[2]), ('hu', arrs[22]), ('xa', arrs[15]), ('xf', arrs[24]), ('wo', arrs[14]), ('w2', arrs[23]), ('n2', arrs[17]), ('h2', arrs[18])):
                    lim = 65535 if nm in ('wo', 'w2') else 32767
                    sat_counts[nm] = sat_counts.get(nm, 0) + int((np.abs(a) >= lim).sum())
        res[l] = sat_counts
    return res


_old_main = main
def main(cmd, args):
    if cmd == 'stress':
        print('layer_ref equals IntModel.step on real text: %d arrays compared' % check_layer_ref())
        r = gen_stress()
        print('stress: saturated elements in the expected traces (values at the limit):', r)
        r = gen_stress('stress2', zero=('wo', 'w2'), nlayers=1, npos=16)
        print('stress2 (no residual contribution): saturated elements:', r)
        return
    return _old_main(cmd, args)
