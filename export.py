"""Offline exporter: float weights -> integer package (model_int.npz) with calibrated static scales and lookup tables.
Floating point is allowed here and in evaluate.py only; model_int.py never uses it.
usage: python -X utf8 export.py   (writes model_int.npz and model_int_kv8.npz)"""
import numpy as np, struct, pathlib, math, sys

R = pathlib.Path(__file__).parent
_b = (R / 'model/stories260K.bin').read_bytes()
dim, hid, nl, nh, nkv, voc, sl = struct.unpack('7i', _b[:28]); voc = abs(voc); hs = dim // nh
_f = np.frombuffer(_b[28:], np.float32); _p = 0


def _take(*s):
    global _p
    n = int(np.prod(s)); a = _f[_p:_p + n].reshape(s).copy(); _p += n; return a


W = dict(emb=_take(voc, dim), an=_take(nl, dim), wq=_take(nl, dim, dim), wk=_take(nl, nkv * hs, dim), wv=_take(nl, nkv * hs, dim),
         wo=_take(nl, dim, dim), fn=_take(nl, dim), w1=_take(nl, hid, dim), w2=_take(nl, dim, hid), w3=_take(nl, hid, dim), nrm=_take(dim))


def load_tokenizer():
    T = (R / 'model/tok512.bin').read_bytes(); q = 4; V = []
    for _ in range(voc):
        _, n = struct.unpack('fi', T[q:q + 8]); V.append(T[q + 8:q + 8 + n]); q += 8 + n
    return V


