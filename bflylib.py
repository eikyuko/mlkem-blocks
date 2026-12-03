"""bflylib: the small expression generator behind gen_rtl.py (self-contained; needs only numpy).

It writes the combinational stages of one ML-KEM butterfly as flat Verilog text:
  st1 : v * w  ->  S, with S == v*w*c (mod q) and S in a range [lo, hi] found by exhaustive enumeration
  st2 : (u, S) -> (x, y) = (u + S mod q, u - S mod q)
Multiplier forms handled: barC1 (Barrett-style with a short parallel correction), kred2 (two K-RED rounds, c = 169),
mont16 (Montgomery with R = 2^16, c = R^-1 mod q).
"""
import numpy as np

Q = 3329
_A = np.arange(Q, dtype=np.int64)
_AB = None


def ab_grid():
    """All (a, b) pairs in [0, q)^2 as two flat arrays (cached)."""
    global _AB
    if _AB is None:
        _AB = (np.repeat(_A, Q), np.tile(_A, Q))
    return _AB


def bits(n):
    return max(1, int(n).bit_length())


class V:
    """Collects wire declarations and assignments of one module body."""

    def __init__(self):
        self.decl, self.asg = [], []

    def wire(self, name, width, expr):
        self.decl.append(f"  wire [{width-1}:0] {name};")
        self.asg.append(f"  assign {name} = {expr};")
        return name

    def body(self):
        return "\n".join(self.decl + self.asg)


class Pre:
    """Wraps V so that every wire name gets a prefix (two corrections in one module must not share names)."""

    def __init__(self, v, p):
        self._v, self._p = v, p

    def wire(self, base, width, expr):
        return self._v.wire(f"{self._p}_{base}", width, expr)


