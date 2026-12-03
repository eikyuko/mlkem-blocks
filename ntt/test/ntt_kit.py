#!/usr/bin/env python3
"""Test driver of the ML-KEM NTT core kit. Needs python3 (numpy), verilator and iverilog.

  python3 ntt_kit.py ref                                  reference self-test            prints PASS n=<checks>
  python3 ntt_kit.py vec  NBF LR PIPE ROMCASE NRAND      core vector test (Verilator)   prints PASS/FAIL n=<cases> + cycles
  python3 ntt_kit.py apb  NBF LR PIPE ROMCASE TOOL        APB test (TOOL verilator|iverilog)
  python3 ntt_kit.py ctrl W1C|CMDPOS NBF LR PIPE          APB test on a deliberately broken wrapper (must print FAIL)

Every sub-command prints one result line that starts with PASS or FAIL, so that run_all.sh can tabulate it.
Work files go to ../_build/ (safe to delete). The functions take the directories as arguments so that the
development tree can reuse them with its own copies of the RTL.
"""
import os
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
KIT = os.path.dirname(HERE)
PUBLIC = os.path.dirname(KIT)
sys.path.insert(0, os.path.join(KIT, "ref"))
import ntt_ref as R  # noqa: E402

RTL_FILES = ("mlkem_ntt_core.v", "mlkem_ntt_small.v", "mlkem_ntt_rom_case.v", "mlkem_ntt_apb.v", "mlkem_ntt_top.v")
BFLY = os.path.join(PUBLIC, "rtl", "mlkem_bfly_kred2.v")
HEXF = os.path.join(PUBLIC, "rtl", "zetas_kred2.hex")
BUILD = os.path.join(KIT, "_build")

# deliberately broken copies of the APB wrapper: (old text, new text), each old text occurs exactly once
MUTATIONS = {
    "W1C": ("if (PWDATA[1]) done_q <= 1'b0;", "if (PWDATA[1]) done_q <= done_q;"),
    "CMDPOS": ("wire [2:0] f_cmd = PWDATA[10:8];", "wire [2:0] f_cmd = PWDATA[11:9];"),
}


def run(cmd, cwd=None, timeout=3000):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout)


def build(workdir, tb_name, tb_file, rtl_dir, params, tool, mutate=None):
    """Compile a test bench with the RTL of rtl_dir; mutate = (file name, old, new) edits a private copy of one RTL file."""
    shutil.rmtree(workdir, ignore_errors=True)
    os.makedirs(workdir)
    files = []
    for fn in RTL_FILES:
        src = os.path.join(rtl_dir, fn)
        if mutate and mutate[0] == fn:
            text = open(src).read()
            assert text.count(mutate[1]) == 1, (fn, mutate[1])
            src = os.path.join(workdir, fn)
            with open(src, "w") as fh:
                fh.write(text.replace(mutate[1], mutate[2]))
        files.append(src)
    files += [BFLY, tb_file]
    shutil.copy(HEXF, os.path.join(workdir, "zetas_kred2.hex"))
    if tool == "verilator":
        cmd = ["verilator", "--binary", "--timing", "-Wno-fatal", "-Wno-lint", "-Wno-style", "--language", "1364-2005",
               "-Mdir", os.path.join(workdir, "obj"), "--top-module", tb_name, "-O2", "-j", "2"]
        cmd += ["-G%s=%d" % kv for kv in params.items()] + files
        r = run(cmd)
        exe = [os.path.join(workdir, "obj", "V" + tb_name)]
    else:
        exe_path = os.path.join(workdir, "tb.vvp")
        cmd = ["iverilog", "-g2005", "-o", exe_path, "-s", tb_name]
        cmd += ["-P%s.%s=%d" % (tb_name, k, v) for k, v in params.items()] + files
        r = run(cmd)
        exe = ["vvp", "-n", exe_path]
    if r.returncode != 0:
        raise RuntimeError("build failed:\n" + (r.stdout + r.stderr)[-2000:])
    return exe


def result_line(text):
    last = [ln for ln in text.splitlines() if ln.startswith(("PASS", "FAIL"))]
    return last[-1] if last else "FAIL n=0 (no result line)"


