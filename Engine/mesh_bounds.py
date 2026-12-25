"""Conservative geometric acceptance for reconstructed, finite native B-reps.

This module does not establish topology/material equivalence.  Its reference is
exactly the supplied triangle surface set.  It never treats a requested OCCT
meshing deflection, optimizer convergence, or a sampled maximum as a bound.

Supported surfaces: planes, cylinders, cones, spheres, tori, and
positive-weight B-spline/Bezier surfaces. Supported UV trims include lines,
circles, ellipses and positive-weight B-spline/Bezier curves.
Unsupported representations fail closed.

Source triangles are laid on the faces' parameters (mesh_charts). A triangle
proven to lie within a face's outline is within its corners' distance, plus the
surface's curvature over it, of the result; others are split, down to pieces
bounded by one point of the result. A face surrounded by the triangles laid on
it is covered by them all at once. If they reach the trims only nearly, further
UV triangles join them to a path around the trims; and a face that this does not
surround is cut into UV rectangles. Each of these, cut as often as it takes, is
either proved outside the trim or bounded against single source triangles. A
winding computation is used only outside conservative enclosures of all trim
segments, so boundaries are covered even when their membership is numerically
uncertain.

Projections, nearest triangles and distances in ordinary arithmetic only choose
what to prove. The bounds themselves use outward-rounded binary64 elementary
operations on whole arrays (mesh_intervals) and a Taylor remainder enclosure
for trigonometry (not libm sin/cos accuracy assumptions).
The OCCT geometric coefficients and pcurves returned by the kernel are the
engineering representation being verified.  Native representation validity and
edge/pcurve consistency must be checked separately by the caller.  The report
records this scope.  Where two curves of a trim end apart, within the tolerance
of the corner they share, a straight segment closes the gap and its physical
size is taken off the allowance.
"""
from __future__ import annotations

from functools import lru_cache
from itertools import batched
import math
import sys
import time
from typing import Any

import numpy as np
from scipy.spatial import cKDTree

from mesh_charts import CLEARANCES, Chart, Surface, outline_of
from mesh_intervals import Intervals, Outline, down, norm_upper, up, upper
from mesh_reference import triangle_distances


_INF = float("inf")


def _down(x):
    return math.nextafter(float(x), -_INF)


def _up(x):
    return math.nextafter(float(x), _INF)


class _I:
    __slots__ = ("lo", "hi")

    def __init__(self, lo, hi=None):
        self.lo = float(lo)
        self.hi = float(lo if hi is None else hi)
        if math.isnan(self.lo) or math.isnan(self.hi) or self.lo > self.hi:
            raise ArithmeticError("Invalid or overflowed numerical enclosure")

    def __add__(self, other):
        b = _ival(other)
        return _I(_down(self.lo + b.lo), _up(self.hi + b.hi))

    __radd__ = __add__

    def __neg__(self):
        return _I(-self.hi, -self.lo)

    def __sub__(self, other):
        return self + -_ival(other)

    def __rsub__(self, other):
        return _ival(other) + -self

    def __mul__(self, other):
        b = _ival(other)
        if (self.lo == self.hi == 0) or (b.lo == b.hi == 0):
            return _I(0)
        values = (self.lo * b.lo, self.lo * b.hi,
                  self.hi * b.lo, self.hi * b.hi)
        return _I(_down(min(values)), _up(max(values)))

    __rmul__ = __mul__

    def __truediv__(self, other):
        b = _ival(other)
        if b.lo <= 0 <= b.hi:
            raise ArithmeticError("Unbounded interval division")
        return self * _I(_down(1 / b.hi), _up(1 / b.lo))

    def mid(self):
        return self.lo * 0.5 + self.hi * 0.5


def _ival(x):
    return x if isinstance(x, _I) else _I(x)


def _norm_upper(coords):
    total = _I(0)
    for c in coords:
        a = _ival(c)
        m = max(abs(a.lo), abs(a.hi))
        total = total + _I(m) * m
    return _up(math.sqrt(max(0, total.hi)))


def _stretch(*vectors):
    """Bound the spectral norm of a matrix with these columns (Gershgorin)."""
    rows = []
    for a in vectors:
        total = _I(0)
        for b in vectors:
            product = sum((x * y for x, y in zip(a, b)), _I(0))
            total = total + max(abs(product.lo), abs(product.hi))
        rows.append(total.hi)
    return _I(_up(math.sqrt(max(rows))))


def _difference_upper(a, b):
    return _norm_upper([x - y for x, y in zip(a, b)])


# These decimal literals bracket mathematical pi, rather than a rounded libm pi.
_PI = _I(3.141592653589793, 3.1415926535897936)


@lru_cache(maxsize=65536)
def _sincos(t):
    """Enclose sin/cos at the exact real value represented by float t."""
    if not math.isfinite(t) or abs(t) > 1e8:
        raise ArithmeticError("Trigonometric parameter exceeds supported range")
    q = round(t / (2 * math.pi))
    x = _I(t) - _PI * (2 * q)
    if max(abs(x.lo), abs(x.hi)) > 3.2:
        raise ArithmeticError("Trigonometric range reduction is inconclusive")
    z = x * x
    # Horner evaluation of degree 39/40 Taylor polynomials.  On |x|<=3.2
    # the omitted term is below 2e-28; 1e-25 also encloses all later terms.
    def coefficient(n, sign):
        exact_denominator = math.factorial(n)
        rounded = sign / exact_denominator
        return _I(_down(rounded), _up(rounded))
    sp = coefficient(39, -1)
    cp = coefficient(40, 1)
    for k in range(18, -1, -1):
        sp = coefficient(2 * k + 1, (-1) ** k) + z * sp
    for k in range(19, -1, -1):
        cp = coefficient(2 * k, (-1) ** k) + z * cp
    s = x * sp
    return (_I(max(-1, _down(s.lo - 1e-25)), min(1, _up(s.hi + 1e-25))),
            _I(max(-1, _down(cp.lo - 1e-25)), min(1, _up(cp.hi + 1e-25))))


def _trig_range(a, b):
    mid = a * 0.5 + b * 0.5
    radius = _up(max(abs(mid - a), abs(b - mid)))
    s, c = _sincos(mid)
    # Both functions are 1-Lipschitz.  This is deliberately broader than
    # extrema-aware bounds, but it encloses every point of the interval.
    return (_I(max(-1, _down(s.lo - radius)), min(1, _up(s.hi + radius))),
            _I(max(-1, _down(c.lo - radius)), min(1, _up(c.hi + radius))))


def _vec(values):
    return tuple(_I(v) for v in values)


def _affine(center, *terms):
    return tuple(center[i] + sum((v[i] * k for v, k in terms), _I(0))
                 for i in range(len(center)))


class _Unsupported(ValueError):
    pass


