# SPDX-License-Identifier: MIT

"""MillieLZ's coder and decoder for CD audio: lossless, one sector of 2,352 bytes (588 stereo frames of 16 bits) at a time.

    python model/millielz_audio.py --selftest

encode() gives the block rtl/millielz_audio.sv decodes; decode() is the same decoder in Python, with sums of 16 bits. Per
sector it picks the stereo mode (left and right, left and side, or side and right; side = left - right modulo 2^16) and
per channel a fixed predictor of order 0 to 3 and one Rice parameter, for the fewest bits.
"""
import sys
from array import array
from bisect import bisect_left

SECTOR = 2352
CAP = 24        # Rice: a run of this many ones is followed by the residual's 16 bits


def rice_cost(su, k):
    """Bits of the residuals su, sorted, in Rice(k), with the escape for those of CAP << k and above."""
    i = bisect_left(su, CAP << k)
    q = sum(map(k.__rrshift__, su[:i]))
    return q + i * (1 + k) + (len(su) - i) * (CAP + 16)


def best_k(u):
    """The lowest k of least cost, as an exhaustive search (the cost can have two minima). Every residual costs at
    least k + 1 bits, so a k whose floor reaches the best cost so far, and every k above it, are skipped."""
    su = sorted(u)
    k_best, c_best = 0, rice_cost(su, 0)
    for k in range(1, 16):
        if len(su) * (k + 1) >= c_best:
            break
        c = rice_cost(su, k)
        if c < c_best:
            k_best, c_best = k, c
    return k_best, c_best


def plan(pcm):
    """Cheapest coding of a block of 16-bit stereo audio: bits, stereo mode, and per channel (order, k, first sample,
    zigzag residuals of the rest). Each channel takes the best fixed predictor of order 0 to 3, warmed up through the
    lower orders, and one Rice k."""
    s = array("h")
    s.frombytes(pcm[:len(pcm) // 4 * 4])
    if sys.byteorder == "big":
        s.byteswap()
    left, right = list(s[0::2]), list(s[1::2])
    side = [((a - b + 32768) & 0xFFFF) - 32768 for a, b in zip(left, right)]
    best = []
    for ch in (left, right, side):
        cands, e = [], ch
        for order in range(4):
            if order:
                e = e[:order] + [e[i] - e[i - 1] for i in range(order, len(e))]
            u = [2 * w if w >= 0 else -2 * w - 1 for w in (((v + 32768) & 0xFFFF) - 32768 for v in e[1:])]
            k, c = best_k(u)
            cands.append((c + 22, order, k, ch[0] & 0xFFFF, u))
        best.append(min(cands, key=lambda c: c[0]))
    mode, pair = min(enumerate(((0, 1), (0, 2), (2, 1))), key=lambda m: best[m[1][0]][0] + best[m[1][1]][0])
    chans = [best[i] for i in pair]
    return 2 + chans[0][0] + chans[1][0], mode, [c[1:] for c in chans]


def encode(pcm):
    """A block of audio as the core reads it. The length says the kind: 0 is silence, len(pcm) is the block stored
    as it is, anything else is coded, bits LSB first: 2 bits of stereo mode; per channel 2 bits of order, 4 bits of k
    and the first sample; then the other samples, channel 0 and 1 in turn, each residual's zigzag u in Rice(k):
    u >> k ones, a zero and k low bits, or CAP ones and the 16 bits of u."""
    if not any(pcm):
        return b""
    bits, mode, chans = plan(pcm)
    acc, n = mode, 2
    for order, k, first, _ in chans:
        acc |= (order | k << 2 | first << 6) << n
        n += 22
    for pair in zip(chans[0][3], chans[1][3]):
        for u, (_, k, _, _) in zip(pair, chans):
            q = u >> k
            if q < CAP:
                acc |= ((1 << q) - 1 | (u & ((1 << k) - 1)) << (q + 1)) << n
                n += q + 1 + k
            else:
                acc |= ((1 << CAP) - 1 | u << CAP) << n
                n += CAP + 16
    assert n == bits
    out = acc.to_bytes((n + 15) // 16 * 2, "little")
    return out if len(out) < len(pcm) else pcm


def decode(block, size):
    """The decoder as the fabric runs it: bit by bit, with sums of 16 bits and no multiplier. Sample i's residual
    enters integrator stage min(order, i + 1) and runs down to stage 1, which is the sample."""
    if len(block) in (0, size):
        return block or bytes(size)
    acc, pos = int.from_bytes(block, "little"), 0

    def take(nbits):
        nonlocal pos
        v = (acc >> pos) & ((1 << nbits) - 1)
        pos += nbits
        return v
    mode = take(2)
    order, k, st = [0, 0], [0, 0], [[0] * 3, [0] * 3]
    for ch in (0, 1):
        order[ch], k[ch], st[ch][0] = take(2), take(4), take(16)
    out = bytearray()
    for i in range(size // 4):
        for ch in (0, 1) if i else ():
            q = 0
            while q < CAP and take(1):
                q += 1
            u = take(16) if q == CAP else q << k[ch] | take(k[ch])
            r = (u >> 1) ^ -(u & 1)
            s = st[ch]
            top = min(order[ch], i + 1)
            if top == 0:
                s[0] = r & 0xFFFF
            else:
                s[top - 1] = (s[top - 1] + r) & 0xFFFF
                for j in range(top - 2, -1, -1):
                    s[j] = (s[j] + s[j + 1]) & 0xFFFF
        c0, c1 = st[0][0], st[1][0]
        for v in ((c0, c1), (c0, (c0 - c1) & 0xFFFF), ((c0 + c1) & 0xFFFF, c1))[mode]:
            out += v.to_bytes(2, "little")
    return bytes(out)


def test_sectors():
    """Synthetic sectors: every stereo mode, order and escape. Also used by sim/prepare_audio.py."""
    import math
    import random
    rnd = random.Random(1)

    def clip(v):
        return max(-32768, min(32767, round(v)))

    def stereo(left, right):
        return b"".join(clip(v).to_bytes(2, "little", signed=True) for p in zip(left, right) for v in p)
    t, out = range(588), []
    for i in range(40):
        a, f = rnd.uniform(100, 30000), rnd.uniform(0.001, 0.3)
        left = [a * math.sin(f * x + i) for x in t]
        walk, at = [], 0.0
        for _ in t:
            at += rnd.gauss(0, 400)
            walk.append(at)
        right = (left, [v * 0.9 + rnd.gauss(0, 30) for v in left], [a * math.sin(f * 1.7 * x) for x in t],
                 [rnd.randrange(-32768, 32768) for _ in t], walk)[i % 5]
        out.append(stereo(left, right))
    out.append(stereo([32767 if x & 8 else -32768 for x in t], [-32768 if x & 4 else 32767 for x in t]))  # escapes, wrap
    out.append(stereo([0] * 588, [0] * 587 + [1]))                                                         # near silence
    return out


def selftest():
    modes, orders, coded = set(), set(), 0
    for s in test_sectors() + [bytes(SECTOR)]:
        b = encode(s)
        assert decode(b, SECTOR) == s
        if 0 < len(b) < SECTOR:
            coded += 1
            modes.add(b[0] & 3)
            orders.add(b[0] >> 2 & 3)
    assert encode(bytes(SECTOR)) == b"" and modes == {0, 1, 2} and len(orders) > 2, (modes, orders)
    print(f"millielz_audio: {coded} coded sectors read back")


if __name__ == "__main__":
    if sys.argv[1:] != ["--selftest"]:
        sys.exit(__doc__)
    selftest()
