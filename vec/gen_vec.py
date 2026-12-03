"""Test vector generator (fixed seed, reproducible).

Usage: python3 gen_vec.py [OUTDIR]     (default: the directory of this script)

bfly_ct.hex / bfly_gs.hex : one line per butterfly: u v w x y (hex, space separated; $readmemh reads blanks as separators).
ntt_in.hex / ntt_out.hex  : 100 polynomials, one value per line, 256 values per polynomial, concatenated.
intt_in.hex / intt_out.hex: 100 other random polynomials and their NTT^-1 (including the 128^-1 = 3303 multiplication).
zetas.hex                 : zetas[0..127], one value per line.
bad_point.hex             : one (u v w) point where a control butterfly is made wrong (not a corner point).
"""
import itertools
import os
import random
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "ref"))
import mlkem_ntt as m

Q = m.Q
N_RANDOM = 100000
N_POLY = 100
SEED = 20261201
BAD_INDEX = 54321          # index inside the random part
OUT = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else HERE


def w(name, lines):
    os.makedirs(OUT, exist_ok=True)
    with open(os.path.join(OUT, name), "w", newline="\n") as fh:
        fh.write("\n".join(lines) + "\n")


def h(v):
    return "%03x" % v


def main():
    rng = random.Random(SEED)
    corners = [0, 1, Q - 1, Q - 2]
    trip = list(itertools.product(corners, repeat=3))
    trip += [(rng.randrange(Q), rng.randrange(Q), rng.randrange(Q)) for _ in range(N_RANDOM)]

    ct = []
    gs = []
    for u, v, wv in trip:
        ct.append(" ".join(h(t) for t in (u, v, wv, (u + v * wv) % Q, (u - v * wv) % Q)))
        gs.append(" ".join(h(t) for t in (u, v, wv, (u + v) % Q, ((u - v) * wv) % Q)))
    w("bfly_ct.hex", ct)
    w("bfly_gs.hex", gs)

    bad = trip[len(corners) ** 3 + BAD_INDEX]
    assert not any(t in corners for t in bad), "the bad point must not contain a corner value"
    w("bad_point.hex", [h(t) for t in bad])

    polys = [[rng.randrange(Q) for _ in range(256)] for _ in range(N_POLY)]
    w("ntt_in.hex", [h(x) for p in polys for x in p])
    w("ntt_out.hex", [h(x) for p in polys for x in m.ntt(p)])
    ipolys = [[rng.randrange(Q) for _ in range(256)] for _ in range(N_POLY)]
    w("intt_in.hex", [h(x) for p in ipolys for x in p])
    w("intt_out.hex", [h(x) for p in ipolys for x in m.intt(p)])
    w("zetas.hex", [h(z) for z in m.ZETAS])
    print("bfly lines:", len(trip), "bad point (u,v,w):", bad)


if __name__ == "__main__":
    main()
