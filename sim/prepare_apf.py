# SPDX-License-Identifier: MIT

"""Fills the run directory of tb_millielz_apf with synthetic streams. vectors.txt has one line per vector:
  name cfg excl wclk hlat mlat off stored length kind
cfg D runs it with the default ring, T with the tiny one, B with both; excl 1 gives the memory to the output too; wclk is
clocks of clk per host word (88 at the Pocket), hlat the host's latency before a piece, mlat the memory's worst latency;
kind ok compares every byte against name.exp, zero expects length zero bytes, err expects err. name.bin is the slot's
file: off bytes of junk, the stream, its zero padding to 512, then junk again, as the next region would be."""
import pathlib
import random
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "model"))
from millielz import pc_encode  # noqa: E402

run = pathlib.Path(sys.argv[1])
rnd = random.Random(2027)
vec = []


def pad(n):
    return -n % 512


def noise(n):
    return rnd.randbytes(n)


def text(n, period=9000):
    block = noise(period)
    return (block * (n // period + 1))[:n]


def mix(n):
    out = bytearray()
    while len(out) < n:
        k = rnd.randrange(1, 4)
        if k == 1:
            out += noise(rnd.randrange(1, 3000))
        elif k == 2:
            out += bytes(rnd.randrange(1, 4000))
        else:
            b = noise(rnd.randrange(3, 40))
            out += b * rnd.randrange(2, 60)
    return bytes(out[:n])


def add(name, cfg, excl, wclk, hlat, mlat, data=None, stream=None, off=512, stored=None, length=None, kind="ok",
        junk=b"\xA5" * 1500, cut=0):
    stream = pc_encode(data) if stream is None else stream
    f = noise(off) + stream + bytes(pad(len(stream))) + junk
    if cut:
        f = f[:-cut]
    (run / f"{name}.bin").write_bytes(f)
    if data is not None and kind == "ok":
        (run / f"{name}.exp").write_bytes(data)
    vec.append(f"{name} {cfg} {excl} {wclk} {hlat} {mlat} {off} {len(stream) if stored is None else stored} "
               f"{len(data) if length is None else length} {kind}")


# streams of 0, 1 and 511 to 513 bytes: noise that the coder leaves at about its size, searched for the exact length
add("s0", "B", 0, 88, 100, 4, data=b"", stream=b"", off=0)
add("s0x", "B", 1, 88, 100, 4, data=b"", stream=b"", off=0)
d1 = b"\x5a"
add("s1", "B", 0, 88, 100, 4, data=d1)
add("s1x", "B", 1, 88, 100, 4, data=d1)
for target in (511, 512, 513):
    n = target - 8
    while True:
        d = noise(n)
        if len(pc_encode(d)) == target:
            break
        n += 1 if len(pc_encode(d)) < target else -1
    add(f"s{target}", "B", 0, 88, 100, 4, data=d)
    add(f"s{target}x", "B", 1, 88, 100, 4, data=d)
    if target == 512:
        d512 = d
# a stream of exactly 512 bytes with junk straight after it: the engine must see zeros, not the junk
add("s512j", "B", 0, 88, 100, 4, data=d512, junk=b"\xFF" * 3000)
# noise, the mix, a stream that compresses 100 to 1
add("noise", "B", 0, 88, 3000, 8, data=noise(200_000))
add("noisex", "B", 1, 88, 3000, 8, data=noise(200_000))
m = mix(300_000)
add("mix", "B", 0, 88, 100, 12, data=m)
add("mixx", "B", 1, 88, 100, 12, data=m)
add("mixfast", "B", 0, 30, 0, 0, data=m)
add("mixslow", "B", 0, 88, 100, 40, data=m)
r100 = text(1_500_000, 128)
assert len(r100) / len(pc_encode(r100)) > 100, len(r100) / len(pc_encode(r100))
add("r100", "D", 0, 88, 100, 4, data=r100)
add("r100x", "D", 1, 88, 100, 4, data=r100)
add("r100t", "T", 0, 88, 100, 4, data=r100[:200_000])
# longer than the ring: 5 MB decoded, 3 MB stored (the tiny ring wraps on the mix)
big = noise(1_800_000) + mix(1_500_000) + text(1_700_000, 5000)
bs = pc_encode(big)
print("big", len(big), len(bs))
add("big", "D", 0, 88, 100, 4, data=big, stream=bs)
add("bigx", "D", 1, 88, 100, 4, data=big, stream=bs)
# the host's latency, 0 to 20 ms (1.5M clocks), and a slow memory
add("lat", "T", 0, 88, 1_500_000, 30, data=m[:100_000])
add("latx", "T", 1, 88, 1_500_000, 30, data=m[:100_000])
# length past 2^24: 17 MB of zeros, in a few KB
z = bytes(17_000_000)
add("zero17m", "D", 0, 88, 100, 4, data=z, kind="zero")
(run / "zero17m.exp").unlink(missing_ok=True)
# failures (a vector named failrd gets an error on its second read, so it runs with the small pieces); the file is cut inside the stream; a stored size too small; not a stream; the host never
# writes a word of a piece (stored larger than the file)
add("failrd", "T", 0, 88, 100, 4, data=m, kind="err")
add("failrdx", "T", 1, 88, 100, 4, data=m, kind="err")
add("cutfile", "B", 0, 88, 100, 4, data=m, kind="err", junk=b"", cut=len(pc_encode(m)) // 2 + pad(len(pc_encode(m))))
add("short", "B", 0, 88, 100, 4, data=m, kind="err", stored=len(pc_encode(m)) // 2)
add("junk", "B", 0, 88, 100, 4, stream=noise(5000), data=None, length=400_000, kind="err")
(run / "vectors.txt").write_text("\n".join(vec) + "\n")
