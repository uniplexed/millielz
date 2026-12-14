# Compressing an FPGA core's save states

This page shows how to put MillieLZ between a save state engine and the host that stores the state. The worked example
is NeoMillie's CD core on the Analogue Pocket, described in prose: that core's code is GPL and is not copied here. The
snippets below are written against MillieLZ's own ports (`millielz.sv`, see [integration.md](../integration.md)) and
are an illustration, not NeoMillie's code. Only `millielz.sv` is needed.

## The idea

A save state engine freezes the core and turns its flip-flops and RAMs into a stream of words. The host (the Pocket)
reads that stream at its own slow pace. If the engine hands its words to `millielz.sv` in compress mode, the host reads
a shorter stream. A load is the same path backwards, with `millielz.sv` in decompress mode.

NeoMillie's CD state is about 7.67 MB raw. Three saves of real games came out at 2.99 to 3.57 MB, 38.9% to 46.6%.

Two facts shape the design:

- The host's read time grows with the size it is told, about 4.4 s per MB on the Pocket. Compression pays for itself
  when the transfer saved is longer than the time spent compressing.
- The size of the compressed state is only known when the last byte has come out, but the host asks for it when the save
  starts or finishes. See "Reporting the size".

## Data flow

```mermaid
flowchart LR
    subgraph Save
        E1[Save engine<br/>frozen core] -->|raw words| P1[Packer]
        P1 -->|bytes| Z1[millielz<br/>dec=0]
        Z1 -->|stream bytes| S1[(Staging<br/>memory)]
    end
    S1 -->|reads| H[Host]
    H -->|writes| S2[(Staging<br/>memory)]
    subgraph Load
        S2 -->|stream bytes| Z2[millielz<br/>dec=1]
        Z2 -->|raw bytes| U2[Unpacker]
        U2 -->|raw words| E2[Load engine<br/>frozen core]
    end
```

The stream waits in a staging memory on both sides. NeoMillie's is free SDRAM, which nothing else uses while the core is
frozen. A save needs it because the host reads the stream after compression has finished; a load needs it because the
host writes at its own pace and the decoder cannot be told to wait for a byte that has not arrived yet while the engine
needs words at a fixed pace.

## Modules and ports used

Only `millielz` (`rtl/millielz.sv`), once, shared by save and load, since the core is frozen during both:

| Port | In a save | In a load |
|---|---|---|
| `reset` | high between saves | high between loads |
| `dec` | 0 | 1 |
| `length` | unused | raw size in bytes, from the header |
| `in_data`, `in_valid`, `in_ready` | raw bytes | stream bytes |
| `in_end` | high once the last raw byte is taken | 0 |
| `out_data`, `out_valid`, `out_ready` | stream bytes | raw bytes |
| `done` | the stream is complete | the last raw byte is made |
| `err` | not used | the stream is damaged |

`LEN_W` is a parameter: 24 bits stops under 16 MB, which covers a state of 7.67 MB.

## Parameters chosen, and why

- Raw LZMA1, `lc = lp = pb = 0`, 4 KB dictionary: the module fixes these and offers no other setting. NeoMillie's states
  shrank to 39 to 47% with them; whether a larger window would help was not tried here.
- One stream for the whole state, not blocks. A state is read from start to end, so blocks would only lose compression.
  The cost is that a loaded stream cannot be checked in parts: check it as a whole before touching the core.
- The stream holds the state without its header. NeoMillie's header (magic, layout, size, tag) is written outside the
  stream, so the host and the load check can read it without decoding.
- The raw size goes in the header, because the stream does not store its length and the decoder needs `length`.
- The stream is padded with zeros to a whole bridge word.
- A sum of the stream words is kept in the header and checked before the load starts.

## Reporting the size

The size of a compressed save is known only after the compressor has finished. NeoMillie handles this in three steps:

1. While the save is busy, the size reported is a safe upper bound. For `millielz.sv` that is 9 bits per raw byte: data
   that does not compress costs LZMA a little over 8.
