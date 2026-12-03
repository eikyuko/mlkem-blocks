"""Expected values and test vectors for the ML-KEM NTT core kit (python3 + numpy).

The expected values come from the FIPS 203 reference model public/ref/mlkem_ntt.py (Algorithms 9 to 12) and from
the constant factors that the core leaves in its results (see README, section "Commands and constants"):

  q = 3329,  c = 169 = 2^-16 mod q,  c^-1 = 2^16 mod q = 2285
  NTT     dst = NTT(f)                              (Algorithm 9)
  INTT    dst = NTT^-1(f)                           (Algorithm 10, including the factor 3303 = 128^-1)
  INTT_M  dst = c^-1 * NTT^-1(f)                    (removes the factor c that BCM leaves)
  BCM     dst = c * MultiplyNTTs(f, g)              (Algorithm 11; one factor c is left in the result)
  ACC     dst = dst + c * MultiplyNTTs(f, g)
  CMUL    dst = 2^16 * f

The program NTT f, NTT g, BCM, INTT_M therefore gives the schoolbook product f*g mod (X^256 + 1, q).
"""
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
KIT = os.path.dirname(HERE)
PUBLIC = os.path.dirname(KIT)
sys.path.insert(0, os.path.join(PUBLIC, "ref"))
import mlkem_ntt as M  # noqa: E402

Q = M.Q
N = M.N
C = pow(2, -16, Q)          # 169
C_INV = pow(2, 16, Q)       # 2285
assert C == 169 and C_INV == 2285 and (C * C_INV) % Q == 1

# Busy cycles per command for every (NBF, LR, PIPE): NTT, INTT (= INTT_M), BCM (= ACC), CMUL.
# Cycle 0 is the first cycle with busy = 1. Measured in simulation, see README.
CYCLES = {
    (1, 1, 0): (898, 1154, 645, 258), (1, 1, 1): (898, 1154, 645, 258), (1, 1, 2): (900, 1156, 650, 260),
    (1, 2, 0): (898, 1154, 645, 258), (1, 2, 1): (900, 1156, 648, 260), (1, 2, 2): (900, 1156, 650, 260),
    (2, 1, 0): (449, 577, 324, 129), (2, 1, 1): (450, 578, 325, 130), (2, 1, 2): (451, 579, 329, 131),
    (2, 2, 0): (450, 578, 325, 130), (2, 2, 1): (451, 579, 326, 131), (2, 2, 2): (452, 580, 330, 132),
}


def exp_ntt(f):
    return M.ntt(f)


def exp_intt(f):
    return M.intt(f)


def exp_inttm(f):
    return [(x * C_INV) % Q for x in M.intt(f)]


def exp_bcm(f, g):
    return [(x * C) % Q for x in M.multiply_ntts(f, g)]


def exp_acc(a, f, g):
    return [(x + y) % Q for x, y in zip(a, exp_bcm(f, g))]


def exp_cmul(f):
    return [(x * C_INV) % Q for x in f]


def schoolbook(f, g):
    """f*g mod (X^256 + 1, q) by a numpy convolution."""
    import numpy as np
    full = np.convolve(np.array(f, dtype=np.int64), np.array(g, dtype=np.int64))
    r = full[:N].copy()
    r[:len(full) - N] -= full[N:]
    return [int(x) % Q for x in r]


def words(poly):
    """128 words of 24 bit: word w = f[2w] | f[2w+1] << 12."""
    return [(poly[2 * w] % Q) | ((poly[2 * w + 1] % Q) << 12) for w in range(128)]


def make_cases(nrand, seed=20261202):
    """List of (f, g, a): zero, all q-1, single coefficients, even-only, odd-only, then random."""
    rng = random.Random(seed)

    def rp():
        return [rng.randrange(Q) for _ in range(N)]
    cases = [([0] * N, [0] * N, rp()), ([Q - 1] * N, [Q - 1] * N, [Q - 1] * N)]
    for k in list(range(0, 16)) + [31, 32, 63, 64, 127, 128, 129, 191, 192, 254, 255]:
        f = [0] * N
        f[k] = 1
        cases.append((f, rp(), rp()))
    for _ in range(4):
        cases.append(([x if i % 2 == 0 else 0 for i, x in enumerate(rp())], rp(), rp()))
        cases.append(([x if i % 2 == 1 else 0 for i, x in enumerate(rp())], rp(), rp()))
    for _ in range(nrand):
        cases.append((rp(), rp(), rp()))
    return cases


def write_vec_files(rundir, cases):
    """vec_in.hex (f, g, a per case) and vec_exp.hex (7 polynomials per case) for tb_ntt_vec.v."""
    with open(os.path.join(rundir, "vec_in.hex"), "w") as fi, open(os.path.join(rundir, "vec_exp.hex"), "w") as fe:
        for f, g, a in cases:
            for poly in (f, g, a):
                fi.write("".join("%06x\n" % x for x in words(poly)))
            for poly in (exp_ntt(f), exp_intt(f), exp_inttm(f), exp_bcm(f, g), exp_acc(a, f, g), exp_cmul(f), schoolbook(f, g)):
                fe.write("".join("%06x\n" % x for x in words(poly)))


def write_prog_files(rundir, cases):
    """prog_in.hex (f, g per vector) and prog_exp.hex (f*g per vector) for tb_ntt_apb.v."""
    with open(os.path.join(rundir, "prog_in.hex"), "w") as fi, open(os.path.join(rundir, "prog_exp.hex"), "w") as fe:
        for f, g, _a in cases:
            fi.write("".join("%06x\n" % x for x in words(f)))
            fi.write("".join("%06x\n" % x for x in words(g)))
            fe.write("".join("%06x\n" % x for x in words(schoolbook(f, g))))


def selftest():
    """Consistency checks of the expected-value functions and of the ROM file. Returns the number of checks."""
    n = 0
    rng = random.Random(7)
    with open(os.path.join(PUBLIC, "rtl", "zetas_kred2.hex")) as fh:
        rom = [int(x, 16) for x in fh.read().split()]
    assert len(rom) == 128
    for i in range(128):
        assert (rom[i] * C) % Q == M.ZETAS[i], i      # ROM word = zeta * c^-1
        n += 1
    for _ in range(20):
        f = [rng.randrange(Q) for _ in range(N)]
        g = [rng.randrange(Q) for _ in range(N)]
        a = [rng.randrange(Q) for _ in range(N)]
        assert M.intt(M.ntt(f)) == f
        prog = exp_inttm(exp_bcm(exp_ntt(f), exp_ntt(g)))
        assert prog == schoolbook(f, g) == M.schoolbook(f, g)
        assert exp_acc(a, f, g) == [(x + y) % Q for x, y in zip(a, exp_bcm(f, g))]
        assert exp_inttm(f) == [(x * C_INV) % Q for x in exp_intt(f)]
        assert exp_cmul(f) == [(x * 2285) % Q for x in f]
        n += 5
    return n


if __name__ == "__main__":
    print("PASS n=%d" % selftest())
