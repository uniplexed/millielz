# The formats

This page is for someone writing a tool that makes MillieLZ data, or a decoder of their own. It gives every field of the
three formats: the data stream, the CD audio block and the `.mlcd` file. With it and the models in `model/` you can
write files that the modules in `rtl/` read. For the modules' ports see [integration.md](integration.md).

## Data: LZMA with fixed settings

The data is raw LZMA1, which liblzma calls `FORMAT_RAW` with `FILTER_LZMA1`, always with these settings:

| Setting | Value |
|---|---|
| `lc`, `lp`, `pb` | 0, 0, 0 |
| `dict_size` | 4,096 |
| Header, sizes, checksum | none |
| End mark | not needed; one after the last byte is ignored |

As in any LZMA stream, the first five bytes start the range coder. The stream does not say how long the data is, so keep
the size somewhere else in your file.

### Making a stream

Python's standard library can do it:

```python
import lzma

FILTERS = [{"id": lzma.FILTER_LZMA1, "dict_size": 4096, "lc": 0, "lp": 0, "pb": 0,
            "mode": lzma.MODE_NORMAL, "mf": lzma.MF_BT4, "nice_len": 273}]
stream = lzma.compress(data, format=lzma.FORMAT_RAW, filters=FILTERS)
```

The last three options set how hard it searches for matches and can be anything. Any other LZMA coder works as well if it
keeps to the table. Two coders may produce different streams from the same data, and both will decode correctly.

`millielz.sv` can also compress. It searches less than a PC does, so its streams come out larger. A save state of The King
of Fighters '99 ended at 38.9% of its size. liblzma reads those streams too.

### One stream or many

If the data is read once from beginning to end, like ROMs copied to memory before a game starts, use one long stream. That
gives the best compression.

To jump around in the data, cut it into groups, make each one its own stream and keep an index of where they start. Every
group begins with an empty dictionary, so very small groups compress worse. NeoMillieCD settled on 32,832 bytes, which is
16 sectors of a CD.

Some pieces will not get smaller at all. Store those uncompressed and mark them in your index.

## CD audio: one sector at a time

Each block is one sector of 2,352 bytes, or 588 frames of two signed 16-bit samples with the left one first. No block needs
the one before it, so playback can start at any sector.

Blocks are made of 16-bit little-endian words, read from the lowest bit up:

| Field | Bits |
|---|---|
| Stereo mode: 0 left and right, 1 left and side, 2 side and right | 2 |
| Channel 0: predictor order, 0 to 3 | 2 |
| Channel 0: Rice parameter `k` | 4 |
| Channel 0: first sample | 16 |
| Channel 1: order, `k`, first sample | 22 |
| The other 587 frames: a residual for channel 0, then one for channel 1 | varies |
| Padding to a whole word | 0 to 15 |

Side is left minus right. With order 0 the residual is the sample itself, and with order 1 it is the difference from the
sample before. Order 2 takes the difference of those differences, and order 3 does it once more. All of it is modulo 2^16.
The first samples of a block use a lower order until there are enough of them to go on.

To write a residual `r`, turn it into `u = 2r`, or `u = -2r - 1` if it is negative. Write `u >> k` ones, a zero, and the
low `k` bits of `u`. If `u >> k` would be 24 or more, write 24 ones and then all 16 bits of `u`.

Silent sectors and sectors that do not get smaller are not written as blocks, so your index has to mark them. The first
kind takes no bytes and the second is stored whole. You can tell them by the length `encode()` in
`model/millielz_audio.py` returns: 0 for silence, and 2,352 for a sector to store whole.

## A CD in one file: `.mlcd`

An `.mlcd` holds a CD image of 2,352-byte sectors, and any sector can be read without reading the ones before it. It
converts back into exactly the same image. `model/mlcd.py` writes and reads it, and [design/mlcd.md](design/mlcd.md) has
the reasons behind the format.

Integers are big-endian. Below, n is the number of sectors, and group g is the 16 sectors from 16g to 16g + 15.

| Bytes | Field |
|---|---|
| 0-2 | `MLZ` |
| 3 | The profile: 0 or 1. A reader refuses any other |
| 4-7 | n |
| 8-11 | ix, the byte offset of the index, a multiple of 2,048 and under 2^30 |
| 12-15 | Profile 0: d, the number of data sectors, 1 to n. Profile 1: 0 |
| 16-19 | 0 |
| 20-23 | Profile 1: gx, the byte offset of the group table, a multiple of 2,048. Profile 0: 0 |
| 24-2,047 | 0 |

The data follows from byte 2,048. The index is 512 * ceil(n / 512) words of {kind[31:30], offset[29:0]}, one a sector and
0 from n on. The file ends with 37,632 zero bytes.

| Kind | The sector is | Offset |
|---|---|---|
| 0 | 2,352 zeros | 0 |
| 1 | stored whole | of its 2,352 bytes |
| 2 | a CD audio block, at most 2,272 bytes | of the block |
| 3 | part of an LZMA group | of the group's stream, the same for all its sectors |

All the sectors of a group are of kind 3 or none is. A stream decodes to 16 * L bytes, where L is what the group's type
keeps of each sector:

| Type | Keeps | L | For |
|---|---|---|---|
| 0 | bytes 12 to 2,063: header and user data | 2,052 | Mode 1 |
| 1 | bytes 12 to 2,071: header, subheader and user data | 2,060 | Mode 2 Form 1 |
| 2 | bytes 12 to 2,351 | 2,340 | Mode 2 Form 2, and data whose check bytes are not the standard ones |
| 3 | all | 2,352 | data without the standard sync pattern |

Types 0 and 1 leave out the sync pattern and the error correction (EDC and ECC, as in ECMA-130). They are only used when
those bytes are the standard ones, which the model can work out again.

### Profile 0: Neo Geo CD

This is what NeoMillieCD reads. Sectors 0 to d - 1 are Mode 1 data and the rest are audio. Each data group is one LZMA
stream of type 0 and at most 24,624 bytes. A group that does not fit in that, or that has a sector with non-standard check
bytes, is stored whole. Then its 16 index entries all hold the group's offset, and sector i is 2,352 * i bytes further on.
There is no group table.

### Profile 1: any disc

Data and audio can come in any order. After the index there is a group table of 512 * ceil(g / 512) words for g groups. Each
word is {type[31:28], 0[27:16], stored bytes[15:0]}, or 0 for a group with no sector of kind 3. A stream takes at most 37,631
bytes. If a group has both data and audio, its sectors are stored one by one.

`encode` writes profile 0 when the disc has that shape and profile 1 when it does not; `--profile 1` forces the general
form. It needs the CUE, because the image does not say which sectors are data.