class _Face:
    def __init__(self, face, delta, clock=lambda: None):
        from OCP.BRep import BRep_Tool
        from OCP.BRepTools import BRepTools
        from OCP.GeomAdaptor import GeomAdaptor_Surface
        from OCP.GeomAbs import (GeomAbs_Plane, GeomAbs_Cylinder, GeomAbs_Cone,
                                 GeomAbs_Sphere, GeomAbs_Torus, GeomAbs_BSplineSurface,
                                 GeomAbs_BezierSurface)
        from OCP.TopLoc import TopLoc_Location

        location = TopLoc_Location()
        raw = BRep_Tool.Surface_s(face.wrapped, location)
        adaptor = GeomAdaptor_Surface(raw)
        kind = adaptor.GetType()
        kinds = {GeomAbs_Plane: ("plane", adaptor.Plane),
                 GeomAbs_Cylinder: ("cylinder", adaptor.Cylinder),
                 GeomAbs_Cone: ("cone", adaptor.Cone),
                 GeomAbs_Sphere: ("sphere", adaptor.Sphere),
                 GeomAbs_Torus: ("torus", adaptor.Torus)}
        is_spline = kind in (GeomAbs_BSplineSurface, GeomAbs_BezierSurface)
        if kind not in kinds and not is_spline:
            raise _Unsupported(f"Surface {kind.name} has no implemented conservative enclosure")
        transform = location.Transformation()
        matrix = [[transform.Value(i, j) for j in range(1, 5)] for i in range(1, 4)]
        def transformed(coords, is_point=False):
            return tuple(sum((_I(matrix[i][j]) * coords[j] for j in range(3)),
                             _I(matrix[i][3] if is_point else 0)) for i in range(3))
        self.spline = None
        if is_spline:
            from mesh_splines import SplineSurface
            self.kind = "bspline"
            geometry = None
            native = adaptor.BSpline() if kind == GeomAbs_BSplineSurface else adaptor.Bezier()
            self.spline = SplineSurface(native, transformed, kind == GeomAbs_BezierSurface)
            self.c = transformed((0,0,0),True)
            self.x,self.y,self.z = [transformed(values) for values in ((1,0,0),(0,1,0),(0,0,1))]
        else:
            self.kind, factory = kinds[kind]
            geometry = factory()
            axes = geometry.Position()
            self.c = transformed(axes.Location().Coord(), True)
            self.x = transformed(axes.XDirection().Coord())
            self.y = transformed(axes.YDirection().Coord())
            self.z = transformed(axes.Direction().Coord())
        self.cn = np.array([x.mid() for x in self.c])
        self.frame = np.array([[x.mid() for x in v] for v in (self.x, self.y, self.z)])
        try:
            self.inverse_frame = np.linalg.inv(self.frame.T)
        except np.linalg.LinAlgError as error:
            raise _Unsupported("Singular analytic surface coordinate frame") from error
        self.nx, self.ny, self.nz = map(_norm_upper, (self.x, self.y, self.z))
        # Bound |a*x + b*y| by flat*|(a,b)|, and |a*x + b*y + c*z| by space*|(a,b,c)|.
        self.flat, self.space = _stretch(self.x, self.y), _stretch(self.x, self.y, self.z)
        self.r = self.major = 0.0
        self.sa = _I(0)
        self.ca = _I(1)
        if self.kind in ("cylinder", "sphere"):
            self.r = geometry.Radius()
        elif self.kind == "cone":
            self.r = geometry.RefRadius()
            self.sa, self.ca = _sincos(geometry.SemiAngle())
        elif self.kind == "torus":
            self.r, self.major = geometry.MinorRadius(), geometry.MajorRadius()
        self.surface = Surface(self)
        self.bounds = tuple(map(float, BRepTools.UVBounds_s(face.wrapped)))
        if not all(math.isfinite(v) and abs(v) < 1e12 for v in self.bounds):
            raise _Unsupported("Infinite or numerically unbounded face parameter domain")
        u0, u1, v0, v1 = self.bounds
        if not (u1 > u0 and v1 > v0):
            raise _Unsupported("Empty or singular face parameter rectangle")
        if self.kind in ("sphere", "torus", "cylinder", "cone") and max(abs(u0), abs(u1)) > 1e8:
            raise _Unsupported("Periodic face parameter exceeds arithmetic enclosure range")
        self.lu, self.lv = self._first_derivative_bounds()
        self.clock = clock
        # A face narrower than the enclosures of its curved trims has no
        # provable interior point until they are drawn closer.
        for refinement in (1, 16, 256):
            self._enclose_trims(face, delta * .015 / refinement)
            self.seed = self._find_seed()
            if self.seed is not None:
                return
        raise _Unsupported("Could not establish an interior surface witness")

    def _enclose_trims(self, face, trim_error):
        from OCP.BRep import BRep_Tool
        from OCP.BRepTools import BRepTools_WireExplorer
        from OCP.BRepAdaptor import BRepAdaptor_Curve2d
        from OCP.TopAbs import TopAbs_REVERSED

        self.loops = []
        boxes = []
        self.capsules = []
        self.max_trim_closure = 0.0
        self.max_trim_endpoint_enclosure = 0.0
        for wire in face.Wires():
            explorer = BRepTools_WireExplorer(wire.wrapped, face.wrapped)
            points = []
            while explorer.More():
                edge = explorer.Current()
                curve = BRepAdaptor_Curve2d(edge, face.wrapped)
                self.clock()
                nodes, segment_boxes, capsules = self._curve_segments(curve, trim_error)
                if edge.Orientation() == TopAbs_REVERSED:
                    nodes.reverse()
                    segment_boxes.reverse()
                    capsules.reverse()
                # The corner between this curve and the one before it.
                corner = BRep_Tool.Pnt_s(explorer.CurrentVertex()).Coord()
                edge_tolerance = BRep_Tool.Tolerance_s(edge)
                tolerance = max(edge_tolerance, BRep_Tool.Tolerance_s(explorer.CurrentVertex()))
                if points:
                    self._join(points[-1], nodes[0], corner, max(tolerance, previous_tolerance), boxes)
                else:
                    first_corner, first_tolerance = corner, tolerance
                previous_tolerance = edge_tolerance
                points.extend(nodes)
                boxes.extend(segment_boxes)
                self.capsules.extend(capsules)
                explorer.Next()
            if len(points) < 2:
                raise _Unsupported("A trim wire has no supported curve evidence")
            self._join(points[-1], points[0], first_corner, max(first_tolerance, previous_tolerance), boxes)
            points.append(points[0])
            self.loops.append(np.array(points, dtype=float))
        if not boxes:
            raise _Unsupported("Face has no finite trim boundary")
        self.boxes = np.array(boxes, dtype=float)
        # UVBounds is a convenient starting estimate, not a certificate.
        # A bounded closed trim can retain no point beyond the enclosure of
        # its boundary.  Cover all analytical pcurve segment boxes.
        self.bounds = (float(self.boxes[:, 0].min()),
                       float(self.boxes[:, 2].max()),
                       float(self.boxes[:, 1].min()),
                       float(self.boxes[:, 3].max()))
        self.lu, self.lv = self._first_derivative_bounds()
        past_seam = self.spline.past_seam(np.concatenate(self.loops)) if self.spline is not None else 0.0
        self.trim_padding = ((_I(self.max_trim_closure) + 2 * self.max_trim_endpoint_enclosure + 2 * _I(past_seam)) *
                             (_I(self.lu) + self.lv)).hi
        # Scale UV axes to approximate physical units.  Selection only; these
        # approximate metrics never enter an acceptance bound.
        self.metric = np.array([max(self.lu, 1e-30), max(self.lv, 1e-30)])
        self.outline = Outline(self.loops, [radius for _, _, radius in self.capsules])

    def _join(self, a, b, corner, tolerance, boxes):
        """Close the trim straight from the end of one curve to the start of
        the next.  trim_padding carries the gap into both bounds."""
        if a != b:
            # The middle tells a gap from a whole turn around the surface,
            # whose two ends are the same point in space.
            middle = (a[0] * 0.5 + b[0] * 0.5, a[1] * 0.5 + b[1] * 0.5)
            points = self.surface.evaluate(np.array((a, middle, b)))
            reach = upper(norm_upper([axis - at for axis, at in zip(points, corner)])).max()
            # The kernel often gives a corner the very distance as its tolerance,
            # which this one, rounded up, then exceeds. However wide the gap,
            # trim_padding covers it, so nothing hangs on the last digits.
            if not reach <= 1.001 * tolerance:
                raise _Unsupported(f"The outline of a {self.kind} face is open: a gap between two of its curves reaches "
                                   f"{reach:.3g} mm from their corner, which has a tolerance of {tolerance:.3g} mm")
        gap = _norm_upper((_I(a[0]) - b[0], _I(a[1]) - b[1]))
        self.max_trim_closure = max(self.max_trim_closure, gap)
        radius = self.max_trim_endpoint_enclosure
        boxes.append([(_I(min(a[0], b[0])) - radius).lo,
                      (_I(min(a[1], b[1])) - radius).lo,
                      (_I(max(a[0], b[0])) + radius).hi,
                      (_I(max(a[1], b[1])) + radius).hi])
        self.capsules.append((a, b, radius))

    def _curve_segments(self, curve, trim_error):
        from OCP.GeomAbs import (GeomAbs_Line, GeomAbs_Circle, GeomAbs_Ellipse,
                                 GeomAbs_BSplineCurve, GeomAbs_BezierCurve)
        first, last = curve.FirstParameter(), curve.LastParameter()
        if not (math.isfinite(first) and math.isfinite(last) and last > first):
            raise _Unsupported("Unbounded or degenerate trim curve parameter interval")
        kind = curve.GetType()
        if kind in (GeomAbs_BSplineCurve,GeomAbs_BezierCurve):
            from mesh_splines import SplineCurve2D
            native = curve.BSpline() if kind == GeomAbs_BSplineCurve else curve.Bezier()
            spline = SplineCurve2D(native,kind==GeomAbs_BezierCurve)
            target = trim_error/max(self.lu+self.lv,1e-30)
            pieces = spline.segments(first,last,target,self.clock)
            nodes,boxes,capsules = [],[],[]
            for a,b,remainder in pieces:
                endpoints=[];errors=[]
                for t in (a,b):
                    enclosed=spline.evaluate(t)
                    point=tuple(x.mid() for x in enclosed)
                    error=_difference_upper(enclosed,tuple(_I(x) for x in point))
                    endpoints.append(point);errors.append(error)
                    self.max_trim_endpoint_enclosure=max(self.max_trim_endpoint_enclosure,error)
                p,q=endpoints
                radius=(_I(remainder)+max(errors)).hi
                if nodes and nodes[-1]!=p:
                    raise _Unsupported('B-spline pcurve subdivision endpoints disagree')
                if not nodes:nodes.append(p)
                nodes.append(q)
                boxes.append([(_I(min(p[0],q[0]))-radius).lo,(_I(min(p[1],q[1]))-radius).lo,
                              (_I(max(p[0],q[0]))+radius).hi,(_I(max(p[1],q[1]))+radius).hi])
                capsules.append((p,q,radius))
            return nodes,boxes,capsules
        second_derivative = _I(0)
        if kind == GeomAbs_Line:
            line = curve.Line()
            c, d = _vec(line.Location().Coord()), _vec(line.Direction().Coord())
            def evaluate(a, b):
                return _affine(c, (d, _I(a, b)))
            count = 1
        elif kind in (GeomAbs_Circle, GeomAbs_Ellipse):
            g = curve.Circle() if kind == GeomAbs_Circle else curve.Ellipse()
            c = _vec(g.Location().Coord())
            x, y = _vec(g.XAxis().Direction().Coord()), _vec(g.YAxis().Direction().Coord())
            ra = g.Radius() if kind == GeomAbs_Circle else g.MajorRadius()
            rb = g.Radius() if kind == GeomAbs_Circle else g.MinorRadius()
            def evaluate(a, b):
                s, co = _trig_range(a, b)
                return _affine(c, (x, co * ra), (y, s * rb))
            second_derivative = ra * _I(_norm_upper(x)) + rb * _I(_norm_upper(y))
            target_uv_error = trim_error / (self.lu + self.lv)
            # Bound interpolation of an arc by a chord, not its arclength.
            # Thus work grows as sqrt(radius/deviation), rather than
            # radius/deviation, for ordinary circular trims.
            count = max(8, math.ceil((last - first) * math.sqrt(
                second_derivative.hi / (8 * target_uv_error))))
            if count > 8192:
                raise _Unsupported("Trim enclosure budget exhausted")
        else:
            raise _Unsupported(f"Trim {kind.name} has no implemented conservative enclosure")
        parameters = np.linspace(first, last, count + 1)
        nodes = []
        endpoint_errors = []
        for t in parameters:
            self.clock()
            point = evaluate(float(t), float(t))
            nominal = tuple(p.mid() for p in point)
            error = _difference_upper(point, tuple(_I(x) for x in nominal))
            self.max_trim_endpoint_enclosure = max(self.max_trim_endpoint_enclosure, error)
            endpoint_errors.append(error)
            nodes.append(nominal)
        boxes, capsules = [], []
        for i in range(count):
            dt = _I(float(parameters[i + 1])) - float(parameters[i])
            # The vector interpolation remainder is ||C''||*dt^2/8.
            # Each chord therefore has a conservative Euclidean capsule;
            # both the curve and the homotopy to the polygon lie within it.
            radius = (second_derivative * dt * dt / 8 +
                      max(endpoint_errors[i], endpoint_errors[i + 1])).hi
            a, b = nodes[i], nodes[i + 1]
            boxes.append([(_I(min(a[0], b[0])) - radius).lo,
                          (_I(min(a[1], b[1])) - radius).lo,
                          (_I(max(a[0], b[0])) + radius).hi,
                          (_I(max(a[1], b[1])) + radius).hi])
            capsules.append((a, b, radius))
        return nodes, boxes, capsules

    def _find_seed(self):
        u0, u1, v0, v1 = self.bounds
        for n in (3, 7, 15):
            grid = np.meshgrid(np.linspace(u0, u1, n + 2)[1:-1], np.linspace(v0, v1, n + 2)[1:-1], indexing="ij")
            seed = self._first_inside(np.stack(grid, axis=-1).reshape(-1, 2))
            if seed is not None:
                return seed
        for candidates in batched(self._points_between_trims(), 256):
            seed = self._first_inside(np.array(candidates))
            if seed is not None:
                return seed
        return None

    def _first_inside(self, points):
        inside = self.outline.inside(points[:, None])
        return tuple(points[np.argmax(inside)].tolist()) if inside.any() else None

    def _points_between_trims(self):
        """Points on lines of constant v, each midway between two trims.

        No trim node lies strictly between consecutive node levels, so the
        lines halfway between levels cross every part of the face, however
        thin.  The tallest gaps between levels and the widest stretches come
        first.  Candidates only; the outline decides.
        """
        a = np.concatenate([loop[:-1] for loop in self.loops])
        b = np.concatenate([loop[1:] for loop in self.loops])
        levels = np.unique(a[:, 1])
        for index in np.argsort(levels[:-1] - levels[1:], kind="stable"):
            self.clock()
            v = float(levels[index] * 0.5 + levels[index + 1] * 0.5)
            crossed = np.flatnonzero((a[:, 1] <= v) != (b[:, 1] <= v))
            start, end = a[crossed], b[crossed]
            u = start[:, 0] + (v - start[:, 1]) / (end[:, 1] - start[:, 1]) * (end[:, 0] - start[:, 0])
            order = np.argsort(u, kind="stable")
            u = u[order]
            winding = np.cumsum(np.where(end[:, 1] > start[:, 1], 1, -1)[order])
            for i in np.argsort(u[:-1] - u[1:], kind="stable"):
                if winding[i]:
                    yield float(u[i] * 0.5 + u[i + 1] * 0.5), v

    def _first_derivative_bounds(self):
        if self.spline is not None:
            # Span-local interval derivatives avoid a sampled curvature claim.
            low,high=np.reshape(self.spline.rectangles(self.bounds),(-1,2,2)).transpose(2,0,1)
            own=np.reshape(self.spline.bounds,(2,2))
            beyond=up(np.maximum(own[:,0]-low.min(axis=0),high.max(axis=0)-own[:,1]))
            with np.errstate(all="ignore"):
                values=self.spline.derivative_bounds(low,high,np.maximum(beyond,0))[:2].max(axis=1)
            if not np.isfinite(values).all():
                raise _Unsupported("B-spline surface has no finite derivative enclosure")
            return tuple(values.tolist())
        if self.kind == "plane":
            return self.nx, self.ny
        if self.kind == "cylinder":
            return (self.r * self.flat).hi, self.nz
        if self.kind == "cone":
            radial = self.r + _I(self.bounds[2], self.bounds[3]) * self.sa
            rmax = max(abs(radial.lo), abs(radial.hi))
            return (rmax * self.flat).hi, self.space.hi
        if self.kind == "sphere":
            return (self.r * self.flat).hi, (self.r * self.space).hi
        return ((_I(self.major) + self.r) * self.flat).hi, (self.r * self.space).hi


