# SPDX-License-Identifier: MIT

"""MillieLZ's reference in Python: raw LZMA1 with lc = lp = pb = 0 and a 4 KB dictionary, no end mark.

    python model/millielz.py encode IN OUT          the stream liblzma makes: the smallest
    python model/millielz.py encode --hw IN OUT     the stream rtl/millielz.sv makes, byte for byte
    python model/millielz.py decode IN OUT LENGTH   LENGTH is the size of the data, which the stream does not hold
    python model/millielz.py --selftest

encode() is what the hardware coder sends: a match finder with one candidate per 3-byte hash, greedy, the last distance
tried as well, coded as literals, matches and long repeats of the last distance. decode() is a whole decoder that also
counts the range coder's steps, one per bit, which is what the hardware's time is made of. pc_encode() and pc_decode()
are Python's own lzma with the same settings.
"""

import lzma
import random
import sys

DICT = 4096
FILTERS = [{'id': lzma.FILTER_LZMA1, 'dict_size': DICT, 'lc': 0, 'lp': 0, 'pb': 0}]
RAW, USER, GROUP = 2352, 2048, 16


def hw_tokens(data, look=64, win=DICT):
    """Literals and (length, distance) pairs, from the hardware's match finder: a lookahead of look, and the last distance tried."""
    head = [0] * 1024
    out, pos, n, last = [], 0, len(data), 0
    maxd = win - look - 14
    while pos < n:
        avail = min(look, n - pos)
        m = back = 0
        if avail >= 3:
            h = (data[pos] << 2) ^ (data[pos + 1] << 1) ^ data[pos + 2]
            d = (pos - head[h]) & 0xFFF
            head[h] = pos & 0xFFF
            if 0 < d <= min(pos, maxd):
                back, c = d, pos - d
                while m < avail and data[c + m] == data[pos + m]:
                    m += 1
            if last and last <= pos:
                c, r = pos - last, 0
                while r < avail and data[c + r] == data[pos + r]:
                    r += 1
                if r >= 2 and r + 1 >= m:
                    m, back = r, last
        if m >= 3 or (m == 2 and back == last):
            out.append((m, back))
            pos += m
            last = back
        else:
            out.append(data[pos])
            pos += 1
    return out


class Coder:
    """LZMA's range coder, the coding side. steps counts the bits coded."""
    def __init__(self):
        self.p, self.low, self.range, self.cache, self.pend, self.out, self.steps = {}, 0, 0xFFFFFFFF, 0, 1, bytearray(), 0

    def shift(self):
        if self.low < 0xFF000000 or self.low >> 32:
            carry = self.low >> 32
            self.out.append((self.cache + carry) & 0xFF)
            self.out += bytes([(0xFF + carry) & 0xFF]) * (self.pend - 1)
            self.pend = 0
            self.cache = self.low >> 24 & 0xFF
        self.pend += 1
        self.low = (self.low & 0x00FFFFFF) << 8

    def bit(self, ctx, b):
        p = self.p.get(ctx, 1024)
        bound = (self.range >> 11) * p
        if b:
            self.low += bound
            self.range -= bound
            self.p[ctx] = p - (p >> 5)
        else:
            self.range = bound
            self.p[ctx] = p + ((2048 - p) >> 5)
        self.steps += 1
        while self.range < 1 << 24:
            self.range <<= 8
            self.shift()

    def direct(self, v, n):
        for i in range(n - 1, -1, -1):
            self.range >>= 1
            if v >> i & 1:
                self.low += self.range
            self.steps += 1
            while self.range < 1 << 24:
                self.range <<= 8
                self.shift()

    def tree(self, name, n, v):
        m = 1
        for i in range(n - 1, -1, -1):
            b = v >> i & 1
            self.bit((name, m), b)
            m = m * 2 + b

    def rtree(self, name, n, v):
        m = 1
        for i in range(n):
            b = v >> i & 1
            self.bit((name, m), b)
            m = m * 2 + b

    def length(self, name, ln):
        ln -= 2
        if ln < 8:
            self.bit((name, 'c'), 0)
            self.tree((name, 'lo'), 3, ln)
        elif ln < 16:
            self.bit((name, 'c'), 1)
            self.bit((name, 'c2'), 0)
            self.tree((name, 'mid'), 3, ln - 8)
        else:
            self.bit((name, 'c'), 1)
            self.bit((name, 'c2'), 1)
            self.tree((name, 'hi'), 8, ln - 16)

    def flush(self):
        for _ in range(5):
            self.shift()
        return bytes(self.out)


