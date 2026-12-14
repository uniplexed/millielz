<p align="center"><img src="docs/logo/millielz.svg" alt="Millie, a dog, with a zipped folder" width="160"></p>

# MillieLZ

MillieLZ is a lossless compression format for FPGA cores, designed for the Analogue Pocket. Its engine is a circuit
inside the FPGA: one small LZMA module (about 700 ALMs, 4 KB dictionary) that compresses and decompresses, plus a
FLAC-like decoder for CD audio. It sits between the host and the emulator's loader as a byte stream with valid/ready
ports, so the emulated machine only sees decoded data, and no processor is involved. It needs a buffer in external memory
and a host that answers file reads. Cartridge games are stored as `.mlz`, and CD images as `.mlcd`, which are read sector
by sector. On a full Neo Geo collection it saves 58% on cartridges and 48% on CDs, and NeoMillieCD also uses it to
compress its save states. A Python model does the same work on a computer and is the reference for the hardware.

This page is for the developer of any FPGA core. It explains what the format is, how the parts fit together, which
modules to copy into your core for each job, what your core has to give them, and which page under `docs/` has the
detail.

Nothing in the two decoders depends on the Pocket. They are plain SystemVerilog with one clock and byte or word ports, so
they should work on other boards and FPGAs, though the Pocket's Cyclone V is the only one we have tried. The two file
readers (`millielz_apf.sv` and `millielz_cd_apf.sv`) expect a host that answers file reads the way the Pocket's APF does.

