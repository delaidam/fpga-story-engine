"""Generate engine test vectors with the Python integer model (model_int.rs is the only rounding rule). The RTL is never used here.
Line format: n shift sel expected_sum expected_res  a0 .. a(n-1)  b0 .. b(n-1)
sel 0,1,2,3 = saturation to 8,15,16,17 bits. Operands are plain integers; the testbench extends them to 17 bits.
Writes vec/engine_vec.txt (synthetic) and vec/real_tok0.txt, vec/real_seq8.txt (products of the S0 model)."""
import pathlib, sys
import numpy as np

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from model_int import IntModel, rs

OUT = HERE / 'vec'; OUT.mkdir(exist_ok=True)
BITS = [8, 15, 16, 17]
SMIN, SMAX = -8, 40
LIM40 = (1 << 39) - 1
rng = np.random.RandomState(20240601)
KINDS = {'i8': ((-127, 127), (-32767, 32767)), 'i16': ((-32767, 32767), (-32767, 32767)), 'u16': ((0, 65535), (-32767, 32767))}
counts = {}


def count(k): counts[k] = counts.get(k, 0) + 1


def case(a, b, s, sel):
    a = np.asarray(a, dtype=np.int64); b = np.asarray(b, dtype=np.int64)
    tot = int((a * b).sum()); assert abs(tot) <= LIM40, 'sum does not fit 40 bits'
    assert 1 <= len(a) <= 512 and SMIN <= s <= SMAX and len(a) == len(b)
    assert abs(a).max() <= 65535 and abs(b).max() <= 65535
    res = int(rs(np.int64(tot), s, BITS[sel]))
    return '%d %d %d %d %d %s %s' % (len(a), s, sel, tot, res, ' '.join(map(str, a.tolist())), ' '.join(map(str, b.tolist())))


def rand_vec(kind, n):
    (alo, ahi), (blo, bhi) = KINDS[kind]
    a = rng.randint(alo, ahi + 1, n); b = rng.randint(blo, bhi + 1, n)
    if kind != 'i8' and rng.rand() < 0.5: a, b = b, a     # the engine is symmetric; also puts the unsigned operand on either side
    return a, b


