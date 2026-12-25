"""Integer-only inference for the 64-32-10 digit network. Same number rules as the S0 model: INT8 weights, INT16 activations,
no biases, every rescale goes through model_int.rs. No floats are used in this file."""
import pathlib, sys
import numpy as np

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from model_int import rs   # the only rounding rule

I64 = np.int64
PIX_SHIFT = 10      # pixel 0..16 -> INT16 activation pixel << 10 (value pixel/16 with 14 fractional bits)
F_X = 14


def forward(P, pix):
    """pix: (64,) ints 0..16. P: dict with W1 (32,64) int8, W2 (10,32) int8, s1, s2 (rescale shifts).
    Returns dict: x0, pre (32 rescaled values before ReLU), h (32 after ReLU), logits (10), pred."""
    x0 = np.asarray(pix, dtype=I64) << PIX_SHIFT
    acc1 = P['W1'].astype(I64) @ x0
    pre = rs(acc1, P['s1'], 16)
    h = np.maximum(pre, 0)
    acc2 = P['W2'].astype(I64) @ h
    logits = rs(acc2, P['s2'], 16)
    return dict(x0=x0, acc1=acc1, pre=pre, h=h, acc2=acc2, logits=logits, pred=int(np.argmax(logits)))   # argmax: first maximum wins
