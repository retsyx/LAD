"""One-point-at-a-time enclosures and exact arithmetic to check the array ones.

The scalar evaluation is how the final comparison worked before it took whole
arrays. Exact values come from rational arithmetic; sines and cosines from
fixed-point Taylor sums with an error far below any binary64 spacing here.
"""
from fractions import Fraction
from pathlib import Path
import sys

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from mesh_bounds import _I, _affine, _norm_upper, _sincos
from mesh_splines import _clip_hull, _deboor, _pieces, _union

_BITS = 300
_ONE = 1 << _BITS


def _arctan_inverse(n):
    total = term = _ONE // n
    k = 1
    while term:
        term //= n * n
        total += (-1) ** k * (term // (2 * k + 1))
        k += 1
    return total


_PI = 4 * (4 * _arctan_inverse(5) - _arctan_inverse(239))
# Bounds the rounding of every fixed-point value below.
SLACK = Fraction(1, 1 << 200)


def exact_sincos(t):
    """Sine and cosine of an exact number, within SLACK."""
    t = Fraction(t)
    x = (t.numerator << _BITS) // t.denominator
    x -= round(Fraction(x, 2 * _PI)) * 2 * _PI
    square = x * x >> _BITS
    result = []
    for start, term in ((1, x), (0, _ONE)):
        total, k = term, start
        while term:
            k += 2
            term = -(term * square >> _BITS) // (k * (k - 1))
            total += term
        result.append(Fraction(total, _ONE))
    return tuple(result)


class ExactSurface:
    """A face's surface with the kernel's own numbers taken as exact."""

    def __init__(self, face):
        from OCP.BRep import BRep_Tool
        from OCP.GeomAdaptor import GeomAdaptor_Surface
        from OCP.TopLoc import TopLoc_Location
        location = TopLoc_Location()
        adaptor = GeomAdaptor_Surface(BRep_Tool.Surface_s(face.wrapped, location))
        move = location.Transformation()
        matrix = [[Fraction(move.Value(i, j)) for j in range(1, 5)] for i in range(1, 4)]

        def moved(coordinates, point=False):
            return [sum(matrix[i][j] * Fraction(coordinates[j]) for j in range(3)) + (matrix[i][3] if point else 0) for i in range(3)]
        self.kind = adaptor.GetType().name.removeprefix("GeomAbs_").removesuffix("Surface").lower()
        if self.kind in ("bspline", "bezier"):
            surface = adaptor.BSpline() if self.kind == "bspline" else adaptor.Bezier()
            self.degree = surface.UDegree(), surface.VDegree()
            self.count = surface.NbUPoles(), surface.NbVPoles()
            if self.kind == "bezier":
                self.knots = [[Fraction(0)] * (p + 1) + [Fraction(1)] * (p + 1) for p in self.degree]
            else:
                self.knots = [[Fraction(k.Value(i)) for i in range(k.Lower(), k.Upper() + 1)]
                              for k in (surface.UKnotSequence(), surface.VKnotSequence())]
            self.poles = []
            for i in range(self.count[0]):
                row = []
                for j in range(self.count[1]):
                    weight = Fraction(surface.Weight(i + 1, j + 1))
                    row.append([value * weight for value in moved(surface.Pole(i + 1, j + 1).Coord(), True)] + [weight])
                self.poles.append(row)
            return
        geometry = getattr(adaptor, self.kind.capitalize())()
        position = geometry.Position()
        self.center = moved(position.Location().Coord(), True)
        self.x, self.y, self.z = [moved(axis.Coord()) for axis in (position.XDirection(), position.YDirection(), position.Direction())]
        self.radius = self.major = Fraction(0)
        if self.kind in ("cylinder", "sphere"):
            self.radius = Fraction(geometry.Radius())
        elif self.kind == "cone":
            self.radius = Fraction(geometry.RefRadius())
            self.slope = exact_sincos(geometry.SemiAngle())
        elif self.kind == "torus":
            self.radius, self.major = Fraction(geometry.MinorRadius()), Fraction(geometry.MajorRadius())

    def __call__(self, u, v):
        """The point at exact parameters, within SLACK times the surface's size."""
        u, v = Fraction(u), Fraction(v)
        if self.kind in ("bspline", "bezier"):
            value = self.homogeneous(u, v, 0, 0)
            return [a / value[3] for a in value[:3]]
        if self.kind == "plane":
            a, b, c = u, v, 0
        else:
            su, cu = exact_sincos(u)
            if self.kind == "cylinder":
                radial, c = self.radius, v
            elif self.kind == "cone":
                radial, c = self.radius + v * self.slope[0], v * self.slope[1]
            else:
                sv, cv = exact_sincos(v)
                radial, c = self.major + self.radius * cv, self.radius * sv
            a, b = radial * cu, radial * su
        return [self.center[i] + a * self.x[i] + b * self.y[i] + c * self.z[i] for i in range(3)]

    def homogeneous(self, u, v, du, dv):
        """A derivative of a spline's homogeneous coordinates."""
        rows = [self._curve(row, self.knots[1], self.degree[1], v, dv) for row in self.poles]
        return self._curve(rows, self.knots[0], self.degree[0], u, du)

    @staticmethod
    def _curve(controls, knots, degree, t, order):
        controls = [list(value) for value in controls]
        for _ in range(order):
            if not degree:
                return [Fraction(0)] * 4
            controls = [[degree * (b - a) / (knots[i + degree + 1] - knots[i + 1]) if knots[i + degree + 1] > knots[i + 1] else Fraction(0)
                         for a, b in zip(controls[i], controls[i + 1])] for i in range(len(controls) - 1)]
            knots, degree = knots[1:-1], degree - 1
        span = degree
        while span < len(controls) - 1 and knots[span + 1] <= t:
            span += 1
        work = controls[span - degree:span + 1]
        for level in range(1, degree + 1):
            for j in range(degree, level - 1, -1):
                low, high = knots[span - degree + j], knots[span + j - level + 1]
                share = (t - low) / (high - low)
                work[j] = [(1 - share) * a + share * b for a, b in zip(work[j - 1], work[j])]
        return work[degree]

    def second_derivatives(self, u, v):
        """Exact squared lengths of a spline's first and second derivatives."""
        h = {(i, j): self.homogeneous(Fraction(u), Fraction(v), i, j) for i, j in ((0, 0), (1, 0), (0, 1), (2, 0), (1, 1), (0, 2))}
        w = h[0, 0][3]
        s = [a / w for a in h[0, 0][:3]]
        su = [(a - x * h[1, 0][3]) / w for a, x in zip(h[1, 0], s)]
        sv = [(a - x * h[0, 1][3]) / w for a, x in zip(h[0, 1], s)]
        suu = [(a - x * h[2, 0][3] - 2 * y * h[1, 0][3]) / w for a, x, y in zip(h[2, 0], s, su)]
        suv = [(a - x * h[1, 1][3] - y * h[0, 1][3] - z * h[1, 0][3]) / w for a, x, y, z in zip(h[1, 1], s, su, sv)]
        svv = [(a - x * h[0, 2][3] - 2 * y * h[0, 1][3]) / w for a, x, y in zip(h[0, 2], s, sv)]
        return [sum(a * a for a in value) for value in (su, sv, suu, suv, svv)]


def evaluate(face, u, v):
    """Enclose one surface point of a prepared face."""
    if face.spline is not None:
        value = _spline_hull(face.spline, (0, 0), (u, u, v, v))
        return tuple(a / value[3] for a in value[:3])
    if face.kind == "plane":
        return _affine(face.c, (face.x, u), (face.y, v))
    su, cu = _sincos(u)
    if face.kind == "cylinder":
        return _affine(face.c, (face.x, cu * face.r), (face.y, su * face.r), (face.z, v))
    if face.kind == "cone":
        radius = face.r + _I(v) * face.sa
        return _affine(face.c, (face.x, cu * radius), (face.y, su * radius), (face.z, _I(v) * face.ca))
    sv, cv = _sincos(v)
    radius = cv * face.r + face.major
    return _affine(face.c, (face.x, cu * radius), (face.y, su * radius), (face.z, sv * face.r))


def _spline_hull(spline, orders, rectangle, controls_only=False):
    net, knots, degree = spline.nets[orders]
    values = np.empty(net.lo.shape, dtype=object)
    for index in np.ndindex(*values.shape):
        values[index] = _I(net.lo[index], net.hi[index])
    ku, kv = [k.tolist() for k in knots]
    pieces = []
    for a, b, i in _pieces(ku, degree[0], values.shape[0], *rectangle[:2]):
        for c, d, j in _pieces(kv, degree[1], values.shape[1], *rectangle[2:]):
            active = values[i - degree[0]:i + 1, j - degree[1]:j + 1].reshape(-1, 4)
            if controls_only:
                pieces.append(_union(active))
                continue
            columns = [_clip_hull(_deboor(values[:, k], ku, degree[0], _I(a, b), i), values[i - degree[0]:i + 1, k])
                       for k in range(j - degree[1], j + 1)]
            value = _deboor(columns, kv[j - degree[1]:j + degree[1] + 2], degree[1], _I(c, d), degree[1])
            pieces.append(_clip_hull(_clip_hull(value, columns), active))
    value = _union(pieces)
    if spline.uniform_weight is not None:
        value = (*value[:3], _I(spline.uniform_weight if orders == (0, 0) else 0))
    return value


def spline_derivative_bounds(spline, rectangle):
    """Bound the first and second derivatives over whole knot spans."""
    h, hu, hv, huu, huv, hvv = [_spline_hull(spline, orders, rectangle, True) for orders in ((0, 0), (1, 0), (0, 1), (2, 0), (1, 1), (0, 2))]
    w = h[3]
    s = [a / w for a in h[:3]]
    su = [(a - x * hu[3]) / w for a, x in zip(hu, s)]
    sv = [(a - x * hv[3]) / w for a, x in zip(hv, s)]
    suu = [(a - x * huu[3] - 2 * y * hu[3]) / w for a, x, y in zip(huu, s, su)]
    suv = [(a - x * huv[3] - y * hv[3] - z * hu[3]) / w for a, x, y, z in zip(huv, s, su, sv)]
    svv = [(a - x * hvv[3] - 2 * y * hv[3]) / w for a, x, y in zip(hvv, s, sv)]
    return [_norm_upper(value) for value in (su, sv, suu, suv, svv)]
