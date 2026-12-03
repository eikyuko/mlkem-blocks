#!/usr/bin/env python3
"""Generator of the mlkem_bfly_<form> RTL (plain Verilog-2005, ASCII only).

Usage:
  python3 gen_rtl.py --vec VECDIR [--ref REFDIR] --out OUTDIR

  VECDIR  directory holding bfly_ct.hex (made by vec/gen_vec.py); used for the flat test vectors
  REFDIR  directory holding fips203_appendixA.txt (default: ref/ next to this file)
  OUTDIR  where the generated files go: mlkem_bfly_<tag>.v, zetas_<tag>.hex, info_<tag>.json,
          vec/<tag>_{ct,gs}.hex, ctrl/<tag>_{st1_badconst,swapuv}.v, tags.txt

Forms: barC1, kred2, mont16 (the shipped forms) and barC1_sep (baseline: barC1 product plus separate
modular add / subtract; for comparison only).
The SystemVerilog sized casts N'(x) of bflylib's text are replaced by one N-bit wire each, so the output is Verilog-2005.
"""
import argparse, json, os, re, sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import bflylib as B  # noqa: E402

Q = B.Q
MULS = ["barC1", "kred2", "mont16"]
BASELINE = ("barC1", "sep")          # baseline: barC1 full product + separate modadd / modsub
CAST = re.compile(r"(\d+)'\(")


# ---------------- SV cast -> 2005 ----------------
def _conv(expr, wires, asg, ctr):
    while True:
        m = CAST.search(expr)
        if not m:
            return expr
        d, j = 1, m.end()
        while d:
            d += {"(": 1, ")": -1}.get(expr[j], 0)
            j += 1
        inner = _conv(expr[m.end():j - 1], wires, asg, ctr)
        nm = f"cst{ctr[0]}"
        ctr[0] += 1
        wires.append(f"  wire [{int(m.group(1)) - 1}:0] {nm};")
        asg.append(f"  assign {nm} = {inner};")
        expr = expr[:m.start()] + nm + expr[j:]


def v2005(text):
    """One module text (head line, wire lines, assign lines, endmodule): strip the N'(...) casts."""
    lines = text.rstrip("\n").split("\n")
    head, tail = lines[0], lines[-1]
    assert head.startswith("module ") and tail == "endmodule", head
    decl, asg, nw, na, ctr = [], [], [], [], [0]
    for ln in lines[1:-1]:
        if ln.startswith("  wire "):
            decl.append(ln)
        else:
            m = re.match(r"^  assign (\S+) = (.*);$", ln)
            assert m, ln
            asg.append(f"  assign {m.group(1)} = {_conv(m.group(2), nw, na, ctr)};")
    out = "\n".join([head] + decl + nw + na + asg + [tail]) + "\n"
    assert "'(" not in out, "cast left over"
    return out


