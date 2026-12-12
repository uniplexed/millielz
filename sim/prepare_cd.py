# SPDX-License-Identifier: MIT

"""Fills the reader bench's run directory (sim/tb_millielz_cd_apf.sv) from the discs of sim/discs.py and the model.

files.txt        the files the bench loads, one name a line; a script names them by their number
NAME.txt         a script, a line `op a b c d` each:
                   mount F E       mount file F, expect mounted (1) or refused (2)
                   read L E K D    read sector L; E 1 for an error; K is kind * 4 + type; D is_data
                   mntbusy L F E X read L, X clocks later mount F (the read must end with err), expect E
                   failnext N      the Nth host request from now fails
NAME.exp         the bytes of every read that expects no error, as the model gives them
vectors.txt      script wclk hlat mlat opt: the host's clocks a word, its latency (0 to hlat clocks), the memory's (0 to
                 mlat); opt 1 runs only with +minute"""
import pathlib
import random
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "model"))
sys.path.insert(0, str(ROOT / "sim"))
import discs  # noqa: E402
import mlcd  # noqa: E402

S = mlcd.SECTOR
run = pathlib.Path(sys.argv[1])
files, vectors = [], []


def add_file(name, data):
    files.append(name)
    (run / name).write_bytes(data)
    return len(files) - 1


class Script:
    def __init__(self, name, wclk, hlat, mlat, opt=0):
        self.name, self.lines, self.exp = name, [], bytearray()
        vectors.append(f"{name} {wclk} {hlat} {mlat} {opt}")

    def mount(self, f, expect=1):
        self.lines.append(f"mount {f} {expect} 0 0")

    def read(self, data, lba, ok=True, view=None):
        """data: the intact file's bytes (for what the sector should be); ok False expects an error."""
        if not ok:
            self.lines.append(f"read {lba} 1 0 0")
            return
        m = mlcd.parse(data)
        kind, typ = m.entry(lba)
        isd = int(kind == 3 or (m.profile == 0 and lba < m.d))
        self.lines.append(f"read {lba} 0 {kind * 4 + (typ or 0)} {isd}")
        self.exp += mlcd.view(data, lba)

    def other(self, line):
        self.lines.append(line)

    def close(self):
        (run / f"{self.name}.txt").write_text("\n".join(self.lines) + "\nend 0 0 0 0\n")
        (run / f"{self.name}.exp").write_bytes(bytes(self.exp) or b"\0")


def lbas_of(m):
    """The sectors a disc's script reads: all of a small disc, the edges and a sample of a big one."""
    n = m.n
    if n <= 100:
        return list(range(n))
    r = random.Random(n)
    return sorted(set(list(range(21)) + list(range(n - 45, n)) + [r.randrange(21, n - 45) for _ in range(12)]))


all_discs = discs.discs()
data = {d.name: mlcd.encode(d.image, d.cue) for d in all_discs}
fid = {n: add_file(f"{n}.mlcd", b) for n, b in data.items()}
for name in discs.P0:                                     # the discs of profile 0, in the general form
    d = [x for x in all_discs if x.name == name][0]
    data[f"{name}_p1"] = mlcd.encode(d.image, d.cue, profile=1)
    fid[f"{name}_p1"] = add_file(f"{name}_p1.mlcd", data[f"{name}_p1"])
img2, cue2 = discs.build(99, [("MODE1", 37, "mix"), ("AUDIO", 50, "mixed")])
data["data_audio2"] = mlcd.encode(img2, cue2, profile=1)
fid["data_audio2"] = add_file("data_audio2.mlcd", data["data_audio2"])
fid["notmlcd"] = add_file("notmlcd.mlcd", random.Random(4).randbytes(4096))
fid["badprof"] = add_file("badprof.mlcd", data["n17"][:3] + b"\2" + data["n17"][4:])
fid["byte16"] = add_file("byte16.mlcd", data["n17"][:16] + b"\1" + data["n17"][17:])      # byte 16 is not read
fid["short"] = add_file("short.mlcd", data["n17"][:100])
order = [d.name for d in all_discs] + [f"{n}_p1" for n in discs.P0]

# ---- Every disc in order, backwards, and at random ----
seq = Script("seq", 30, 40, 3)
seq.mount(fid["notmlcd"], 2)
seq.mount(fid["badprof"], 2)
seq.mount(fid["short"], 2)
seq.mount(fid["byte16"])
for lba in (0, 5, 16):
    seq.read(data["n17"], lba)
for name in order:
    d, m = data[name], mlcd.parse(data[name])
    seq.mount(fid[name])
    for lba in lbas_of(m):
        seq.read(d, lba)
    seq.read(d, m.n, ok=False)
    seq.read(d, m.n + 5, ok=False)
seq.read(data["n1"], 0xFFFFFF, ok=False)
seq.close()

back = Script("back", 30, 0, 0)
for name in order:
    d, m = data[name], mlcd.parse(data[name])
    if m.n <= 100:
        back.mount(fid[name])
        for lba in reversed(range(m.n)):
            back.read(d, lba)
back.close()