def rand_len():
    r = rng.rand()
    if r < 0.40: return int(rng.randint(1, 513))
    if r < 0.75: return int(rng.randint(1, 17))
    return max(1, int(rng.randint(1, 129)) // 4 * 4 + int(rng.randint(0, 4)))


def split_sum(B, n, bmin, bmax):
    """n integers in [bmin, bmax] with sum exactly B, spread randomly."""
    assert bmin * n <= B <= bmax * n
    v = np.full(n, B // n, dtype=np.int64); r = B - int(v.sum())
    v[rng.permutation(n)[:r]] += 1
    for _ in range(n):
        i, j = rng.randint(0, n, 2)
        d = int(rng.randint(0, min(int(v[i]) - bmin, bmax - int(v[j])) + 1))
        v[i] -= d; v[j] += d
    return v


def vec_for_sum(T):
    """(a, b) with sum(a*b) == T exactly: constant weight +-2^j times a split of T / 2^j over n activations."""
    if T == 0:
        a, b = rand_vec('i16', int(rng.randint(1, 40))); return a, np.zeros_like(b)
    tz = (abs(T) & -abs(T)).bit_length() - 1; sgn = 1 if T > 0 else -1
    for j in sorted(set(int(x) for x in rng.randint(0, min(tz, 14) + 1, 3)) | {min(tz, 14)}):
        c = 1 << j; B = T // c
        opts = ['u', 's']; rng.shuffle(opts)
        for o in opts:
            if o == 'u' and abs(B) <= 65535 * 512:                   # UINT16 probabilities times a signed weight +-2^j
                nmin = -(-abs(B) // 65535); n = int(rng.randint(max(nmin, 1), min(512, nmin + 40) + 1))
                return np.full(n, sgn * c), split_sum(abs(B), n, 0, 65535)
            if o == 's' and abs(B) <= 32767 * 512:                   # signed activations times weight +2^j
                nmin = -(-abs(B) // 32767); n = int(rng.randint(max(nmin, 1), min(512, nmin + 40) + 1))
                return np.full(n, c), split_sum(B, n, -32767, 32767)
    # large odd sums: bulk of weight-32767 terms with UINT16 activations, plus one weight-1 term for the remainder
    A = 32767; Q, r = divmod(abs(T), A); nb = max(1, -(-Q // 65535)); n = int(rng.randint(nb, min(511, nb + 40) + 1)) if nb <= 511 else None
    if n is None: raise ValueError(T)
    a = np.full(n + 1, sgn * A); b = np.concatenate([split_sum(Q, n, 0, 65535), [r]]); a[n] = sgn
    p = rng.permutation(n + 1); return a[p], b[p]


lines = []

# 1. random dot products, three kinds, mixed lengths, shifts aimed at the interesting range 60 % of the time
for k in range(12000):
    kind = ['i8', 'i16', 'u16'][k % 3]; n = rand_len(); a, b = rand_vec(kind, n)
    tot = int((a * b).sum()); sel = int(rng.randint(0, 4))
    if rng.rand() < 0.6: s = int(np.clip(abs(tot).bit_length() - BITS[sel] + rng.randint(-2, 3), SMIN, SMAX))
    else: s = int(rng.randint(SMIN, SMAX + 1))
    lines.append(case(a, b, s, sel)); count('random')

# 2. extreme values: all-min / all-max operands, lengths around lane and 40-bit boundaries
ext = {'i8': [(-127, -32767), (127, 32767), (-127, 32767), (127, -32767)],
       'i16': [(-32767, -32767), (32767, 32767), (-32767, 32767), (32767, -32767)],
       'u16': [(65535, 32767), (65535, -32767), (0, 32767), (65535, 0)]}
for kind, prs in ext.items():
    for av, bv in prs:
        for n in (1, 2, 3, 4, 5, 6, 7, 8, 9, 15, 16, 17, 31, 64, 127, 128, 255, 256, 257, 511, 512):
            tot = av * bv * n
            if abs(tot) > LIM40: continue
            for sel in range(4):
                for s in (int(np.clip(abs(tot).bit_length() - BITS[sel], SMIN, SMAX)), 0, 1, 8, 20, 40):
                    lines.append(case(np.full(n, av), np.full(n, bv), s, sel)); count('extreme')
for n in (4, 5, 64, 255, 256, 512):                   # alternating signs: partial sums swing, final sum small
    a = np.where(np.arange(n) % 2 == 0, 32767, -32767); b = np.full(n, 32767)
    for s, sel in ((0, 3), (12, 2), (-8, 0)): lines.append(case(a, b, s, sel)); count('extreme')

# 3. rounding ties (positive and negative) at every right shift, plus tie -1 and tie +1
for s in range(1, 39):
    for sign in (1, -1):
        for _ in range(8):
            sel = int(rng.randint(0, 4)); m = int(rng.randint(0, (1 << (BITS[sel] - 1)) + 2))
            for off in (0, -1, 1):
                T = sign * ((2 * m + 1) << (s - 1)) + off
                if abs(T) > LIM40: continue
                a, b = vec_for_sum(T); lines.append(case(a, b, s, sel)); count('tie')
for T in (1, 3, 5, 7, -1, -3, -5, -7):               # smallest ties, single product, shift 1
    for sel in range(4): lines.append(case([T], [1], 1, sel)); count('tie')

# 4. saturation at and around each limit, both signs, every width, every shift -8..40
for sel in range(4):
    lim = (1 << (BITS[sel] - 1)) - 1
    for s in range(SMIN, SMAX + 1):
        for target in (lim, lim + 1, lim - 1, -lim, -lim - 1, -lim + 1, 2 * lim, -2 * lim, 0, 1, -1):
            for rep in range(2):
                if s > 0: T = (target << s) + (int.from_bytes(rng.bytes(8), 'little') % (1 << s) - (1 << (s - 1)) if rep else 0)
                else: T = target * (1 << -s)
                if abs(T) > LIM40: continue
                a, b = vec_for_sum(T); lines.append(case(a, b, s, sel)); count('sat')

# 5. random data for every legal shift, width and kind
for s in range(SMIN, SMAX + 1):
    for sel in range(4):
        for kind in ('i8', 'i16', 'u16'):
            for _ in range(8):
                a, b = rand_vec(kind, rand_len()); lines.append(case(a, b, s, sel)); count('shift_sweep')

(OUT / 'engine_vec.txt').write_text('\n'.join(lines) + '\n')


# ---------------- real data: matrix products of the S0 model ----------------
class Rec(IntModel):
    """Same model, only records the operands of every matrix product (model_int.py itself is not changed)."""
    def mat(s, W, sw, x, f_x, f_out, name, bits=16):
        s.rec.append((name, np.array(W), np.array(x), f_x + sw - f_out, bits))
        return super().mat(W, sw, x, f_x, f_out, name, bits)


def real_lines(tokens):
    m = Rec(HERE.parent / 'model_int.npz'); L = []; kinds = {}
    for pos, tok in enumerate(tokens):
        m.rec = []; tr = {}
        m.step(tok, pos, trace=tr)
        for name, W, x, s, bits in m.rec:                                  # matrix products: INT8 weight row . INT16 vector
            for r in range(W.shape[0]): L.append(case(W[r], x, s, BITS.index(bits)))
            exp = np.array([int(rs(np.int64(int((W[r] * x).sum())), s, bits)) for r in range(W.shape[0])])
            assert (tr[name] == exp).all(), name                           # the recorded operands reproduce the model's own result
            kinds[name.split('.')[0]] = kinds.get(name.split('.')[0], 0) + W.shape[0]
        for l in range(m.nl):
            q = tr['q.%d' % l]; sc = tr['score.%d' % l]; p = tr['sm.%d.p' % l]
            Kc = np.repeat(m.K[l, :pos + 1].astype(np.int64), m.nh // m.nkv, axis=1)
            Vc = np.repeat(m.V[l, :pos + 1].astype(np.int64), m.nh // m.nkv, axis=1)
            for h in range(m.nh):                                          # INT16 x INT16 attention scores, no rescale in the model
                for t in range(pos + 1):
                    assert int((Kc[t, h] * q[h]).sum()) == int(sc[h, t])
                    L.append(case(Kc[t, h], q[h], 0, 3)); kinds['score'] = kinds.get('score', 0) + 1
            fv = int(m.P['f_v'][l]); fo = int(m.P['f_o'][l]); oa = tr['o.acc.%d' % l]; o = tr['o.%d' % l]
            for h in range(m.nh):                                          # UINT16 probability x INT16 v, then rescale
                for d in range(m.hs):
                    a, b = p[h, :pos + 1], Vc[:, h, d]; assert int((a * b).sum()) == int(oa[h, d])
                    L.append(case(a, b, 15 + fv - fo, 2)); kinds['pv'] = kinds.get('pv', 0) + 1
        E = m.P['emb']; hf = tr['hf']                                          # logits: embedding (INT8) . final norm output, no rescale in the model
        for r in range(E.shape[0]): L.append(case(E[r], hf, 0, 3))
        assert (tr['logits'] == np.array([int((E[r] * hf).sum()) for r in range(E.shape[0])])).all()
        kinds['logits'] = kinds.get('logits', 0) + E.shape[0]
    return L, kinds


for fname, toks in (('real_tok0.txt', [1]), ('real_seq8.txt', [1, 12, 300, 77, 5, 200, 9, 100])):
    L, kinds = real_lines(toks); (OUT / fname).write_text('\n'.join(L) + '\n')
    print(fname, len(L), 'dot products', kinds)
print('engine_vec.txt', len(lines), 'dot products', counts)