def plan_reduce(H, cmax=3, nmax=6):
    """y in [0, H] -> r in [0, q). Small ranges use parallel corrections only; otherwise a truncated Barrett step
    plus parallel corrections. The parameters are found by enumeration."""
    if H // Q <= nmax:
        return {"kind": "cmp", "n": H // Q, "H": H}
    best = None
    for s in range(0, bits(H) - 4):
        ys = np.arange((H >> s) + 1, dtype=np.int64)
        ymin = ys << s
        ymax = np.minimum(ymin + (1 << s) - 1, H)
        for K in range(12, 34):
            m = (1 << K) // Q
            if m == 0:
                continue
            q1 = (ys * m) >> K
            if (ymin - q1 * Q).min() < 0:
                continue
            c = int((ymax - q1 * Q).max() // Q)
            if c <= cmax:
                cost = bits(int(ys.max())) * bits(m)
                if best is None or cost < best["cost"] or (cost == best["cost"] and c < best["C"]):
                    best = {"kind": "bar", "s": s, "K": K, "m": m, "C": c, "cost": cost, "H": H,
                            "q1max": int(q1.max())}
                break
    return best


def emit_corr(v, y, W, n, tag):
    """y in [0, (n+1)q) -> y mod q: n constant compares, n subtractions of the low 12 bits, priority select."""
    lo = f"{y}[11:0]" if W >= 12 else f"12'({y})"
    if n == 0:
        return lo
    ge = [None] + [v.wire(f"ge{tag}{k}", 1, f"{y} >= {W}'d{k * Q}") for k in range(1, n + 1)]
    d = [lo] + [v.wire(f"d{tag}{k}", 12, f"{lo} - 12'd{(k * Q) % 4096}") for k in range(1, n + 1)]
    e = d[0]
    for k in range(1, n + 1):
        e = f"{ge[k]} ? {d[k]} : ({e})"
    return v.wire(f"r{tag}", 12, e)


def emit_reduce(v, y, H, plan):
    W = bits(H)
    if plan["kind"] == "cmp":
        return emit_corr(v, y, W, plan["n"], "c")
    s, K, m, C = plan["s"], plan["K"], plan["m"], plan["C"]
    ysw = bits(H >> s)
    ys = v.wire("ys", ysw, f"{y}[{W-1}:{s}]") if s else y
    pw = ysw + bits(m)
    prod = v.wire("bp", pw, f"{pw}'({ys}) * {pw}'d{m}")
    q1w = bits(plan["q1max"])
    q1 = v.wire("q1", q1w, f"{prod}[{pw-1}:{K}]" if pw - 1 >= K else "0")
    nb = bits((C + 1) * Q - 1)
    qq = v.wire("qq", nb, f"{nb}'({nb}'({q1}) * {nb}'d{Q})")
    rr = v.wire("rr", nb, f"{y}[{nb-1}:0] - {qq}" if W >= nb else f"{nb}'({y}) - {qq}")
    return emit_corr(v, rr, nb, C, "k")


def corr_to(v, y, W, H, m, tag):
    """y in [0, H] -> [0, m*q) (m = 1: full reduction). Parallel compares, low-bit subtractions, priority select."""
    n = H // Q
    ow = bits(m * Q - 1)
    lo = f"{y}[{ow-1}:0]" if W >= ow else f"{ow}'({y})"
    ks = list(range(m, n + 1))
    if not ks:
        return lo, ow
    e = lo
    for k in ks:
        ge = v.wire(f"ge{tag}{k}", 1, f"{y} >= {W}'d{k * Q}")
        d = v.wire(f"d{tag}{k}", ow, f"{lo} - {ow}'d{((k - m + 1) * Q) % (1 << ow)}")
        e = f"{ge} ? {d} : ({e})"
    return v.wire(f"r{tag}", ow, e), ow


def corr(v, y, W, H, tag):
    """y in [0, H] -> [0, q): parallel compares if at most 7 are needed, else a short Barrett step."""
    if H // Q <= 7:
        return corr_to(v, y, W, H, 1, tag)[0]
    return emit_reduce(Pre(v, tag), y, H, plan_reduce(H, cmax=3))


# ---------------- multiplier front end ----------------
MULS_KRED = {"kred2": 2}
MULS_MONT = {"mont16": 16}


def mulinfo(mul, full):
    """Range, width and plan of the S that st1 produces. full: S in [0, q) (the separate-adder baseline)."""
    if mul in MULS_KRED or mul in MULS_MONT:
        a, b = ab_grid()
        PV = a * b
        if mul in MULS_KRED:
            vals = 13 * (PV & 255) - (PV >> 8)
            c = 13
            vals = 13 * (vals & 255) - (vals >> 8)
            c = 169
            info = dict(mul=mul, kind="kred", rounds=2)
        else:
            k = MULS_MONT[mul]
            Rr = 1 << k
            m = ((PV % Rr) * ((-pow(Q, -1, Rr)) % Rr)) % Rr
            vals = (PV + m * Q) >> k
            c = pow(Rr, -1, Q)
            info = dict(mul=mul, kind="mont", k=k, Ninv=(-pow(Q, -1, Rr)) % Rr)
        assert not ((vals - PV * c) % Q).any(), mul
        lo0, hi0 = int(vals.min()), int(vals.max())
        t = -(-max(0, -lo0) // Q)
        info.update(scale=c, t=t, lo0=lo0, h0=hi0 + t * Q)
        if full:
            return dict(info, lo=0, hi=Q - 1, W1=12)
        return dict(info, lo=lo0 + t * Q, hi=hi0 + t * Q, W1=bits(hi0 + t * Q))
    if mul == "barC1":
        H = (Q - 1) ** 2
        plan = plan_reduce(H, cmax=1)
        info = dict(mul=mul, kind="bar", plan=plan)
        if full:
            return dict(info, lo=0, hi=Q - 1, W1=12)
        a, b = ab_grid()
        x = a * b
        rr = x - (((x >> plan["s"]) * plan["m"]) >> plan["K"]) * Q
        nb = bits((plan["C"] + 1) * Q - 1)
        return dict(info, lo=int(rr.min()), hi=int(rr.max()), W1=nb, nb=nb)
    raise ValueError("unknown multiplier form " + mul)


def emit_bar_pre(v, y, H, plan):
    """Barrett step up to (not including) the last parallel correction: returns (rr wire, width)."""
    W = bits(H)
    s, K, m, C = plan["s"], plan["K"], plan["m"], plan["C"]
    ysw = bits(H >> s)
    ys = v.wire("ys", ysw, f"{y}[{W-1}:{s}]") if s else y
    pw = ysw + bits(m)
    prod = v.wire("bp", pw, f"{pw}'({ys}) * {pw}'d{m}")
    q1 = v.wire("q1", bits(plan["q1max"]), f"{prod}[{pw-1}:{K}]" if pw - 1 >= K else "0")
    nb = bits((C + 1) * Q - 1)
    qq = v.wire("qq", nb, f"{nb}'({nb}'({q1}) * {nb}'d{Q})")
    return v.wire("rr", nb, f"{y}[{nb-1}:0] - {qq}"), nb


def st1_text(info):
    v = V()
    p = v.wire("p", 24, "v * w")
    if info["kind"] in ("kred", "mont"):
        W1, full = info["W1"], info["W1"] == 12 and info["hi"] == Q - 1
        Wi = bits(info["h0"])
        if info["kind"] == "kred":
            # K-RED: y1 = 13*P[7:0] - P[23:8] (18-bit two's complement); kred2 repeats once: y2 = 13*y1[7:0] - (y1 >>> 8)
            a = v.wire("ka", 18, "18'(%s[7:0]) * 18'd13" % p)
            y = v.wire("y1", 18, f"{a} - 18'({p}[23:8])")
            if info["rounds"] == 2:
                a2 = v.wire("kb", 18, "18'(%s[7:0]) * 18'd13" % y)
                y = v.wire("y2", 18, f"{a2} - {{{{8{{{y}[17]}}}}, {y}[17:8]}}")
            tq = info["t"] * Q
            y = v.wire("yo", 18, f"{y} + 18'd{tq}") if tq else y
            S0 = v.wire("S0", Wi, f"{y}[{Wi-1}:0]")
        else:
            k = info["k"]
            m = v.wire("m", k, f"{p}[{k-1}:0] * {k}'d{info['Ninv']}")
            mq = v.wire("mq", 29, f"29'({m}) * 29'd{Q}")
            sm = v.wire("sm", 29, f"29'({p}) + {mq}")
            S0 = v.wire("S0", Wi, f"{sm}[{k+Wi-1}:{k}]")
        out = corr_to(v, S0, Wi, info["h0"], 1, "f")[0] if full else S0
        return f"module st1(input [11:0] v, input [11:0] w, output [{W1-1}:0] S);\n{v.body()}\n  assign S = {out};\nendmodule\n"
    plan = info["plan"]
    rr, nb = emit_bar_pre(v, p, (Q - 1) ** 2, plan)
    out = emit_corr(v, rr, nb, plan["C"], "k") if info["W1"] == 12 and info["hi"] == Q - 1 else rr
    return f"module st1(input [11:0] v, input [11:0] w, output [{info['W1']-1}:0] S);\n{v.body()}\n  assign S = {out};\nendmodule\n"


def st2_text(info, form):
    """Module st2 (u, S -> x, y) for the after-multiply form 'sep' (S in [0,q)) or 'fuse' (S in [lo,hi])."""
    v = V()
    lo, hi, W1 = info["lo"], info["hi"], info["W1"]
    if form == "sep":
        s = v.wire("s", 13, "13'(u) + 13'(S)")
        x = corr(v, s, 13, 2 * Q - 2, "a")
        d = v.wire("d", 13, f"13'(u) - 13'(S) + 13'd{Q}")
        y = corr(v, d, 13, 2 * Q - 1, "s")
    elif form == "fuse":
        HX = hi + Q - 1
        K = -(-hi // Q) * Q
        W = bits(max(HX, K + Q - 1))
        X = v.wire("X", W, f"{W}'(u) + {W}'(S)")
        x = corr(v, X, W, HX, "a")
        Y = v.wire("Y", W, f"{W}'(u) - {W}'(S) + {W}'d{K}")
        y = corr(v, Y, W, K + Q - 1 - lo, "s")
    else:
        raise ValueError(form)
    return (f"module st2(input [11:0] u, input [{W1-1}:0] S, output [11:0] x, output [11:0] y);\n{v.body()}\n"
            f"  assign x = {x};\n  assign y = {y};\nendmodule\n")