rnd = Script("rand", 30, 2000, 8)
r = random.Random(11)
for name in order:
    d, m = data[name], mlcd.parse(data[name])
    rnd.mount(fid[name])
    pool = lbas_of(m)
    for _ in range(40 if m.n <= 100 else 24):
        rnd.read(d, r.choice(pool))
rnd.close()

# ---- A Pocket's pace: 20 ms of latency, a word every 88 clocks ----
lat = Script("lat", 88, 960000, 3)
for name in ("a17", "data_audio"):
    d, m = data[name], mlcd.parse(data[name])
    lat.mount(fid[name])
    for lba in (0, 3, 16, 20, 40, 60, m.n - 1) if m.n > 20 else (0, 5, 16):
        lat.read(d, lba)
lat.close()

# ---- Mounts, errors and damage ----
sp = Script("special", 30, 20, 4)
A, A2, B = data["data_audio_p1"], data["data_audio2"], data["audio_data_audio"]
mA = mlcd.parse(A)
kinds = {k: next(i for i in range(mA.n) if mA.entry(i)[0] == k) for k in (0, 1, 2, 3)}
# the window and the tables are dropped on a mount
sp.mount(fid["data_audio_p1"])
for lba in (5, kinds[2], 20):
    sp.read(A, lba)
sp.mount(fid["data_audio2"])
for lba in (5, kinds[2], 20, 36):
    sp.read(A2, lba)
sp.mount(fid["data_audio2"])
sp.read(A2, 5)
# a mount while a read is going on ends it with err
for lba, xs in ((5, (1, 40, 5000, 20000, 100000, 270000)), (kinds[2], (1, 40, 5000)), (kinds[1], (1, 40, 5000))):
    for x in xs:
        sp.mount(fid["data_audio_p1"])
        sp.exp += mlcd.view(A, lba)                      # the bytes of the read that is cut short
        sp.other(f"mntbusy {lba} {fid['audio_data_audio']} 1 {x}")
        for q in (3, 50):
            sp.read(B, q)
        sp.mount(fid["data_audio_p1"])
# host failures: the index, the group table, the window; and the header
sp.mount(fid["data_audio_p1"])
for nth in (1, 2, 2):
    sp.other(f"failnext {nth} 0 0 0")
    sp.read(A, 5, ok=False)
sp.read(A, 5)
sp.other("failnext 1 0 0 0")
sp.mount(fid["data_audio_p1"], 2)
sp.mount(fid["data_audio_p1"])
sp.read(A, 5)


def damaged(name, edit, reads):
    """A copy of A edited by edit(bytes) and the reads to try on it: (lba, ok) in turn."""
    f = bytearray(A)
    edit(f)
    fid[name] = add_file(f"{name}.mlcd", bytes(f))
    sp.mount(fid[name])
    for lba, ok in reads:
        sp.read(A, lba, ok)


gt = mA.gx
ent = lambda g: mA.gx + 4 * g                                                  # noqa: E731
off0, st0 = mA.index[0][1], mA.gtab[0][2]
off1, st1 = mA.index[16][1], mA.gtab[1][2]


def stream_ff(f):
    f[off0 + 5:off0 + st0] = b"\xff" * (st0 - 5)


def stream_cut(f):
    f[off1 + st1 // 2:off1 + st1] = bytes(st1 - st1 // 2)


damaged("dam_stream", lambda f: (stream_ff(f), stream_cut(f)),
        [(3, False), (5, False), (20, False), (3, False), (36, True), (kinds[2], True), (31, False), (0, False)])
damaged("dam_type", lambda f: (f.__setitem__(slice(ent(0), ent(0) + 4), (5 << 28 | st0).to_bytes(4, "big")),
                               f.__setitem__(slice(ent(1), ent(1) + 4), (0).to_bytes(4, "big"))),
        [(3, False), (20, False), (36, True)])
damaged("dam_stored", lambda f: (f.__setitem__(slice(ent(0), ent(0) + 4), (40000).to_bytes(4, "big")),
                                 f.__setitem__(slice(ent(1), ent(1) + 4), (st1 // 2).to_bytes(4, "big"))),
        [(3, False), (20, False), (36, True)])
damaged("dam_offset", lambda f: [f.__setitem__(slice(mA.ix + 4 * i, mA.ix + 4 * i + 4), (3 << 30 | 1 << 29).to_bytes(4, "big"))
                                 for i in range(16)],
        [(3, False), (3, False), (20, True)])
sp.mount(fid["data_audio_p1"])
sp.read(A, 5)
sp.close()

# ---- A minute of audio: 4,500 coded sectors ----
img, cue = discs.build(7, [("AUDIO", 4500, "music")])
mf = mlcd.encode(img, cue)
fm = add_file("minute.mlcd", mf)
mn = Script("minute", 88, 3000, 3, 1)
mn.mount(fm)
for lba in range(4500):
    mn.read(mf, lba)
mn.close()

(run / "files.txt").write_text("\n".join(files) + "\n")
(run / "vectors.txt").write_text("\n".join(vectors) + "\n")
