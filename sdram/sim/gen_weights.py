"""Weights and reference results of the first layer of the S0 integer model for the first token (token 1, position 0).
The matrices are written as 32-bit words (four INT8 weights per word, lowest byte = first weight) in the order they are used, with the
activation vector, the shift and width, and the expected exact sum and rescaled result of every row, all from model_int.py.
Output: vec/layer0.txt  (text: 'M name rows n shift sel base', 'X ...', 'R sum res' per row, then 'WORDS n' and hex words)."""
import pathlib, sys
import numpy as np

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT))
from model_int import IntModel, rs

BITS = [8, 15, 16, 17]
OUT = HERE / 'vec'; OUT.mkdir(exist_ok=True)


class Rec(IntModel):
    def mat(s, W, sw, x, f_x, f_out, name, bits=16):
        s.rec.append((name, np.array(W), np.array(x), f_x + sw - f_out, bits))
        return super().mat(W, sw, x, f_x, f_out, name, bits)


m = Rec(ROOT / 'model_int.npz'); m.rec = []
m.step(1, 0, trace={})
rows_out = []; words = []; base = 0
for name, W, x, s, bits in m.rec:
    if not name.endswith('.0'):
        continue
    R, n = W.shape
    assert n % 4 == 0 and abs(W).max() <= 127 and n <= 256
    rows_out.append('M %s %d %d %d %d %d' % (name, R, n, s, BITS.index(bits), base))
    rows_out.append('X ' + ' '.join(str(int(v)) for v in x))
    for r in range(R):
        tot = int((W[r].astype(np.int64) * x).sum())
        rows_out.append('R %d %d' % (tot, int(rs(np.int64(tot), s, bits))))
        for k in range(0, n, 4):
            b = [int(v) & 0xFF for v in W[r, k:k + 4]]
            words.append(b[0] | (b[1] << 8) | (b[2] << 16) | (b[3] << 24))
    base += R * n // 4
tot_bytes = sum(int(np.asarray(m.P[k]).size) for k in ('wq', 'wk', 'wv', 'wo', 'w1', 'w2', 'w3', 'emb'))
(OUT / 'layer0.txt').write_text('\n'.join(rows_out) + '\nWORDS %d\n' % len(words) + '\n'.join('%08x' % w for w in words) + '\n')
print('layer0.txt: %d matrices, %d rows, %d words; INT8 weights of the whole model: %d bytes' % (sum(1 for l in rows_out if l.startswith('M ')), sum(1 for l in rows_out if l.startswith('R ')), len(words), tot_bytes))