2. When the compressor is done, the packer counts the stream's bytes (see `stream_len` below), pads to a whole word, and
   changes the reported size.
3. Only then is the save answered as done. The size does not change after that.

The Pocket accepts this: it takes the size given with the done, smaller or larger than the one shown while busy. It
waits through at least 5 s of busy and gives up somewhere between 5 and 8 s, so check what your host does. If the stream
reaches the bound, stop storing it, answer an error and release the core.

```mermaid
sequenceDiagram
    participant H as Host
    participant C as Save logic
    participant Z as millielz
    H->>C: save command
    C-->>H: busy, size = bound
    C->>Z: raw bytes (dec=0)
    Z-->>C: stream bytes
    C->>Z: in_end
    Z-->>C: done
    C-->>H: size = real, ok
    H->>C: read blob
    C-->>H: header, then stream
    H->>C: load command and writes
    C->>C: check header and sum
    C->>Z: stream bytes (dec=1)
    Z-->>C: raw bytes
    C-->>H: ok or err
```

## A compress-side example

This module takes 32-bit words, feeds their bytes to `millielz` in compress mode, and counts the stream. It is
an illustration. The words must be presented first byte in bits 31 to 24. Verilator lints it against `rtl/millielz.sv`; it has not been run in a bench.

```systemverilog
// Illustrative: feeds 32-bit words to millielz in code mode, counts the stream bytes.
module save_packer (
    input             clk,
    input             reset,          // held high by the owner between saves
    input      [31:0] word,           // raw words, first byte in bits 31 to 24
    input             word_valid,
    output            word_ready,
    input             last_word,      // steady with the final word
    output      [7:0] stream_byte,
    output            stream_valid,
    input             stream_ready,
    output reg [23:0] stream_len,     // final once sized is high
    output reg        sized
);
    reg [31:0] sh;
    reg  [2:0] left;
    reg        last_q, end_r;
    wire       in_ready, done, err;

    assign word_ready = left == 0 && !last_q;

    millielz lz (
        .clk, .reset, .dec(1'b0), .length(24'd0),
        .in_data(sh[31:24]), .in_valid(left != 0), .in_ready, .in_end(end_r),
        .out_data(stream_byte), .out_valid(stream_valid), .out_ready(stream_ready),
        .done, .err
    );

    always @(posedge clk) begin
        if (reset) begin
            left <= 0; last_q <= 0; end_r <= 0; stream_len <= 0; sized <= 0;
        end else begin
            if (word_valid && word_ready) begin
                sh <= word; left <= 4; last_q <= last_word;
            end else if (left != 0 && in_ready) begin
                sh <= sh << 8; left <= left - 1'd1;
            end
            if (last_q && left == 0) end_r <= 1;
            if (stream_valid && stream_ready) stream_len <= stream_len + 1'd1;
            if (done) sized <= 1;
        end
    end
endmodule
```

`word_ready` stays low while the last word is held, so `last_word` is taken once. `stream_len` is complete when
`sized` rises. Round it up to your bridge word and put it in the header. The stream is zero-padded to a whole word, so
the padding bytes need to be written to your staging memory too, or the sum will not match.

## A decompress-side example

```systemverilog
// Illustrative: decodes a stream of known raw size, bytes collected into 32-bit words.
module save_unpacker (
    input             clk,
    input             reset,
    input      [23:0] raw_bytes,      // from the blob's header, steady from reset's fall
    input       [7:0] stream_byte,
    input             stream_valid,
    output            stream_ready,
    output reg [31:0] word,           // first byte in bits 31 to 24
    output reg        word_valid,     // one clock
    output            bad             // damaged stream
);
    wire [7:0] b;
    wire       b_valid, done;
    reg  [1:0] n;
    millielz lz (
        .clk, .reset, .dec(1'b1), .length(raw_bytes),
        .in_data(stream_byte), .in_valid(stream_valid), .in_ready(stream_ready), .in_end(1'b0),
        .out_data(b), .out_valid(b_valid), .out_ready(1'b1),
        .done, .err(bad)
    );
    always @(posedge clk) begin
        word_valid <= 0;
        if (reset) n <= 0;
        else if (b_valid) begin
            word <= {word[23:0], b};
            n <= n + 1'd1;
            if (n == 3) word_valid <= 1;
        end
    end
endmodule
```

