"""Train the 64-32-10 digit MLP (PyTorch), export INT8 weights and INT16 activation scales, report float and integer accuracy.
Writes: weights.mem, digit_params.svh, digit_vectors.txt, report.json (all next to this file)."""
import json, pathlib, sys
import numpy as np
import torch
from sklearn.datasets import load_digits

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import digit_model as DM
from model_int import rs

SEED = 1234
perm = np.random.RandomState(SEED).permutation(1797)
d = load_digits(); X = d.data.astype(np.int64); y = d.target.astype(np.int64)    # pixels are integers 0..16
te, tr = perm[:1000], perm[1000:]            # fixed split: 1,000 test images, 797 training images
Xtr, ytr, Xte, yte = X[tr], y[tr], X[te], y[te]

torch.manual_seed(SEED)
net = torch.nn.Sequential(torch.nn.Linear(64, 32, bias=False), torch.nn.ReLU(), torch.nn.Linear(32, 10, bias=False))
opt = torch.optim.Adam(net.parameters(), lr=3e-3, weight_decay=1e-4)
xt = torch.tensor(Xtr / 16.0, dtype=torch.float32); yt = torch.tensor(ytr)
for ep in range(1500):
    opt.zero_grad(); loss = torch.nn.functional.cross_entropy(net(xt), yt); loss.backward(); opt.step()
with torch.no_grad():
    float_acc = float((net(torch.tensor(Xte / 16.0, dtype=torch.float32)).argmax(1).numpy() == yte).mean())
    float_train = float((net(xt).argmax(1).numpy() == ytr).mean())
W1f = net[0].weight.detach().numpy().astype(np.float64); W2f = net[2].weight.detach().numpy().astype(np.float64)


def int8_export(W):
    """Largest power-of-two scale f with max|W| * 2^f <= 127; returns INT8 matrix and f."""
    f = 0
    while np.abs(W).max() * 2.0 ** (f + 1) <= 127: f += 1
    return np.clip(np.rint(W * 2.0 ** f), -127, 127).astype(np.int8), f


def best_frac(acc, f_in_total):
    """Largest f such that the training maximum fits INT16 without saturation: |acc| rescaled by s = f_in_total - f."""
    m = int(np.abs(acc).max())
    for f in range(30, -1, -1):
        s = f_in_total - f
        v = (m + (1 << (s - 1))) >> s if s > 0 else m << -s
        if v <= 32767: return f
    raise ValueError


W1, sw1 = int8_export(W1f); W2, sw2 = int8_export(W2f)
# activation scales from the training images only
x0 = Xtr << DM.PIX_SHIFT
acc1 = x0 @ W1.astype(np.int64).T
f_h = best_frac(acc1, DM.F_X + sw1); s1 = DM.F_X + sw1 - f_h
h = np.maximum(rs(acc1, s1, 16), 0)
acc2 = h @ W2.astype(np.int64).T
f_o = best_frac(acc2, f_h + sw2); s2 = f_h + sw2 - f_o
assert -8 <= s1 <= 40 and -8 <= s2 <= 40
P = dict(W1=W1, W2=W2, s1=s1, s2=s2)

res = [DM.forward(P, p) for p in Xte]
int_acc = float(np.mean([r['pred'] == t for r, t in zip(res, yte)]))
int_train = float(np.mean([DM.forward(P, p)['pred'] == t for p, t in zip(Xtr, ytr)]))
agree = float(np.mean([r['pred'] == int(a) for r, a in zip(res, net(torch.tensor(Xte / 16.0, dtype=torch.float32)).argmax(1).numpy())]))
sat = int(sum(int((np.abs(r['pre']) == 32767).any()) + int((np.abs(r['logits']) == 32767).any()) for r in res))

def word(w4): return sum((int(v) & 255) << (8 * i) for i, v in enumerate(w4))
lines = []
for r in range(32): lines += ['%08x' % word(W1[r, 4 * b:4 * b + 4]) for b in range(16)]      # 512 words
for r in range(10): lines += ['%08x' % word(W2[r, 4 * b:4 * b + 4]) for b in range(8)]       # 80 words at 512
(HERE / 'weights.mem').write_text('\n'.join(lines) + '\n')
(HERE / 'digit_params.svh').write_text('localparam int DIGIT_S1 = %d;\nlocalparam int DIGIT_S2 = %d;\n' % (s1, s2))
with open(HERE / 'digit_vectors.txt', 'w') as f:
    for i, (p, t, r) in enumerate(zip(Xte, yte, res)):
        f.write(' '.join(map(str, [i, int(t), r['pred']] + list(map(int, p)) + list(map(int, r['pre'])) + list(map(int, r['h'])) + list(map(int, r['logits'])))) + '\n')
rep = dict(test_images=1000, train_images=len(Xtr), float_test_acc=float_acc, int_test_acc=int_acc, float_train_acc=float_train, int_train_acc=int_train,
           int_float_agree=agree, sw1=sw1, sw2=sw2, f_h=f_h, f_o=f_o, s1=s1, s2=s2, images_with_saturated_value=sat)
(HERE / 'report.json').write_text(json.dumps(rep, indent=1))
print(json.dumps(rep))
