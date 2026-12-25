#!/usr/bin/env python3
"""Generator for the layer project. Everything numeric comes from model_int.npz and model_int.py.
Commands (run from the project root):
  tables [outdir]            ROM files, parameter package, SDRAM image          -> layer/build/mem, layer/rtl/layer_params_pkg.sv
  text                       512 tokens sampled from the integer model            -> layer/build/vec/text512.txt
  trace L N [pkg]            expected values of layer L for positions 0..N-1      -> layer/build/vec/trace_L<L>.bin
  units                      vectors for the unit tests                           -> layer/build/vec/*.txt
  stress                     stress package, its tables, image and traces
"""
import sys, pathlib, struct
import numpy as np

HERE = pathlib.Path(__file__).resolve().parent
LAYER = HERE.parent
ROOT = LAYER.parent
sys.path.insert(0, str(ROOT))
from model_int import IntModel, rs, sat, rsqrt_lookup  # noqa: E402

BUILD = LAYER / 'build'
VEC = BUILD / 'vec'
WORDS_PER_LAYER = 11328
OFF = dict(wq=0, wk=1024, wv=1536, wo=2048, w13=3072, w2=8576)
EMB_BASE = 5 * WORDS_PER_LAYER
KBASE, VBASE = 65536, 106496

TRACE_IDS = ['ss1', 'n1', 'h1', 'qp', 'q', 'kp', 'k', 'v', 'score', 'e', 'z', 'p', 'oacc', 'o', 'wo', 'xa',
             'ss2', 'n2', 'h2', 'g', 'u', 'silu', 'hu', 'w2', 'xf']


def hex16(v):
    return '%04x' % (int(v) & 0xFFFF)


def write_mem(path, arr):
    pathlib.Path(path).write_text('\n'.join(hex16(v) for v in np.asarray(arr).reshape(-1)) + '\n')


def pack_words(M):
    """INT8 matrix (rows, n) -> list of 32-bit words, four weights per word, lowest byte first, row major."""
    out = []
    for r in range(M.shape[0]):
        for k in range(0, M.shape[1], 4):
            b = [int(v) & 0xFF for v in M[r, k:k + 4]]
            out.append(b[0] | (b[1] << 8) | (b[2] << 16) | (b[3] << 24))
    return out


def params(P):
    """Per-layer shift table, the only place where the f and s values of the package are combined."""
    rows = []
    for l in range(5):
        f = lambda n: int(P['f_' + n][l]); s = lambda n: int(P['s_' + n][l])
        rows.append([12 + int(P['s_g_an'][l]) - f('h1'), f('h1') + s('wq') - f('qp'), f('h1') + s('wk') - f('kp'),
                     f('h1') + s('wv') - f('v'), 14 + f('qp') - f('q'), 14 + f('kp') - f('k'), f('q') + f('k') - 10,
                     15 + f('v') - f('o'), f('o') + s('wo') - int(P['f_x']), 12 + int(P['s_g_fn'][l]) - f('h2'),
                     f('h2') + s('w1') - f('g'), f('h2') + s('w3') - f('u'), f('g') - 10, 11 + f('u') - f('hu'),
                     f('hu') + s('w2') - int(P['f_x'])])
    return rows


PNAMES = ['N1SH', 'QP', 'KP', 'V', 'ROPEQ', 'ROPEK', 'SMD', 'PV', 'WO', 'N2SH', 'G', 'U', 'SILU', 'HU', 'W2']


def gen_tables(pkgfile, outdir, rtl_pkg=True):
    m = IntModel(pkgfile); P = m.P
    outdir = pathlib.Path(outdir); outdir.mkdir(parents=True, exist_ok=True)
    assert [int(v) for v in P['cfg']] == [64, 172, 5, 8, 4, 512, 512, 16, 10]
    write_mem(outdir / 'rsqrt.mem', P['rsqrt'].reshape(-1))            # index {parity, 9 bits}
    write_mem(outdir / 'exp_frac.mem', P['exp_frac'])
    write_mem(outdir / 'exp_int.mem', P['exp_int'])
    write_mem(outdir / 'silu.mem', P['silu'])
    write_mem(outdir / 'rope_cos.mem', P['rope_cos'].reshape(-1))      # index pos*4 + pair
    write_mem(outdir / 'rope_sin.mem', P['rope_sin'].reshape(-1))
    gains = np.concatenate([P['g_an'].reshape(-1), P['g_fn'].reshape(-1), P['g_nrm']])   # 0.., 320.., 640..
    write_mem(outdir / 'gains.mem', gains)
    # SDRAM image (weights only), words
    img = []
    for l in range(5):
        blk = []
        blk += pack_words(P['wq'][l]); blk += pack_words(P['wk'][l]); blk += pack_words(P['wv'][l]); blk += pack_words(P['wo'][l])
        w1w = pack_words(P['w1'][l]); w3w = pack_words(P['w3'][l])
        for i in range(172):                      # row i of w1, then row i of w3
            blk += w1w[16 * i:16 * i + 16] + w3w[16 * i:16 * i + 16]
        blk += pack_words(P['w2'][l])
        assert len(blk) == WORDS_PER_LAYER
        img += blk
    img += pack_words(P['emb'])
    np.array(img, dtype=np.uint32).tofile(outdir / 'sdram_image.bin')
    pr = params(P)
    for r in pr:
        for v in r:
            assert 1 <= v <= 20, r
    if rtl_pkg:
        txt = ['// Generated from the model package. Do not edit.', 'package layer_params;',
               '  localparam int NP = %d;' % len(PNAMES)]
        for i, n in enumerate(PNAMES):
            txt.append('  localparam logic [3:0] P_%s = 4\'d%d;' % (n, i))
        txt.append('  localparam logic [4:0] PT [5][NP] = \'{')
        txt.append(',\n'.join('    \'{' + ', '.join("5'd%d" % v for v in r) + '}' for r in pr))
        txt.append('  };')
        txt.append('  localparam int EPS = %d;' % int(P['eps']))
        txt.append('  localparam int SCORE_C = %d;' % int(P['score_c']))
        txt.append('  localparam int FINAL_NSH = %d;' % (12 + int(P['s_g_nrm']) - int(P['f_hf'])))
        txt.append('endpackage')
        (LAYER / 'rtl' / 'layer_params_pkg.sv').write_text('\n'.join(txt) + '\n')
    return m, pr