class _OutOfTime(Exception):
    pass


class _OutOfCells(Exception):
    pass


class _Unresolved(Exception):
    """A comparison that no further work can settle."""


class _TooFar(Exception):
    """A point of one side proven farther from the other than the bounds may be."""

    def __init__(self, explanation, side, point, lower, distance):
        super().__init__(explanation)
        self.side, self.point, self.lower, self.distance = side, point, lower, distance


_UNFINISHED = (
    "The upper bounds reached so far hold, but do not show agreement within the allowance, so this neither "
    "accepts nor rejects the result. First correct the largest discrepancies in a preview comparison. The check "
    "needs far less work where the result has room to spare within the allowance, and with few analytic faces "
    "instead of many small or spline ones. If the result cannot come closer, keep it as an intermediate "
    "reconstruction or ask whether a larger maximum deviation is acceptable.")


# Cells evaluated together, which bounds both memory and the time between two
# looks at the clock.
_BATCH = 4096
_SIDES = np.array(((0, 1), (1, 2), (2, 0)))
_DEPTH = 60
# Rectangles that may be tried to prove one point too far from the result. Only
# a few attempts may fail.
_POINT_CELLS = 20_000
# Both diagonals of a rectangle with corners 0-3 cover all of it. Trying both
# avoids splitting a flat face only because the source took the other one.
_HALVES = np.array(((0, 1, 2), (0, 2, 3), (0, 1, 3), (1, 2, 3)))


