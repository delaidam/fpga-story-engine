"""Teacher-forced loss, top-choice agreement and a greedy story for the integer model on the 20 evaluation texts (seeds 0..19).
Float is used here only to turn logits into a loss and to run the float reference. usage: python -X utf8 evaluate.py"""
import numpy as np, json, re, pathlib, time
import export as E
from model_int import IntModel

R = pathlib.Path(__file__).parent; V = E.load_tokenizer()
text = lambda t: b''.join(V[i] for i in t[1:]).decode('utf8', 'replace').strip()


def ce(L, t):
    L = L - L.max(1, keepdims=True); return float(np.mean(np.log(np.exp(L).sum(1)) - L[np.arange(len(L)), t[1:]]))


def greedy(step, n=200):
    t = [1]
    for i in range(n):
        t.append(int(np.argmax(step(t[-1], i))))
        if t[-1] == 1: break
    return t


def run(pkg, seqs, F, Gf):
    seen = {}; C = 0.0; ag = 0; N = sum(len(x) for x in F); mxlogit = 0
    for t, L in zip(seqs, F):
        m = IntModel(R / pkg); Y = np.array([m.step(t[i], i) for i in range(len(t) - 1)])
        for k, (d, o) in m.seen.items():
            k = re.sub(r'\.\d+', '', k); seen[k] = (d, max(o, seen.get(k, (0, 0))[1]))
        Yf = Y * 2.0 ** -m.logit_frac_bits(); C += ce(Yf, t) * len(Y); ag += int((Y.argmax(1) == L.argmax(1)).sum())
    m = IntModel(R / pkg); g = greedy(m.step); same = next((i for i, (u, v) in enumerate(zip(g, Gf)) if u != v), min(len(g), len(Gf)))
    r = dict(package=pkg, loss=C / N, agree=ag / N, tokens=N, greedy_tokens=len(g) - 1, greedy_same_prefix=same, kv_bytes=m.kv_bytes(),
             table_bytes=m.table_bytes(), table_total_bytes=sum(m.table_bytes().values()), paper_bound_bits=m.paper_bounds(),
             accumulators={k: dict(declared=d, observed=o) for k, (d, o) in sorted(seen.items())}, greedy_text=text(g))
    return r


if __name__ == '__main__':
    t0 = time.time(); seqs = [E.sample(s) for s in range(20)]; F = []
    for t in seqs:
        m = E.FloatModel(); F.append(np.array([m.step(t[i], i) for i in range(len(t) - 1)]))
    N = sum(len(x) for x in F); fl = float(np.average([ce(L, t) for L, t in zip(F, seqs)], weights=[len(x) for x in F]))
    mf = E.FloatModel(); Gf = greedy(mf.step); out = dict(float_loss=fl, tokens=N, float_greedy_text=text(Gf), runs=[])
    print('float loss %.4f on %d positions' % (fl, N)); print('float greedy:', text(Gf)[:300])
    for pkg in ('model_int.npz', 'model_int_kv8.npz'):
        r = run(pkg, seqs, F, Gf); out['runs'].append(r)
        print('\n%s: loss %.4f agree %.4f greedy same-prefix %d/%d tokens, KV %d bytes, tables %d bytes' % (pkg, r['loss'], r['agree'], r['greedy_same_prefix'], r['greedy_tokens'], r['kv_bytes'], r['table_total_bytes']))
        print('int greedy:', r['greedy_text'][:300]); print('paper bound bits (signed):', r['paper_bound_bits'])
        print('goal loss <= 1.35:', 'MET' if r['loss'] <= 1.35 else 'NOT MET')
        for k, v in r['accumulators'].items(): print('  %-10s declared %2d observed %2d' % (k, v['declared'], v['observed']))
    (R / 'result.json').write_text(json.dumps(out, indent=1)); print('time %.0fs' % (time.time() - t0))