# ---------------- stage texts ----------------
def stage_texts(mul, form, tag, bad=False):
    """Dict of stage module texts; module names start with mlkem_bfly_<tag>_.
    bad=True changes one constant of the reduction (control (a))."""
    pf = f"mlkem_bfly_{tag}"
    info = B.mulinfo(mul, form == "sep")
    W1, hi = info["W1"], info["hi"]
    t1 = B.st1_text(info)
    head = f"module st1(input [11:0] v, input [11:0] w, output [{W1-1}:0] S);"
    assert t1.startswith(head), t1.split("\n")[0]
    out = dict(info=info, pf=pf)
    assert "  wire [23:0] p;\n" in t1 and "  assign p = v * w;\n" in t1
    red = t1.replace(head, f"module {pf}_red(input [23:0] p, output [{W1-1}:0] S);", 1)
    red = red.replace("  wire [23:0] p;\n", "", 1).replace("  assign p = v * w;\n", "", 1)
    red = v2005(red)
    if bad:
        # Montgomery keeps the same function if q changes (floor division), so its N' constant is changed instead
        old, newc = ((f"'d{info['Ninv']}", f"'d{info['Ninv'] + 1}") if info["kind"] == "mont" else ("'d3329", "'d3330"))
        assert old in red
        red = red.replace(old, newc, 1)
    out["mulp"] = (f"module {pf}_mulp(input [11:0] a, input [11:0] wr, output [23:0] P);\n"
                   f"  assign P = a * wr;\nendmodule\n")
    out["red"] = red
    out["st1"] = (f"module {pf}_st1(input [11:0] a, input [11:0] wr, output [{W1-1}:0] S);\n  wire [23:0] P;\n"
                  f"  {pf}_mulp m(.a(a), .wr(wr), .P(P));\n  {pf}_red r(.p(P), .S(S));\nendmodule\n")
    out["pre"] = (f"module {pf}_pre(input mode, input [11:0] u, input [11:0] v, output [11:0] a);\n"
                  f"  wire [12:0] d;\n  wire ge;\n  wire [11:0] dm;\n"
                  f"  assign d = {{1'b0, v}} + 13'd{Q} - {{1'b0, u}};\n  assign ge = d >= 13'd{Q};\n"
                  f"  assign dm = ge ? d[11:0] - 12'd{Q} : d[11:0];\n  assign a = mode ? dm : v;\nendmodule\n")
    t2 = B.st2_text(info, form)
    st2ct = v2005(t2.replace("module st2(", f"module {pf}_st2ct(", 1))
    vv = B.V()
    s = vv.wire("sg", 13, "13'(u) + 13'(v)")
    xg = B.corr_to(vv, s, 13, 2 * Q - 2, 1, "x")[0]
    yg = B.corr(vv, "S", W1, hi, "y")
    st2gs = v2005(f"module {pf}_st2gs(input [11:0] u, input [11:0] v, input [{W1-1}:0] S, output [11:0] x, output [11:0] y);\n"
                  f"{vv.body()}\n  assign x = {xg};\n  assign y = {yg};\nendmodule\n")
    st2 = (f"module {pf}_st2(input mode, input [11:0] u, input [11:0] v, input [{W1-1}:0] S, output [11:0] x, output [11:0] y);\n"
           f"  wire [11:0] xc;\n  wire [11:0] yc;\n  wire [11:0] xg;\n  wire [11:0] yg;\n"
           f"  {pf}_st2ct c(.u(u), .S(S), .x(xc), .y(yc));\n  {pf}_st2gs g(.u(u), .v(v), .S(S), .x(xg), .y(yg));\n"
           f"  assign x = mode ? xg : xc;\n  assign y = mode ? yg : yc;\nendmodule\n")
    out.update(st2ct=st2ct, st2gs=st2gs, st2=st2)
    return out


def top_text(tag, W1):
    """Top module. PIPE check: any PIPE other than 0, 1, 2 instantiates a module that does not exist, so
    simulation / synthesis stops (Verilog-2005 has no $error)."""
    pf = f"mlkem_bfly_{tag}"
    p0 = f"""    if (PIPE == 0) begin : g_p0
      wire [{W1-1}:0] S;
      {pf}_st1 s1(.a(a), .wr(wr), .S(S));
      {pf}_st2 s2(.mode(mode), .u(u), .v(v), .S(S), .x(x), .y(y));
    end else """
    p1 = f"""if (PIPE == 1) begin : g_p1
      wire [{W1-1}:0] S;
      reg [{W1-1}:0] S_r;
      reg [11:0] u_r, v_r;
      reg mode_r;
      {pf}_st1 s1(.a(a), .wr(wr), .S(S));
      always @(posedge clk) begin
        if (!rst_n) begin
          S_r <= {W1}'d0; u_r <= 12'd0; v_r <= 12'd0; mode_r <= 1'b0;
        end else begin
          S_r <= S; u_r <= u; v_r <= v; mode_r <= mode;
        end
      end
      {pf}_st2 s2(.mode(mode_r), .u(u_r), .v(v_r), .S(S_r), .x(x), .y(y));
    end else """
    p2 = f"""if (PIPE == 2) begin : g_p2
      wire [23:0] P;
      wire [{W1-1}:0] S;
      reg [23:0] P_r;
      reg [{W1-1}:0] S_r;
      reg [11:0] u_r1, v_r1, u_r2, v_r2;
      reg mode_r1, mode_r2;
      {pf}_mulp m(.a(a), .wr(wr), .P(P));
      always @(posedge clk) begin
        if (!rst_n) begin
          P_r <= 24'd0; u_r1 <= 12'd0; v_r1 <= 12'd0; mode_r1 <= 1'b0;
        end else begin
          P_r <= P; u_r1 <= u; v_r1 <= v; mode_r1 <= mode;
        end
      end
      {pf}_red r(.p(P_r), .S(S));
      always @(posedge clk) begin
        if (!rst_n) begin
          S_r <= {W1}'d0; u_r2 <= 12'd0; v_r2 <= 12'd0; mode_r2 <= 1'b0;
        end else begin
          S_r <= S; u_r2 <= u_r1; v_r2 <= v_r1; mode_r2 <= mode_r1;
        end
      end
      {pf}_st2 s2(.mode(mode_r2), .u(u_r2), .v(v_r2), .S(S_r), .x(x), .y(y));
    end else """
    bad = f"""begin : g_bad
      // PIPE check: this module does not exist, so elaboration stops here for any PIPE outside the supported set.
      {pf}_ERROR_PIPE_value_not_supported bad_pipe_value();
    end
"""
    return f"""module {pf} #(parameter PIPE = 0) (
  input wire clk, input wire rst_n,
  input wire mode,
  input wire [11:0] u, input wire [11:0] v, input wire [11:0] wr,
  output wire [11:0] x, output wire [11:0] y);
  wire [11:0] a;
  {pf}_pre pre(.mode(mode), .u(u), .v(v), .a(a));
  generate
{p0 + p1 + p2 + bad}  endgenerate
endmodule
"""