class _Budget:
    """The work and time one comparison may still take."""

    def __init__(self, cells, deadline):
        self.cells, self.deadline, self.used = cells, deadline, 0

    def clock(self):
        # The app's clock, which stands still while the Mac sleeps.
        if self.deadline is not None and time.monotonic() >= self.deadline:
            raise _OutOfTime

    def spend(self, cells):
        if self.used + cells > self.cells:
            raise _OutOfCells
        self.used += cells


class _SourceTree:
    """Nearest source triangles for arrays of points: guesses, never bounds."""

    def __init__(self, triangles):
        centers = triangles.mean(axis=1)
        low = centers.min(axis=0)
        grid = ((centers - low) / max(float(np.ptp(centers, axis=0).max()), 1e-300) * (2 ** 20 - 1)).astype(np.uint64)
        code = np.zeros(len(triangles), dtype=np.uint64)
        for bit in range(20):
            for axis in range(3):
                code |= ((grid[:, axis] >> np.uint64(bit)) & np.uint64(1)) << np.uint64(3 * bit + axis)
        self.order = np.argsort(code, kind="stable")
        self.triangles = triangles[self.order]
        self.centers = cKDTree(centers[self.order])
        low, high = self.triangles.min(axis=1), self.triangles.max(axis=1)
        self.levels = []
        while len(low) > 1:
            starts = np.arange(0, len(low), 8)
            low, high = np.minimum.reduceat(low, starts), np.maximum.reduceat(high, starts)
            self.levels.insert(0, (low, high))

    def nearest(self, points, within, clock, count=4):
        """Up to `count` near triangles for each point, best first. The very
        nearest is among them if it is closer than `within`."""
        rows = np.empty((len(points), count), dtype=np.int64)
        for first in range(0, len(points), 512):
            clock()
            p = points[first:first + 512]
            _, start = self.centers.query(p, k=min(count, len(self.triangles)))
            start = start.reshape(len(p), -1)
            item = np.repeat(np.arange(len(p)), start.shape[1])
            row = start.ravel()
            reach = triangle_distances(p[item], self.triangles[row], witnesses=False).reshape(start.shape).max(axis=1)
            reach = np.minimum(reach, within * within) * (1 + 1e-9) + 1e-300
            found, node = np.arange(len(p)), np.zeros(len(p), dtype=np.int64)
            for level, (low, high) in enumerate(self.levels):
                if level:
                    found, node = self._children(found, node, len(low))
                gap = np.maximum(np.maximum(low[node] - p[found], p[found] - high[node]), 0)
                close = (gap * gap).sum(axis=1) <= reach[found]
                found, node = found[close], node[close]
            if self.levels:
                found, node = self._children(found, node, len(self.triangles))
            item, row = np.concatenate((item, found)), np.concatenate((row, node))
            distance = np.concatenate([triangle_distances(p[item[i:i + 100_000]], self.triangles[row[i:i + 100_000]],
                                                          witnesses=False) for i in range(0, len(item), 100_000)])
            order = np.lexsort((row, distance, item))
            item, row = item[order], row[order]
            fresh = np.r_[True, (item[1:] != item[:-1]) | (row[1:] != row[:-1])]
            item, row = item[fresh], row[fresh]
            starts = np.searchsorted(item, np.arange(len(p)))
            ends = np.append(starts[1:], len(item))
            rows[first:first + 512] = row[np.minimum(starts[:, None] + np.arange(count), ends[:, None] - 1)]
        return rows

    @staticmethod
    def _children(item, node, count):
        child = (node[:, None] * 8 + np.arange(8)).ravel()
        item = np.repeat(item, 8)
        return item[child < count], child[child < count]


def _distance_lower(point, triangles):
    """Bound the distance from one enclosed point to each flat triangle from below.

    The triangles are an array, or enclosures of their corners. All of a
    triangle lies as far along any direction as its nearest corner does. The
    projection only chooses the direction.
    """
    corners = [Intervals(triangles[..., i]) for i in range(3)] if isinstance(triangles, np.ndarray) else triangles
    nominal = np.array([axis.mid()[0] for axis in point])
    middle = np.stack([axis.mid() for axis in corners], axis=2)
    _, nearest, _ = triangle_distances(nominal, middle)
    direction = nominal - nearest
    along = sum(((point[i] - corners[i]) * direction[:, i:i + 1] for i in range(3)), Intervals(0.0))
    result = down(along.lo.min(axis=1) / norm_upper(direction.T))
    return np.where(result > 0, result, 0.0)


def _distance_upper(points, triangles):
    """Bound the distance from enclosed points to a point of each triangle.

    The projection only chooses two weights. As exact nonnegative numbers with
    a sum of at most one they name a point of the triangle, however well chosen.
    """
    nominal = np.stack([axis.mid() for axis in points], axis=1)
    _, _, weights = triangle_distances(nominal, triangles)
    v, w = np.maximum(weights[:, 1], 0), np.maximum(weights[:, 2], 0)
    excess = np.where(up(v + w) > 1, (1 - 2.0 ** -50) / np.maximum(v + w, 1), 1.0)
    v, w = v * excess, w * excess
    member = (v >= 0) & (w >= 0) & (up(v + w) <= 1)
    differences = []
    for i, axis in enumerate(points):
        origin = Intervals(triangles[:, 0, i])
        differences.append(axis - (origin + (Intervals(triangles[:, 1, i]) - origin) * v +
                                   (Intervals(triangles[:, 2, i]) - origin) * w))
    return np.where(member, upper(norm_upper(differences)), np.inf)