def sample_text(m, n=512, seed=7, temp=0.9):
    """Tokens sampled from the integer model itself (logits scaled to float only to draw the random choice)."""
    rng = np.random.default_rng(seed)
    toks = [1]
    m.reset()
    lf = 2.0 ** -m.logit_frac_bits()
    for pos in range(n - 1):
        lg = m.step(toks[-1], pos).astype(np.float64) * lf
        lg = lg / temp
        top = np.argsort(lg)[-40:]
        p = np.exp(lg[top] - lg[top].max()); p /= p.sum()
        toks.append(int(rng.choice(top, p=p)))
    return toks


def run_trace(m, toks, npos):
    """Yield (pos, trace dict) for the first npos positions."""
    m.reset()
    for pos in range(npos):
        tr = {}
        m.step(toks[pos], pos, trace=tr)
        yield pos, tr


def layer_arrays(tr, l, x_in):
    """Expected arrays of one layer for one position in the order of TRACE_IDS."""
    L = lambda n: '%s.%d' % (n, l)
    g = lambda k: np.asarray(tr[k], dtype=np.int64).reshape(-1)
    return [g(L('h1') + '.ss'), g(L('h1') + '.n'), g(L('h1')), g(L('qp')), g(L('q')), g(L('kp')), g(L('k')), g(L('v')),
            g(L('score')), g(L('sm') + '.e'), g(L('sm') + '.z'), g(L('sm') + '.p'), g(L('o.acc')), g(L('o')), g(L('wo')), g(L('xa')),
            g(L('h2') + '.ss'), g(L('h2') + '.n'), g(L('h2')), g(L('g')), g(L('u')), g(L('silu')), g(L('hu')), g(L('w2')), g(L('xf'))]


def write_trace(m, toks, l, npos, path):
    with open(path, 'wb') as f:
        f.write(struct.pack('<qq', npos, l))
        for pos, tr in run_trace(m, toks, npos):
            x_in = np.asarray(tr['x0'] if l == 0 else tr['xf.%d' % (l - 1)], dtype=np.int64).reshape(-1)
            arrs = layer_arrays(tr, l, x_in)
            f.write(struct.pack('<q', pos))
            f.write(x_in.astype('<i8').tobytes())
            for a in arrs:
                f.write(struct.pack('<q', a.size)); f.write(a.astype('<i8').tobytes())


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else 'tables'
    VEC.mkdir(parents=True, exist_ok=True)
    pkg = ROOT / 'model_int.npz'
    if cmd == 'tables':
        out = sys.argv[2] if len(sys.argv) > 2 else BUILD / 'mem'
        m, pr = gen_tables(pkg, out)
        print('tables written:', out, 'params', len(pr), 'x', len(PNAMES))
    elif cmd == 'text':
        m = IntModel(pkg)
        toks = sample_text(m)
        (VEC / 'text512.txt').write_text(' '.join(map(str, toks)) + '\n')
        print('text: %d tokens, first %s' % (len(toks), toks[:12]))
    elif cmd == 'trace':
        l = int(sys.argv[2]); n = int(sys.argv[3])
        toks = [int(v) for v in (VEC / 'text512.txt').read_text().split()]
        m = IntModel(pkg)
        write_trace(m, toks, l, n, VEC / ('trace_L%d.bin' % l))
        print('trace layer %d, %d positions' % (l, n))
    else:
        import gen_units
        gen_units.main(cmd, sys.argv[2:])


if __name__ == '__main__':
    main()
