# SPDX-License-Identifier: MIT

"""The .mlcd coder of docs/design/mlcd.md: a CD image of 2,352-byte sectors, compressed so that a sector can be read alone.

    python model/mlcd.py encode DISC.cue OUT.mlcd [--profile 1]   one BINARY FILE; writes OUT.cue beside it
    python model/mlcd.py decode IN.mlcd OUT.bin
    python model/mlcd.py info IN.mlcd                  profile, sectors and bytes by kind and type

encode() writes profile 0 when the disc fits it and 1 otherwise. Everything reads both; profile 0 is NeoMillieCD's layout (encode picks it whenever the disc fits). view() is what the hardware reader gives for a sector: the sync pattern and the user data, zeros in place of the
check bytes of types 0 and 1, and for profile 0 zeros in place of the sync pattern, as NeoMillieCD's reader gave them.
"""
import functools
import lzma
import os
import re
import sys
from bisect import bisect_right
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import millielz_audio as ma  # noqa: E402

SECTOR = 2352
GROUP = 16
HEADER = 2048
TAIL = 37632                    # zero bytes at the end of every file
KEPT = (2052, 2060, 2340, 2352)  # what a group type keeps of each sector
STREAM_MAX = 37631
P0_STREAM_MAX = 24624
CODED_MAX = 2272
SYNC = bytes([0] + [255] * 10 + [0])
FILTERS = [{"id": lzma.FILTER_LZMA1, "dict_size": 4096, "lc": 0, "lp": 0, "pb": 0}]
FILTERS_PC = [dict(FILTERS[0], mode=lzma.MODE_NORMAL, mf=lzma.MF_BT4, nice_len=273)]


class MlcdError(Exception):
    pass


# ---- EDC and ECC of ECMA-130 ----

def _edc_table():
    t = []
    for i in range(256):
        e = i
        for _ in range(8):
            e = e >> 1 ^ (0xD8018001 if e & 1 else 0)
        t.append(e)
    return t


EDC_T = _edc_table()
ECC_F = [(i << 1 ^ (0x11D if i & 0x80 else 0)) & 0xFF for i in range(256)]
ECC_B = [0] * 256
for _i in range(256):
    ECC_B[_i ^ ECC_F[_i]] = _i


def edc(b):
    c = 0
    for x in b:
        c = c >> 8 ^ EDC_T[(c ^ x) & 255]
    return c.to_bytes(4, "little")


def _ecc_block(s, major, minor, mult, inc, dest):
    size = major * minor
    for m in range(major):
        i = (m >> 1) * mult + (m & 1)
        a = b = 0
        for _ in range(minor):
            t = s[12 + i]
            i += inc
            if i >= size:
                i -= size
            a ^= t
            b ^= t
            a = ECC_F[a]
        a = ECC_B[ECC_F[a] ^ b]
        s[dest + m] = a
        s[dest + m + major] = a ^ b


def ecc(s, zero_address):
    """The P and Q parity of bytes 12 to 2,075 into 2,076 to 2,351 of the 2,352 bytes s. Mode 2 takes the header as zero."""
    head = s[12:16]
    if zero_address:
        s[12:16] = bytes(4)
    _ecc_block(s, 86, 24, 2, 86, 2076)
    _ecc_block(s, 52, 43, 86, 88, 2248)
    s[12:16] = head


def rebuild(typ, kept):
    """The sector of a group type from what it keeps: the sync pattern in front and, for types 0 and 1, the EDC and ECC."""
    if typ == 3:
        return bytes(kept)
    s = bytearray(SYNC + kept)
    if typ == 0:
        s += edc(s) + bytes(8 + 276)
        ecc(s, False)
    elif typ == 1:
        s += edc(s[16:]) + bytes(276)
        ecc(s, True)
    return bytes(s)


def fits(typ, sec):
    """Whether type typ keeps sector sec whole."""
    if typ == 3:
        return True
    if sec[:12] != SYNC:
        return False
    if typ < 2 and sec[15] != typ + 1:
        return False
    return rebuild(typ, sec[12:12 + KEPT[typ]]) == sec


# ---- The file ----

