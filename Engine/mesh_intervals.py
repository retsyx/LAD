"""Outward-rounded interval arithmetic on whole arrays.

An Intervals holds two arrays; each pair of elements encloses one exact real
number. Every elementary operation rounds its bounds outward with nextafter.
Sums are written out: dot, einsum, matmul and sum promise neither an order nor
separate roundings, and sin and cos no accuracy, so none of them appears here.

An element that cannot be enclosed (overflow, division by zero, an argument out
of range) becomes NaN in both bounds and stays NaN. A comparison with NaN is
false, so callers accept only what a true comparison proves, never the absence
of a contradiction. Bounds taken from an Intervals turn NaN into infinity.
"""
from __future__ import annotations

from fractions import Fraction
import math

import numpy as np


def down(values):
    return np.nextafter(values, -np.inf)


def up(values):
    return np.nextafter(values, np.inf)


class Intervals:
    __slots__ = ("lo", "hi")
    __array_ufunc__ = None  # An array on the left defers to the methods here.

    def __init__(self, lo, hi=None):
        lo = np.asarray(lo, dtype=np.float64)
        hi = lo if hi is None else np.asarray(hi, dtype=np.float64)
        ordered = lo <= hi
        if not np.all(ordered):
            lo, hi = np.where(ordered, lo, np.nan), np.where(ordered, hi, np.nan)
        self.lo, self.hi = lo, hi

    def __getitem__(self, index):
        return Intervals(self.lo[index], None if self.hi is self.lo else self.hi[index])

    def __neg__(self):
        return Intervals(-self.hi, None if self.hi is self.lo else -self.lo)

    def __add__(self, other):
        b = intervals(other)
        return Intervals(down(self.lo + b.lo), up(self.hi + b.hi))

    __radd__ = __add__

    def __sub__(self, other):
        b = intervals(other)
        return Intervals(down(self.lo - b.hi), up(self.hi - b.lo))

    def __rsub__(self, other):
        return intervals(other) - self

    def __mul__(self, other):
        a, b = self, intervals(other)
        # minimum and maximum return NaN when either argument is NaN.
        low = high = a.lo * b.lo
        others = []
        if b.hi is not b.lo:
            others.append((a.lo, b.hi))
        if a.hi is not a.lo:
            others.append((a.hi, b.lo))
        if len(others) == 2:
            others.append((a.hi, b.hi))
        for x, y in others:
            product = x * y
            low, high = np.minimum(low, product), np.maximum(high, product)
        lo, hi = down(low), up(high)
        # A factor of exactly zero gives exactly zero, unless the other factor
        # is unbounded or NaN, which has already made these products NaN.
        zero = ((a.lo == 0) & (a.hi == 0) | (b.lo == 0) & (b.hi == 0)) & (low == 0) & (high == 0)
        if np.any(zero):
            lo, hi = np.where(zero, 0.0, lo), np.where(zero, 0.0, hi)
        return Intervals(lo, hi)

    __rmul__ = __mul__

    def __truediv__(self, other):
        b = intervals(other)
        apart = (b.lo > 0) | (b.hi < 0)
        return self * Intervals(np.where(apart, down(1 / b.hi), np.nan),
                                np.where(apart, up(1 / b.lo), np.nan))

    def square(self):
        low, high = np.minimum(np.abs(self.lo), np.abs(self.hi)), self.magnitude()
        return Intervals(np.where((self.lo > 0) | (self.hi < 0), np.maximum(down(low * low), 0), 0 * low),
                         up(high * high))

    def magnitude(self):
        """The largest absolute value; exact, and NaN for a NaN element."""
        return np.maximum(np.abs(self.lo), np.abs(self.hi))

    def intersection(self, other):
        """Two enclosures of the same number narrow each other."""
        return Intervals(np.maximum(self.lo, other.lo), np.minimum(self.hi, other.hi))

    def where(self, condition, other):
        return Intervals(np.where(condition, self.lo, other.lo), np.where(condition, self.hi, other.hi))

    def mid(self):
        return self.lo * 0.5 + self.hi * 0.5


def intervals(value):
    return value if isinstance(value, Intervals) else Intervals(value)


