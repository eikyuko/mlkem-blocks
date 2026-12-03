"""ML-KEM (FIPS 203) NTT reference model - standard library only.

Algorithms 9, 10, 11 and 12 of FIPS 203 (final, 2024-08-13), transcribed line by line.
Checked against the NIST text (2026-12-01): the lines of Algorithms 9 and 10 and the two tables of Appendix A
(zetas and gammas, 256 values) were compared with the body text of the NIST PDF; the tables are kept in
fips203_appendixA.txt and all values match. The lines of Algorithm 12 were not seen in the source;
Algorithms 11 and 12 are checked against a schoolbook product (X^256 + 1) on 1000 random pairs (test_ref.py).
"""

Q = 3329          # eq. (2.1)  q = 2^8 * 13 + 1
ZETA = 17         # primitive 256th root of unity mod q
N = 256


def bitrev7(i):
    """BitRev7(i): reverse the bits of a 7-bit integer (FIPS 203 sec. 2.3)."""
    assert 0 <= i < 128
    r = 0
    for _ in range(7):
        r = (r << 1) | (i & 1)
        i >>= 1
    return r


# zetas[i] = ZETA^BitRev7(i) mod q, i = 0..127  (same values as the Appendix A table)
ZETAS = [pow(ZETA, bitrev7(i), Q) for i in range(128)]

# ZETA^(2*BitRev7(i)+1), used by Algorithm 11
GAMMAS = [pow(ZETA, 2 * bitrev7(i) + 1, Q) for i in range(128)]

INV128 = 3303     # 128^-1 mod q (last line of Algorithm 10)


def ntt(f):
    """Algorithm 9  NTT(f)  (p.26).

    1: fh <- f
    2: i <- 1
    3: for (len <- 128; len >= 2; len <- len/2)
    4:   for (start <- 0; start < 256; start <- start + 2*len)
    5:     zeta <- ZETA^BitRev7(i) mod q
    6:     i <- i + 1
    7:     for (j <- start; j < start + len; j++)
    8:       t <- zeta * fh[j+len]
    9:       fh[j+len] <- fh[j] - t
    10:      fh[j] <- fh[j] + t
    """
    assert len(f) == N
    fh = [x % Q for x in f]
    i = 1
    ln = 128
    while ln >= 2:
        for start in range(0, 256, 2 * ln):
            zeta = ZETAS[i]
            i += 1
            for j in range(start, start + ln):
                t = (zeta * fh[j + ln]) % Q
                fh[j + ln] = (fh[j] - t) % Q
                fh[j] = (fh[j] + t) % Q
        ln //= 2
    return fh


def intt(fh):
    """Algorithm 10  NTT^-1(fh)  (p.26).

    1: f <- fh
    2: i <- 127
    3: for (len <- 2; len <= 128; len <- 2*len)
    4:   for (start <- 0; start < 256; start <- start + 2*len)
    5:     zeta <- ZETA^BitRev7(i) mod q
    6:     i <- i - 1
    7:     for (j <- start; j < start + len; j++)
    8:       t <- f[j]
    9:       f[j] <- t + f[j+len]
    10:      f[j+len] <- zeta * (f[j+len] - t)
    11: f <- f * 3303 mod q
    """
    assert len(fh) == N
    f = [x % Q for x in fh]
    i = 127
    ln = 2
    while ln <= 128:
        for start in range(0, 256, 2 * ln):
            zeta = ZETAS[i]
            i -= 1
            for j in range(start, start + ln):
                t = f[j]
                f[j] = (t + f[j + ln]) % Q
                f[j + ln] = (zeta * (f[j + ln] - t)) % Q
        ln *= 2
    return [(x * INV128) % Q for x in f]


def base_case_multiply(a0, a1, b0, b1, gamma):
    """Algorithm 12  BaseCaseMultiply(a0,a1,b0,b1,gamma)  (p.27, lines not seen in the source).

    1: c0 <- a0*b0 + a1*b1*gamma
    2: c1 <- a0*b1 + a1*b0
    3: return (c0, c1)
    """
    c0 = (a0 * b0 + a1 * b1 * gamma) % Q
    c1 = (a0 * b1 + a1 * b0) % Q
    return c0, c1


def multiply_ntts(fh, gh):
    """Algorithm 11  MultiplyNTTs(fh, gh)  (p.27; checked by the schoolbook comparison, not line by line).

    1: for (i <- 0; i < 128; i++)
    2:   (h[2i], h[2i+1]) <- BaseCaseMultiply(fh[2i], fh[2i+1], gh[2i], gh[2i+1], ZETA^(2*BitRev7(i)+1))
    4: return h
    """
    assert len(fh) == N and len(gh) == N
    h = [0] * N
    for i in range(128):
        h[2 * i], h[2 * i + 1] = base_case_multiply(
            fh[2 * i], fh[2 * i + 1], gh[2 * i], gh[2 * i + 1], GAMMAS[i])
    return h


def schoolbook(f, g):
    """Schoolbook product: f*g mod (X^256 + 1, q)."""
    r = [0] * N
    for i in range(N):
        if f[i] == 0:
            continue
        for j in range(N):
            k = i + j
            term = f[i] * g[j]
            if k >= N:
                r[k - N] = (r[k - N] - term) % Q
            else:
                r[k] = (r[k] + term) % Q
    return r