def data_flags(cue, n):
    """For each of n sectors, whether its track is data. A track starts at its first INDEX, 00 or 01."""
    tracks, files = [], 0
    for line in cue.splitlines():
        w = line.split()
        if w[:1] == ["FILE"]:
            files += 1
            if files > 1 or w[-1] != "BINARY":
                raise MlcdError("one BINARY FILE only")
        elif w[:1] == ["TRACK"]:
            if w[2] not in ("AUDIO", "MODE1/2352", "MODE2/2352"):
                raise MlcdError(f"track mode {w[2]}: sectors of 2,352 bytes only")
            tracks.append([None, w[2] != "AUDIO"])
        elif w[:1] == ["INDEX"] and tracks and tracks[-1][0] is None:
            m, s, f = map(int, w[2].split(":"))
            tracks[-1][0] = (m * 60 + s) * 75 + f
    if not tracks or any(t[0] is None for t in tracks):
        raise MlcdError("no tracks in the CUE")
    starts = [t[0] for t in tracks]
    return [tracks[max(0, bisect_right(starts, i) - 1)][1] for i in range(n)]


@functools.lru_cache(maxsize=256)
def block(raw):
    """An audio sector's (kind, block)."""
    enc = ma.encode(raw)
    return (0, b"") if not enc else (1, raw) if len(enc) > CODED_MAX else (2, enc)


def _pad(n, to):
    return -n % to


def _tables(index, gtab):
    pad_i = index + [0] * _pad(len(index), 512)
    pad_g = gtab + [0] * _pad(len(gtab), 512)
    return (b"".join(e.to_bytes(4, "big") for e in pad_i), b"".join(e.to_bytes(4, "big") for e in pad_g))


def profile0_fit(flags, image):
    """(d, None) when the disc fits profile 0: data in sectors 0 to d - 1, d at least 1, then audio only, and every data
    sector Mode 1 (byte 15 is 1) or all zeros; else (None, why not)."""
    d = next((i for i, f in enumerate(flags) if not f), len(flags))
    if d == 0:
        return None, "sector 0 is audio"
    if any(flags[d:]):
        return None, f"sector {d + flags[d:].index(True)} is data after audio"
    for i in range(d):
        s = image[i * SECTOR:(i + 1) * SECTOR]
        if s[15] != 1 and any(s):
            return None, f"sector {i} is not Mode 1"
    return d, None


