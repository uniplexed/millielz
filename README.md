<p align="center"><img src="docs/logo/millielz.svg" alt="Millie, a dog, with a zipped folder" width="160"></p>

# MillieLZ

MillieLZ is a lossless compression format for FPGA cores. It was designed for the Analogue Pocket, where logic and internal
memory are scarce, so the decompressor is small. The core decodes the files itself, with no processor next to the FPGA.

Nothing in it depends on the Pocket. It is plain SystemVerilog with one clock and simple byte ports, so it should work on
other boards and FPGAs too, though the Pocket's Cyclone V is the only one we have tried. A Python model makes and reads the
same data on a computer.

It comes from [NeoMillie](https://github.com/uniplexed/neomillie), the Neo Geo cores for the Pocket. They use `.mlz` for a
file read from start to end, such as a cartridge game, and `.mlcd` for a CD, whose sectors are read in any order. How an
`.mlz` is arranged is up to each core. The `.mlcd` is described here, and works for CDs of other systems too.

## Data only, or data and CD audio

| You have | Use | What it does |
|---|---|---|
| Only data: ROMs, save states, level data, tables | `millielz.sv` | Compresses and decompresses with LZMA, using the settings in [docs/format.md](docs/format.md) |
| A CD with data and music | `millielz.sv` for the data track and `millielz_audio.sv` for the music | The same for the data, plus a decoder made for CD audio |

LZMA looks for repeated bytes, and recorded music has hardly any. `millielz_audio.sv` works the way FLAC does: it predicts
each sample from the previous ones and stores only the error, in a format simple enough to decode one bit per clock. If
your game has no CD music, leave that file out; the two modules do not depend on each other.

Samples that are already compressed, like the ADPCM in a cartridge, count as data. LZMA still takes about a quarter off
them in our tests. If a piece does not get smaller, store it as it was.

## A whole CD in one file

`model/mlcd.py` turns a BIN/CUE image into one `.mlcd`, and can turn it back into exactly the same image. Data and audio
tracks can come in any order, so it is meant for other systems besides the Neo Geo CD. On the FPGA side,
`rtl/millielz_cd_apf.sv` reads it: you give it a sector number and it gives you the sector.

    python model/mlcd.py encode DISC.cue OUT.mlcd

A disc with the shape of a Neo Geo CD game, data first and music after, comes out in the form NeoMillieCD reads, so the
same file works in both.

## What has been tried

MillieLZ has been tested on an Analogue Pocket, and NeoMillie 0.6.2 ships with it.

| Part | In simulation | On an Analogue Pocket |
|---|---|---|
| Data and CD audio decoders | Yes | Yes, in NeoMillie and NeoMillieCD |
| A file read from the host, `millielz_apf.sv`, and the loading bar | Yes | Yes, five cartridge games of up to 39 MB |
| `.mlcd` of a Neo Geo CD game, in NeoMillieCD | Yes | Yes, one game |
| `.mlcd` of any other disc, and `millielz_cd_apf.sv` | Yes, with discs made by a script | No |

`millielz_cd_apf.sv` is a reference design: complete, self-contained and easy to connect, but not the smallest. A core that is
short of space can spread the same work over parts it already has. NeoMillieCD does that. It had under 200 ALMs free, so its
reader shares the buffers, the memory ring and the decompressor with the rest of the core, and only opens Neo Geo CD discs.

Take the general `.mlcd` and its reader as a starting point. The Python tool has converted one real disc, a Neo Geo CD game,
and turned it back into the same image. The reader has only seen discs made by a script, and you will have to test it in
your own core. The code that rebuilds a sector's error correction has only been checked against itself.

## Size and speed

These are Quartus Prime Lite 25.1 results for the Cyclone V 5CEBA4F23C8, the Analogue Pocket's FPGA, which is the slowest
speed grade of the family.

| Module | ALMs | M10K | DSP | Highest clock |
|---|---|---|---|---|
| `millielz.sv`, built alone for area (`synth/`) | 628 | 9 | 1 | 61 MHz |
| `millielz.sv`, built alone for speed (`synth/`) | 696 | 9 | 1 | 83 MHz |
| `millielz_audio.sv`, inside NeoMillieCD | 206 | 0 | 0 | runs at 48 MHz |
| `millielz_cd_apf.sv` with both decoders, built alone for area (`synth/`) | 1,604 | 11 | 3 | 55 MHz |
| `millielz_cd_apf.sv` with both decoders, built alone for speed (`synth/`) | 1,744 | 11 | 3 | 66 MHz |

The time goes into each bit of the compressed stream, so the better something compresses, the faster it loads.

| `millielz.sv` | Clocks per byte of data | At 48 MHz |
|---|---|---|
| Decompress, zeros | 2.2 | 21.9 MB/s |
| Decompress, pieces of a console's memory | 4.4 to 28.1 | 11.0 to 1.7 MB/s |
| Decompress, noise | 30.1 | 1.6 MB/s |
| Compress, three real save states | 10.7 to 11.5 | 4.5 to 4.2 MB/s |
| Compress, noise | 19.0 | 2.5 MB/s |

Those figures are from simulation, with input always ready and output always taken. In its own bench, which makes it wait
at random, `millielz_audio.sv` needed 21,896 clocks for the slowest sector. At 48 MHz that is 0.46 ms, and a CD takes
13.3 ms to play one.

This is what was left of some Neo Geo data after compressing it on a PC:

| Data | Size left |
|---|---|
| 242 cartridge games, 7.9 GB: program | 25% |
| The same games: graphics | 32% |
| The same games: ADPCM samples | 77% |
| The same games: everything | 41% |
| Data tracks of two Neo Geo CD games | 41% and 42% |

## Try it

The model runs on plain Python 3, with no packages to install (we use 3.11):

    python model/millielz.py encode game.bin game.lz
    python model/millielz.py decode game.lz back.bin 1048576

`decode` needs the original size, 1,048,576 bytes here, because the stream does not store it. The hardware needs it too.

To run the benches you need [Verilator](https://verilator.org) 5:

    python sim/run.py

If you use the [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build), set `VERILATOR_SUITE` to its folder.

## Adding it to a core

To decompress something, set `dec` and `length` while `reset` is high, then lower `reset`, feed it the stream and take the
bytes until `done` rises. [docs/integration.md](docs/integration.md) goes through the ports and what a CD core needs around
the two decoders.

If your core loads whole files, `rtl/millielz_apf.sv` already does the part between the Pocket and the decoder: it asks for
the file in pieces and keeps them in external memory until the decoder wants them. The Pocket shows no progress bar for a
file the core reads by itself, so `examples/load_bar.sv` draws one.

To compress save states, [docs/examples/save-states.md](docs/examples/save-states.md) shows the data path, how to report a
size known only at the end, and example modules for both directions, with NeoMillie's CD core as the worked case.

## Testing

`sim/tb_millielz.sv` runs 123 jobs and compares 1.18 million bytes, with both sides stalling at random. It decodes streams
from liblzma and from the model, and checks that what the hardware compresses matches the model byte for byte. There are
also jobs for the awkward cases: distances at the edge of the window, long carries in the range coder, and streams that
are damaged or cut short. `sim/tb_millielz_audio.sv` decodes 42 sectors covering every stereo mode and the escape code.

`sim/tb_millielz_apf.sv` reads whole files through a host and a memory with random delays. It covers streams from 0 bytes to
3 MB, a 17 MB output, and files that are cut short or damaged.

The two decoders have run on an Analogue Pocket. Nobody has tried them on an FPGA other than the
Cyclone V yet.

## Limits

- It handles one stream at a time, either compressing or decompressing.
- `length` is 24 bits by default, which stops just short of 16 MB. Set the `LEN_W` parameter for more: NeoMillie uses 27.
- Ordinary `.lzma`, `.xz` and `.7z` files will not work, because the dictionary here is only 4 KB. Compress your data with
  the settings in [docs/format.md](docs/format.md).
- There is no checksum, and a damaged stream can decode to the wrong bytes without raising `err`. If that matters to you,
  add a check of your own.
- `millielz_audio.sv` only decodes; CD audio is compressed with the Python model.

## Licence

MIT, see [LICENSE](LICENSE). LZMA was created by Igor Pavlov, who put his LZMA SDK in the public domain.
MillieLZ is a separate implementation and uses none of that code.