class _Cells:
    """Cells still to be bounded: arrays with one row each."""

    def __init__(self, **values):
        self.values = values
        values.setdefault("depth", np.zeros(len(self), dtype=np.int64))

    def __getattr__(self, name):
        try:
            return self.__dict__["values"][name]
        except KeyError:
            raise AttributeError(name) from None

    def set(self, **values):
        self.values.update(values)

    def __len__(self):
        return len(self.values["face"])

    def select(self, rows):
        return _Cells(**{name: value[rows] for name, value in self.values.items()})

    def worst(self):
        return float(self.upper.max(initial=0.0))

    def take(self, budget):
        """The cells farthest from being accepted, as many as one batch and the budget allow."""
        count = min(_BATCH, len(self), (budget.cells - budget.used) // 2)
        if count < 1:
            raise _OutOfCells
        budget.spend(2 * count)
        return np.argpartition(-self.upper, count - 1)[:count] if count < len(self) else np.arange(count)

    def replace(self, parents, children, kept):
        rest = np.ones(len(self), dtype=bool)
        rest[parents] = False
        return _Cells(**{name: np.concatenate((value[rest], children.values[name][kept]))
                         for name, value in self.values.items()})


def _box(face, margin):
    """The space within margin of a face, with room for rounding."""
    from OCP.BRepBndLib import BRepBndLib
    from OCP.Bnd import Bnd_Box
    box = Bnd_Box()
    BRepBndLib.Add_s(face.wrapped, box, False)
    corners = np.reshape(box.Get(), (2, 3))
    margin = margin + 1e-9 * np.abs(corners).max()
    return corners[0] - margin, corners[1] + margin


class _Comparison:
    """Both directions of one comparison, with whatever has been bounded so far."""

    def __init__(self, vertices, corners, shape, faces, allowance, working, budget):
        self.vertices, self.corners = vertices, corners
        self.allowance, self.working, self.budget = allowance, working, budget
        self.triangles = vertices[corners]
        self.charts = [Chart(face, _box(native, working), working, budget.clock)
                       for native, face in zip(shape.Faces(), faces)]
        self.tree = None
        self.source_cells = self.result_cells = 0
        self.source_upper = self.result_upper = _INF
        self.attempts, self.tried = 8, set()

    # Source to result

    def bound_source(self):
        """Bound the distance from every source triangle to the result."""
        self.budget.spend(len(self.corners))
        self.source_cells = self.budget.used
        self.root = np.full(len(self.corners), _INF)
        self.root_face = np.full(len(self.corners), -1)
        self.over = []
        for number, chart in enumerate(self.charts):
            self.over.append(self._source_over(number, chart))
        waiting = np.flatnonzero(~(self.root <= self.working))
        accepted = float(self.root[self.root <= self.working].max(initial=0.0))
        cells = _Cells(origin=waiting, weights=np.broadcast_to(np.eye(3), (len(waiting), 3, 3)).copy(),
                       face=self.root_face[waiting])
        cells.set(upper=self._witnesses(cells, *self._corners_of(cells)))
        rounds = 0
        while True:
            self.source_upper = max(accepted, cells.worst())
            if not len(cells):
                return
            if rounds % 8 == 1:
                self._reject_source(cells)
            rounds += 1
            if cells.depth.max() >= 40:
                raise _Unresolved("Source subdivision reached its exact dyadic parameter limit")
            parents = cells.take(self.budget)
            children = self._halve_source(cells, parents)
            children.set(upper=self._bound_source_cells(children))
            self.source_cells = self.budget.used
            done = children.upper <= self.working
            accepted = max(accepted, float(children.upper[done].max(initial=0.0)))
            cells = cells.replace(parents, children, ~done)

    def _source_over(self, number, chart):
        """Bound the source triangles that lie along one face, all at once."""
        self.budget.clock()
        low, high = chart.box
        near = np.flatnonzero(((self.vertices >= low) & (self.vertices <= high)).all(axis=1))
        base, pole = chart.project(self.vertices[near])
        along = np.zeros(len(self.vertices), dtype=bool)
        for first in range(0, len(near), _BATCH):
            block = slice(first, first + _BATCH)
            surface = np.stack([axis.mid() for axis in chart.evaluate(base[block])], axis=1)
            gap = np.linalg.norm(surface - self.vertices[near[block]], axis=1)
            along[near[block]] = gap <= 1.01 * self.working
        selected = np.flatnonzero(along[self.corners].all(axis=1))
        local = np.zeros(len(self.vertices), dtype=np.int64)
        local[near] = np.arange(len(near))
        points = [Intervals(self.vertices[near, i]) for i in range(3)]
        placed = chart.place(base, pole, local[self.corners[selected]])
        bounds = chart.bound_source(points, placed, len(selected))
        better = bounds < self.root[selected]
        self.root[selected[better]] = bounds[better]
        self.root_face[selected[better]] = number
        return points, placed, selected

    def _corners_of(self, cells):
        """Enclose each cell's three corners; and name them approximately."""
        original = self.triangles[cells.origin]
        points = []
        for axis in range(3):
            total = Intervals(cells.weights[:, :, 0]) * original[:, None, 0, axis]
            for j in (1, 2):
                total = total + Intervals(cells.weights[:, :, j]) * original[:, None, j, axis]
            points.append(Intervals(total.lo.ravel(), total.hi.ravel()))
        return points, np.stack([axis.mid() for axis in points], axis=1)

    def _halve_source(self, cells, parents):
        """Cut cells across their longest side, at exact dyadic weights."""
        weights = cells.weights[parents]
        nominal = np.einsum("nij,njk->nik", weights, self.triangles[cells.origin[parents]])
        lengths = np.linalg.norm(nominal[:, _SIDES[:, 0]] - nominal[:, _SIDES[:, 1]], axis=2)
        side = _SIDES[np.argmax(lengths, axis=1)]
        number = np.arange(len(parents))
        middle = (weights[number, side[:, 0]] + weights[number, side[:, 1]]) * 0.5
        halves = np.repeat(weights, 2, axis=0)
        halves[2 * number, side[:, 0]] = middle
        halves[2 * number + 1, side[:, 1]] = middle
        return _Cells(origin=np.repeat(cells.origin[parents], 2), weights=halves,
                      face=np.repeat(cells.face[parents], 2), depth=np.repeat(cells.depth[parents] + 1, 2))

    def _bound_source_cells(self, cells):
        points, nominal = self._corners_of(cells)
        best = np.full(len(cells), _INF)
        within = np.stack([((nominal >= chart.box[0]) & (nominal <= chart.box[1])).all(axis=1).reshape(-1, 3).all(axis=1)
                           for chart in self.charts])
        # The face that served a cell's parent comes first; one bound within
        # the allowance is enough.
        for preferred in (True, False):
            for number, chart in enumerate(self.charts):
                index = np.flatnonzero(within[number] & ((cells.face == number) == preferred) & ~(best <= self.working))
                if not len(index):
                    continue
                own = (index[:, None] * 3 + np.arange(3)).ravel()
                base, pole = chart.project(nominal[own])
                placed = chart.place(base, pole, np.arange(len(own)).reshape(-1, 3))
                bounds = chart.bound_source([axis[own] for axis in points], placed, len(index))
                better = bounds < best[index]
                best[index[better]], cells.face[index[better]] = bounds[better], number
        index = np.flatnonzero(~(best <= self.working))
        best[index] = np.minimum(best[index], self._witnesses(cells, points, nominal, index))
        return best

    def _witnesses(self, cells, points, nominal, index=None):
        """Bound cells by their farthest corner from one proven point of the result."""
        index = np.arange(len(cells)) if index is None else index
        best = np.full(len(index), _INF)
        centers = nominal.reshape(-1, 3, 3)[index].mean(axis=1)
        for number, chart in enumerate(self.charts):
            self.budget.clock()
            rows = np.flatnonzero(((centers >= chart.box[0]) & (centers <= chart.box[1])).all(axis=1))
            if not len(rows):
                continue
            uv, proven = chart.witnesses(centers[rows])
            rows, uv = rows[proven], uv[proven]
            bounds = self._farthest(points, index[rows], chart.evaluate(uv))
            better = bounds < best[rows]
            best[rows[better]], cells.face[index[rows[better]]] = bounds[better], number
        rows = np.flatnonzero(np.isinf(best))
        if len(rows):
            seeds = [chart.evaluate(np.asarray([chart.face.seed])) for chart in self.charts]
            places = np.array([[axis.mid()[0] for axis in seed] for seed in seeds])
            _, choice = cKDTree(places).query(centers[rows])
            seeds = [Intervals(np.array([seed[i].lo[0] for seed in seeds]), np.array([seed[i].hi[0] for seed in seeds])) for i in range(3)]
            best[rows] = self._farthest(points, index[rows], [axis[choice] for axis in seeds])
        return best

    @staticmethod
    def _farthest(points, cells, witness):
        bounds = [norm_upper([axis[3 * cells + corner] - w for axis, w in zip(points, witness)]) for corner in range(3)]
        return upper(np.maximum(np.maximum(bounds[0], bounds[1]), bounds[2]))

    # Result to source

    def bound_result(self):
        """Bound the distance from every point of the result's faces to the source."""
        start = self.budget.used
        accepted, strips, roots = 0.0, [], []
        self.around, self.slip = [], np.zeros((len(self.charts), 2))
        for number, chart in enumerate(self.charts):
            self.budget.spend(1)
            self.result_cells = self.budget.used - start
            covered, bound, around, rest = self._cover(number, chart)
            self.around.append((around, bound))
            if covered:
                accepted = max(accepted, bound)
                strips.append((number, rest))
                if len(rest):
                    self.slip[number] = chart.slip(rest, _DEPTH)
                continue
            face = chart.face
            own = np.reshape(face.spline.rectangles(face.bounds) if face.spline is not None else face.bounds, (-1, 4))
            roots.append((number, own[:, ((0, 2), (1, 2), (1, 3), (0, 3))]))
        self.over = None
        # Triangles beside the rims of the covered parts, and rectangles over
        # the faces that the source does not surround.
        groups = []
        for found, corners in ((strips, 3), (roots, 4)):
            cells = _Cells(corners=np.concatenate([np.empty((0, corners, 2)), *(part for _, part in found)]),
                           face=np.repeat(np.array([number for number, _ in found], dtype=np.int64), [len(part) for _, part in found]))
            self.budget.spend(max(0, len(cells) - len(found)))
            outside = self._bound_parameters(cells)
            done = cells.upper <= self.working
            accepted = max(accepted, float(cells.upper[done & ~outside].max(initial=0.0)))
            groups.append(cells.select(~done & ~outside))
        rounds = 0
        while True:
            self.result_cells = self.budget.used - start
            self.result_upper = max(accepted, *(cells.worst() for cells in groups))
            if not any(map(len, groups)):
                return
            for index, cells in enumerate(groups):
                if not len(cells):
                    continue
                if rounds % 8 == 1:
                    self._reject_result(cells)
                if cells.depth.max() >= _DEPTH:
                    raise _Unresolved("Result parameter subdivision reached its precision limit")
                parents = cells.take(self.budget)
                children = self._halve_parameters(cells, parents)
                outside = self._bound_parameters(children)
                done = children.upper <= self.working
                accepted = max(accepted, float(children.upper[done & ~outside].max(initial=0.0)))
                groups[index] = cells.replace(parents, children, ~done & ~outside)
            rounds += 1

    def _cover(self, number, chart):
        """Cover a face with the source triangles along it: whether they do, the
        bound of those within the allowance, their outline unless they do so
        alone, and the triangles of parameters that remain to be bounded then.

        The triangles serving this face best are tried alone, then all that lie
        along it. Corners on their joint boundary move out beyond the trims.
        """
        points, placed, selected = self.over[number]
        self.over[number] = None
        partial, none = (None, _INF), np.empty((0, 3, 2))
        if not len(selected):
            return False, _INF, None, none
        still = chart.distances(points, placed, np.arange(len(placed.corners)), placed.uv)
        facing = chart.facing(points, placed)
        serving = self.root_face[selected][placed.owner]
        everything = np.ones(len(serving), dtype=bool)
        for eligible in (serving == number, everything):
            usable = eligible & facing & (still <= self.working)
            if not usable.any():
                continue
            walks = outline_of(placed.corners[usable])
            if not walks:
                continue
            rim = np.unique(np.concatenate(walks))
            changed = np.flatnonzero(np.isin(placed.corners, rim).any(axis=1) & usable)
            trims = chart.trims_near(placed.uv[rim], self.working)
            for fraction in CLEARANCES:
                self.budget.clock()
                uv = placed.uv.copy()
                uv[rim] = chart.move(placed.uv[rim], trims, chart.clearance(fraction), 1)
                bounds = still.copy()
                bounds[changed] = chart.distances(points, placed, changed, uv)
                kept = usable & (bounds <= self.working)
                if not kept.any():
                    break
                whole = walks if (kept == usable).all() else outline_of(placed.corners[kept])
                bound = float(bounds[kept].max())
                if chart.covers(whole, uv):
                    return True, bound, None, none
                if whole and (partial[0] is None or whole is walks and fraction <= .25):
                    partial = Outline([uv[walk] for walk in whole]), bound
        # A triangle that no face serves yet would leave a hole.
        for eligible in ((serving == number) | (serving < 0), everything):
            rest = self._strip(chart, placed, eligible & facing, still)
            if rest is not None:
                usable = eligible & facing & (still <= self.working)
                walks = outline_of(placed.corners[usable])
                return True, float(still[usable].max(initial=0.0)), Outline([placed.uv[walk] for walk in walks]) if walks else None, rest
        return False, partial[1], partial[0], none

    def _strip(self, chart, placed, chosen, still):
        """What the chosen source triangles leave of a face, as triangles of parameters.

        Where a face reaches past the source, or the source past the face, no
        one place serves a corner of the source both beyond the trims and
        within the allowance. So the corners stay where they are, and further
        triangles join each side of their boundary to a path around the trims.
        Together they surround the face as the source triangles alone would
        (Chart.covers), so every point of it lies in one of them: in a source
        triangle within the allowance, or in a triangle returned here.
        """
        walks = outline_of(placed.corners[chosen])
        # Rectangles follow a spline's knots. Its enclosures are wide, or
        # infinite, over triangles that lie across them.
        if not walks or chart.spline is not None:
            return None
        rim, local = np.unique(np.concatenate([walk[:-1] for walk in walks]), return_inverse=True)
        ends = np.cumsum([len(walk) - 1 for walk in walks])
        following = np.arange(1, len(local) + 1)
        following[ends - 1] = ends - [len(walk) - 1 for walk in walks]
        own = placed.uv[rim]
        beyond, paths = chart.around(own, local, local[following])
        if not chart.covers([np.concatenate([*(path[:-1] for path in part), part[0][:1]]) for part in
                             (paths[end - len(walk) + 1:end] for walk, end in zip(walks, ends))], beyond):
            return None
        last = np.array([path[-1] for path in paths])
        first, one, other = (np.concatenate(part) for part in zip(*((np.full(len(path) - 1, corner), path[:-1], path[1:])
                                                                    for corner, path in zip(local, paths))))
        apart = (beyond[one] != beyond[other]).any(axis=1)
        flaps = (np.stack((own[local], own[local[following]], beyond[last]), axis=1),
                 np.stack((own[first], beyond[one], beyond[other]), axis=1)[apart])
        return np.concatenate((placed.uv[placed.corners[chosen & ~(still <= self.working)]], *flaps))

    def _halve_parameters(self, cells, parents):
        """Cut cells of parameters across their longest physical extent."""
        corners = cells.corners[parents]
        number = np.arange(len(parents))
        metric = np.array([chart.metric for chart in self.charts])[cells.face[parents]]
        if corners.shape[1] == 3:
            sides = (corners[:, _SIDES[:, 0]] - corners[:, _SIDES[:, 1]]) * metric[:, None]
            ends = _SIDES[np.argmax(np.hypot(sides[..., 0], sides[..., 1]), axis=1)]
            pairs = ends[:, None], ends[:, ::-1][:, None]
        else:
            size = (corners[:, 2] - corners[:, 0]) * metric
            across = (size[:, 0] >= size[:, 1])[:, None, None]
            # Corners 0-3 run round the rectangle, 0-1 and 3-2 along the first parameter.
            low, high = np.array(((0, 1), (3, 2))), np.array(((0, 3), (1, 2)))
            pairs = np.where(across, low, high), np.where(across, low[:, ::-1], high[:, ::-1])
        halves = np.repeat(corners, 2, axis=0)
        for half, moving in enumerate(pairs):
            for pair in range(moving.shape[1]):
                kept, replaced = moving[:, pair, 0], moving[:, pair, 1]
                one, other = corners[number, kept], corners[number, replaced]
                middle = one * 0.5 + other * 0.5
                if ((middle == one).all(axis=1) | (middle == other).all(axis=1)).any():
                    raise _Unresolved("Result parameter subdivision cannot make progress")
                halves[2 * number + half, replaced] = middle
        return _Cells(corners=halves, face=np.repeat(cells.face[parents], 2), depth=np.repeat(cells.depth[parents] + 1, 2))

    def _bound_parameters(self, cells):
        """Bound cells of the faces, and mark those proven to lie off their face."""
        best = np.full(len(cells), _INF)
        outside = np.zeros(len(cells), dtype=bool)
        for number in np.unique(cells.face).tolist():
            self.budget.clock()
            chart, (around, bound) = self.charts[number], self.around[number]
            index = np.flatnonzero(cells.face == number)
            hulls = cells.corners[index]
            aside, moved = self.slip[number]
            clear = ~chart.outline.touches(hulls, aside)
            clear[clear] = chart.outline.winding(hulls[clear, 0]) == 0
            outside[index[clear]] = True
            index, hulls = index[~clear], hulls[~clear]
            bound = up(bound + moved)
            if around is not None and bound <= self.working:
                covered = ~around.touches(hulls)
                covered[covered] = around.winding(hulls[covered, 0]) % 2 == 1
                best[index[covered]] = bound
                index, hulls = index[~covered], hulls[~covered]
            for first in range(0, len(index), _BATCH):
                best[index[first:first + _BATCH]] = up(self._match(chart, hulls[first:first + _BATCH]) + moved)
        cells.set(upper=best)
        return outside

    def _match(self, chart, hulls):
        """Bound triangles, or rectangles by their halves, each matched to one source triangle.

        Distance to a triangle is convex, so the corners of a flat triangle bound
        all of it, and the surface's curvature bounds the rest.
        """
        count, sides = hulls.shape[:2]
        points = [Intervals(axis.lo.reshape(count, sides), axis.hi.reshape(count, sides)) for axis in chart.evaluate(hulls.reshape(-1, 2))]
        nominal = np.nan_to_num(np.stack([axis.mid() for axis in points], axis=2))
        cuts = _HALVES if sides == 4 else _HALVES[:1]
        halves = nominal[:, cuts]
        near = self._source_tree().nearest(halves.mean(axis=2).reshape(-1, 3), self.working, self.budget.clock)
        item = np.repeat(np.arange(len(cuts) * count), near.shape[1] * 3)
        corner = np.tile(np.arange(3), len(cuts) * count * near.shape[1])
        distance = triangle_distances(halves.reshape(-1, 3, 3)[item, corner],
                                      self.tree.triangles[np.repeat(near.ravel(), 3)], witnesses=False)
        choice = np.argmin(distance.reshape(len(near), -1, 3).max(axis=2), axis=1)
        chosen = near[np.arange(len(near)), choice].reshape(count, len(cuts))
        bounds = []
        for half, cut in enumerate(cuts):
            triangles = self.tree.triangles[chosen[:, half]]
            corners = [_distance_upper([axis[:, i] for axis in points], triangles) for i in cut]
            bounds.append(np.maximum(np.maximum(corners[0], corners[1]), corners[2]))
        flat = bounds[0] if sides == 3 else np.minimum(np.maximum(bounds[0], bounds[1]), np.maximum(bounds[2], bounds[3]))
        return upper(up(flat + chart.curvature(hulls.min(axis=1), hulls.max(axis=1))))

    def _source_tree(self):
        if self.tree is None:
            self.tree = _SourceTree(self.triangles)
        return self.tree

    # Points proven too far away

    def _reject_source(self, cells):
        """Stop when a corner or the middle of a cell of the source is proven
        too far from the result.

        No number of cells would bring its bound within the allowance.
        """
        worst = np.repeat(np.argsort(-cells.upper)[:32], 4)
        weights = np.concatenate((cells.weights[worst[::4]], cells.weights[worst[::4]].mean(axis=1, keepdims=True)), axis=1).reshape(-1, 3)
        places = _Cells(origin=cells.origin[worst], weights=np.repeat(weights[:, None], 3, axis=1), face=cells.face[worst])
        bounds = self._bound_source_cells(places)
        for index in np.argsort(-bounds)[:4]:
            if not bounds[index] > self._plainly_over():
                return
            self.reject_source(cells.origin[worst[index]], weights[index])

    def reject_source(self, triangle, weights):
        """The same for the point of one source triangle with about these weights."""
        order = np.argsort(-np.asarray(weights, dtype=np.float64), kind="stable")
        a, b, c = self.triangles[triangle][order]
        v, w = (max(float(weights[corner]), 0.0) for corner in order[1:])
        if up(v + w) > 1:
            return
        point = [Intervals(a[i:i + 1]) + (Intervals(b[i:i + 1]) - a[i]) * v + (Intervals(c[i:i + 1]) - a[i]) * w for i in range(3)]
        place = tuple(float(axis.mid()[0]) for axis in point)
        if place in self.tried:
            return
        self.tried.add(place)
        lower, distance = self._distance_to_result(point)
        self._reject("source", np.array([axis.mid()[0] for axis in point]), lower, distance)

    def _reject_result(self, cells):
        """The same for a point of the result."""
        worst = np.argsort(-cells.upper)[:32]
        places = np.concatenate((cells.corners[worst], cells.corners[worst].mean(axis=1, keepdims=True)), axis=1)
        for number in np.unique(cells.face[worst]).tolist():
            self._reject_parameters(self.charts[number], places[cells.face[worst] == number].reshape(-1, 2))

    def reject_result(self, number, point):
        """The same for the place on one face nearest an approximate point."""
        uv, _ = self.charts[number].nearest(np.asarray([point], dtype=np.float64))
        self._reject_parameters(self.charts[number], uv)

    def _reject_parameters(self, chart, uv):
        """The same for the points of a face at those of these parameters proven to lie on it."""
        uv = uv[chart.outline.inside(uv[:, None])]
        if not len(uv):
            return
        points = chart.evaluate(uv)
        nominal = np.stack([axis.mid() for axis in points], axis=1)
        tree = self._source_tree()
        distance = np.sqrt(triangle_distances(nominal, tree.triangles[tree.nearest(nominal, _INF, self.budget.clock)[:, 0]], witnesses=False))
        index = int(np.argmax(distance))
        distance = float(distance[index])
        if distance > self._plainly_over():
            point = [axis[index:index + 1] for axis in points]
            # Boxes tell most triangles to be farther away than the nearest.
            apart = np.max([np.maximum(down(self.triangles[..., i].min(axis=1) - axis.hi), down(axis.lo - self.triangles[..., i].max(axis=1)))
                            for i, axis in enumerate(point)], axis=0)
            lower = _distance_lower(point, self.triangles[~(apart > distance)]).min(initial=distance)
            self._reject("result", nominal[index], float(lower), distance)

    def _plainly_over(self):
        return self.working * (1 + 1e-6) + 1e-12 * np.abs(self.vertices).max()

    def _reject(self, side, point, lower, distance):
        if not lower > self.working:
            return
        x, y, z = (f"{value:.6g}" for value in point)
        one, other = ("reference", "result") if side == "source" else ("result", "reference")
        raise _TooFar(f"At ({x}, {y}, {z}) the {one} is about {distance:.4g} mm from the {other}, "
                      f"which the allowance of {self.allowance:.4g} mm does not admit", side, point.tolist(), lower, distance)

    def _distance_to_result(self, point):
        """Bound the distance of one enclosed point from the result below, and estimate it.

        The faces' parameters are cut into rectangles, each proven to lie off
        its face, or about as far from the point as the nearest place found.
        The bound is zero if that place is about within the allowance, or if
        the proof takes too many rectangles.
        """
        nominal = np.array([axis.mid()[0] for axis in point])
        low, high = (np.array([chart.box[side] for chart in self.charts]) for side in (0, 1))
        boxes = np.linalg.norm(np.maximum(np.maximum(low - nominal, nominal - high), 0), axis=1)
        near = _INF
        for number in np.argsort(boxes, kind="stable").tolist():
            if boxes[number] > near:
                break
            self.budget.clock()
            uv, proven = self.charts[number].nearest(nominal[None])
            if proven[0]:
                near = min(near, float(upper(norm_upper([axis - own for axis, own in zip(self.charts[number].evaluate(uv), point)]))[0]))
        if not near < _INF or not self.attempts:
            return 0.0, near
        roots = [np.reshape(chart.spline.rectangles(chart.face.bounds) if chart.spline is not None else chart.face.bounds, (-1, 4))
                 for chart in self.charts]
        cells = _Cells(corners=np.concatenate(roots)[:, ((0, 2), (1, 2), (1, 3), (0, 3))],
                       face=np.repeat(np.arange(len(roots)), [len(own) for own in roots]))
        lower, used = _INF, 0
        while len(cells):
            used += len(cells)
            if not near > self._plainly_over():
                return 0.0, near
            if used > _POINT_CELLS or cells.depth.max() >= _DEPTH:
                self.attempts -= 1
                return 0.0, near
            # The trims are enclosed only so closely, which may leave less to prove.
            share = .9 if used < _POINT_CELLS / 20 else .5 if used < _POINT_CELLS / 4 else .1
            enough = self.working + share * (near - self.working)
            apart = np.full(len(cells), _INF)
            for number in np.unique(cells.face).tolist():
                self.budget.clock()
                chart, index = self.charts[number], np.flatnonzero(cells.face == number)
                hulls = cells.corners[index]
                # Within a rectangle the surface stays within its curvature of
                # two flat triangles between the corners.
                corners = chart.evaluate(hulls.reshape(-1, 2))
                flat = [_distance_lower(point, [axis[4 * np.arange(len(index))[:, None] + half] for axis in corners]) for half in _HALVES[:2]]
                bound = down(np.minimum(*flat) - chart.curvature(hulls[:, 0], hulls[:, 2]))
                close = np.flatnonzero(~(bound >= enough))
                clear = ~chart.outline.touches(hulls[close])
                clear[clear] = chart.outline.winding(hulls[close[clear], 0]) == 0
                bound[close[clear]] = _INF
                apart[index] = bound
                # The first place found may be some way off, in a sharp corner of a face.
                close = 4 * close[~clear, None] + np.arange(4)
                proven = close[chart.outline.inside(hulls.reshape(-1, 1, 2)[close.ravel()]).reshape(close.shape)]
                near = min(near, float(upper(norm_upper([axis[proven] - own for axis, own in zip(corners, point)])).min(initial=_INF)))
            settled = apart >= enough
            lower = min(lower, float(apart[settled].min(initial=_INF)))
            cells = cells.select(~settled)
            cells = self._halve_parameters(cells, np.arange(len(cells)))
        return min(lower, near), near


def _deviation(upper, cells, completed, margin):
    return {"lower_bound": 0.0,
            "upper_bound": _up(upper + margin) if math.isfinite(upper) else None,
            "verification": "bounded" if completed else "unverified",
            "method": "native_domain_enclosures_by_charts_and_adaptive_cells",
            "processed_cells": cells,
            "complete": completed}


def verify(mesh_triangles, shape, max_deviation, *, max_cells=2_000_000,
           arithmetic_margin=0.0, deadline=None, welded=None, suspects=None) -> dict[str, Any]:
    """Bound both directed distances; fail closed on unsupported/incomplete work.

    A point of either side proven farther from the other than the allowance
    ends the work: the report is ``refuted`` and holds that lower bound.

    ``max_cells`` is the combined adaptive-cell budget and ``deadline`` the
    time.monotonic() at which the work stops with the bounds reached so far.
    ``arithmetic_margin`` is additional physical padding, never a replacement
    for interval bounds. It is subtracted from the working acceptance threshold
    and reported. ``welded`` gives the triangles' distinct points and each
    triangle's three indices into them, when the caller already has them.
    With ``suspects`` only those points are tried, and nothing is accepted:
    ("source", triangle, weights of its corners) or ("result", face number,
    position), all of which may be approximate.
    Topology and material obligations are the caller's responsibility.
    """
    triangles = np.asarray(mesh_triangles, dtype=np.float64)
    if triangles.ndim != 3 or triangles.shape[1:] != (3, 3) or not len(triangles):
        raise ValueError("mesh_triangles must be a nonempty [N,3,3] array")
    if not np.isfinite(triangles).all():
        raise ValueError("mesh_triangles must contain finite coordinates")
    if not math.isfinite(max_deviation) or max_deviation < 0:
        raise ValueError("max_deviation must be finite and nonnegative")
    if not math.isfinite(arithmetic_margin) or arithmetic_margin < 0:
        raise ValueError("arithmetic_margin must be finite and nonnegative")
    if isinstance(max_cells, bool) or not isinstance(max_cells, int) or max_cells < 1:
        raise ValueError("max_cells must be a positive integer")
    if welded is None:
        vertices, corners = np.unique(triangles.reshape(-1, 3), axis=0, return_inverse=True)
        corners = corners.reshape(-1, 3)
    else:
        vertices, corners = (np.asarray(part) for part in welded)
        if not np.array_equal(vertices[corners], triangles):
            raise ValueError("welded must describe mesh_triangles exactly")
    report = {
        "source_to_result_deviation": _deviation(_INF, 0, False, arithmetic_margin),
        "result_to_source_deviation": _deviation(_INF, 0, False, arithmetic_margin),
        "error_verification_method": {
            "name": "native_domain_enclosures_by_charts_and_adaptive_cells",
            "arithmetic": "IEEE-754 binary64 outward nextafter rounding; enclosed Taylor sin/cos; exact filtered orientation",
            "arithmetic_margin": arithmetic_margin,
            "reference": "original supplied triangle surface set",
            "tested_result": "OCCT analytic or positive-weight spline support surfaces restricted by nominal UV trim wires",
            "coverage": "each source triangle is bounded over one face, or split until it is; a face is covered at once where the source triangles along it surround it, and elsewhere by parameter triangles or rectangles matched to single source triangles",
            "topology_and_material_verified": False,
            "lower_bounds": "zero, or the proven distance of one point beyond the allowance: every triangle, or every rectangle of the faces' parameters, lies at least that far from it",
            "supported_surfaces": ["plane", "cylinder", "cone", "sphere", "torus", "bspline", "bezier"],
            "supported_trims": ["line", "circle", "ellipse", "bspline", "bezier"],
            "representation_assumption": "caller checks native BRep/pcurve validity; gaps between the curves of a trim close straight, only within the tolerance of the corner they share, and trim_endpoint_physical_padding takes them off the allowance",
        },
    }
    def failure(message, code="INSUFFICIENT_VERIFICATION"):
        return {"accepted": False, "refuted": False, "report": report,
                "issues": [{"code": code, "explanation": message}]}
    working = _down(max_deviation - arithmetic_margin)
    if working <= 0:
        return failure("Arithmetic padding exhausts the deviation allowance")
    if (sys.float_info.radix != 2 or sys.float_info.mant_dig != 53 or
            math.nextafter(0.0, 1.0) != float.fromhex('0x0.0000000000001p-1022') or
            float.fromhex('0x0.0000000000001p-1022') * 2 != float.fromhex('0x0.0000000000002p-1022')):
        return failure("This arithmetic enclosure requires IEEE-754 binary64 with gradual underflow")
    budget = _Budget(max_cells, deadline)
    comparison = None
    def record(finished=()):
        for key, name in (("source_to_result_deviation", "source"), ("result_to_source_deviation", "result")):
            report[key] = _deviation(getattr(comparison, name + "_upper"), getattr(comparison, name + "_cells"),
                                     name in finished, arithmetic_margin)
    try:
        native_faces = shape.Faces()
        if not native_faces:
            return failure("Result has no finite boundary faces")
        if len(triangles) + len(native_faces) > max_cells:
            raise _OutOfCells
        # Overflow and invalid operations give infinite or NaN bounds, which
        # are never accepted.
        with np.errstate(all="ignore"):
            faces = [_Face(face, working, budget.clock) for face in native_faces]
        report["error_verification_method"]["max_uv_endpoint_closure"] = max(f.max_trim_closure for f in faces)
        trim_padding = max(f.trim_padding for f in faces)
        report["error_verification_method"]["trim_endpoint_physical_padding"] = trim_padding
        arithmetic_margin = _up(arithmetic_margin + trim_padding)
        working = _down(max_deviation - arithmetic_margin)
        if working <= 0:
            return failure(f"The gaps in the outlines of faces, up to {trim_padding:.3g} mm, use up the deviation allowance")
        with np.errstate(all="ignore"):
            comparison = _Comparison(vertices, corners, shape, faces, max_deviation, working, budget)
            finished = ()
            if suspects is not None:
                for side, number, place in suspects:
                    (comparison.reject_source if side == "source" else comparison.reject_result)(number, place)
                return failure("None of the given points is proven too far away")
            try:
                comparison.bound_source()
                finished = ("source",)
                comparison.bound_result()
                finished = ("source", "result")
            finally:
                record(finished)
        if any(report[key]["upper_bound"] > max_deviation for key in
               ("source_to_result_deviation", "result_to_source_deviation")):
            return failure("Final outward rounding leaves the threshold unresolved")
        return {"accepted": True, "refuted": False, "report": report, "issues": []}
    except _TooFar as error:
        # The outline may run elsewhere by the padding, and the source by the margin.
        lower = _down(error.lower - arithmetic_margin)
        result = failure(str(error))
        if lower > max_deviation:
            report[f"{error.side}_to_{'result' if error.side == 'source' else 'source'}_deviation"]["lower_bound"] = lower
            result["refuted"] = True
            result["issues"][0].update(code="DEVIATION", side=error.side, position=error.point, distance=error.distance)
        return result
    except _OutOfTime:
        return failure(f"Time ran out after {budget.used:,} cells of the continuous comparison. {_UNFINISHED}", "TIME_LIMIT")
    except _OutOfCells:
        return failure(f"The continuous comparison used up its budget of {max_cells:,} cells (final_max_cells). {_UNFINISHED}")
    except (_Unresolved, _Unsupported, ArithmeticError, OverflowError) as error:
        return failure(str(error))
    except Exception as error:
        # Native geometric operations may raise several OCCT exception
        # classes.  An unexpected kernel failure cannot authorize delivery.
        return failure(f"Verification operation failed ({type(error).__name__}): {error}")
