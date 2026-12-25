"""Integer-only inference for the 260K llama2 model. Every value is an integer array; tables come from the package file.
Arrays are held in int64 containers; the width each value really needs is declared in declare() and checked on every step."""
import numpy as np

I64 = np.int64
FRAC_N = 12      # fractional bits of the normalised vector (|n| <= 8 so it fits 16 bits)
S_BITS = 11      # fractional bits of the SiLU table output
ROPE_B = 14      # fractional bits of the sine/cosine tables


def sat(a, bits, unsigned=False):
    """Saturate to the signed symmetric range +-(2^(bits-1)-1), or to 0..2^bits-1 when unsigned."""
    if unsigned: return np.clip(a, 0, (1 << bits) - 1)
    m = (1 << (bits - 1)) - 1; return np.clip(a, -m, m)


def rs(a, s, bits, unsigned=False):
    """The one rescale function: arithmetic shift right by s with round-half-up (add 2^(s-1) first), then saturate.
    s <= 0 means an exact left shift. Ties go towards +infinity, so -2.5 -> -2 and 2.5 -> 3."""
    a = np.asarray(a, dtype=I64)
    if s > 0: a = (a + (1 << (s - 1))) >> s
    elif s < 0: a = a << (-s)
    return sat(a, bits, unsigned)


def need_bits(a, unsigned=False):
    """Smallest width that holds every element (two's complement unless unsigned)."""
    lo, hi = int(a.min()), int(a.max())
    if unsigned: return max(hi, 0).bit_length()
    return max(hi.bit_length(), (-lo - 1).bit_length() if lo < 0 else 0) + 1


def _ints(a, name):
    a = np.asarray(a)
    if a.dtype.kind not in 'iu': raise TypeError('non-integer array in %s: %s' % (name, a.dtype))
    return a


def rsqrt_lookup(tab, ss):
    """ss > 0 (Python int): returns (m, k) with 1/sqrt(ss) = m * 2^-15 * 2^-k. m comes from the table indexed by the parity of the
    leading-one position and the 9 bits below it."""
    p = ss.bit_length() - 1; f = ((ss << 9) >> p) & 511
    return int(tab[p & 1][f]), p >> 1


