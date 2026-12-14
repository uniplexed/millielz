# Using the modules

This page is for someone connecting MillieLZ's modules to a core. It lists the ports of each module and the order of a
job, so that after reading it you can write the instance and the logic around it. The [README](../README.md) says which
module each job needs, and [format.md](format.md) describes the data they read.

Every module runs on a single clock. `millielz.sv`, `millielz_audio.sv` and `millielz_cd_apf.sv` have a synchronous `reset`;
`millielz_apf.sv` has `start` and `abort` in its place. Data moves on a clock edge where `valid` and `ready` are both high,
and either side can wait as long as it needs to.

## Only data: `millielz.sv`

| Port | Direction | Meaning |
|---|---|---|
| `clk` | in | |
| `reset` | in | High between jobs. A job starts when it falls |
| `dec` | in | 1 decompresses, 0 compresses. Steady from the fall of `reset` to `done` |
| `length[23:0]` | in | Decompress: how many bytes to make. Steady, as `dec`. The `LEN_W` parameter changes its width |
| `in_data[7:0]`, `in_valid`, `in_ready` | in, in, out | The stream, or the data to compress |
| `in_end` | in | Compress: high once the last byte has been taken, and held until `done` |
| `out_data[7:0]`, `out_valid`, `out_ready` | out, out, in | The result |
| `done` | out | The job is over. Stays high until `reset` |
| `err` | out | Decompress: the stream names bytes that do not exist. `done` rises with it |

### Decompress

1. With `reset` high for a few clocks, set `dec` to 1 and `length` to the size of the data.
2. Lower `reset`. It spends 2,048 clocks clearing its table before it asks for the first byte.
3. Feed it the stream. It may ask for a few bytes past the end, so keep `in_valid` high and send zeros.
4. Take `length` bytes. `done` rises after the last one.
5. Raise `reset` before the next job.

```systemverilog
millielz lz (
    .clk, .reset(lz_reset), .dec(1'b1), .length(24'd32832),
    .in_data(rom_q), .in_valid(rom_valid), .in_ready(rom_next), .in_end(1'b0),
    .out_data(byte_q), .out_valid(byte_valid), .out_ready(byte_ready),
    .done(lz_done), .err(lz_err)
);
```

### Compress

1. With `reset` high, set `dec` to 0.
2. Lower `reset` and feed the data.
3. Raise `in_end` once the last byte has been taken, and hold it.
4. Take bytes until `done`, and count them, because nothing else tells you the size of the stream.

Data that does not compress comes out slightly larger than it went in, so make the output buffer a little bigger than the
input.

### Loading from a host

Between one input byte and the next, the module can take tens of clocks. Many cores receive the whole ROM at the host's
pace and have no way to slow it down, so the compressed stream needs somewhere to wait.

