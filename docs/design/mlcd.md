# `.mlcd`: a compressed CD for any system

Design, 2026-12-12, approved in outline by the owner. It generalises the file NeoMillieCD reads, which stays valid as it
is. The general form is tested with synthetic discs in simulation; nobody has run it on hardware. The README says so.

## Goals

- Any CD image of 2,352-byte sectors: data and audio tracks in any order, Mode 1, Mode 2 Form 1 and 2, anything odd.
- Converting back gives the original image, byte for byte.
- A reader in SystemVerilog that takes a sector number and gives the sector, so that a core connects it to its own drive.
- Files already made for NeoMillieCD are read by the same reader, and a core that looks only at the first 12 bytes of a
  file takes a profile 0 file for its own and a profile 1 file for none.

Not goals: subchannels, images with other sector sizes, writing, CHD or other formats as input (convert them to BIN/CUE first).

## The file

All integers big-endian. A sector is 2,352 bytes, n the number of sectors. Groups are sectors 16g to 16g + 15.

| Bytes | Field |
|---|---|
| 0-3 | `MLZ` and the profile: 0 is NeoMillieCD's layout, 1 the general one. A reader refuses any other |
| 4-7 | n |
| 8-11 | ix, byte offset of the index, a multiple of 2,048, under 2^30 |
| 12-15 | profile 0: d, the data sectors, 1 to n. Profile 1: 0 |
| 16-19 | 0, not read by a reader |
| 20-23 | profile 1: gx, byte offset of the group table, a multiple of 2,048 |
| 24-2,047 | 0 |

The index is 512 * ceil(n / 512) words {kind[31:30], offset[29:0]}, one a sector, 0 from n on:

| Kind | The sector is | Offset |
|---|---|---|
| 0 | 2,352 zeros | 0 |
| 1 | stored whole | of its 2,352 bytes |
| 2 | an audio block (`docs/format.md`), at most 2,272 bytes | of the block |
| 3 | part of an LZMA group | of the group's stream, the same for its sectors |

Profile 1 adds the group table, 512 * ceil(g / 512) words for the g = ceil(n / 16) groups: {type[31:28], 0[27:16],
stored bytes[15:0]}; 0 for a group with no sector of kind 3. All the sectors of a group are of kind 3 or none is. The
stream decodes to 16 * L bytes, L being what the type keeps of each sector, in order; sectors past n are zeros.

| Type | Keeps of each sector | L | For |
|---|---|---|---|
| 0 | bytes 12 to 2,063: header and user data | 2,052 | Mode 1 |
| 1 | bytes 12 to 2,071: header, subheader and user data | 2,060 | Mode 2 Form 1 |
| 2 | bytes 12 to 2,351 | 2,340 | Mode 2 Form 2, and data whose check bytes are not the standard ones |
| 3 | all | 2,352 | a data sector without the standard sync pattern |

Other types are refused. A stream is at most 37,631 bytes; a group that does not shrink is stored by sectors, kind 1.

Profile 0 is the layout at the top of NeoMillie's `tools/cdconv/mlcd.py`: no group table, data only in sectors 0 to d - 1,
always type 0, streams of at most 24,624 bytes read whole, and a raw data group whose 16 index entries all hold the group's
offset, so that sector i of it starts 2,352 * i further on.

What the file does not keep, the reader can make: bytes 0 to 11 are the sync pattern, and what follows the user data of
types 0 and 1 is the standard EDC and ECC. The coder uses types 0 and 1 only when those bytes are exactly the standard
ones. The Python model rebuilds them, so the image comes back whole. The hardware reader gives the sync pattern and, in
place of the check bytes, zeros: consoles check them in the drive, which the core replaces.

## The coder: `model/mlcd.py`

    python model/mlcd.py encode DISC.cue OUT.mlcd      one BINARY FILE; writes OUT.cue beside it
    python model/mlcd.py decode IN.mlcd OUT.bin
    python model/mlcd.py info IN.mlcd                  profile, sectors and bytes by kind and type

- A sector is data when its track says so in the CUE, whatever it holds. Audio sectors are coded one by one.
- A group with both data and audio sectors stores its data sectors whole.
- It writes profile 0 whenever the disc fits it and profile 1 otherwise; `--profile 1` forces the general form. It
  reads both. Every file is read back and compared before it replaces `OUT.mlcd.part`. It prints the profile and, for
  profile 1, why the disc missed profile 0.
- A disc fits profile 0 when its data is in sectors 0 to d - 1, d at least 1, the rest is audio, and every data sector
  is Mode 1 (byte 15 is 1) or all zeros. Each data group is then a type 0 stream of at most 24,624 bytes when all its
  sectors are standard Mode 1 (sync, EDC and ECC), and is stored whole (kind 1, the 16 sectors) when not, for instance
  with one wrong check byte or a zero sector. A disc with a Mode 2 sector, or a data sector of any other mode, is
  profile 1.
- `encode` prints why a disc is profile 1 ("sector N is audio", "is data after audio", "is not Mode 1"). `info` names the
  profile and, for profile 1, what it can tell of why from the file alone: it cannot see the sector modes.