class FloatModel:
    """Reference float32 model (same arithmetic as the original check script). rec(name, layer, array) is an optional probe."""
    def __init__(s, rec=None):
        s.k = np.zeros((nl, sl, nkv, hs), np.float32); s.v = s.k.copy(); s.rec = rec or (lambda *a: None)

    def step(s, tok, pos):
        w, r = W, s.rec; rms = lambda x, g: x / np.sqrt((x * x).mean() + 1e-5) * g; x = w['emb'][tok].copy(); r('x', 0, x)
        fr = pos / 10000.0 ** (np.arange(0, hs, 2) / hs); c, d = np.cos(fr), np.sin(fr)
        def rot(z): o = z.copy(); o[:, ::2] = z[:, ::2] * c - z[:, 1::2] * d; o[:, 1::2] = z[:, ::2] * d + z[:, 1::2] * c; return o
        for l in range(nl):
            h = rms(x, w['an'][l]); r('h1', l, h)
            qp = (w['wq'][l] @ h).reshape(nh, hs); r('qp', l, qp); Q = rot(qp); r('q', l, Q)
            kp = (w['wk'][l] @ h).reshape(nkv, hs); r('kp', l, kp); kk = rot(kp); r('k', l, kk)
            vv = (w['wv'][l] @ h).reshape(nkv, hs); r('v', l, vv)
            s.k[l, pos] = kk; s.v[l, pos] = vv; o = np.zeros((nh, hs), np.float32)
            for i in range(nh):
                e = s.k[l, :pos + 1, i // (nh // nkv)] @ Q[i] / np.sqrt(hs); e = np.exp(e - e.max()); o[i] = (e / e.sum()) @ s.v[l, :pos + 1, i // (nh // nkv)]
            r('o', l, o); x = x + w['wo'][l] @ o.ravel(); r('x', l, x)
            h = rms(x, w['fn'][l]); r('h2', l, h); g = w['w1'][l] @ h; u = w['w3'][l] @ h; r('g', l, g); r('u', l, u)
            hu = g / (1 + np.exp(-g)) * u; r('hu', l, hu); x = x + w['w2'][l] @ hu; r('x', l, x)
        hf = rms(x, w['nrm']); r('hf', 0, hf)
        return w['emb'] @ hf


def sample(seed, n=255):
    """Text sampled from the float model (token 1 starts, stops at token 1)."""
    m = FloatModel(); rg = np.random.default_rng(seed); t = [1]
    for i in range(n):
        y = m.step(t[-1], i); e = np.exp(y - y.max()); t.append(int(rg.choice(voc, p=e / e.sum())))
        if t[-1] == 1: break
    return t


def calibrate(seeds=range(100, 120)):
    """Max absolute value of every tensor, over float runs on texts sampled with the given seeds."""
    mx = {}
    def rec(name, l, a): mx[(name, l)] = max(mx.get((name, l), 0.0), float(np.abs(a).max()))
    for sd in seeds:
        t = sample(sd); m = FloatModel(rec)
        for i in range(len(t) - 1): m.step(t[i], i)
    return mx


def frac_bits(absmax, maxint, headroom):
    """Largest f with absmax*headroom*2^f <= maxint (value = int * 2^-f)."""
    return int(math.floor(math.log2(maxint / (absmax * headroom)) + 1e-9))


def quant_w(a):
    f = frac_bits(float(np.abs(a).max()), 127, 1.0)
    return np.clip(np.round(a * 2.0 ** f), -127, 127).astype(np.int8), f


def build(mx, kv_bits=16, headroom=1.25, fe=10):
    P = {}; kvmax = 2 ** (kv_bits - 1) - 1
    P['cfg'] = np.array([dim, hid, nl, nh, nkv, voc, sl, kv_bits, fe], np.int32)
    P['emb'], we = quant_w(W['emb']); P['we'] = np.int32(we)
    for k in ('wq', 'wk', 'wv', 'wo', 'w1', 'w2', 'w3'):
        qs = [quant_w(W[k][l]) for l in range(nl)]; P[k] = np.stack([a for a, _ in qs]); P['s_' + k] = np.array([f for _, f in qs], np.int32)
    for k in ('an', 'fn'):
        qs = []
        for l in range(nl):
            f = frac_bits(float(np.abs(W[k][l]).max()), 32767, 1.0); qs.append((np.clip(np.round(W[k][l] * 2.0 ** f), -32767, 32767).astype(np.int16), f))
        P['g_' + k] = np.stack([a for a, _ in qs]); P['s_g_' + k] = np.array([f for _, f in qs], np.int32)
    f = frac_bits(float(np.abs(W['nrm']).max()), 32767, 1.0); P['g_nrm'] = np.clip(np.round(W['nrm'] * 2.0 ** f), -32767, 32767).astype(np.int16); P['s_g_nrm'] = np.int32(f)
    fx = frac_bits(max(v for (n, _), v in mx.items() if n == 'x'), 32767, headroom); P['f_x'] = np.int32(fx)
    P['eps'] = np.int64(round(dim * 1e-5 * 4.0 ** fx))
    for n, lim in (('h1', 32767), ('qp', 32767), ('kp', 32767), ('q', 32767), ('k', kvmax), ('v', kvmax), ('o', 32767), ('h2', 32767), ('g', 32767), ('u', 32767), ('hu', 32767)):
        P['f_' + n] = np.array([frac_bits(mx[(n, l)], lim, headroom) for l in range(nl)], np.int32)
    P['f_hf'] = np.int32(frac_bits(mx[('hf', 0)], 32767, headroom))
    P['rsqrt'] = np.array([[round(2 ** 15 / math.sqrt((1 + (f + .5) / 512) * (1 + par))) for f in range(512)] for par in (0, 1)], np.uint16)
    P['exp_int'] = np.array([round(2 ** 15 * math.exp(-k)) for k in range(16)], np.uint16)
    P['exp_frac'] = np.array([round(2 ** 15 * math.exp(-f / 2 ** fe)) for f in range(2 ** fe)], np.uint16)
    x = -16 + np.arange(1025) / 32.0; P['silu'] = np.clip(np.round(2 ** 11 * x / (1 + np.exp(-x))), -32767, 32767).astype(np.int16)
    fr = np.arange(sl)[:, None] / 10000.0 ** (np.arange(0, hs, 2) / hs)[None]
    P['rope_cos'] = np.round(2 ** 14 * np.cos(fr)).astype(np.int16); P['rope_sin'] = np.round(2 ** 14 * np.sin(fr)).astype(np.int16)
    P['score_c'] = np.int32(round(2 ** 16 / math.sqrt(hs)))
    return P


if __name__ == '__main__':
    # settings chosen on the calibration texts only (see README); the second package keeps the KV cache in 8 bits
    mx = calibrate()
    for name, kv, hr, fe in (('model_int.npz', 16, 2.0, 10), ('model_int_kv8.npz', 8, 1.0, 8)):
        P = build(mx, kv, hr, fe); np.savez(R / name, **P); print('wrote', name, 'kv_bits', kv, 'headroom', hr, 'fe', fe, 'f_x', int(P['f_x']))