On the Analogue Pocket the core can ask for a file itself, but every request seems to cost about 6 ms however small it
is. (We worked that out from NeoMillieCD's loading times; we have not measured it directly.) Asking for 4 KB at a time
would add about a minute to a 40 MB game. Request the stream in one go instead, or in pieces of hundreds of kilobytes, and
let it land in external memory. The module can start reading as soon as the first bytes are there, as long as it never
gets ahead of the host.

Often the memory you are loading into is big enough for both. Put the stream at the far end and write the result from the
beginning. Check on the PC, when you make the file, that the output never catches up with the part of the stream still to
be read.

### The file reader: `millielz_apf.sv`

This is the module NeoMillie loads its `.mlz` cartridges with. Give it the stream's place in the file, its stored size and the
size it decodes to, then pulse `start`. The decoded bytes come out of `out_data` with `out_valid` and `out_ready`. `done` rises
at the end, with `err` if the host, the file or the stream failed.

It asks the host for 512 KB at a time (`PIECE_LW`) and keeps up to 2 MB of stream in external memory (`RING_LW`), so the host's
delay on each request is paid a few dozen times in a large game. The header of the file describes every port.

| Ports | |
|---|---|
| `clk`, `start`, `abort` | There is no `reset`. A one-clock pulse on `start` begins a job. A pulse on `abort` drops it, and is only allowed with no piece in flight |
| `offset[31:0]`, `stored[31:0]`, `length` | Where the stream is in the file, its bytes, and the bytes it decodes to. Held until `done`. `length` is `LEN_W` bits, 27 by default here |
| `busy`, `done`, `err` | |
| `out_data[7:0]`, `out_valid`, `out_ready` | The decoded bytes |
| `rd_req`, `rd_offset`, `rd_length`, `rd_at`, `rd_ack`, `rd_done`, `rd_err` | One request to the host. `rd_at` is where the piece goes in the ring |
| `rd_wait` | High from `rd_req` until the piece is read and all its words are in the ring |
| `host_wr`, `host_at`, `host_data` | The words as the host sends them, first byte in bits 31 to 24 |
| `mem_req`, `mem_we`, `mem_addr`, `mem_wdata`, `mem_ack`, `mem_rdata` | The ring's memory, 16 bits wide |
| `excl`, `drained`, `hold` | For a ring in the same chip the game is being written to: the module then takes turns with the output |
| `fifo_peak` | For the bench: the most words the host FIFO held |

Start each stream at a multiple of 512 bytes in the file, and pad the last one with zeros.

`examples/load_bar.sv` makes a full video signal with a progress bar, so it works while the rest of the core is in reset. Show
it until the load ends, then switch to the core's own picture.

On the Pocket, mark the data slot `deferload` so that the host leaves the reading to the core. Do not hold `setup_done` until
your file is loaded: the Pocket gave up with "error in framework" when we tried.

## A CD with data and music

The data track uses `millielz.sv` as described above. For the music, add one `millielz_audio.sv`:

| Port | Direction | Meaning |
|---|---|---|
| `clk`, `reset` | in | `reset` is high between sectors |
| `in_data[15:0]`, `in_valid`, `in_ready` | in, in, out | The block, in 16-bit words. The first byte is in bits 7 to 0 |
| `out_data[15:0]`, `out_valid`, `out_ready` | out, out, in | Samples: left, right, left, right. 1,176 words |
| `done` | out | The last word has been taken. Stays high until `reset` |

It stops by itself after 588 frames, so there is no length to give it, and it ignores whatever follows the block in the
file.

Around the decoders, the core needs an index that says what each sector is and where it starts in the file. A sector is
silence, stored whole, an audio block or part of an LZMA group, so two bits for the kind and 30 for the offset fit in one
32-bit word.

A data sector compresses badly by itself, so group them. NeoMillieCD puts 16 in a group, about 32 KB. In simulation its
slowest group took 19.6 ms to decode at 48 MHz, and a single-speed drive takes 213 ms to read the same 16 sectors.

You can also drop what your core never reads. Only 2,048 of the 2,352 bytes in a Mode 1 sector are data; most of the rest
is error correction.

For a complete format built like this, see the `.mlcd` in [format.md](format.md) and its reader below.

## The `.mlcd` reader: `millielz_cd_apf.sv`

Give it a sector number and it gives you that sector's 2,352 bytes; your core connects it to its own drive. It already
includes `millielz` and `millielz_audio`. If your discs have no CD audio, set `AUDIO` to 0 and the second one is left out.

This module has only run in simulation, with discs made by a script. NeoMillieCD reads the same files on a Pocket with a
reader of its own.

It brings its own buffers and decoders, about 1,600 ALMs in all. If that is too much for your core, use it as a model: the file
format is what has to stay the same.

| Ports | |
|---|---|
| `clk`, `reset` | |
| `mount`, `mounted`, `refused`, `sectors[23:0]` | A pulse on `mount` reads the header. `refused` is high for a file it does not know, `mounted` for one it does |
| `req`, `lba[23:0]`, `busy`, `err`, `is_data` | One sector for each one-clock pulse of `req`. A request while busy, or during a mount, is ignored. A mount during a request ends it with `err` |
| `out_data[7:0]`, `out_valid`, `out_ready`, `out_last` | The 2,352 bytes |
| `rd_req`, `rd_offset`, `rd_length`, `rd_ack`, `rd_done`, `rd_err`, `host_wr`, `host_at`, `host_data` | The host's file reads |
| `mem_req`, `mem_we`, `mem_addr[16:1]`, `mem_wdata`, `mem_ack`, `mem_rdata` | 128 KB of external memory, 16 bits wide |

A request fails when the host's read fails, the stream is damaged, the file's tables make no sense or `lba` is past the last
sector. It then gives no bytes, and `err` stays high until the next `req` or mount. You can go on asking for sectors
after that.

### The host

`rd_req` stays high, with `rd_offset` and `rd_length`, until you answer with `rd_ack`. Both are multiples of 512. Then pass
on the words as the host sends them: `host_wr` with the word's number in the piece on `host_at`, from 0, and the first
byte in bits 31 to 24 of `host_data`. When the piece is complete, pulse `rd_done`, with `rd_err` not zero if the read failed.

There is room for 32 words while the memory is busy and no way to stop the host, so the memory has to manage two accesses
in the time of one word. The reader asks for 32 KB at a time because on a Pocket each request costs about 6 ms, however
small it is.

### The memory

`mem_req` stays high until `mem_ack`, a one-clock pulse that comes with `mem_rdata`, and is low on the clock after it. The
lower 64 KB (`mem_addr[16]` = 0) hold the part of the file read last: a byte sits at its file offset modulo 64 KB. The upper
64 KB hold the last group decoded. In each 16-bit word the even address is in bits 15 to 8.

### What is zero in a sector

The error correction of types 0 and 1 comes out as zeros. On a console the drive checks it, and here your core takes the
drive's place. The 12 bytes of sync are right in profile 1 and zeros in profile 0.

`is_data` is 1 for sectors in an LZMA group and, in profile 0, for the whole data track. A data sector stored whole in
profile 1 gives 0, so take the type of each track from the CUE.

### How far ahead to ask

The reader takes one request at a time and does not read ahead. A CD plays a sector every 13.3 ms, so your core has to ask
early and keep some sectors. These are its clocks per sector in simulation, without the host's time:

| Kind | Clocks on average | Most |
|---|---|---|
| 0, zeros | 3,140 | 3,252 |
| 1, stored whole | 12,699 | 15,696 |
| 2, audio block | 13,334 | 21,580 |
| 3, in a group | 68,300 to 138,990 by type | 605,526 |

The first sector you ask for in a group pays for decoding all 16, which took 12.6 ms at 48 MHz in the worst case. The other
15 are then in memory. Reading 32 KB from a Pocket takes about 10 ms, plus those 6 ms of the request. Asking for the next
group while the last one is playing is enough.

With music it has plenty of time: a minute of audio took 163 host requests and 3.6 seconds of decoding.