def encode(data, look=64):
    """(stream, coder steps) of data as the hardware would code it."""
    return code_tokens(data, hw_tokens(data, look))


def code_tokens(data, tokens):
    """(stream, coder steps) of tokens; data is read only for the byte at the last distance before a literal."""
    e, st, pos, rep0 = Coder(), 0, 0, 0
    for t in tokens:
        if not isinstance(t, tuple):
            e.bit(('m', st), 0)
            if st >= 7:
                mb, sym, offs = data[pos - rep0], 1, 0x100
                for i in range(7, -1, -1):
                    mbit, b = (mb >> i & 1) << 8, t >> i & 1
                    e.bit(('l', offs + (mbit & offs) + sym), b)
                    sym = sym * 2 + b
                    if mbit >> 8 != b:
                        offs = 0
            else:
                e.tree('l', 8, t)
            st = 0 if st < 4 else st - 3 if st < 10 else st - 6
            pos += 1
            continue
        m, back = t
        e.bit(('m', st), 1)
        if back == rep0:
            e.bit(('r', st), 1)
            e.bit(('g0', st), 0)
            e.bit(('r0l', st), 1)
            e.length('rl', m)
            st = 8 if st < 7 else 11
        else:
            e.bit(('r', st), 0)
            e.length('ml', m)
            d = back - 1
            if d < 4:
                slot = d
            else:
                nb = d.bit_length()
                slot = 2 * (nb - 1) + (d >> (nb - 2) & 1)
            e.tree(('s', min(m - 2, 3)), 6, slot)
            if slot >= 4:
                fb = (slot >> 1) - 1
                low = d - ((2 | slot & 1) << fb)
                if slot < 14:
                    e.rtree(('sp', slot), fb, low)
                else:
                    e.direct(low >> 4, fb - 4)
                    e.rtree('al', 4, low & 15)
            st = 7 if st < 7 else 10
            rep0 = back
        pos += m
    return e.flush(), e.steps


def decode(stream, n):
    """(the n bytes the stream holds, coder steps), or (None, steps) for a stream that is not one. decode.read is then
    how many of the stream's bytes were read, which is what the hardware asks for."""
    p, out, steps = {}, bytearray(), 0
    rng, code, at = 0xFFFFFFFF, int.from_bytes(stream[1:5], 'big'), 5
    stream = stream + bytes(8)

    def bit(ctx):
        nonlocal rng, code, at, steps
        if rng < 1 << 24:
            rng <<= 8
            code = (code << 8 | stream[at]) & 0xFFFFFFFF
            at += 1
        q = p.get(ctx, 1024)
        bound = (rng >> 11) * q
        steps += 1
        if code < bound:
            rng = bound
            p[ctx] = q + ((2048 - q) >> 5)
            return 0
        code -= bound
        rng -= bound
        p[ctx] = q - (q >> 5)
        return 1

    def direct(k):
        nonlocal rng, code, at, steps
        v = 0
        for _ in range(k):
            if rng < 1 << 24:
                rng <<= 8
                code = (code << 8 | stream[at]) & 0xFFFFFFFF
                at += 1
            rng >>= 1
            steps += 1
            b = code >= rng
            if b:
                code -= rng
            v = v * 2 + b
        return v

    def tree(name, k):
        m = 1
        for _ in range(k):
            m = m * 2 + bit((name, m))
        return m - (1 << k)

    def rtree(name, k):
        m, v = 1, 0
        for i in range(k):
            b = bit((name, m))
            m = m * 2 + b
            v |= b << i
        return v

    def length(name):
        if not bit((name, 'c')):
            return 2 + tree((name, 'lo'), 3)
        if not bit((name, 'c2')):
            return 10 + tree((name, 'mid'), 3)
        return 18 + tree((name, 'hi'), 8)

    st, rep = 0, [1, 1, 1, 1]            # LZMA starts with every repeat distance at 1
    while len(out) < n:
        if at > len(stream):
            return None, steps
        if not bit(('m', st)):
            if st >= 7:
                mb, sym = out[-rep[0]], 1
                while sym < 0x100:
                    mbit = mb >> 7 & 1
                    mb = mb << 1 & 0xFF
                    b = bit(('l', ((1 + mbit) << 8) + sym))
                    sym = sym * 2 + b
                    if mbit != b:
                        break
                while sym < 0x100:
                    sym = sym * 2 + bit(('l', sym))
                out.append(sym & 0xFF)
            else:
                out.append(tree('l', 8))
            st = 0 if st < 4 else st - 3 if st < 10 else st - 6
            continue
        if not bit(('r', st)):
            ln = length('ml')
            slot = tree(('s', min(ln - 2, 3)), 6)
            if slot < 4:
                d = slot
            else:
                fb = (slot >> 1) - 1
                d = (2 | slot & 1) << fb
                d += rtree(('sp', slot), fb) if slot < 14 else (direct(fb - 4) << 4) + rtree('al', 4)
            rep = [d + 1] + rep[:3]
            st = 7 if st < 7 else 10
        else:
            if not bit(('g0', st)):
                if not bit(('r0l', st)):
                    if not 0 < rep[0] <= len(out):
                        return None, steps
                    out.append(out[-rep[0]])
                    st = 9 if st < 7 else 11
                    continue
            elif not bit(('g1', st)):
                rep = [rep[1], rep[0], rep[2], rep[3]]
            elif not bit(('g2', st)):
                rep = [rep[2], rep[0], rep[1], rep[3]]
            else:
                rep = [rep[3], rep[0], rep[1], rep[2]]
            ln = length('rl')
            st = 8 if st < 7 else 11
        if not 0 < rep[0] <= min(len(out), DICT):
            return None, steps
        for _ in range(ln):
            out.append(out[-rep[0]])
    decode.read = at
    return bytes(out[:n]), steps