def file_head(mul, form, tag, info):
    c = info.get("scale", 1)
    pf = f"mlkem_bfly_{tag}"
    lo, hi, W1 = info["lo"], info["hi"], info["W1"]
    t = [f"// {pf}: ML-KEM (FIPS 203) combined CT / GS NTT butterfly, plain Verilog-2005.\n",
         "// Generated by gen_rtl.py; do not edit by hand.\n"]
    t.append(f"// Multiplier {mul}, after-multiply form {form}; reduction output S in [{lo},{hi}] ({W1} bits).\n")
    t.append(f"""//
// PORTS
//   clk, rst_n : used only when PIPE >= 1. Present (unused) when PIPE = 0.
//   mode       : 0 = CT butterfly (forward NTT), FIPS 203 Algorithm 9 lines 8-10, with zeta = zetas[i]:
//                    u = f[j], v = f[j+len]  ->  x = f[j]     = (u + zeta*v) mod q
//                                                y = f[j+len] = (u - zeta*v) mod q
//                1 = GS butterfly (inverse NTT), FIPS 203 Algorithm 10 lines 8-10, with zeta = zetas[i]:
//                    u = f[j], v = f[j+len]  ->  x = f[j]     = (u + v) mod q
//                                                y = f[j+len] = zeta*(v - u) mod q
//                The final multiplication by 128^-1 = 3303 mod q of Algorithm 10 is NOT done here (do it outside the butterfly).
//   u, v       : data, must be in [0,{Q}). q = {Q}. An input outside [0,q) gives an undefined result.
//   wr         : twiddle ROM value, must be in [0,q): wr = zeta * c^-1 mod q with c = {c}
//                (c = 1 means wr = zeta). Load the 128 ROM words from zetas_{tag}.hex
//                (one 3-digit hex word per line, line k = zetas[k] * c^-1 mod q, k = 0..127, FIPS 203 Appendix A order).
//   x, y       : results, exactly in [0,q).
//
// TIMING
//   Latency = PIPE clock cycles, throughput = 1 butterfly per cycle, no valid signal (the caller tracks the latency).
//   PIPE = 0 : purely combinational.  PIPE = 1 : one register stage after the multiplier reduction.
//   PIPE = 2 : two register stages, after the raw product and after the reduction.
//   PIPE must be 0, 1 or 2; any other value stops elaboration (see g_bad below).
//   Reset: synchronous, active low (rst_n = 0 clears the data registers to 0; there is no reset on anything else).
//   With PIPE = 2 the outputs are still 0 on the first clock edge after rst_n is released.
//   There are NO registers on the inputs or on the outputs: even with PIPE >= 1 the first stage (from u, v, wr to the
//   first register) and the last stage (from the last register to x, y) are combinational paths in the caller's
//   timing budget.
//
// This file starts with `default_nettype none and restores `default_nettype wire at the end; it declares no timescale directive.
""")
    return "".join(t)