def upper(value):
    """An array of upper bounds, where an unknown bound is infinite."""
    value = np.asarray(value, dtype=np.float64)
    return np.where(np.isnan(value), np.inf, value)


def norm_upper(coordinates):
    """Upper bounds of Euclidean norms; NaN where a coordinate is."""
    total = 0.0
    for value in coordinates:
        size = intervals(value).magnitude()
        total = up(total + up(size * size))
    return up(np.sqrt(total))


# Decimal literals on either side of pi/2, not libm's rounded value.
_HALF_PI = Intervals(1.5707963267948966, 1.5707963267948968)


def _coefficient(n, sign):
    rounded = sign / math.factorial(n)
    return Intervals(math.nextafter(rounded, -math.inf), math.nextafter(rounded, math.inf))


_SINE = [_coefficient(2 * k + 1, (-1) ** k) for k in range(8, -1, -1)]
_COSINE = [_coefficient(2 * k, (-1) ** k) for k in range(9, -1, -1)]


def sincos(t):
    """Enclose sine and cosine at the exact numbers in the float array t."""
    t = np.asarray(t, dtype=np.float64)
    t = np.where(np.abs(t) <= 1e8, t, np.nan)
    quarter = np.rint(t / 1.5707963267948966)
    x = t - _HALF_PI * quarter
    size = x.magnitude()
    x = Intervals(np.where(size <= 0.79, x.lo, np.nan), np.where(size <= 0.79, x.hi, np.nan))
    z = x.square()
    s, c = _SINE[0], _COSINE[0]
    for coefficient in _SINE[1:]:
        s = coefficient + z * s
    for coefficient in _COSINE[1:]:
        c = coefficient + z * c
    # Taylor's remainders on |x| <= 0.79: |x|^19/19! < 1e-19 for the sine
    # polynomial of degree 17 and |x|^20/20! < 1e-20 for the cosine's 18.
    remainder = Intervals(-1e-19, 1e-19)
    s, c = x * s + remainder, c + remainder
    turn = np.mod(quarter, 4)
    swap, one = (turn == 1) | (turn == 3), Intervals(-1.0, 1.0)
    sine, cosine = c.where(swap, s), s.where(swap, c)
    sine = (-sine).where(turn >= 2, sine)
    cosine = (-cosine).where((turn == 1) | (turn == 2), cosine)
    return sine.intersection(one), cosine.intersection(one)


def orientation(a, b, p):
    """The exact side of the line a->b on which p lies: 1 left, -1 right, 0 on it."""
    left = (Intervals(b[:, 0]) - a[:, 0]) * (Intervals(p[:, 1]) - a[:, 1])
    right = (Intervals(b[:, 1]) - a[:, 1]) * (Intervals(p[:, 0]) - a[:, 0])
    determinant = left - right
    sign = np.where(determinant.lo > 0, 1, np.where(determinant.hi < 0, -1, 0))
    for index in np.flatnonzero(~(determinant.lo > 0) & ~(determinant.hi < 0)):
        # Rare near-degeneracies only. Fraction is exact for finite numbers and
        # refuses others.
        (ax, ay), (bx, by), (px, py) = ([Fraction(float(v)) for v in point[index]] for point in (a, b, p))
        value = (bx - ax) * (py - ay) - (by - ay) * (px - ax)
        sign[index] = (value > 0) - (value < 0)
    return sign


def _separated(points, a, b, radius):
    """Whether a direction proves the hulls of points (n,k,2) farther than
    radius (n) from the segments a-b (n,2 each).

    The directions tried come from rounded arithmetic. Any direction in which
    every point lies beyond both ends by more than the radius is a proof.
    """
    proven = np.zeros(len(points), dtype=bool)
    center = points.mean(axis=1) - (a + b) * 0.5
    count = points.shape[1]

    def attempt(direction, index):
        flip = direction[:, 0] * center[index, 0] + direction[:, 1] * center[index, 1] < 0
        direction = np.where(flip[:, None], -direction, direction)
        x, y = Intervals(direction[:, :1]), Intervals(direction[:, 1:])
        p = points[index]
        beyond = np.full(len(index), np.inf)
        for end in (a[index], b[index]):
            offset = x * (Intervals(p[..., 0]) - end[:, :1]) + y * (Intervals(p[..., 1]) - end[:, 1:])
            beyond = np.minimum(beyond, offset.lo.min(axis=1))
        proven[index] = beyond > up(radius[index] * norm_upper((direction[:, 0], direction[:, 1])))

    edge = b - a
    attempt(np.column_stack((-edge[:, 1], edge[:, 0])), np.arange(len(points)))
    for i in range(count if count > 2 else count - 1):
        index = np.flatnonzero(~proven)
        edge = points[index, (i + 1) % count] - points[index, i]
        attempt(np.column_stack((-edge[:, 1], edge[:, 0])), index)
    index = np.flatnonzero(~proven)
    if len(index):
        attempt(_shortest(points[index], a[index], b[index]), index)
    return proven


