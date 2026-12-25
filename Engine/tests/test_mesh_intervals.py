"""Array enclosures against exact rational and high-precision arithmetic."""
from fractions import Fraction
import itertools
import math
from pathlib import Path
import sys
import unittest

import numpy as np

sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parents[1])]
from mesh_bounds import _I, _norm_upper, _sincos
from mesh_intervals import Intervals, Outline, boundary, norm_upper, orientation, sincos, upper, _separated
from scalar_enclosures import SLACK, exact_sincos

SPECIAL = np.array([0.0, -0.0, 5e-324, -5e-324, 2.2250738585072014e-308, -1e-310, 1e-200, -1e-160, 1.0, -1.0,
                    1 + 2.0 ** -52, 1 - 2.0 ** -53, 1 / 3, 0.1, -0.1, 1e16, 1e155, -1e200, 1.7976931348623157e308, -1.7976931348623157e308])


def numbers(rng, count):
    """Floats of every size, with many special and many nearly equal ones."""
    bits = rng.integers(0, 2 ** 64, count, dtype=np.uint64).view(np.float64)
    values = np.where(np.isfinite(bits), bits, 1.5)
    values = np.where(rng.random(count) < .5, rng.normal(size=count) * 10.0 ** rng.integers(-3, 4, count), values)
    return np.where(rng.random(count) < .25, rng.choice(SPECIAL, count), values)


def pairs(rng, count):
    """Intervals: single numbers, neighbours, wide ones and ones around zero."""
    a, b = numbers(rng, count), numbers(rng, count)
    kind = rng.integers(0, 4, count)
    b = np.where(kind == 0, a, np.where(kind == 1, np.nextafter(a, np.inf), np.where(kind == 2, -a, b)))
    b = np.where(np.isfinite(b), b, a)
    return np.minimum(a, b), np.maximum(a, b)


def holds(low, exact_low, exact_high, high):
    """Whether bounds enclose an exact range; infinities bound everything on their side."""
    return ((low == -math.inf or (math.isfinite(low) and Fraction(low) <= exact_low)) and
            (high == math.inf or (math.isfinite(high) and Fraction(high) >= exact_high)))


class IntervalTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(np.errstate(all="ignore"))
        self.rng = np.random.default_rng(98)

    def check(self, result, exact, scalar, overflows=lambda index: False):
        """Every element encloses its exact range, or is unknown; and is no wider than the scalar enclosure."""
        known = 0
        for index, (low, high) in enumerate(zip(result.lo.tolist(), result.hi.tolist())):
            range_ = exact(index)
            try:
                reference = scalar(index)
            except (ArithmeticError, ValueError):
                reference = None
            if math.isnan(low) or math.isnan(high):
                self.assertTrue(math.isnan(low) and math.isnan(high))
                self.assertTrue(reference is None or math.isinf(reference.hi - reference.lo) or overflows(index), index)
                continue
            self.assertIsNotNone(range_, f"{index}: a value that does not exist was enclosed")
            self.assertTrue(holds(low, *range_, high), (index, low, high))
            if reference is not None and math.isfinite(high - low):
                self.assertLessEqual(high - low, reference.hi - reference.lo + 5e-324)
            known += 1
        return known

    def test_elementary_operations_enclose_exact_results_as_tightly_as_scalar_ones(self):
        count = 6000
        (a, b), (c, d) = pairs(self.rng, count), pairs(self.rng, count)
        # Single numbers share one array for both bounds, which has its own path.
        for x, y in itertools.product((Intervals(a, b), Intervals(a)), (Intervals(c, d), Intervals(c))):
            corners = lambda i: [(Fraction(p), Fraction(q)) for p in (x.lo[i], x.hi[i]) for q in (y.lo[i], y.hi[i])]
            scalar = lambda i: (_I(x.lo[i], x.hi[i]), _I(y.lo[i], y.hi[i]))

            def spread(operation):
                def exact(i):
                    values = [operation(p, q) for p, q in corners(i)]
                    return min(values), max(values)
                return exact

            def quotient(i):
                if y.lo[i] <= 0 <= y.hi[i]:
                    return None
                return spread(lambda p, q: p / q)(i)
            self.assertGreater(self.check(x + y, spread(lambda p, q: p + q), lambda i: scalar(i)[0] + scalar(i)[1]), .9 * count)
            self.assertGreater(self.check(x - y, spread(lambda p, q: p - q), lambda i: scalar(i)[0] - scalar(i)[1]), .9 * count)
            self.assertGreater(self.check(x * y, spread(lambda p, q: p * q), lambda i: scalar(i)[0] * scalar(i)[1]), .9 * count)
            self.assertGreater(self.check(x / y, quotient, lambda i: scalar(i)[0] / scalar(i)[1],
                                          lambda i: min(abs(y.lo[i]), abs(y.hi[i])) < 1e-307), .3 * count)

            def square(i):
                p, q = Fraction(x.lo[i]), Fraction(x.hi[i])
                return 0 if p <= 0 <= q else min(p * p, q * q), max(p * p, q * q)
            self.assertGreater(self.check(x.square(), square, lambda i: scalar(i)[0] * scalar(i)[0]), .9 * count)

    def test_unknown_numbers_stay_unknown(self):
        nan, inf = math.nan, math.inf
        unknown = [Intervals(np.array([nan])), Intervals(np.array([nan]), np.array([1.0])), Intervals(np.array([0.0]), np.array([nan])),
                   Intervals(np.array([2.0]), np.array([1.0]))]
        zero, one, wide = Intervals(np.zeros(1)), Intervals(np.ones(1)), Intervals(-np.ones(1), np.ones(1))
        for a in unknown:
            for b in (zero, one, wide):
                for value in (a + b, b + a, a - b, b - a, a * b, b * a, a / one, b / a, -a, a.square(), a.intersection(b), b.intersection(a)):
                    self.assertTrue(np.isnan(value.lo[0]) and np.isnan(value.hi[0]))
                self.assertEqual(upper(norm_upper([b, a, b]))[0], inf)
                self.assertEqual(upper(norm_upper([a, b]))[0], inf)
        # Nothing times something unbounded is not nothing, and no quotient by a range around zero exists.
        endless = Intervals(np.zeros(1), np.array([inf]))
        for value in (zero * endless, endless * zero, one / wide, one / zero, zero / zero, one / Intervals(np.zeros(1), np.ones(1))):
            self.assertTrue(np.isnan(value.lo[0]) and np.isnan(value.hi[0]))
        # An overflowed bound is only ever on the outside.
        huge = Intervals(np.array([1.7e308]))
        self.assertEqual((huge + huge).hi[0], inf)
        self.assertLess((huge + huge).lo[0], inf)
        self.assertEqual((huge * huge).hi[0], inf)
        self.assertTrue(np.isnan(sincos(np.array([nan]))[0].lo[0]))
        self.assertTrue(np.isnan(sincos(np.array([inf]))[1].hi[0]))
        self.assertTrue(np.isnan(sincos(np.array([1.00001e8]))[1].hi[0]))

    def test_norms_are_upper_bounds(self):
        count = 4000
        low, high = zip(*(pairs(self.rng, count) for _ in range(3)))
        result = upper(norm_upper([Intervals(a, b) for a, b in zip(low, high)]))
        finite = 0
        for i in range(count):
            exact = sum(max(abs(Fraction(a[i])), abs(Fraction(b[i]))) ** 2 for a, b in zip(low, high))
            if math.isinf(result[i]):
                self.assertGreater(exact, Fraction(2) ** 1020)
                continue
            finite += 1
            self.assertGreaterEqual(Fraction(result[i]) ** 2, exact)
            self.assertLessEqual(result[i], _norm_upper([_I(a[i], b[i]) for a, b in zip(low, high)]) * (1 + 1e-15) + 1e-161)
        self.assertGreater(finite, count // 3)
        # Where only the roundings matter.
        plain = self.rng.uniform(1, 2, (2, count))
        for bound, values in zip(norm_upper(list(plain)).tolist(), plain.T.tolist()):
            self.assertGreaterEqual(Fraction(bound) ** 2, sum(Fraction(value) ** 2 for value in values))

    def test_sine_and_cosine_enclose_exact_values_about_as_tightly_as_scalar_ones(self):
        quarters = np.concatenate((np.arange(-9, 10), self.rng.integers(-63661977, 63661977, 60))) * (math.pi / 2)
        near = (quarters[:, None] + np.array([0, 1e-300, 1e-17, -1e-16, 3e-9, -1e-5, math.pi / 4, -math.pi / 4])).ravel()
        t = np.concatenate((SPECIAL[np.abs(SPECIAL) < 1e8], [1e8, -1e8], near[np.abs(near) <= 1e8], np.nextafter(quarters[:19], 9), self.rng.uniform(-7, 7, 2000),
                            self.rng.uniform(-1, 1, 1000) * 10.0 ** self.rng.uniform(-12, 8, 1000)))
        s, c = sincos(t)
        for i, value in enumerate(t.tolist()):
            for result, exact, scalar in zip((s, c), exact_sincos(value), _sincos(value)):
                self.assertTrue(holds(result.lo[i], exact + SLACK, exact - SLACK, result.hi[i]), value)
                self.assertLessEqual(result.hi[i] - result.lo[i], 2.2 * (scalar.hi - scalar.lo) + 1e-15)

    def test_orientation_is_exact(self):
        rng, count = self.rng, 4000
        a, b = rng.normal(size=(2, count, 2)) * 10.0 ** rng.integers(-8, 9, (1, count, 1))
        p = a + (b - a) * rng.uniform(-1, 2, (count, 1))  # Within rounding of the line.
        p[::3] = np.nextafter(p[::3], np.inf)
        p[1::7], b[2::7] = b[1::7], a[2::7]
        a[::11], b[::11], p[::11] = [np.round(v[::11], 1) for v in (a, b, p)]
        expected = []
        for (ax, ay), (bx, by), (px, py) in zip(a.tolist(), b.tolist(), p.tolist()):
            value = (Fraction(bx) - Fraction(ax)) * (Fraction(py) - Fraction(ay)) - (Fraction(by) - Fraction(ay)) * (Fraction(px) - Fraction(ax))
            expected.append((value > 0) - (value < 0))
        self.assertEqual(orientation(a, b, p).tolist(), expected)
        self.assertEqual({-1, 0, 1}, set(expected))
        with self.assertRaises((ValueError, OverflowError)):
            orientation(a[:1], b[:1], np.array([[math.nan, 0.0]]))


def squared_distance(hull, a, b):
    """Exact squared distance between a segment and the hull of one to four points in order."""
    def cross(p, q, r):
        return (q[0] - p[0]) * (r[1] - p[1]) - (q[1] - p[1]) * (r[0] - p[0])

    def to_segment(p, q, r):
        edge = (r[0] - q[0], r[1] - q[1])
        length = edge[0] ** 2 + edge[1] ** 2
        t = 0 if not length else min(max(((p[0] - q[0]) * edge[0] + (p[1] - q[1]) * edge[1]) / length, 0), 1)
        return (p[0] - q[0] - t * edge[0]) ** 2 + (p[1] - q[1] - t * edge[1]) ** 2
    sides = list(zip(hull, hull[1:] + hull[:1]))
    if len(hull) > 2:
        signs = [cross(p, q, a) for p, q in sides]
        if any(signs) and (min(signs) >= 0 or max(signs) <= 0):
            return 0
    for p, q in sides:
        if cross(p, q, a) * cross(p, q, b) < 0 and cross(a, b, p) * cross(a, b, q) < 0:
            return 0
    return min(min(to_segment(p, a, b), to_segment(a, p, q), to_segment(b, p, q)) for p, q in sides)


class OutlineTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(np.errstate(all="ignore"))
        self.rng = np.random.default_rng(99)

    def loops(self, count, size=40, grid=None):
        result = []
        for _ in range(count):
            points = self.rng.uniform(-1, 1, (self.rng.integers(3, size), 2))
            if grid:
                points = np.round(points * grid) / grid
            result.append(np.concatenate((points, points[:1])))
        return result

    def test_a_proven_gap_is_a_real_one_and_real_gaps_are_proven(self):
        rng, proven, wide = self.rng, 0, 0
        for corners in (1, 2, 3, 4):
            count = 700
            hulls = rng.normal(size=(count, corners, 2)) * 10.0 ** rng.integers(-2, 1, (count, 1, 1))
            if corners == 4:  # Rectangles, as the cells are.
                low, high = hulls.min(axis=1), hulls.max(axis=1)
                hulls = np.stack((low, np.column_stack((high[:, 0], low[:, 1])), high, np.column_stack((low[:, 0], high[:, 1]))), axis=1)
            a, b = rng.normal(size=(2, count, 2))
            b[::5] = a[::5]
            a[1::5] = hulls[1::5, 0]
            exact = [squared_distance([tuple(map(Fraction, p)) for p in hull], tuple(map(Fraction, p)), tuple(map(Fraction, q)))
                     for hull, p, q in zip(hulls.tolist(), a.tolist(), b.tolist())]
            distance = np.sqrt(np.array([float(value) for value in exact]))
            for scale in (0, .5, 1 - 1e-9, 1 - 1e-16, 1, 1 + 1e-16, 1 + 1e-9, 3):
                radius = distance * scale
                result = _separated(hulls, a, b, radius)
                for i in np.flatnonzero(result):
                    self.assertGreater(exact[i], Fraction(radius[i]) ** 2)
                proven += int(result.sum())
                if scale < 1 - 1e-10:
                    clear = distance > 1e-6
                    wide += int(clear.sum())
                    self.assertTrue(result[clear].all(), "A clear gap went unproven")
        self.assertGreater(min(proven, wide), 3000)
        hull = np.array([[[0.0, 0.0], [1.0, 0.0], [math.nan, 1.0]]])
        self.assertFalse(_separated(hull, np.array([[9.0, 9.0]]), np.array([[9.0, 8.0]]), np.zeros(1))[0])

    def test_winding_numbers_are_exact(self):
        def exact(point, loops):
            x, y = map(Fraction, point)
            winding = 0
            for loop in loops:
                for (ax, ay), (bx, by) in zip(loop[:-1].tolist(), loop[1:].tolist()):
                    side = (Fraction(bx) - Fraction(ax)) * (y - Fraction(ay)) - (Fraction(by) - Fraction(ay)) * (x - Fraction(ax))
                    winding += (ay <= y < by and side > 0) - (by <= y < ay and side < 0)
            return winding
        seen = set()
        for grid in (None, 4, 16):
            loops = self.loops(5, 60, grid)
            points = self.rng.uniform(-1.2, 1.2, (150, 2))
            if grid:
                points = np.round(points * grid) / grid
                # A point on an outline has no winding number; its callers rule it out first.
                points = points[~Outline(loops).touches(points[:, None])]
            expected = [exact(point, loops) for point in points.tolist()]
            self.assertEqual(Outline(loops).winding(points).tolist(), expected)
            seen.update(expected)
        self.assertGreater(len(seen), 4)

    def test_only_hulls_clear_of_every_edge_are_untouched(self):
        loops = self.loops(3, 50)
        edges = np.concatenate([np.stack((loop[:-1], loop[1:]), axis=1) for loop in loops])
        radii = self.rng.uniform(0, .02, len(edges))
        outline = Outline(loops, radii)
        hulls = self.rng.uniform(-1.5, 1.5, (400, 1, 2)) + self.rng.normal(size=(400, 3, 2)) * .03
        touched = outline.touches(hulls)
        for hull, found in zip(hulls.tolist(), touched):
            clear = all(squared_distance([tuple(map(Fraction, p)) for p in hull], tuple(map(Fraction, a)), tuple(map(Fraction, b))) > Fraction(r) ** 2
                        for (a, b), r in zip(edges.tolist(), radii.tolist()))
            self.assertEqual(clear, not found)
        self.assertGreater(min(touched.sum(), (~touched).sum()), 50)
        # A margin counts like that much more radius.
        wider = outline.touches(hulls, .05)
        for hull, found in zip(hulls.tolist(), wider):
            clear = all(squared_distance([tuple(map(Fraction, p)) for p in hull], tuple(map(Fraction, a)), tuple(map(Fraction, b))) > (Fraction(r) + Fraction(.05)) ** 2
                        for (a, b), r in zip(edges.tolist(), radii.tolist()))
            self.assertEqual(clear, not found)
        self.assertGreater((wider & ~touched).sum(), 20)
        self.assertTrue(outline.touches(np.array([[[9.0, 9.0], [9.0, math.nan], [9.5, 9.0]]]))[0])
        self.assertTrue(Outline([]).touches(np.array([[[math.inf, 0.0]]]))[0])

    def test_boundaries_hold_exactly_the_edges_met_an_odd_number_of_times(self):
        for _ in range(60):
            triangles = self.rng.integers(0, 12, (self.rng.integers(1, 30), 3))
            edges = np.concatenate((triangles[:, :2], triangles[:, 1:], triangles[:, ::2]))
            count = {}
            for i, j in np.sort(edges, axis=1).tolist():
                if i != j:
                    count[i, j] = count.get((i, j), 0) + 1
            walks = boundary(edges)
            walked = []
            for walk in walks:
                self.assertEqual(walk[0], walk[-1])
                walked += [tuple(sorted(pair)) for pair in zip(walk[:-1].tolist(), walk[1:].tolist())]
            self.assertEqual(sorted(walked), sorted(edge for edge, uses in count.items() if uses % 2))


if __name__ == "__main__":
    unittest.main()
