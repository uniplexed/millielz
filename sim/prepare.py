# SPDX-License-Identifier: MIT

"""Fills the bench's run directory with the vectors of model/millielz.py. vectors.txt has one line per vector:
  name dec in_len out_len kind stall
with name_in.hex and name_out.hex beside it, a byte a line. dec 1 decodes name_in into name_out, 0 codes it; kind 0
compares every byte, 1 expects err, 2 only expects done (a cut stream). stall 0 runs with no stall and prints the
clocks per input byte."""
import pathlib
import random
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "model"))
import millielz as m  # noqa: E402

run = pathlib.Path(sys.argv[1])


def reps(n=40000):
    """Four blocks at alternating distances, some with a byte changed: liblzma's repeat kinds and short repeats."""
    r = random.Random(7)
    blocks = [r.randbytes(r.randrange(40, 120)) for _ in range(4)]
    out = bytearray()
    while len(out) < n:
        b = bytearray(r.choice(blocks))
        if r.random() < 0.5:
            b[r.randrange(len(b))] ^= 1 << r.randrange(8)
        out += b
        if r.random() < 0.3:
            out += r.randbytes(r.randrange(1, 4))
    return bytes(out[:n])


vec = []


def add(name, dec, inp, out, kind, stall=1):
    for suffix, data in (("_in", inp), ("_out", out)):
        (run / f"{name}{suffix}.hex").write_text("\n".join(f"{b:02x}" for b in data or b"\0") + "\n")
    vec.append(f"{name} {dec} {len(inp)} {len(out)} {kind} {stall}")


def carry():
    """Data whose stream has a carry over pending 0xFF bytes (2 of them: 3 are about one in 100 MB of coding)."""
    d = random.Random(1040).randbytes(4000)
    seen = [0]
    orig = m.Coder.shift

    def shift(self):
        if self.low >> 32:
            seen.append(self.pend - 1)
        orig(self)
    m.Coder.shift = shift
    try:
        m.encode(d)
    finally:
        m.Coder.shift = orig
    assert max(seen) >= 2, seen
    return d


sets = m.test_data() + [reps()]
for n, d in enumerate(sets):
    add(f"dp{n}", 1, m.pc_encode(d), d, 0)
    add(f"dm{n}", 1, m.encode(d)[0], d, 0)

coded = sets + [carry(), random.Random(2).randbytes(60000)]
streams = [m.encode(d)[0] for d in coded]
for n, d in enumerate(coded):
    add(f"c{n}", 0, d, streams[n], 0)
for n in (2, 5, 6, 8):                                      # zeros, the mix, the repeats, noise: timed
    add(f"t{n}", 0, coded[n], streams[n], 0, 0)
# Back to back, only reset between: code the mix, decode its stream, code zeros
add("bb_c", 0, sets[5], streams[5], 0)
add("bb_d", 1, streams[5], sets[5], 0)
add("bb_z", 0, sets[2], streams[2], 0)

bad, _ = m.code_tokens(bytes(100), [0x61, (3, 50)])        # a match 50 back after one byte
add("bad_dist", 1, bad, bytes(100), 1)
mixed = m.pc_encode(sets[5])
add("cut", 1, mixed[:-20] + bytes(20), sets[5], 2)

# ---- Decode robustness: a distance of 4,096 with the window full, distances one past the bytes made, slots 24 and
# up, each repeat kind and a short repeat before any byte, and lengths that end inside a token ----
ramp = bytes((i * 7 + (i >> 8)) & 255 for i in range(5000))
lits = list(ramp)
s, _ = m.code_tokens(ramp, lits + [(20, 4096)])
want = m.pc_decode(s, 5020)
assert want[:5000] == ramp and want[5000:] == ramp[5000-4096:5000-4096+20]
assert m.decode(s, 5020)[0] == want
add("d4096", 1, s, want, 0)
s, _ = m.code_tokens(ramp, lits + [(20, 4097)]); assert m.decode(s, 5020)[0] is None
add("slot24", 1, s, bytes(5020), 1)
s, _ = m.code_tokens(ramp, lits + [(20, 1 << 20)]); add("slotbig", 1, s, bytes(5020), 1)
s, _ = m.code_tokens(ramp, lits + [(20, 0xFFFFFFFF)]); add("slot63", 1, s, bytes(5020), 1)
s, _ = m.code_tokens(ramp, lits[:10] + [(30, 10)]); want = m.pc_decode(s, 40); add("deq", 1, s, want, 0)
s, _ = m.code_tokens(ramp, lits[:10] + [(30, 11)]); add("dplus1", 1, s, bytes(40), 1)
def raw_bits(bits):
    e = m.Coder()
    for ctx, b in bits: e.bit(ctx, b)
    return e.flush()