def _shortest(points, a, b):
    """Approximate vectors from segments a-b to the hull corners or edges nearest them."""
    def from_segment(p, start, end):
        edge = end - start
        length = np.maximum((edge * edge).sum(axis=1), 1e-300)
        t = np.clip(((p - start) * edge).sum(axis=1) / length, 0, 1)
        return p - (start + t[:, None] * edge)
    count = points.shape[1]
    vectors = [from_segment(points[:, i], a, b) for i in range(count)]
    for i in range(count):
        for end in (a, b):
            vectors.append(-from_segment(end, points[:, i], points[:, (i + 1) % count]))
    vectors = np.stack(vectors)
    return vectors[np.argmin((vectors * vectors).sum(axis=2), axis=0), np.arange(len(points))]


_GROUP = 16
_PAIRS = 2_000_000


class Outline:
    """Closed polylines in the plane, each edge with the radius within which
    the curve it stands for stays. All results are proofs, not estimates."""

    def __init__(self, loops, radii=None):
        loops = [np.asarray(loop, dtype=np.float64) for loop in loops]
        if any(len(loop) < 2 or not np.array_equal(loop[0], loop[-1]) for loop in loops):
            raise ValueError("An outline needs closed loops")
        self.a = np.concatenate([loop[:-1] for loop in loops]) if loops else np.empty((0, 2))
        self.b = np.concatenate([loop[1:] for loop in loops]) if loops else np.empty((0, 2))
        self.radius = np.zeros(len(self.a)) if radii is None else np.asarray(radii, dtype=np.float64)
        if len(self.radius) != len(self.a) or not (np.isfinite(self.a).all() and np.isfinite(self.radius).all()):
            raise ValueError("An outline needs finite edges and radii")
        self.low = down(np.minimum(self.a, self.b) - self.radius[:, None])
        self.high = up(np.maximum(self.a, self.b) + self.radius[:, None])
        # Consecutive edges of one loop, so that a group's crossings can be
        # told from its two ends when it lies wholly beside a point.
        starts, offset = [], 0
        for loop in loops:
            starts.extend(range(offset, offset + len(loop) - 1, _GROUP))
            offset += len(loop) - 1
        self.starts = np.asarray(starts, dtype=np.int64)
        self.sizes = np.diff(np.append(self.starts, offset))
        if len(self.starts):
            self.group_low = np.minimum.reduceat(self.low, self.starts)
            self.group_high = np.maximum.reduceat(self.high, self.starts)

    def _expand(self, item, group):
        """Every (item, edge) pair of (item, group) pairs, a bounded number at a time."""
        sizes = self.sizes[group]
        ends = np.cumsum(sizes)
        first = 0
        while first < len(group):
            base = ends[first - 1] if first else 0
            last = max(first + 1, int(np.searchsorted(ends, base + _PAIRS, side="right")))
            count = sizes[first:last]
            steps = np.arange(count.sum()) - np.repeat(np.cumsum(count) - count, count)
            yield np.repeat(item[first:last], count), np.repeat(self.starts[group[first:last]], count) + steps
            first = last

    def near(self, low, high):
        """All (box, edge) pairs whose boxes are not strictly apart."""
        step = max(1, _PAIRS // max(1, len(self.starts)))
        for first in range(0, len(low), step):
            a, b = low[first:first + step, None], high[first:first + step, None]
            # Phrased as "not apart" so that a NaN coordinate counts as near.
            apart = ((self.group_high[None, :, 0] < a[..., 0]) | (self.group_low[None, :, 0] > b[..., 0]) |
                     (self.group_high[None, :, 1] < a[..., 1]) | (self.group_low[None, :, 1] > b[..., 1]))
            item, group = np.nonzero(~apart)
            for box, edge in self._expand(item + first, group):
                apart = np.any((self.high[edge] < low[box]) | (self.low[edge] > high[box]), axis=1)
                yield box[~apart], edge[~apart]

    def touches(self, points, margin=0.0):
        """False only for the hulls of points (n,k,2) proven clear of every edge's radius and the margin."""
        touched = ~np.isfinite(points).all(axis=(1, 2))
        if not len(self.a):
            return touched
        for item, edge in self.near(down(points.min(axis=1) - margin), up(points.max(axis=1) + margin)):
            waiting = ~touched[item]
            item, edge = item[waiting], edge[waiting]
            apart = _separated(points[item], self.a[edge], self.b[edge], up(self.radius[edge] + margin))
            touched[item[~apart]] = True
        return touched

    def inside(self, points):
        """True only for the hulls of points (n,k,2) proven to lie within the outline."""
        clear = ~self.touches(points)
        index = np.flatnonzero(clear)
        clear[index] = self.winding(points[index, 0]) != 0
        return clear

    def winding(self, points):
        """Exact winding numbers of the polylines around points (n,2) not on them."""
        winding = np.zeros(len(points), dtype=np.int64)
        if not len(self.a):
            return winding
        last = self.starts + self.sizes - 1
        step = max(1, _PAIRS // len(self.starts))
        for first in range(0, len(points), step):
            x, y = points[first:first + step, :1], points[first:first + step, 1:]
            level = (self.group_low[None, :, 1] <= y) & (self.group_high[None, :, 1] >= y)
            right = self.group_low[None, :, 0] > x
            # Seen along +x, a group wholly to the right crosses the point's
            # level upwards as often more as its ends say; one to the left never.
            ends = (self.b[last][None, :, 1] > y).astype(np.int64) - (self.a[self.starts][None, :, 1] > y)
            winding[first:first + step] += np.where(level & right, ends, 0).sum(axis=1)
            item, group = np.nonzero(level & ~right & (self.group_high[None, :, 0] >= x))
            for point, edge in self._expand(item + first, group):
                height, start, end = points[point, 1], self.a[edge, 1], self.b[edge, 1]
                rising, falling = (start <= height) & (height < end), (end <= height) & (height < start)
                crossed = np.flatnonzero(rising | falling)
                side = orientation(self.a[edge[crossed]], self.b[edge[crossed]], points[point[crossed]])
                counted = np.where(rising[crossed], side > 0, side < 0)
                np.add.at(winding, point[crossed[counted]], np.where(rising[crossed[counted]], 1, -1))
        return winding


def boundary(edges):
    """The edges (n,2 vertex numbers) that occur an odd number of times, as closed walks."""
    if not len(edges):
        return []
    ordered = np.sort(edges, axis=1)
    ordered = ordered[ordered[:, 0] != ordered[:, 1]]
    size = int(ordered.max()) + 1 if len(ordered) else 1
    keys, counts = np.unique(ordered[:, 0] * size + ordered[:, 1], return_counts=True)
    keys = keys[counts % 2 == 1]
    # Triangles meet every vertex with an even number of these edges, so a walk
    # over unused edges can only get stuck where it began.
    beside = {}
    for number, (i, j) in enumerate(zip((keys // size).tolist(), (keys % size).tolist())):
        beside.setdefault(i, []).append((j, number))
        beside.setdefault(j, []).append((i, number))
    used, walks = [False] * len(keys), []
    for start in beside:
        while beside[start]:
            walk = [start]
            while True:
                options = beside[walk[-1]]
                while options and used[options[-1][1]]:
                    options.pop()
                if not options:
                    break
                following, number = options.pop()
                used[number] = True
                walk.append(following)
                if following == start:
                    break
            if len(walk) == 1:
                break
            if walk[-1] != start:
                raise ArithmeticError("An odd boundary is not closed")
            walks.append(np.asarray(walk))
    return walks