def plan(image, cue):
    """(profile encode() picks, why not 0)."""
    d, why = profile0_fit(data_flags(cue, len(image) // SECTOR), image)
    return (0, None) if d else (1, why)


def encode(image, cue, profile=None):
    """The file of a disc image and its CUE: profile 0 when the disc fits it, else 1; profile 1 forces the general form."""
    if not image or len(image) % SECTOR:
        raise MlcdError("the image is not a whole number of 2,352-byte sectors")
    n = len(image) // SECTOR
    flags = data_flags(cue, n)
    d, _ = profile0_fit(flags, image)
    if d and profile != 1:
        return encode_profile0(image, d)
    body, index, gtab = bytearray(HEADER), [], []
    for g in range(-(-n // GROUP)):
        lo, hi = g * GROUP, min(n, g * GROUP + GROUP)
        secs = [image[i * SECTOR:(i + 1) * SECTOR] for i in range(lo, hi)]
        nonzero = sum(1 for s in secs if any(s))
        done = False
        if all(flags[lo:hi]) and nonzero:
            typ = next(t for t in range(4) if all(fits(t, s) for s in secs))
            kept = b"".join(s[12:12 + KEPT[typ]] if typ < 3 else s for s in secs)
            kept += bytes((GROUP - len(secs)) * KEPT[typ])
            stream = lzma.compress(kept, format=lzma.FORMAT_RAW, filters=FILTERS_PC)
            if len(stream) <= STREAM_MAX and len(stream) < nonzero * SECTOR:
                index += [3 << 30 | len(body)] * len(secs)
                gtab.append(typ << 28 | len(stream))
                body += stream
                done = True
        if not done:
            gtab.append(0)
            for i, s in zip(range(lo, hi), secs):
                kind, blk = (0, b"") if not any(s) else (1, s) if flags[i] else block(s)
                index.append(kind << 30 | (len(body) if blk else 0))
                body += blk
    body += bytes(_pad(len(body), HEADER))
    ix = len(body)
    ti, tg = _tables(index, gtab)
    gx = ix + len(ti)
    if gx + len(tg) >= 1 << 30:
        raise MlcdError("too large for an .mlcd")
    head = b"MLZ\1" + n.to_bytes(4, "big") + ix.to_bytes(4, "big") + bytes(8) + gx.to_bytes(4, "big")
    body[:24] = head
    return bytes(body + ti + tg + bytes(TAIL))


def encode_profile0(image, d):
    """NeoMillieCD's layout: sectors 0 to d - 1 data, the rest audio. A data group is a stream when its sectors are
    Mode 1 with standard sync, EDC and ECC and the stream is short enough; else it is stored whole."""
    n = len(image) // SECTOR
    body, index = bytearray(HEADER), []
    for g in range(-(-d // GROUP)):
        raw = image[g * GROUP * SECTOR:min(d, g * GROUP + GROUP) * SECTOR]
        raw += bytes(GROUP * SECTOR - len(raw))
        secs = [raw[i:i + SECTOR] for i in range(0, len(raw), SECTOR)]
        kind, blk = 1, raw
        real = secs[:min(d, g * GROUP + GROUP) - g * GROUP]
        if all(fits(0, s) for s in real):
            stream = lzma.compress(b"".join(s[12:2064] for s in secs), format=lzma.FORMAT_RAW, filters=FILTERS_PC)
            if len(stream) <= P0_STREAM_MAX:
                kind, blk = 3, stream
        index += [kind << 30 | len(body)] * (min(d, g * GROUP + GROUP) - g * GROUP)
        body += blk
    for i in range(d, n):
        kind, blk = block(image[i * SECTOR:(i + 1) * SECTOR])
        index.append(kind << 30 | (len(body) if blk else 0))
        body += blk
    body += bytes(_pad(len(body), HEADER))
    ix = len(body)
    ti, _ = _tables(index, [])
    body[:16] = b"MLZ\0" + n.to_bytes(4, "big") + ix.to_bytes(4, "big") + d.to_bytes(4, "big")
    return bytes(body + ti + bytes(TAIL))


class Mlcd:
    """A parsed and checked file. Anything the structure rules out is an MlcdError."""

    def __init__(self, data):
        self.data = data
        if len(data) < HEADER or data[:3] != b"MLZ":
            raise MlcdError("not an .mlcd")
        word = lambda at: int.from_bytes(data[at:at + 4], "big")   # noqa: E731
        self.n, self.ix, self.profile = word(4), word(8), data[3]
        if self.profile not in (0, 1):
            raise MlcdError(f"profile {self.profile}")
        if any(data[16:20]) or any(data[24:HEADER]):
            raise MlcdError("the header's reserved bytes are not zero")
        n, ix = self.n, self.ix
        if not 1 <= n < 1 << 24 or ix % HEADER or not HEADER <= ix < 1 << 30:
            raise MlcdError("n or ix")
        words = 512 * -(-n // 512)
        end = ix + 4 * words
        if self.profile == 0:
            self.d, self.gx = word(12), 0
            if not 1 <= self.d <= n or any(data[20:24]):
                raise MlcdError("d")
        else:
            self.d, self.gx = 0, word(20)
            if word(12) or self.gx % HEADER or not HEADER <= self.gx < 1 << 30:
                raise MlcdError("d or gx")
            gwords = 512 * -(-(-(-n // GROUP)) // 512)
            if not (self.gx >= end or self.gx + 4 * gwords <= ix):
                raise MlcdError("the group table overlaps the index")
            end = max(end, self.gx + 4 * gwords)
        if len(data) != end + TAIL or any(data[end:]):
            raise MlcdError("the file's length, or what follows the tables, is wrong")
        self.index = [(e >> 30, e & (1 << 30) - 1) for e in (word(ix + 4 * i) for i in range(words))]
        if any(e != (0, 0) for e in self.index[n:]):
            raise MlcdError("an index entry past n")
        self.gtab = []
        if self.profile == 1:
            self.gtab = [(e >> 28, e >> 16 & 0xFFF, e & 0xFFFF) for e in (word(self.gx + 4 * i) for i in range(gwords))]
            if any(e != (0, 0, 0) for e in self.gtab[-(-n // GROUP):]):
                raise MlcdError("a group table entry past the groups")
        self.cache = {}
        self._check()

    def _check(self):
        ix, n = self.ix, self.n
        for g in range(-(-n // GROUP)):
            ents = self.index[g * GROUP:min(n, g * GROUP + GROUP)]
            threes = [e for e in ents if e[0] == 3]
            if self.profile == 0 and g * GROUP < self.d:
                ents = self.index[g * GROUP:min(self.d, g * GROUP + GROUP)]
                if len(set(ents)) != 1 or ents[0][0] not in (1, 3):
                    raise MlcdError(f"data group {g}")
                kind, off = ents[0]
                if not HEADER <= off < ix or (kind == 1 and off + GROUP * SECTOR > ix):
                    raise MlcdError(f"data group {g}'s offset")
                threes = []
                ents = self.index[min(self.d, g * GROUP + GROUP):min(n, g * GROUP + GROUP)]
            if self.profile == 0 and threes:
                raise MlcdError("kind 3 in the audio")
            if self.profile == 1:
                if threes and (len(threes) != len(ents) or len(set(threes)) != 1):
                    raise MlcdError(f"group {g} is not all kind 3 with one offset")
                typ, zero, stored = self.gtab[g]
                if threes:
                    if typ > 3 or zero or not 1 <= stored <= STREAM_MAX or threes[0][1] < HEADER \
                            or threes[0][1] + stored > ix:
                        raise MlcdError(f"group {g}'s table entry")
                elif typ or zero or stored:
                    raise MlcdError(f"group {g} has a table entry and no kind 3")
            for kind, off in ents:
                if kind == 0 and off or kind == 2 and not HEADER <= off < ix \
                        or kind == 1 and not HEADER <= off <= ix - SECTOR:
                    raise MlcdError(f"an index entry of group {g}")

    def group(self, g):
        """(type, the 16 sectors' kept bytes) of kind 3 group g."""
        if g not in self.cache:
            kind, off = self.index[g * GROUP]
            typ, stored = (0, P0_STREAM_MAX) if self.profile == 0 else (self.gtab[g][0], self.gtab[g][2])
            want = GROUP * KEPT[typ]
            try:
                out = lzma.LZMADecompressor(lzma.FORMAT_RAW, filters=FILTERS).decompress(self.data[off:off + stored], want)
            except lzma.LZMAError as e:
                raise MlcdError(f"group {g}: {e}") from None
            if len(out) != want:
                raise MlcdError(f"group {g}'s stream is short")
            self.cache[g] = (typ, out)
        return self.cache[g]

    def entry(self, lba):
        kind, off = self.index[lba]
        typ = None
        if kind == 3:
            typ = 0 if self.profile == 0 else self.gtab[lba // GROUP][0]
        return kind, typ

    def raw(self, lba):
        """(kind, type, the sector's own bytes): what the file keeps of it, before the check bytes and sync are made."""
        kind, off = self.index[lba]
        if kind == 0:
            return kind, None, bytes(SECTOR)
        if kind == 1:
            if self.profile == 0 and lba < self.d:
                off += SECTOR * (lba % GROUP)
            return kind, None, self.data[off:off + SECTOR]
        if kind == 2:
            if ("a", off) not in self.cache:
                self.cache[("a", off)] = ma.decode(self.data[off:off + CODED_MAX], SECTOR)
            return kind, None, self.cache[("a", off)]
        typ, out = self.group(lba // GROUP)
        i = lba % GROUP
        return kind, typ, out[i * KEPT[typ]:(i + 1) * KEPT[typ]]


@functools.lru_cache(maxsize=4)
def parse(data):
    return Mlcd(data)


def entry(data, lba):
    """(kind, type) of sector lba; the type is None unless the kind is 3."""
    return parse(data).entry(lba)


def view(data, lba):
    """The sector as the hardware reader gives it."""
    m = parse(data)
    if not 0 <= lba < m.n:
        raise MlcdError("past the end")
    kind, typ, b = m.raw(lba)
    if kind != 3:
        return b
    if m.profile == 0:
        return bytes(12) + b + bytes(SECTOR - 2064)
    full = SYNC + b if typ < 3 else b
    return full + bytes(SECTOR - len(full))


def decode(data):
    """The original image."""
    m = parse(data)
    out = []
    for lba in range(m.n):
        kind, typ, b = m.raw(lba)
        out.append(rebuild(typ, b) if kind == 3 else b)
    return b"".join(out)


def info(data):
    m = parse(data)
    kinds, types, size = {k: 0 for k in range(4)}, {t: 0 for t in range(4)}, {k: 0 for k in range(4)}
    for lba in range(m.n):
        kinds[m.index[lba][0]] += 1
    # Bytes: a kind 3 group is its stored bytes, a kind 1 sector 2,352, a block the gap to the next offset (the last
    # is measured by coding it again)
    offs = sorted({off for kind, off in m.index[:m.n] if kind}) + [m.ix]
    for lba in range(m.n):
        kind, off = m.index[lba]
        if kind == 1 and m.profile == 1:
            size[1] += SECTOR
        elif kind == 3 and m.profile == 1 and lba % GROUP == 0:
            size[3] += m.gtab[lba // GROUP][2]
        elif kind == 2:
            nxt = offs[bisect_right(offs, off)]
            size[2] += len(ma.encode(m.raw(lba)[2])) if nxt == m.ix else nxt - off
        elif m.profile == 0 and kind in (1, 3) and (lba % GROUP == 0 or lba == 0):
            size[kind] += offs[bisect_right(offs, off)] - off
    for g in range(-(-m.n // GROUP)):
        if m.index[g * GROUP][0] == 3:
            types[m.entry(g * GROUP)[1]] += 1
    why = None
    if m.profile == 1:
        k3 = [lba for lba in range(m.n) if m.index[lba][0] == 3]
        if not k3 or k3[0] != 0:
            why = "no LZMA group at sector 0"
        elif k3 != list(range(len(k3))) and any(b - a > 1 for a, b in zip(k3, k3[1:])):
            why = f"LZMA sectors are not one run from sector 0 (a gap after {next(a for a, b in zip(k3, k3[1:]) if b - a > 1)})"
        elif any(t for t in (m.entry(g * GROUP)[1] for g in range(-(-m.n // GROUP)) if m.index[g * GROUP][0] == 3)):
            why = "a group of a type other than 0"
        else:
            why = "written by --profile 1, or data not in a prefix"
    return {"profile": m.profile, "sectors": m.n, "kinds": kinds, "types": types, "bytes": size, "file": len(data),
            "why_not_0": why}


def write_checked(image, cue, out, profile=None):
    """encode(), read back and compared, to out; the file replaces out only when it matches."""
    data = encode(image, cue, profile)
    if decode(data) != image:
        raise MlcdError("the file does not read back as the image")
    part = Path(str(out) + ".part")
    part.write_bytes(data)
    os.replace(part, out)
    return data


def main(argv):
    force = None
    if argv[-2:] == ["--profile", "1"]:
        force, argv = 1, argv[:-2]
    if len(argv) == 3 and argv[0] == "encode":
        cue_in, out = Path(argv[1]), Path(argv[2])
        cue = cue_in.read_text(encoding="utf-8")
        m = re.search(r'FILE\s+"([^"]+)"', cue)
        if not m:
            raise MlcdError("no FILE in the CUE")
        image = (cue_in.parent / m.group(1)).read_bytes()
        prof, why = plan(image, cue)
        write_checked(image, cue, out, force)
        print(f"profile {1 if force else prof}" + (f" ({why})" if why and not force else " (forced)" if force else ""))
        out.with_suffix(".cue").write_text(re.sub(r'FILE\s+"[^"]+"', lambda _: f'FILE "{out.name}"', cue, count=1),
                                           encoding="utf-8", newline="\n")
    elif len(argv) == 3 and argv[0] == "decode":
        Path(argv[2]).write_bytes(decode(Path(argv[1]).read_bytes()))
    elif len(argv) == 2 and argv[0] == "info":
        i = info(Path(argv[1]).read_bytes())
        print(f"profile {i['profile']}, {i['sectors']} sectors, {i['file']} bytes"
              + (f"; not profile 0: {i['why_not_0']}" if i["why_not_0"] else ""))
        for k, name in enumerate(("zero", "whole", "audio block", "LZMA group")):
            print(f"  kind {k} {name}: {i['kinds'][k]} sectors, {i['bytes'][k]} bytes")
        for t in range(4):
            print(f"  type {t}: {i['types'][t]} groups")
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except MlcdError as e:
        sys.exit(f"mlcd: {e}")
