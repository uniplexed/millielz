# SPDX-License-Identifier: MIT

"""Builds and runs the three benches with Verilator 5: python sim/run.py

python sim/run.py cd [SCRIPT] runs the reader's bench alone, or one script of it; python sim/run.py minute runs it with the minute of audio too
(sim/prepare_cd.py), which takes long.

With +raw=FILE +stream=FILE it codes FILE instead, compares the result with the stream (model/millielz.py encode --hw)
and prints the clocks.

VERILATOR_SUITE names an OSS CAD Suite folder; without it verilator comes from PATH. On Windows the suite's verilator
is a perl script, so Git for Windows' perl runs it, with MinGW's make and g++ from PATH."""
import os
import pathlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
WIN = os.name == "nt"
GIT = pathlib.Path(r"C:\Program Files\Git\usr\bin")


def posix(p):
    """C:\\a\\b to /c/a/b: perl splits PERL5LIB on the drive's colon."""
    p = pathlib.Path(p)
    return f"/{p.drive[0].lower()}{p.as_posix()[2:]}" if WIN and p.drive else p.as_posix()


env = dict(os.environ)
verilator = ["verilator"]
suite = os.environ.get("VERILATOR_SUITE")
if suite:
    suite = pathlib.Path(suite)
    env["PATH"] = os.pathsep.join([str(suite / "bin"), str(suite / "lib"), env["PATH"]])
    if WIN:
        env["PATH"] += os.pathsep + str(GIT)
        env["PERL5LIB"] = posix(ROOT / "tools" / "perl")
        if not shutil.which("make"):
            env["MAKE"] = "mingw32-make"
        verilator = [str(GIT / "perl.exe"), posix(suite / "bin" / "verilator")]


def bench(top, rtl, prepare, args, params=(), tag=""):
    """Builds sim/TOP.sv with the files rtl (a path or a list), fills its run directory and runs it there; True when it
    passed."""
    run = BUILD / (top + tag)
    shutil.rmtree(run, ignore_errors=True)
    run.mkdir(parents=True)
    # -O1: GCC 16 with -Os does not link on MinGW
    b = subprocess.run([*verilator, "--binary", "--timing", "-Wno-fatal", "-j", "0", "-MAKEFLAGS",
                    "OPT_GLOBAL=-O1 OPT_FAST=-O1 OPT_SLOW=-O1", "--top-module", top, "--Mdir", f"build/{top}{tag}/obj", *params,
                    f"sim/{top}.sv", *([rtl] if isinstance(rtl, str) else rtl)], cwd=ROOT, env=env, capture_output=True, text=True)
    if b.returncode:
        print(b.stdout + b.stderr, "FAIL", top, "does not build")
        return False
    if prepare:
        subprocess.run([sys.executable, str(ROOT / "sim" / prepare), str(run)], check=True)
    r = subprocess.run([str(run / "obj" / (f"V{top}.exe" if WIN else f"V{top}")), *args], cwd=run, env=env,
                       capture_output=True, text=True)
    print(r.stdout + r.stderr, end="")
    ok = r.returncode == 0 and not any(line.startswith(("%Error", "%Fatal")) for line in r.stdout.splitlines())
    print("PASS" if ok else "FAIL", top + tag)
    return ok


CD = ("tb_millielz_cd_apf", ["rtl/millielz_cd_apf.sv", "rtl/millielz.sv", "rtl/millielz_audio.sv"], "prepare_cd.py")
if sys.argv[1:2] in (["cd"], ["minute"]):
    sys.exit(not bench(*CD, ["+minute"] * (sys.argv[1] == "minute") + [f"+script={a}" for a in sys.argv[2:]]))
args = [f"{a.split('=', 1)[0]}={pathlib.Path(a.split('=', 1)[1]).resolve().as_posix()}" if "=" in a else a for a in sys.argv[1:]]
passed = bench("tb_millielz", "rtl/millielz.sv", "prepare.py", args)
if not args:
    passed &= bench("tb_millielz_audio", "rtl/millielz_audio.sv", "prepare_audio.py", [])
    passed &= bench(*CD, [])
    APF = ("tb_millielz_apf", ["rtl/millielz_apf.sv", "rtl/millielz.sv"], "prepare_apf.py", [])
    passed &= bench(*APF)
    passed &= bench(*APF, ["-GPIECE_LW=12", "-GRING_LW=14"], "_tiny")    # a ring that wraps often
    passed &= bench("tb_load_bar", "examples/load_bar.sv", None, [])
sys.exit(not passed)
