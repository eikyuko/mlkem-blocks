import os
import random
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mlkem_ntt as m


class TestRef(unittest.TestCase):
    def test_zetas_head_and_order(self):
        # zetas[1..3] = 1729, 2580, 3289 (FIPS 203 Appendix A), zetas[0] = 1
        self.assertEqual(m.ZETAS[0], 1)
        self.assertEqual(m.ZETAS[1:4], [1729, 2580, 3289])
        self.assertEqual(pow(m.ZETA, 128, m.Q), m.Q - 1)
        self.assertEqual(pow(m.ZETA, 256, m.Q), 1)
        self.assertEqual((128 * m.INV128) % m.Q, 1)

    def test_roundtrip_1000(self):
        rng = random.Random(203)
        for _ in range(1000):
            f = [rng.randrange(m.Q) for _ in range(256)]
            self.assertEqual(m.intt(m.ntt(f)), f)

    def test_multiply_1000(self):
        rng = random.Random(2031)
        for _ in range(1000):
            f = [rng.randrange(m.Q) for _ in range(256)]
            g = [rng.randrange(m.Q) for _ in range(256)]
            got = m.intt(m.multiply_ntts(m.ntt(f), m.ntt(g)))
            self.assertEqual(got, m.schoolbook(f, g))


if __name__ == "__main__":
    unittest.main(verbosity=2)
