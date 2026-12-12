# `.mlcd` general form: plan

**Spec:** `docs/design/mlcd.md`. Branch `general-cd`, folder `D:/Projects/personal/millielz-cd`. No push, no merge.

- The present modules, model and benches keep their behaviour: `python sim/run.py` passes as before, plus the new bench.
- `rtl/millielz.sv` takes `LEN_W` as in NeoMillie's `rtl/millielz/millielz.sv` (branch `claude/cart-mlz`): 24 by default.
- `millielz_apf.sv` of that branch is the reference for the host and memory handshakes; it is not copied here yet.
- MIT notice, plain short comments, English. Python standard library only. Synthetic data only.

1. **Model.** `model/mlcd.py` and `sim/discs.py` (the discs of the spec). Self-test first. Mutations: type 0 for a sector with
   a wrong ECC byte; a group's last short part not padded; the profile byte ignored.
2. **Reader.** `rtl/millielz_cd_apf.sv`, `sim/tb_millielz_cd_apf.sv`. Bench first. Mutations: the window not dropped on a
   mount; the group kept after an error; type 1 read as type 0; profile 0's raw offset without 2,352 * i; a host word written
   outside the window.
3. **Size.** A `synth/` revision for the reader alone, area and speed: ALMs, M10K, DSP, clock.
4. **Documents.** `docs/format.md`: the file. `docs/integration.md`: the reader, how far ahead to ask, what is zero in a
   sector. `README.md`: the two parts and a table of what has run in simulation and what on a Pocket; the general `.mlcd` and
   its reader are marked as tried only in simulation.