add("srep0", 1, raw_bits([(('m',0),1),(('r',0),1),(('g0',0),0),(('r0l',0),0)]), bytes(100), 1)
lenbits = [(('rl','c'),0),((('rl','lo'),1),0),((('rl','lo'),2),0),((('rl','lo'),4),0)]
add("lrep0", 1, raw_bits([(('m',0),1),(('r',0),1),(('g0',0),0),(('r0l',0),1)] + lenbits), bytes(100), 1)
add("rep1", 1, raw_bits([(('m',0),1),(('r',0),1),(('g0',0),1),(('g1',0),0)] + lenbits), bytes(100), 1)
add("rep2", 1, raw_bits([(('m',0),1),(('r',0),1),(('g0',0),1),(('g1',0),1),(('g2',0),0)] + lenbits), bytes(100), 1)
add("rep3", 1, raw_bits([(('m',0),1),(('r',0),1),(('g0',0),1),(('g1',0),1),(('g2',0),1)] + lenbits), bytes(100), 1)
r = random.Random(99)
for k in range(6):
    blocks = [r.randbytes(r.randrange(2, 400)) for _ in range(6)]
    d = b''.join(r.choice(blocks) if r.random() < .8 else r.randbytes(r.randrange(1, 5000)) for _ in range(30))
    s = m.pc_encode(d); cutn = len(d) - r.randrange(1, 200)
    add(f"pc{k}", 1, s, d, 0)
    add(f"pcs{k}", 1, s, d[:cutn], 0)        # length ends inside a token

# ---- Coding: short inputs around LOOK, periods around MAXD and the window, a mix of distances and lengths ----
def chk(name, d):
    s = m.encode(d)[0]; assert m.pc_decode(s, len(d)) == d; add(name, 0, d, s, 0)
for n in (1, 2, 3, 4, 63, 64, 65, 66, 127, 128, 129):
    chk(f"cz{n}", bytes(n)); chk(f"cr{n}", r.randbytes(n)); chk(f"cab{n}", (b'ab' * n)[:n])
for per in (4000, 4017, 4018, 4019, 4020, 4030, 4032, 4095, 4096, 4097, 4100):
    blk = r.randbytes(per); chk(f"per{per}", (blk * 4)[:3 * per + 777])
    blk = bytes(r.choice(b'ab') for _ in range(per)); chk(f"lo{per}", (blk * 4)[:3 * per + 77])
d = bytearray()
while len(d) < 120000:
    if d and r.random() < .7:
        dist = r.choice([1, 2, 3, 4, 5, 63, 64, 65, 4016, 4017, 4018, 4019, r.randrange(1, 4100)]); dist = min(dist, len(d))
        for _ in range(r.choice([2, 3, 4, 5, 62, 63, 64, 65, 66, 130, r.randrange(2, 300)])): d.append(d[-dist])
    else: d += r.randbytes(r.randrange(1, 6))
chk("cmix", bytes(d))

# ---- Carries over 4 to 6 pending 0xFF bytes: literals steered so that the coder's interval straddles a byte
# boundary T for several shifts, then cross it (the random search of carry() finds 2 at most) ----
seen = []
class C2(m.Coder):
    def __init__(s):
        super().__init__(); s.T = None
    def shift(s):
        if s.T is not None: s.T = (s.T - (s.low >> 24 << 24)) << 8      # T in the frame of low
        super().shift()
found = 0
for seed in range(20000):
    rr = random.Random(seed)
    e = C2(); data = bytearray()
    def lit(steer, cross=False):
        e.bit(('m', 0), 0); sym = 1; crossed = False
        for i in range(8):
            if not steer or crossed: b = rr.getrandbits(1)
            else:
                p = e.p.get(('l', sym), 1024); bound = (e.range >> 11) * p
                inside_low = e.T < e.low + bound
                b = 0 if inside_low else 1
                if cross and inside_low: b = 1; crossed = True
            e.bit(('l', sym), b); sym = sym * 2 + b
        data.append(sym & 255); return crossed
    for _ in range(rr.randrange(3, 12)): lit(False)
    e.T = ((e.low >> 24) + 1) << 24
    if not (e.low < e.T < e.low + e.range): continue
    ok = True
    for _ in range(rr.randrange(5, 9)):
        lit(True)
        if not (e.low <= e.T < e.low + e.range): ok = False; break
    if not ok: continue
    for _ in range(4):
        if lit(True, True): break
    else: continue
    e.T = None
    for _ in range(5): lit(False)
    d = bytes(data)
    if any(isinstance(t, tuple) for t in m.hw_tokens(d)): continue
    seen = []; orig = m.Coder.shift
    def sh(self):
        if self.low >> 32: seen.append(self.pend - 1)
        orig(self)
    m.Coder.shift = sh
    try: s = m.encode(d)[0]
    finally: m.Coder.shift = orig
    if seen and max(seen) >= 3:
        assert m.pc_decode(s, len(d)) == d
        add(f"carry{found}", 0, d, s, 0); add(f"carryd{found}", 1, s, d, 0)
        found += 1
        if found >= 6: break
assert found, "no carry vector found"
(run / "vectors.txt").write_text("\n".join(vec) + "\n")