class IntModel:
    def __init__(s, pkg):
        s.P = {k: _ints(v, k) for k, v in dict(np.load(pkg) if not isinstance(pkg, dict) else pkg).items()}
        c = [int(v) for v in s.P['cfg']]; s.dim, s.hid, s.nl, s.nh, s.nkv, s.voc, s.sl, s.kvb, s.fe = c; s.hs = s.dim // s.nh
        s.P = {k: (v if v.ndim == 0 else v.astype(I64)) for k, v in s.P.items()}
        s.reset(); s.seen = {}; s.trace = None

    def reset(s):
        dt = np.int8 if s.kvb == 8 else np.int16
        s.K = np.zeros((s.nl, s.sl, s.nkv, s.hs), dt); s.V = s.K.copy()

    def declare(s, name, a, bits, unsigned=False):
        """Check that a fits the declared width, remember the observed width, keep it in the trace."""
        a = _ints(a, name); w = need_bits(a, unsigned)
        if w > bits: raise OverflowError('%s needs %d bits, declared %d' % (name, w, bits))
        s.seen[name] = (bits, max(w, s.seen.get(name, (0, 0))[1]))
        if s.trace is not None: s.trace[name] = np.array(a, dtype=I64)
        return a

    def norm(s, x, g, gs, f_out, name):
        """x (int16, scale f_x) -> normalised and weighted int16 at scale f_out."""
        P = s.P; ss = int((x * x).sum()) + int(P['eps']); s.declare(name + '.ss', np.array(ss), 37, True)
        rm, k = rsqrt_lookup(P['rsqrt'], ss); n = rs(x * rm, k, 16); s.declare(name + '.n', n, 16)
        return s.declare(name, rs(n * g, FRAC_N + gs - f_out, 16), 16)

    def mat(s, W, sw, x, f_x, f_out, name, bits=16):
        acc = s.declare(name + '.acc', W @ x, 31)
        return s.declare(name, rs(acc, f_x + sw - f_out, bits), bits)

    def rope(s, z, pos, f_in, f_out, bits, name):
        P = s.P; c, d = P['rope_cos'][pos], P['rope_sin'][pos]; z = z.reshape(-1, s.hs); o = np.zeros_like(z); sh = ROPE_B + f_in - f_out
        o[:, ::2] = rs(z[:, ::2] * c - z[:, 1::2] * d, sh, bits); o[:, 1::2] = rs(z[:, ::2] * d + z[:, 1::2] * c, sh, bits)
        return s.declare(name, o, bits)

    def exp_neg(s, dfp):
        """exp(-d) in 15 fractional bits for d = dfp / 2^fe; 0 beyond d >= 16."""
        P = s.P; fe = s.fe; k = np.minimum(dfp >> fe, 15); f = dfp & ((1 << fe) - 1)
        e = rs(P['exp_int'][k] * P['exp_frac'][f], 15, 16, True)
        return np.where(dfp >= (16 << fe), 0, e)

    def softmax(s, acc, fqk, name):
        """acc: (heads, T) raw q.k sums at scale fqk. Returns probabilities with 15 fractional bits."""
        P = s.P; D = acc.max(1, keepdims=True) - acc; s.declare(name + '.d', D, 36, True)
        d1 = rs(D, fqk - 10, 21, True); dfp = rs(d1 * int(P['score_c']), 26 - s.fe, 20, True)
        E = s.declare(name + '.e', s.exp_neg(dfp), 16, True); Z = E.sum(1, keepdims=True); s.declare(name + '.z', Z, 25, True)
        num = (E << 15) + (Z >> 1); s.declare(name + '.num', num, 40, True)
        return s.declare(name + '.p', num // Z, 16, True)

    def silu(s, g, f_g, name):
        u = rs(g, f_g - 10, 15); i = u + 16384; j = i >> 5; r = i & 31; T = s.P['silu']
        return s.declare(name, T[j] + rs((T[j + 1] - T[j]) * r, 5, 16), 16)

    def step(s, tok, pos, trace=None):
        """One token: returns the logits as int accumulators (scale f_hf + we). trace: dict to collect intermediate arrays."""
        P = s.P; s.trace = trace; hs, nh, nkv = s.hs, s.nh, s.nkv; fx = int(P['f_x'])
        x = s.declare('x0', rs(P['emb'][tok], int(P['we']) - fx, 16), 16)
        for l in range(s.nl):
            L = lambda n: '%s.%d' % (n, l); f = lambda n: int(P['f_' + n][l]); sw = lambda n: int(P['s_' + n][l])
            h = s.norm(x, P['g_an'][l], int(P['s_g_an'][l]), f('h1'), L('h1'))
            qp = s.mat(P['wq'][l], sw('wq'), h, f('h1'), f('qp'), L('qp'))
            kp = s.mat(P['wk'][l], sw('wk'), h, f('h1'), f('kp'), L('kp'))
            v = s.mat(P['wv'][l], sw('wv'), h, f('h1'), f('v'), L('v'), s.kvb)
            q = s.rope(qp, pos, f('qp'), f('q'), 16, L('q')); k = s.rope(kp, pos, f('kp'), f('k'), s.kvb, L('k'))
            s.K[l, pos] = k.reshape(nkv, hs); s.V[l, pos] = v.reshape(nkv, hs)
            Kc = np.repeat(s.K[l, :pos + 1].astype(I64), nh // nkv, axis=1); Vc = np.repeat(s.V[l, :pos + 1].astype(I64), nh // nkv, axis=1)
            sc = s.declare(L('score'), np.einsum('thd,hd->ht', Kc, q), 16 + s.kvb + 3)
            p = s.softmax(sc, f('q') + f('k'), L('sm'))
            oa = s.declare(L('o.acc'), np.einsum('ht,thd->hd', p, Vc), 32)
            o = s.declare(L('o'), rs(oa, 15 + f('v') - f('o'), 16), 16).reshape(-1)
            t = s.mat(P['wo'][l], sw('wo'), o, f('o'), fx, L('wo'), 17)
            x = s.declare(L('xa'), sat(x + t, 16), 16)
            h = s.norm(x, P['g_fn'][l], int(P['s_g_fn'][l]), f('h2'), L('h2'))
            g = s.mat(P['w1'][l], sw('w1'), h, f('h2'), f('g'), L('g')); u = s.mat(P['w3'][l], sw('w3'), h, f('h2'), f('u'), L('u'))
            a = s.silu(g, f('g'), L('silu'))
            hu = s.declare(L('hu'), rs(a * u, S_BITS + f('u') - f('hu'), 16), 16)
            t = s.mat(P['w2'][l], sw('w2'), hu, f('hu'), fx, L('w2'), 17)
            x = s.declare(L('xf'), sat(x + t, 16), 16)
        hf = s.norm(x, P['g_nrm'], int(P['s_g_nrm']), int(P['f_hf']), 'hf')
        return s.declare('logits', P['emb'] @ hf, 31)

    def logit_frac_bits(s): return int(s.P['f_hf']) + int(s.P['we'])

    def kv_bytes(s): return 2 * s.nl * s.sl * s.nkv * s.hs * (s.kvb // 8)

    def table_bytes(s):
        return {k: int(s.P[k].size * 2) for k in ('rsqrt', 'exp_int', 'exp_frac', 'silu', 'rope_cos', 'rope_sin')}

    def paper_bounds(s):
        """Worst-case accumulator width per matrix kind from the weights: 32767 * max over rows of sum |w|."""
        out = {}
        for k in ('wq', 'wk', 'wv', 'wo', 'w1', 'w2', 'w3', 'emb'):
            Wk = s.P[k]; Wk = Wk if Wk.ndim == 3 else Wk[None]
            out[k] = (32767 * int(np.abs(Wk).sum(-1).max())).bit_length() + 1
        return out