def vec_test(workdir, rtl_dir, tb_dir, nbf, lr, pipe, romcase, nrand):
    cases = R.make_cases(nrand)
    nc = len(cases)
    exe = build(workdir, "tb_ntt_vec", os.path.join(tb_dir, "tb_ntt_vec.v"), rtl_dir,
                {"NBF": nbf, "LR": lr, "PIPE": pipe, "ROMCASE": romcase, "NC": nc}, "verilator")
    R.write_vec_files(workdir, cases)
    r = run(exe, cwd=workdir)
    out = {}
    for ln in r.stdout.splitlines():
        t = ln.split()
        if t and t[0] in ("CYC", "CYCVAR", "BAD", "ERR", "END"):
            out[t[0]] = t[1:]
    if "END" not in out or r.returncode != 0:
        return "FAIL n=%d (simulation did not finish)" % nc
    cyc = dict(zip(out["CYC"][0::2], (int(x) for x in out["CYC"][1::2])))
    want = R.CYCLES[(nbf, lr, pipe)]
    wantd = {"NTT": want[0], "INTT": want[1], "INTT_M": want[1], "BCM": want[2], "ACC": want[2], "CMUL": want[3]}
    bad = dict(zip(out["BAD"][0::2], (int(x) for x in out["BAD"][1::2])))
    problems = []
    if cyc != wantd:
        problems.append("busy cycles %r, expected %r" % (cyc, wantd))
    if int(out["CYCVAR"][0]):
        problems.append("busy cycles vary between cases (%s)" % out["CYCVAR"][0])
    if any(bad.values()):
        problems.append("wrong results %r" % {k: v for k, v in bad.items() if v})
    if int(out["ERR"][0]):
        problems.append("err pulses %s" % out["ERR"][0])
    if problems:
        return "FAIL n=%d %s" % (nc, "; ".join(problems))
    return "PASS n=%d (7 results per case; NTT %d INTT %d BCM %d CMUL %d cycles)" % (nc, want[0], want[1], want[2], want[3])


def apb_test(workdir, rtl_dir, tb_dir, nbf, lr, pipe, romcase, tool, mutation=None, nv=6):
    cases = R.make_cases(nv)[-nv:]
    mut = None
    if mutation:
        old, new = MUTATIONS[mutation]
        mut = ("mlkem_ntt_apb.v", old, new)
    exe = build(workdir, "tb_ntt_apb", os.path.join(tb_dir, "tb_ntt_apb.v"), rtl_dir,
                {"NBF": nbf, "LR": lr, "PIPE": pipe, "ROMCASE": romcase, "NV": nv}, tool, mutate=mut)
    R.write_prog_files(workdir, cases)
    r = run(exe, cwd=workdir)
    line = result_line(r.stdout)
    fails = [ln for ln in r.stdout.splitlines() if ln.startswith("FAIL ") and not ln.startswith("FAIL n=")]
    if fails and line.startswith("FAIL"):
        line += " (first: %s)" % fails[0][5:]
    return line


def main(argv):
    if not argv:
        print(__doc__)
        return 2
    os.makedirs(BUILD, exist_ok=True)
    rtl_dir = os.path.join(KIT, "rtl")
    tb_dir = os.path.join(KIT, "tb")
    cmd = argv[0]
    if cmd == "ref":
        print("PASS n=%d" % R.selftest())
    elif cmd == "vec":
        nbf, lr, pipe, romcase, nrand = (int(x) for x in argv[1:6])
        wd = os.path.join(BUILD, "vec_%d%d%d_r%d" % (nbf, lr, pipe, romcase))
        print(vec_test(wd, rtl_dir, tb_dir, nbf, lr, pipe, romcase, nrand))
    elif cmd == "apb":
        nbf, lr, pipe, romcase = (int(x) for x in argv[1:5])
        tool = argv[5]
        wd = os.path.join(BUILD, "apb_%d%d%d_r%d_%s" % (nbf, lr, pipe, romcase, tool))
        print(apb_test(wd, rtl_dir, tb_dir, nbf, lr, pipe, romcase, tool))
    elif cmd == "ctrl":
        name = argv[1]
        nbf, lr, pipe = (int(x) for x in argv[2:5])
        wd = os.path.join(BUILD, "ctrl_%s_%d%d%d" % (name, nbf, lr, pipe))
        print(apb_test(wd, rtl_dir, tb_dir, nbf, lr, pipe, 1, "verilator", mutation=name))
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