[integration.md](../integration.md) notes that the decoder may ask for a few bytes past the end of the stream, and
that you should then keep `in_valid` high and send zeros. The stream in this example ends in padding, but check the
case in your own bench: NeoMillie's CD core stops sending at the end of the padded stream and loads correctly.

## A PC-side check

Check a saved blob on a PC with the model and with Python's `lzma`. This runs as is, with `model/` on the path:

```python
import lzma, sys
sys.path.insert(0, "model")
import millielz

def check(stream: bytes, raw_size: int) -> bytes:
    """Decode the same stream with MillieLZ's model and with liblzma; they must agree."""
    mine, _steps = millielz.decode(stream, raw_size)
    filters = [{"id": lzma.FILTER_LZMA1, "dict_size": 4096, "lc": 0, "lp": 0, "pb": 0}]
    ref = lzma.LZMADecompressor(format=lzma.FORMAT_RAW, filters=filters).decompress(stream, max_length=raw_size)
    assert mine == ref and len(mine) == raw_size
    return mine
```

`lzma.decompress` fails on these streams, which have no end mark; use `LZMADecompressor` with `max_length`, as above.
`millielz.encode(data)` returns `(stream, steps)` and gives the same bytes as the hardware coder, so a bench can compare
the hardware stream with it byte for byte. Zero padding on the stream's end is ignored.

## Measured

NeoMillie CD core, Analogue Pocket, Cyclone V, firmware 3.0:

| Save | Stream | Of raw | Pocket read at 4.4 s/MB |
|---|---|---|---|
| Fatal Fury 3 | 3,496,548 bytes | 45.6% | 15.4 s |
| Metal Slug 2 | 3,574,992 bytes | 46.6% | 15.7 s |
| The King of Fighters '99 | 2,986,812 bytes | 38.9% | 13.1 s |

These sizes include the 32-byte header. Compression took 2.76 to 2.78 s in simulation (3.04 s on data that does not
compress), before the host could start reading. The raw state takes about 32 s to read. Load time was not measured on the
Pocket.

The compressor's own speed is about 11 clocks per byte on real saves (README). In NeoMillie the compress time is set by
the engine's word rate, one word every 1.19 us, which is a floor of about 2.3 s for the 1.9 million words (computed). The measured 2.8 s is close to that floor. The compress step costs 654 ALMs built for area or 721 built for speed, with 9 M10K and 1 DSP; the staging memory and the packer
are extra.

## Pitfalls

- Nothing may stall the engine mid-word. If your engine cannot wait for the compressor, put a small FIFO between them,
  or read the engine at a pace the coder keeps up with. NeoMillie reads a word only when the coder has room.
- Data that does not compress grows. Size your staging memory for the bound, not for the expected result.
- Keep the core frozen until the host has read the last word. The host may pause between reads, so use a timeout much
  longer than the gap between two reads, and a keep-alive if your engine has one.
- `millielz.sv` clears its table for 2,048 clocks after `reset` falls, in a load before it asks for its first byte.
  Release `reset` early, while the host's writes arrive, and the table is clear in time.
- A stream that ends early or fails its sum must be refused before any register or RAM is written. A cut stream leaves a
  partial state otherwise.
- The tag or layout of the state changes with every edit to the core. Put it in the header and refuse a load that does
  not match. Compression does not change this.
- The compressor shares one stream per job: it cannot compress a save and decode a disc at once. NeoMillie lends the one
  instance to the save while the core is frozen and drops anything else it was decoding.
