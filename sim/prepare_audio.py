# SPDX-License-Identifier: MIT

"""Fills the audio bench's run directory: blocks.bin, the coded sectors, each behind its length in a 16-bit
little-endian word, and pcm.bin, the 2,352 bytes each must give back."""
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "model"))
import millielz_audio as m  # noqa: E402

run = pathlib.Path(sys.argv[1])
blocks, pcm = bytearray(), bytearray()
for s in m.test_sectors():
    b = m.encode(s)
    if 0 < len(b) < m.SECTOR:
        blocks += len(b).to_bytes(2, "little") + b
        pcm += s
(run / "blocks.bin").write_bytes(blocks)
(run / "pcm.bin").write_bytes(pcm)