def assemble(mul, form, tag, info, parts):
    order = [parts["pre"], parts["mulp"], parts["red"], parts["st1"], parts["st2ct"], parts["st2gs"], parts["st2"],
             top_text(tag, info["W1"])]
    body = file_head(mul, form, tag, info) + "`default_nettype none\n" + "".join(order) + "`default_nettype wire\n"
    assert all(ord(ch) < 128 for ch in body), "not ASCII"
    assert "`timescale 1ns" not in body
    return body


def appendix_zetas(refdir):
    z = []
    for ln in open(os.path.join(refdir, "fips203_appendixA.txt"), encoding="utf-8"):
        if ln.startswith("#"):
            if len(z) >= 128:
                break
            continue
        z += [int(t) for t in ln.split()]
    assert len(z) == 128 and z[0] == 1 and z[1] == 1729 and z[127] == 2154, len(z)
    return z


def hx(v):
    return "%03x" % v


def write(path, txt):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", newline="\n", encoding="utf-8") as f:
        f.write(txt)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--vec", required=True)
    ap.add_argument("--ref", default=os.path.join(HERE, "ref"))
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    out = os.path.abspath(a.out)
    zet = appendix_zetas(a.ref)
    trip = []
    for ln in open(os.path.join(a.vec, "bfly_ct.hex")):
        u, v, w = (int(t, 16) for t in ln.split()[:3])
        trip.append((u, v, w))
    tags = []
    for mul, form in [(m, "fuse") for m in MULS] + [BASELINE]:
        tag = mul if form == "fuse" else f"{mul}_{form}"
        parts = stage_texts(mul, form, tag)
        info = parts["info"]
        body = assemble(mul, form, tag, info, parts)
        c = info.get("scale", 1)
        write(os.path.join(out, f"mlkem_bfly_{tag}.v"), body)
        ci = pow(c, -1, Q)
        write(os.path.join(out, f"zetas_{tag}.hex"), "\n".join(hx(z * ci % Q) for z in zet) + "\n")
        ct = [" ".join(hx(t) for t in (u, v, w * ci % Q, (u + v * w) % Q, (u - v * w) % Q)) for u, v, w in trip]
        gs = [" ".join(hx(t) for t in (u, v, w * ci % Q, (u + v) % Q, (w * (v - u)) % Q)) for u, v, w in trip]
        write(os.path.join(out, "vec", f"{tag}_ct.hex"), "\n".join(ct) + "\n")
        write(os.path.join(out, "vec", f"{tag}_gs.hex"), "\n".join(gs) + "\n")
        write(os.path.join(out, f"info_{tag}.json"),
              json.dumps(dict(tag=tag, mul=mul, form=form, c=c, ci=ci, lo=info["lo"], hi=info["hi"], W1=info["W1"]), indent=1))
        # control (a): one constant of the reduction is wrong (module names stay the same; compiled alone)
        bp = stage_texts(mul, form, tag, bad=True)
        write(os.path.join(out, "ctrl", f"{tag}_st1_badconst.v"),
              f"// Control (a): one constant of {bp['pf']}_red is wrong (+1; Montgomery: the N' constant, others: q 3329 -> 3330).\n"
              + bp["mulp"] + bp["red"] + bp["st1"])
        # control (b): u and v swapped on the GS path
        write(os.path.join(out, "ctrl", f"{tag}_swapuv.v"),
              f"// Control (b): u and v swapped on the GS path (compile together with mlkem_bfly_{tag}.v)\n"
              f"module mlkem_bfly_{tag}_swapuv #(parameter PIPE = 0) (input clk, input rst_n, input mode,\n"
              f"  input [11:0] u, input [11:0] v, input [11:0] wr, output [11:0] x, output [11:0] y);\n"
              f"  mlkem_bfly_{tag} #(.PIPE(PIPE)) d(.clk(clk), .rst_n(rst_n), .mode(mode),\n"
              f"    .u(mode ? v : u), .v(mode ? u : v), .wr(wr), .x(x), .y(y));\nendmodule\n")
        tags.append(tag)
        print("made", tag, "c =", c, "S in [%d,%d] W1=%d" % (info["lo"], info["hi"], info["W1"]))
    write(os.path.join(out, "tags.txt"), "\n".join(tags) + "\n")


if __name__ == "__main__":
    main()