## The reader: `rtl/millielz_cd_apf.sv`

| Ports | |
|---|---|
| `clk`, `reset` | one clock |
| `mount`, `mounted`, `refused`, `sectors[23:0]` | reads the header; `refused` for a file it does not know |
| `req`, `lba[23:0]`, `busy`, `err`, `is_data` | one sector a request; `err` for a read that failed, a bad stream, or `lba` past the end |
| `out_data[7:0]`, `out_valid`, `out_ready`, `out_last` | its 2,352 bytes |
| `rd_req`, `rd_offset`, `rd_length`, `rd_ack`, `rd_done`, `rd_err`, `host_wr`, `host_at`, `host_data` | the host's file reads, as in `millielz_apf.sv` |
| `mem_req`, `mem_we`, `mem_addr[16:1]`, `mem_wdata`, `mem_ack`, `mem_rdata` | 128 KB of external memory, 16 bits wide |

- The lower 64 KB of the memory are a window on the file: it reads 32 KB at a time from the first byte it lacks, so that a
  run of audio sectors or a group costs few requests (one costs about 6 ms on a Pocket). The upper 64 KB hold the last group
  decoded.
- 512 words of the index and 512 of the group table are kept in block RAM.
- One `millielz` (`LEN_W` 17) and, with `AUDIO` = 1, one `millielz_audio`.
- A request during a mount or another request is ignored. A mount during a request ends it with `err` first.
- After an error the next request starts clean.

How far ahead to ask, and where to keep sectors, is the core's business: the guide says a CD plays 75 sectors a second.

## Tests

Discs made by a script from a fixed seed, with their own EDC and ECC: data first then audio; audio first, then data, then
audio; three data tracks between audio; Mode 2 Form 1 and Form 2 mixed sector by sector; a sector with one wrong ECC byte;
a data sector without sync; silence; a track change inside a group; n of 1, 15, 16, 17, 8,191 and 8,193; a NeoMillieCD file.

- Model: every disc comes back equal; `info` counts; cut and altered files are refused or give an error, never a wrong
  image without one when the header, index or table is what was altered.
- Bench: the same files, read in order, in random order and backwards, with a host of 0 to 20 ms of latency and a slow memory:
  every byte against the original, except the check bytes, which are zeros. Damaged streams give `err`, and the next good
  request is right. Reported: clocks a sector by kind, worst group, host requests for a minute of audio.
- Mutations in the plan, and the fourth byte of the magic ignored.
- A Neo Geo style disc is written as profile 0 and read; the same disc forced to profile 1 reads the same; a disc that
  misses profile 0 by one sector, or has a Mode 2 sector, is written as profile 1; one with a wrong check byte or a zero
  data sector stays profile 0. A profile 0 file is accepted by `check()` of NeoMillie's
  `tools/cdconv/mlcd.py`; the self-test makes that check when NEOMILLIE_CDCONV_TOOLS names the tools folder.

## Rulings made while building it

Written 2026-12-12. Each is the smallest change that keeps the goals above.

1. **Tail.** Every file ends with 37,632 zero bytes after its last table and nothing else, as profile 0 files already do.
   The reader works out where the file ends from n, ix and gx and never asks for a byte past it; a block read near the
   end then lies in the zeros.
2. **Profile 0 sector bytes.** A reader gives a profile 0 sector of kind 3 as NeoMillieCD's reader did: bytes 0 to 11
   zero, not the sync pattern. Profile 1 gives the sync pattern. Converting a file back to an image rebuilds the sync
   pattern in both.
3. **`is_data`.** The file has no bit for it. It is 1 for a sector of kind 3 and, in profile 0, for sectors 0 to d - 1; it
   is 0 for the rest, so a data sector stored whole or all zeros in profile 1 reads 0. A core takes its track types
   from the CUE.
4. **Altered files.** A file has no checksum, so an index entry changed to point at other valid data cannot be told
   from the original. What is promised: the model refuses any file whose structure is wrong (header, tail, ranges,
   alignment, groups that mix kinds, table entries that do not fit their group), and a stream that does not decode to
   its size is an error. The self-test alters each of those once.
5. **Host words.** `host_at` is the word's number from 0 in the piece asked for, in 4-byte words, 13 bits. Offsets and
   lengths of the piece are multiples of 512, so a window piece always starts on a 16-bit memory word.
6. **What the reader checks.** The magic, the profile, n, ix, d and gx; for a request lba against n, a group's type
   above 3, stored bytes of 0 or over 37,631, a read that fails, a host word out of its place, a stream that takes more
   than 8 bytes past its stored size (24,624 in profile 0), and a decoder error. It does not check bytes 16 to 2,047 of
   the header, bits 27 to 16 of a table word, or the structure of the index; the model does.
7. **Zero sectors.** In a group stored by sectors an all-zero sector is kind 0, whether its track is data or audio.
8. **Memory words.** In a 16-bit memory word the byte at the even address is in bits 15 to 8.