def pc_encode(data):
    """The stream a PC makes: liblzma's own coder, every kind of match."""
    return lzma.compress(data, format=lzma.FORMAT_RAW, filters=[dict(FILTERS[0], mode=lzma.MODE_NORMAL, mf=lzma.MF_BT4,
                                                                      nice_len=273)])


def pc_decode(stream, n):
    return lzma.LZMADecompressor(lzma.FORMAT_RAW, filters=FILTERS).decompress(stream, n)


def test_data():
    """The self-test's data sets, also used by sim/prepare.py: empty, one byte, zeros, a ramp, noise, a mix."""
    rnd = random.Random(1)
    return [b'', b'a', bytes(5000), bytes(range(256)) * 40, rnd.randbytes(3000),
            b''.join(rnd.choice([b'abc', b'neo geo', bytes(rnd.randrange(1, 300)), rnd.randbytes(rnd.randrange(1, 9))])
                     for _ in range(4000))]


def selftest():
    cases = test_data()
    checks = 0
    for d in cases:
        s, steps = encode(d)
        assert decode(s, len(d)) == (d, steps), 'own decoder'
        assert pc_decode(s, len(d)) == d, 'liblzma reads the hardware stream'
        got, _ = decode(pc_encode(d), len(d))
        assert got == d, 'own decoder reads liblzma'
        checks += 3
    assert decode(b'\0' + bytes([255] * 40), 100)[0] != bytes(100)
    print(f'millielz: {checks} checks passed')


def main(argv):
    if argv == ['--selftest']:
        return selftest()
    hw = '--hw' in argv
    args = [a for a in argv if a != '--hw']
    if len(args) == 3 and args[0] == 'encode':
        with open(args[1], 'rb') as f:
            data = f.read()
        out = encode(data)[0] if hw else pc_encode(data)
        assert pc_decode(out, len(data)) == data
        print(f'{len(data)} bytes to {len(out)}')
    elif len(args) == 4 and args[0] == 'decode' and not hw:
        with open(args[1], 'rb') as f:
            stream = f.read()
        out = decode(stream, int(args[3]))[0]
        if out is None or len(out) != int(args[3]):
            sys.exit('not a MillieLZ stream of that length')
    else:
        sys.exit(__doc__)
    with open(args[2], 'wb') as f:
        f.write(out)


if __name__ == '__main__':
    main(sys.argv[1:])
