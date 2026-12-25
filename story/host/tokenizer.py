"""Tokenizer of the stories260K model, the same method as llama2.c (run.c): byte-pair encoding with merge scores from the tokenizer file,
a dummy space in front of the text, byte fallback with the ids 3..258, token 1 = start of text, token 2 = end of text.
File layout (tok512.bin): int32 max token length, then for every token: float32 score, int32 length, the bytes."""
import struct, pathlib


class Tokenizer:
    def __init__(self, path):
        raw = pathlib.Path(path).read_bytes()
        self.max_len = struct.unpack_from('<i', raw, 0)[0]
        q = 4; self.vocab = []; self.score = []
        while q < len(raw):
            sc, n = struct.unpack_from('<fi', raw, q); q += 8
            self.vocab.append(raw[q:q + n]); self.score.append(sc); q += n
        self.lookup = {}
        for i, v in enumerate(self.vocab):
            self.lookup.setdefault(v, i)                    # first id wins for equal strings
        self.n = len(self.vocab)

    def encode(self, text, bos=True, eos=False):
        """llama2.c encode(): optional BOS, a space token in front of a non-empty text, one token per UTF-8 code point (byte
        fallback for unknown ones), then repeated merging of the best-scoring neighbour pair until no pair is in the vocabulary."""
        data = text.encode('utf-8'); toks = []
        if bos: toks.append(1)
        if data: toks.append(self.lookup[b' '])
        i = 0
        while i < len(data):
            j = i + 1
            while j < len(data) and (data[j] & 0xC0) == 0x80 and j - i < 4: j += 1       # one code point, at most 4 bytes
            piece = data[i:j]
            tid = self.lookup.get(piece)
            if tid is not None: toks.append(tid)
            else: toks.extend(b + 3 for b in piece)
            i = j
        while True:
            best, bid, bi = -1e10, -1, -1
            for k in range(len(toks) - 1):
                tid = self.lookup.get(self.vocab[toks[k]] + self.vocab[toks[k + 1]])
                if tid is not None and self.score[tid] > best: best, bid, bi = self.score[tid], tid, k
            if bi < 0: break
            toks[bi:bi + 2] = [bid]                          # merge the pair into one token
        if eos: toks.append(2)
        return toks

    def piece(self, prev, tok):
        """Bytes of one token as llama2.c decode() writes them: a space right after the start token is dropped, <0xXX> is a raw byte."""
        p = self.vocab[tok]
        if prev == 1 and p[:1] == b' ': p = p[1:]
        if len(p) == 6 and p[:3] == b'<0x' and p[5:] == b'>':
            try: return bytes([int(p[3:5], 16)])
            except ValueError: pass
        return p

    def decode(self, toks):
        out = b''; prev = None
        for t in toks:
            if t == 1 and prev is None: prev = t; continue          # the start token itself is not text
            out += self.piece(prev, t); prev = t
        return out.decode('utf-8', 'replace')


class Streamer:
    """Turns a token stream into text pieces, holding back incomplete UTF-8 sequences."""
    def __init__(self, tok, prev=1): self.tok, self.prev, self.buf = tok, prev, b''

    def add(self, t):
        self.buf += self.tok.piece(self.prev, t); self.prev = t
        try:
            s = self.buf.decode('utf-8'); self.buf = b''; return s
        except UnicodeDecodeError as e:
            if e.reason == 'unexpected end of data' and len(self.buf) < 4: return ''
            s = self.buf.decode('utf-8', 'replace'); self.buf = b''; return s
