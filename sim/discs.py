# SPDX-License-Identifier: MIT

"""The synthetic discs of docs/design/mlcd.md, and the model's self-test:

    python sim/discs.py --selftest

discs() makes them from a fixed seed, every sector with its own EDC and ECC. The bench's prepare script uses them too."""
import os
import pathlib
import random
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "model"))
import millielz_audio as ma  # noqa: E402
import mlcd  # noqa: E402

S = mlcd.SECTOR
WORDS = [b"neo", b"geo", b"MVS", b"AES", b"sprite", b"fix", b"palette", b"z80", b"68000", b"ADPCM"]


def bcd(v):
    return (v // 10) << 4 | v % 10


def header(lba, mode):
    t = lba + 150
    return bytes([bcd(t // 4500), bcd(t // 75 % 60), bcd(t % 75), mode])


def user(rnd, n, style):
    """n bytes of user data: 'text' shrinks well, 'noise' does not."""
    if style == "noise":
        return rnd.randbytes(n)
    out = bytearray()
    while len(out) < n:
        out += rnd.choice(WORDS) + bytes([rnd.randrange(4)]) * rnd.randrange(1, 6)
    return bytes(out[:n])


def sector(rnd, lba, mode, style):
    """A data sector with standard sync, EDC and ECC. mode: 1, 'f1' or 'f2' (Mode 2 forms)."""
    if mode == 1:
        return mlcd.rebuild(0, header(lba, 1) + user(rnd, 2048, style))
    sub = bytes([0, 0, 8 if mode == "f1" else 0x20, 0]) * 2
    if mode == "f1":
        return mlcd.rebuild(1, header(lba, 2) + sub + user(rnd, 2048, style))
    return mlcd.rebuild(2, header(lba, 2) + sub + user(rnd, 2324, style) + rnd.randbytes(4))


AUDIO = ma.test_sectors()


def audio(rnd, lba, style, fixed=None):
    """An audio sector: 'music' (coded), 'silence', 'noise' (stored whole), 'mixed', 'sparse'."""
    if style == "mixed":
        style = ("music", "music", "silence", "noise")[lba % 4]
    if style == "sparse":
        style = "music" if lba % 997 == 0 else "silence"
    if style == "silence":
        return bytes(S)
    if style == "noise":
        return rnd.randbytes(S)
    return AUDIO[lba % len(AUDIO)]


def build(seed, tracks):
    """(image, cue) from tracks of (type, sectors, style); type MODE1, MODE2 (F1 and F2 by sector), F1, F2 or AUDIO.
    A style 'mix' makes every third group noise."""
    rnd = random.Random(seed)
    img, cue = bytearray(), ['FILE "disc.bin" BINARY']
    for i, (kind, count, style) in enumerate(tracks):
        lba = len(img) // S
        cue += [f"  TRACK {i + 1:02d} " + ("AUDIO" if kind == "AUDIO" else "MODE1/2352" if kind == "MODE1" else "MODE2/2352"),
                f"    INDEX 01 {lba // 4500:02d}:{lba // 75 % 60:02d}:{lba % 75:02d}"]
        for _ in range(count):
            lba = len(img) // S
            if kind == "AUDIO":
                img += audio(rnd, lba, style)
                continue
            if style == "silence":
                img += bytes(S)
                continue
            st = "noise" if style == "mix" and lba // 16 % 3 == 2 else "text" if style == "mix" else style
            mode = rnd.choice(("f1", "f2")) if kind == "MODE2" else 1 if kind == "MODE1" else kind.lower()
            img += sector(rnd, lba, mode, st)
    return bytes(img), "\n".join(cue) + "\n"


P0 = {"data_audio": 37, "bad_ecc": 48, "silence": 16, "n1": 1, "n15": 15, "n16": 16, "n17": 17,
      "neomillie": 40}


class Disc:
    def __init__(self, name, image, cue, profile0=0):
        self.name, self.image, self.cue, self.profile0 = name, image, cue, P0.get(name, 0)


def discs():
    """Every disc of the spec. P0 names the discs that fit profile 0 and their data sectors."""
    out = []

    def add(name, tracks, seed=1, mutate=None, profile0=0):
        img, cue = build(seed, tracks)
        if mutate:
            img = bytearray(img)
            mutate(img)
            img = bytes(img)
        out.append(Disc(name, img, cue, profile0))

    def flip(lba, at):
        def f(img):
            img[lba * S + at] ^= 0x40
        return f

    def nosync(lba):
        def f(img):
            img[lba * S:(lba + 1) * S] = random.Random(5).randbytes(S)
        return f

    add("data_audio", [("MODE1", 37, "mix"), ("AUDIO", 50, "mixed")])
    add("audio_data_audio", [("AUDIO", 20, "mixed"), ("MODE1", 45, "text"), ("AUDIO", 30, "music")])
    add("three_data", [("AUDIO", 10, "music"), ("MODE1", 17, "text"), ("F1", 33, "text"), ("MODE1", 14, "text"),
                       ("AUDIO", 9, "music")])
    add("mode2_mixed", [("F1", 16, "text"), ("MODE2", 40, "text"), ("F2", 16, "text")])
    add("bad_ecc", [("MODE1", 48, "text")], mutate=flip(20, 2300))
    add("no_sync", [("MODE1", 48, "text")], mutate=nosync(33))
    add("silence", [("MODE1", 16, "silence"), ("AUDIO", 20, "silence")], seed=2)
    add("track_change", [("MODE1", 20, "text"), ("AUDIO", 20, "music"), ("MODE1", 8, "text")])
    for n in (1, 15, 16, 17):
        add(f"n{n}", [("MODE1", n, "text")])
    add("a17", [("AUDIO", 17, "mixed")])
    for n in (8191, 8193):
        add(f"n{n}", [("MODE1", 21, "text"), ("AUDIO", n - 38, "sparse"), ("MODE1", 17, "text")])

    add("neomillie", [("MODE1", 40, "mix"), ("AUDIO", 30, "mixed")])
    add("p0_miss", [("MODE1", 40, "mix"), ("AUDIO", 30, "mixed"), ("MODE1", 1, "text")])
    return out


# ---- The self-test ----

def expected_view(d, img, lba):
    """What a reader gives for lba, from the original image and the coder's entry for it (kind and type), nothing else."""
    sec = img[lba * S:(lba + 1) * S]
    kind, typ = mlcd.entry(d, lba)
    if kind == 3 and d[3] == 0:
        return bytes(12) + sec[12:2064] + bytes(S - 2064)
    if kind == 3 and typ < 2:
        return sec[:(2064, 2072)[typ]] + bytes(S - (2064, 2072)[typ])
    return sec


def selftest():
    kinds_seen, types_seen = set(), set()
    for disc in discs():
        n = len(disc.image) // S
        d = mlcd.encode(disc.image, disc.cue)
        assert mlcd.decode(d) == disc.image, disc.name
        info = mlcd.info(d)
        want_p = 0 if disc.profile0 else 1
        assert info["profile"] == want_p and info["sectors"] == n and sum(info["kinds"].values()) == n, (disc.name, info)
        assert (info["why_not_0"] is None) == (want_p == 0), (disc.name, info)
        assert mlcd.plan(disc.image, disc.cue)[0] == want_p
        for lba in range(n):
            assert mlcd.view(d, lba) == expected_view(d, disc.image, lba), (disc.name, lba)
            kind, typ = mlcd.entry(d, lba)
            kinds_seen.add(kind)
            types_seen.add(typ)
        # the same disc in the general form reads the same, apart from the 12 bytes in front of a data sector
        d1 = mlcd.encode(disc.image, disc.cue, profile=1)
        assert mlcd.info(d1)["profile"] == 1 and mlcd.decode(d1) == disc.image, disc.name
        for lba in range(n):
            a, b = mlcd.view(d, lba), mlcd.view(d1, lba)
            assert a == b or (want_p == 0 and a[12:2064] == b[12:2064]), (disc.name, "profile 1", lba)
            assert mlcd.view(d1, lba) == expected_view(d1, disc.image, lba), (disc.name, "profile 1", lba)
            types_seen.add(mlcd.entry(d1, lba)[1])
        info1 = mlcd.info(d1)
        types = {t: c for t, c in info1["types"].items() if c}
        want = {"data_audio": {0: 2}, "bad_ecc": {0: 2, 2: 1}, "no_sync": {0: 2, 3: 1},
                "n8191": {0: 2}, "n17": {0: 2}, "silence": {}}.get(disc.name)
        if want is not None:
            assert types == want, (disc.name, types)
        if disc.name == "three_data":
            assert info1["types"][1] >= 1, info1        # a whole group of Mode 2 Form 1
        if disc.name == "mode2_mixed":
            assert info1["types"][1] == 1 and info1["types"][2] >= 2, info1
        if want_p == 0:
            assert d == mlcd.encode_profile0(disc.image, disc.profile0), disc.name
            assert {mlcd.entry(d, lba)[0] for lba in range(disc.profile0)} <= {1, 3}
    p0 = [x for x in discs() if x.name == "neomillie"][0]
    kinds0 = {mlcd.entry(mlcd.encode(p0.image, p0.cue), lba)[0] for lba in range(len(p0.image) // S)}
    assert {1, 3} <= kinds0, kinds0                        # a group stored whole, and one as a stream
    by = {x.name: x for x in discs()}
    assert mlcd.plan(by["p0_miss"].image, by["p0_miss"].cue) == (1, "sector 70 is data after audio")
    assert mlcd.plan(by["mode2_mixed"].image, by["mode2_mixed"].cue) == (1, "sector 0 is not Mode 1")
    assert mlcd.plan(by["no_sync"].image, by["no_sync"].cue) == (1, "sector 33 is not Mode 1")
    # Mode 1 with a wrong check byte, and all zeros, keep the disc in profile 0
    assert mlcd.plan(by["bad_ecc"].image, by["bad_ecc"].cue)[0] == 0 and mlcd.plan(by["silence"].image, by["silence"].cue)[0] == 0
    ref_check([x for x in discs() if x.profile0])
    mlcd_kinds = {mlcd.entry(mlcd.encode(x.image, x.cue, profile=1), lba)[0] for x in discs()[:4] for lba in range(30)}
    kinds_seen |= mlcd_kinds
    assert kinds_seen == {0, 1, 2, 3} and types_seen >= {0, 1, 2, 3}, (kinds_seen, types_seen)
    refusals(discs())
    cli(discs()[0])
    cli(discs()[1])
    print(f"mlcd: {len(discs())} discs come back equal; kinds {sorted(kinds_seen)}")


def ref_check(p0_discs):
    """Optional: NeoMillie's own check() and read() accept the profile 0 files. Runs when NEOMILLIE_CDCONV_TOOLS names
    the tools folder of a NeoMillie checkout."""
    tools = os.environ.get("NEOMILLIE_CDCONV_TOOLS")
    if not tools:
        print("mlcd: check against NeoMillie's tools/cdconv skipped (set NEOMILLIE_CDCONV_TOOLS to its tools folder)")
        return
    import tempfile
    sys.path.insert(0, tools)
    from cdconv import mlcd as ref
    with tempfile.TemporaryDirectory() as t:
        t = pathlib.Path(t)
        for disc in p0_discs:
            f = mlcd.encode(disc.image, disc.cue)
            (t / "x.bin").write_bytes(disc.image)
            (t / "x.mlcd").write_bytes(f)
            ref.check(t / "x.mlcd", t / "x.bin")
            cache = {}
            assert all(ref.read(f, i, cache) == mlcd.view(f, i) for i in range(len(disc.image) // S)), disc.name
    print(f"mlcd: NeoMillie's check() and read() accept {len(p0_discs)} profile 0 discs")


def cli(disc):
    """The command line: encode, info and decode through files."""
    import tempfile
    with tempfile.TemporaryDirectory() as t:
        t = pathlib.Path(t)
        (t / "disc.bin").write_bytes(disc.image)
        (t / "disc.cue").write_text(disc.cue)
        mlcd.main(["encode", str(t / "disc.cue"), str(t / "out.mlcd")])
        assert not (t / "out.mlcd.part").exists() and 'FILE "out.mlcd"' in (t / "out.cue").read_text()
        mlcd.main(["info", str(t / "out.mlcd")])
        mlcd.main(["decode", str(t / "out.mlcd"), str(t / "back.bin")])
        assert (t / "back.bin").read_bytes() == disc.image


def refusals(all_discs):
    """Cut files and altered headers, indexes and tables must be refused; padding and the like must not pass."""
    by = {x.name: x for x in all_discs}
    d = mlcd.encode(by["audio_data_audio"].image, by["audio_data_audio"].cue)
    p0 = mlcd.encode(by["neomillie"].image, by["neomillie"].cue)
    assert p0[3] == 0 and d[3] == 1
    ix, gx = int.from_bytes(d[8:12], "big"), int.from_bytes(d[20:24], "big")
    n = int.from_bytes(d[4:8], "big")

    def word(f, at, v):
        f = bytearray(f)
        f[at:at + 4] = v.to_bytes(4, "big")
        return bytes(f)

    def byte(f, at, v):
        f = bytearray(f)
        f[at] = v
        return bytes(f)

    kind3 = next(i for i in range(n) if mlcd.entry(d, i)[0] == 3)
    kind1 = next(i for i in range(n) if mlcd.entry(d, i)[0] == 1)
    kind0 = next(i for i in range(n) if mlcd.entry(d, i)[0] == 0)
    e3 = int.from_bytes(d[ix + 4 * kind3:ix + 4 * kind3 + 4], "big")
    g3 = kind3 // 16
    gt = int.from_bytes(d[gx + 4 * g3:gx + 4 * g3 + 4], "big")
    bad = {
        "magic": byte(d, 0, 0x4E),
        "profile 2": byte(d, 3, 2), "profile 0 for a profile 1 file": byte(d, 3, 0), "byte 16": byte(d, 16, 1),
        "byte 16 of profile 0": byte(p0, 16, 1),
        "reserved 17": byte(d, 17, 1), "reserved 19": byte(d, 19, 1), "reserved 24": byte(d, 24, 1),
        "reserved 2047": byte(d, 2047, 1), "d of profile 1": word(d, 12, 3),
        "n zero": word(d, 4, 0), "n huge": word(d, 4, 1 << 24), "n more than the index holds": word(d, 4, n + 512),
        "ix misaligned": word(d, 8, ix + 4), "ix past the file": word(d, 8, len(d)), "ix 2^30": word(d, 8, 1 << 30),
        "ix low": word(d, 8, 2048), "gx misaligned": word(d, 20, gx + 4), "gx past the file": word(d, 20, len(d)),
        "gx zero": word(d, 20, 0), "gx on the index": word(d, 20, ix),
        "kind 0 with an offset": word(d, ix + 4 * kind0, 5),
        "offset past ix": word(d, ix + 4 * kind1, 1 << 30 | ix),
        "offset in the header": word(d, ix + 4 * kind1, 1 << 30 | 100),
        "kind 3 offset differs in the group": word(d, ix + 4 * kind3, e3 + 8),
        "kind 3 beside kind 1": word(d, ix + 4 * kind3, 1 << 30 | (e3 & ((1 << 30) - 1))),
        "entry past n": word(d, ix + 4 * n, 1 << 30 | 4096),
        "type 5": word(d, gx + 4 * g3, 5 << 28 | gt & 0xFFFF), "type 15": word(d, gx + 4 * g3, 15 << 28 | gt & 0xFFFF),
        "type bits 27-16": word(d, gx + 4 * g3, gt | 1 << 16), "stored 0": word(d, gx + 4 * g3, gt & ~0xFFFF),
        "stored 37632": word(d, gx + 4 * g3, gt & ~0xFFFF | 37632),
        "table of a group with no kind 3": word(d, gx + 4 * (n // 16 + 1), 1),
        "table past the groups": word(d, gx + 4 * (-(-n // 16)), 1),
        "profile 1 for a profile 0 file": byte(p0, 3, 1), "d zero": word(p0, 12, 0), "d past n": word(p0, 12, 1 << 20),
        "p0 reserved 20": byte(p0, 20, 1),
        "tail not zero": byte(d, len(d) - 1, 1), "extra byte": d + b"\0", "p0 extra byte": p0 + b"\0",
    }
    for cut in (0, 100, 2047, 2048, ix, ix + 100, len(d) // 2, len(d) - 37632, len(d) - 1):
        bad[f"cut at {cut}"] = d[:cut]
    for cut in (2047, len(p0) - 1, len(p0) - 37632):
        bad[f"p0 cut at {cut}"] = p0[:cut]
    survivors = []
    for name, f in bad.items():
        try:
            mlcd.decode(f)
        except mlcd.MlcdError:
            continue
        survivors.append(name)
    assert not survivors, f"not refused: {survivors}"
    # A bad LZMA stream is an error, not a wrong image
    f = bytearray(d)
    off, stored = e3 & ((1 << 30) - 1), gt & 0xFFFF
    f[off:off + stored] = b"\xff" * stored
    try:
        mlcd.decode(bytes(f))
        raise AssertionError("a stream of 0xFF decoded")
    except mlcd.MlcdError:
        pass


if __name__ == "__main__":
    if sys.argv[1:] != ["--selftest"]:
        sys.exit(__doc__)
    selftest()