MillieLZ comes from [NeoMillie](https://github.com/uniplexed/neomillie), the Neo Geo cores for the Pocket. They use `.mlz`
for a file read from start to end, such as a cartridge game, and `.mlcd` for a CD, whose sectors are read in any order.

## What the format is

There are three pieces. A core uses only the ones it needs.

| Piece | What it is | Described in |
|---|---|---|
| Data stream | Raw LZMA1 with fixed settings: `lc`, `lp` and `pb` are 0 and the dictionary is 4,096 bytes. No header, no size, no checksum, no end mark | [docs/format.md](docs/format.md#data-lzma-with-fixed-settings) |
| CD audio block | One 2,352-byte sector of CD audio, coded alone: a fixed predictor of order 0 to 3 for each channel and Rice codes for the error, in 16-bit words | [docs/format.md](docs/format.md#cd-audio-one-sector-at-a-time) |
| `.mlcd` file | A whole CD image: a header, an index with one word for each sector, and sectors stored as zeros, whole, as audio blocks or in LZMA groups of 16 | [docs/format.md](docs/format.md#a-cd-in-one-file-mlcd) |

The small dictionary is what keeps the decoder small: its window is 4 KB of block RAM. It also means that ordinary
`.lzma`, `.xz` and `.7z` files will not decode. Any LZMA coder can make a stream if it is given these settings, and
Python's standard `lzma` module is one.

The stream does not say how long the data is. Your file has to keep the size of the data somewhere, because both the
hardware and the model need it to decode.

LZMA looks for repeated bytes, and recorded music has hardly any. That is why CD audio has its own block. It works the way
FLAC does: it predicts each sample from the previous ones and stores only the error, in a form simple enough to decode one
bit per clock. Samples that are already compressed, like the ADPCM in a cartridge, count as data. LZMA still takes about a
quarter off them in our tests. If a piece does not get smaller, store it as it was.

`.mlz` is only a name for a file that holds one or more data streams, and how such a file is arranged is up to each core.
The `.mlcd` layout is fixed, and it works for CDs of other systems besides the Neo Geo CD.

## What you need for each job

| I want to | In the core | On the PC | Read |
|---|---|---|---|
| Decompress data | `rtl/millielz.sv` with `dec` = 1 | `model/millielz.py encode`, or Python's `lzma`, to make the stream | [Using the modules](docs/integration.md#decompress) |
| Compress data | `rtl/millielz.sv` with `dec` = 0 | `model/millielz.py encode --hw` gives the same stream, to check against | [Using the modules](docs/integration.md#compress) |
| Decompress CD audio | `rtl/millielz_audio.sv` | `encode()` in `model/millielz_audio.py` to make the blocks | [Using the modules](docs/integration.md#a-cd-with-data-and-music) |
| Compress and decompress save states | `rtl/millielz.sv`, once, plus a packer and an unpacker you write | `model/millielz.py` and Python's `lzma` to check a saved file | [Save states](docs/examples/save-states.md) |
| Load a whole compressed file on a Pocket | `rtl/millielz_apf.sv` and `rtl/millielz.sv`; `examples/load_bar.sv` if you want a progress bar | A tool of your own that writes the file | [Using the modules](docs/integration.md#the-file-reader-millielz_apfsv) |
| Read a compressed CD by sector | `rtl/millielz_cd_apf.sv`, `rtl/millielz.sv` and `rtl/millielz_audio.sv` | `model/mlcd.py encode` to make the `.mlcd` | [Using the modules](docs/integration.md#the-mlcd-reader-millielz_cd_apfsv) |
| Check my own coder or decoder | The benches in `sim/` | `--selftest` in each model | [Testing](#testing) |

### Decompress data

Copy `rtl/millielz.sv`. Your core gives it the stream one byte at a time and the size of the data, and takes the data one
byte at a time. Set `dec` to 1 and `length` to the size while `reset` is high, lower `reset`, feed the stream and take the
bytes until `done` rises. `err` rises with `done` if the stream is damaged in a way the decoder can see.

The stream has to wait somewhere while the decoder works, because the decoder can spend tens of clocks between one input
byte and the next. If your host cannot be slowed down, that place is external memory. `rtl/millielz_apf.sv` does this for
the Pocket.

Make the stream on the PC:

    python model/millielz.py encode game.bin game.lz

### Compress data

The same `rtl/millielz.sv` compresses when `dec` is 0. Feed it the data, raise `in_end` after the last byte, and take the
stream until `done`. Count the bytes that come out, because nothing else tells you the size of the stream. Data that does
not compress comes out slightly larger than it went in.

The hardware searches less than a PC does, so its streams are larger than the ones liblzma makes from the same data. Any
LZMA decoder with the same settings reads them. `python model/millielz.py encode --hw IN OUT` writes the stream the
hardware would write, byte for byte, which is what the bench compares against.

A core that only decompresses uses the same module with `dec` tied to 1. There is no decode-only version.

### Decompress CD audio

Copy `rtl/millielz_audio.sv`. Your core gives it one block in 16-bit words and takes 1,176 sample words, left then right.
It stops by itself after 588 frames, so it needs no length. It does not depend on `millielz.sv`. If your game has no CD
music, leave it out.

It only decodes. Blocks are made on the PC by `encode()` in `model/millielz_audio.py`, which has no command of its own for
this; `model/mlcd.py` calls it for every audio sector of a disc. A silent sector and a sector that does not get smaller
are not blocks, so your index has to mark them and your core has to handle them without the decoder.

### Compress and decompress save states

There is no save state module in this repository, because the engine that freezes a core and reads out its state belongs
to each core. What you need from here is one `rtl/millielz.sv`, used with `dec` = 0 for a save and `dec` = 1 for a load.
Around it you write three things: a packer that turns the engine's words into bytes and counts the stream, an unpacker
for the other direction, and a staging memory where the stream waits for the host.

[docs/examples/save-states.md](docs/examples/save-states.md) shows the data path, example code for the packer and the
unpacker, how to report a size that is known only when the compressor ends, and what NeoMillie's CD core measured. The
example modules are illustrations. Verilator lints the packer against `rtl/millielz.sv` and it has not run in a bench. The
page does not say how the unpacker was checked, so test both in your own bench.

### Load a whole compressed file on a Pocket

`rtl/millielz_apf.sv` does the part between the Pocket and the decoder. You give it the stream's place in the file, its
stored size and the size it decodes to, and pulse `start`. It asks the host for the file in pieces, keeps them in a ring
in external memory until the decoder wants them, and gives you the decoded bytes. It already contains `millielz`.

Your core has to give it a 16-bit memory for the ring (2 MB by default) and pass on the host's read commands and data
words. The Pocket shows no progress bar for a file the core reads by itself, so `examples/load_bar.sv` draws one. The
reader has no progress output. Your core works out the `progress` value itself, for instance by counting the bytes that
come out of `out_data`.

### Read a compressed CD by sector

`model/mlcd.py` turns a BIN/CUE image into one `.mlcd`, and can turn it back into exactly the same image:

    python model/mlcd.py encode DISC.cue OUT.mlcd
    python model/mlcd.py decode IN.mlcd OUT.bin
    python model/mlcd.py info IN.mlcd

In the core, `rtl/millielz_cd_apf.sv` reads it: you give it a sector number and it gives you the sector's 2,352 bytes. It
already contains `millielz` and `millielz_audio`. Your core gives it 128 KB of 16-bit memory and the host's file reads, and
connects it to its own drive.

A disc with the shape of a Neo Geo CD game, data first and music after, is written as profile 0, the form NeoMillieCD
reads, so the same file works in both. Any other disc is written as profile 1.

## Architecture

```mermaid
flowchart LR
    subgraph PC
        M1[model/millielz.py<br/>or Python lzma] -->|data streams| F1[your file<br/>.mlz]
        M2[model/mlcd.py<br/>with millielz_audio.py] --> F2[.mlcd]
    end
    F1 --> H[Host<br/>file reads]
    F2 --> H
    subgraph Core
        A[millielz_apf<br/>whole file]
        A <-->|ring| X1[(external memory<br/>2 MB)]
        A -->|stream bytes| Z[millielz]
        Z -->|data bytes| U1[your loader]
        C[millielz_cd_apf<br/>sector by number]
        C <-->|window and group| X2[(external memory<br/>128 KB)]
        C -->|stream bytes| Z2[millielz]
        C -->|block words| AU[millielz_audio]
        Z2 --> C
        AU --> C
        C -->|2,352 bytes| U2[your drive]
    end
    H -->|words| A
    H -->|words| C
```

Each reader has its own decoders inside. A core that reads its files another way uses `millielz` and `millielz_audio`
directly and leaves the readers out.

| Part | File | What it does |
|---|---|---|
| Coder and decoder | `rtl/millielz.sv` | Compresses or decompresses one LZMA stream |
| Audio decoder | `rtl/millielz_audio.sv` | Decodes one CD audio block into one sector of samples |
| File reader | `rtl/millielz_apf.sv` | Reads one stream from a host file through a ring in external memory, and decodes it |
| CD reader | `rtl/millielz_cd_apf.sv` | Mounts an `.mlcd` and gives any sector by number |
| Progress bar | `examples/load_bar.sv` | Makes a video signal with a bar, for the time a load takes |
| Models | `model/` | The reference for the three formats and the `.mlcd` tool, in Python |
| Benches | `sim/` | Test every module, against its model where there is one |
| Fit projects | `synth/` | Quartus projects that measure size and speed |

### The coder and decoder: `millielz.sv`

One state machine walks LZMA's bit model in both directions, so compressing and decompressing share almost all the logic.
Each step handles one bit. A bit takes three clocks to decode: read its probability, multiply it with the range, update.
It takes two clocks to code. So the time follows the number of bits in the stream: the better something compresses, the
faster it loads.

It keeps three tables in block RAM: 2,048 probabilities of 11 bits, the 4,096-byte window, and a hash table of 1,024
positions that only the compressor uses. After `reset` falls it spends 2,048 clocks clearing the probabilities. The
multiplication uses one DSP block.

The compressor's match finder is small. It hashes the next three bytes, compares one candidate, also tries the last
distance, and looks at most 64 bytes ahead. It runs as a second state machine that finds the next match while the first
one codes the last.

`length` is 24 bits by default, which stops just short of 16 MB; the `LEN_W` parameter changes it.

### The audio decoder: `millielz_audio.sv`

Everything in it is bit serial: it reads one bit of the block per clock and uses one 16-bit adder for the predictor and one
add or subtract for the stereo mode. It uses no block RAM. In its own bench, which makes it wait at random, the slowest
sector took 21,896 clocks, 0.46 ms at 48 MHz. A CD takes 13.3 ms to play one sector.

### The file reader: `millielz_apf.sv`

The Pocket cannot be told to wait in the middle of a file read, and every read request seems to cost about 6 ms however
small it is. So the reader asks for 512 KB at a time (`PIECE_LW`) and lets the piece land in a ring of external memory,
2 MB by default (`RING_LW`). The host's words pass through a small FIFO on the way to the ring. The decoder takes its
bytes from a buffer of 256 words in block RAM, which is refilled from the ring. A new piece is asked for only when the
ring has room for it.

If the ring is in the same memory chip the decoded data is being written to, set `excl`. The reader then takes turns: it
stops its output while it uses the memory.

It has no `reset` port. A pulse on `start` begins a job and `abort` drops it. The stream must start at a multiple of 512
bytes in the file, and its last piece must be padded with zeros.

### The CD reader: `millielz_cd_apf.sv`

A pulse on `mount` reads the header. After that, each pulse on `req` with a sector number in `lba` gives that sector on
`out_data`. For each request the reader looks up the sector's index word and then does one of four things: gives zeros,
copies the sector from the file, decodes an audio block, or decodes the sector's whole LZMA group and gives the part asked
for. The decoded group stays in memory, so the other 15 sectors of the group cost no more decoding.

Its 128 KB of external memory are two halves. The lower 64 KB are a window on the file, filled 32 KB at a time. The upper
64 KB hold the last group decoded. It keeps 512 words of the index and 512 of the group table in block RAM.

This module is a reference design: complete, self-contained and easy to connect, but not the smallest. NeoMillieCD had
under 200 ALMs free, so its own reader shares the buffers, the memory ring and the decompressor with the rest of the core,
and only opens Neo Geo CD discs. The file format is what has to stay the same.

### The models and the benches

Each of the three formats has a Python model that is its reference. Every module has a bench, and the benches of the
decoders and the CD reader compare the hardware with the model.

| Model | Is the reference for | Command line |
|---|---|---|
| `model/millielz.py` | `millielz.sv`: `encode()` gives the hardware's stream, `decode()` reads any stream | `encode`, `encode --hw`, `decode`, `--selftest` |
| `model/millielz_audio.py` | `millielz_audio.sv`: `encode()` makes a block, `decode()` reads it | `--selftest` |
| `model/mlcd.py` | `millielz_cd_apf.sv` and the `.mlcd` file: `view()` gives a sector as the reader does | `encode`, `decode`, `info` |

The models use only Python's standard library. `sim/prepare*.py` make the benches' test data from them, and `sim/discs.py`
makes the synthetic discs for the CD reader.

### Clocks and handshakes

Every module runs on one clock, and all of a module's ports belong to it. If your host or memory is on another clock, the
crossing is yours to make.

Data ports use `valid` and `ready`: a byte or word moves on a clock edge where both are high, and either side can wait as
long as it needs to. `reset` is synchronous and is held high between jobs in `millielz` and between sectors in
`millielz_audio`.

The two readers have nearly the same two interfaces to the core. For a file read, `rd_req` stays high with `rd_offset` and
`rd_length` until `rd_ack`; the host's words then arrive on `host_wr`, `host_at` and `host_data`, and `rd_done` pulses at
the end, with `rd_err`. The host cannot be stalled once it is sending. For the memory, `mem_req` stays high until `mem_ack`,
a one-clock pulse that comes with `mem_rdata`. They differ in `host_at`. In `millielz_apf` it is the word's place in the
ring, and the module gives the start of each piece on `rd_at`. In `millielz_cd_apf` it is the word's number in the piece,
from 0.

### Memory

| Module | Memory inside the module | External memory your core gives it |
|---|---|---|
| `millielz.sv` | Probabilities 2,048 x 11 bits, window 4,096 x 8, hash table 1,024 x 12: 9 M10K on a Cyclone V | None |
| `millielz_audio.sv` | Registers only | None |
| `millielz_apf.sv` | A buffer of 256 x 16 bits, a FIFO of 128 host words (`FIFO_AW`), and those of its `millielz` | The ring, 16 bits wide: 2 MB by default (`RING_LW`) |
| `millielz_cd_apf.sv` | Index 512 x 32 bits, group table 512 x 20, a FIFO of 32 host words, and the probabilities and window of its `millielz`: 11 M10K in all | 128 KB, 16 bits wide |

To compress or decompress with `millielz.sv` alone you also need somewhere for the stream to wait. Often the memory you
are loading into is big enough for both: put the stream at the far end and write the result from the beginning.

### Where to look in the source

| Part | Files |
|---|---|
| LZMA coder and decoder | `rtl/millielz.sv`; its model `model/millielz.py`; bench `sim/tb_millielz.sv`, `sim/prepare.py` |
| CD audio decoder | `rtl/millielz_audio.sv`; `model/millielz_audio.py`; `sim/tb_millielz_audio.sv`, `sim/prepare_audio.py` |
| File reader | `rtl/millielz_apf.sv`; `sim/tb_millielz_apf.sv`, `sim/prepare_apf.py` |
| `.mlcd` tool and reader | `model/mlcd.py`; `rtl/millielz_cd_apf.sv`; `sim/tb_millielz_cd_apf.sv`, `sim/prepare_cd.py`, `sim/discs.py` |
| Progress bar | `examples/load_bar.sv`; `sim/tb_load_bar.sv` |
| Running the benches | `sim/run.py` |
| Size and speed | `synth/millielz_fit.qpf` (revisions `area` and `speed`), `synth/millielz_cd_fit.qpf` (`cd_area` and `cd_speed`) |
| The formats | [docs/format.md](docs/format.md); the reasons behind `.mlcd` in [docs/design/mlcd.md](docs/design/mlcd.md) |
| Ports and how to connect them | [docs/integration.md](docs/integration.md) |
| Save states | [docs/examples/save-states.md](docs/examples/save-states.md) |
| The logo | `tools/make_logo.py`, `docs/logo/` |

## What has been tried

MillieLZ has been tested on an Analogue Pocket, and NeoMillie 0.6.2 ships with it.

| Part | In simulation | On an Analogue Pocket |
|---|---|---|
| Data and CD audio decoders | Yes | Yes, in NeoMillie and NeoMillieCD |
| A file read from the host, `millielz_apf.sv`, and the loading bar | Yes | Yes, five cartridge games of up to 39 MB |
| `.mlcd` of a Neo Geo CD game, in NeoMillieCD | Yes | Yes, one game |
| `.mlcd` of any other disc, and `millielz_cd_apf.sv` | Yes, with discs made by a script | No |

Take the general `.mlcd` and its reader as a starting point. The Python tool has converted one real disc, a Neo Geo CD game,
and turned it back into the same image. The reader has only seen discs made by a script, and you will have to test it in
your own core. The code that rebuilds a sector's error correction has only been checked against itself.

Nobody has tried any of it on an FPGA other than the Cyclone V yet.

## Size and speed

These are Quartus Prime Lite 25.1 results for the Cyclone V 5CEBA4F23C8, the Analogue Pocket's FPGA, which is the slowest
speed grade of the family. The rows built alone come from the projects in `synth/`. The audio decoder's row is from
NeoMillieCD's fit and cannot be rebuilt from this repository. `millielz_apf.sv` has not been measured alone.

| Module | ALMs | M10K | DSP | Highest clock |
|---|---|---|---|---|
| `millielz.sv`, built alone for area | 654 | 9 | 1 | 62 MHz |
| `millielz.sv`, built alone for speed | 721 | 9 | 1 | 87 MHz |
| `millielz_audio.sv`, inside NeoMillieCD | 206 | 0 | 0 | runs at 48 MHz |
| `millielz_cd_apf.sv` with both decoders, built alone for area | 1,604 | 11 | 3 | 55 MHz |
| `millielz_cd_apf.sv` with both decoders, built alone for speed | 1,744 | 11 | 3 | 66 MHz |

The speed figures below are from simulation, with input always ready and output always taken.

| `millielz.sv` | Clocks per byte of data | At 48 MHz |
|---|---|---|
| Decompress, zeros | 2.2 | 21.9 MB/s |
| Decompress, pieces of a console's memory | 4.4 to 28.1 | 11.0 to 1.7 MB/s |
| Decompress, noise | 30.1 | 1.6 MB/s |
| Compress, three real save states | 10.7 to 11.5 | 4.5 to 4.2 MB/s |
| Compress, noise | 19.0 | 2.5 MB/s |

This is what was left of some Neo Geo data after compressing it on a PC:

| Data | Size left |
|---|---|
| 242 cartridge games, 7.9 GB: program | 25% |
| The same games: graphics | 32% |
| The same games: ADPCM samples | 77% |
| The same games: everything | 41% |
| Data tracks of two Neo Geo CD games | 41% and 42% |

## Try it

The models run on plain Python 3, with no packages to install (we use 3.11):

    python model/millielz.py encode game.bin game.lz
    python model/millielz.py decode game.lz back.bin 1048576
    python model/millielz.py --selftest

`decode` needs the original size, 1,048,576 bytes here, because the stream does not store it.

To run the benches you need [Verilator](https://verilator.org) 5:

    python sim/run.py

If you use the [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build), set `VERILATOR_SUITE` to its folder.

## Testing

`python sim/run.py` builds and runs every bench and prints PASS or FAIL for each.

| Bench | What it checks |
|---|---|
| `sim/tb_millielz.sv` | 123 jobs and 1.18 million bytes, with both sides stalling at random. It decodes streams from liblzma and from the model, and checks that what the hardware compresses matches the model byte for byte. It includes distances at the edge of the window, long carries in the range coder, and streams that are damaged or cut short |
| `sim/tb_millielz_audio.sv` | 42 sectors covering every stereo mode and the escape code |
| `sim/tb_millielz_apf.sv` | Whole files through a host and a memory with random delays: streams from 0 bytes to 3 MB, a 17 MB output, and files that are cut short or damaged. It runs twice, the second time with a small ring that wraps often |
| `sim/tb_millielz_cd_apf.sv` | The synthetic discs of `sim/discs.py`, read through a host and a memory with random delays, every byte against the model |
| `sim/tb_load_bar.sv` | Whole frames of the progress bar for a set of values |

## Limits

- There is no checksum, and a damaged stream can decode to the wrong bytes without raising `err`. If that matters to you,
  add a check of your own.
- `millielz.sv` handles one stream at a time, so one instance cannot compress a save state while it decodes a disc.
- `length` is 24 bits by default. NeoMillie sets `LEN_W` to 27.

## Licence

MIT, see [LICENSE](LICENSE). LZMA was created by Igor Pavlov, who put his LZMA SDK in the public domain.
MillieLZ is a separate implementation and uses none of that code.
