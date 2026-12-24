"""Tapered extrusions of outlines that contain splines.

The kernel's own operation (BRepFill_Evolved) can crash on these, and mostly
fails. This makes the same solid: the section at each height is the profile
inset by the height times the tangent of the taper angle.

Each point of an outline moves along its normal, so a smooth piece makes a
ruled wall, and a corner that opens makes a cone around it. A point's way ends
where it becomes as near to another part of the outline, whose point then ends
there too: their walls meet in a crease. That inset, the point's limit, is the
radius of the largest circle that touches the outline in the point and does
not cross it. So nothing but the profile decides which walls meet, and no
surfaces have to be intersected.
"""
import math

import numpy as np
from scipy.interpolate import make_interp_spline
from scipy.optimize import brentq
from scipy.spatial import cKDTree
from OCP.BRep import BRep_Builder
from OCP.BRepAdaptor import BRepAdaptor_Curve2d, BRepAdaptor_Surface
from OCP.BRepCheck import BRepCheck_Analyzer
from OCP.BRepFeat import BRepFeat_MakePrism
from OCP.BRepTools import BRepTools_WireExplorer
from OCP.Geom import Geom_BSplineCurve, Geom_BSplineSurface, Geom_Circle, Geom_ConicalSurface, Geom_Line, Geom_Plane
from OCP.Geom2d import Geom2d_BSplineCurve, Geom2d_Line, Geom2d_TrimmedCurve
from OCP.Geom2dAdaptor import Geom2dAdaptor_Curve
from OCP.GeomAPI import GeomAPI
from OCP.GeomAbs import GeomAbs_Circle, GeomAbs_Line, GeomAbs_Shape
from OCP.MAT2d import MAT2d_CutCurve
from OCP.Standard import Standard_Failure
from OCP.TColStd import TColStd_Array1OfInteger, TColStd_Array1OfReal
from OCP.TColgp import TColgp_Array1OfPnt, TColgp_Array1OfPnt2d, TColgp_Array2OfPnt
from OCP.TopAbs import TopAbs_FORWARD, TopAbs_REVERSED
from OCP.TopLoc import TopLoc_Location
from OCP.TopoDS import (TopoDS, TopoDS_Edge, TopoDS_Face, TopoDS_Iterator, TopoDS_Shell, TopoDS_Solid, TopoDS_Vertex,
                        TopoDS_Wire)
from OCP.gp import gp_Ax2, gp_Ax3, gp_Circ, gp_Dir, gp_Dir2d, gp_Pln, gp_Pnt, gp_Pnt2d, gp_Vec, gp_Vec2d

FIT_TOLERANCE_MM = 1e-8  # Of walls and creases.
MAX_FIT_ERROR_MM = 1e-5  # Where rounding keeps a fit from that.
EDGE_TOLERANCE_MM = 1e-7
MAX_EDGE_TOLERANCE_MM = 1e-4
VERTEX_DISTANCE_MM = 1e-6  # Ends of edges nearer than this are one vertex.
SMOOTH_ANGLE = 1e-5  # Pieces that turn less than this meet without a corner.
SMALL_ANGLE = 1e-3  # Where a corner turns less, rounding hides where its walls meet.
KINK_ANGLE = 1e-3  # Inside a curve.
MAX_SAMPLES = 20_000
MAX_SPANS = 400
MAX_RUNS = 100  # Of one wall. Only rounding makes more.

TOP, APEX = "top", "apex"  # What ends a point's way other than another piece.
STOPS = "The outline has a spline that stops at a point. Draw it with fewer or better spaced points."
CROSSES = "The outline of this tapered extrusion crosses or touches itself. Change its points so that it doesn't."

GAUSS_NODES = (np.polynomial.legendre.leggauss(5)[0] + 1) / 2
GAUSS_WEIGHTS = np.polynomial.legendre.leggauss(5)[1] / 2
# The integrals from 0 to each node.
GAUSS_STEPS = (GAUSS_NODES[:, None] ** np.arange(1, 6) / np.arange(1, 6)) @ np.linalg.inv(GAUSS_NODES[:, None] ** np.arange(5))


class TaperError(ValueError):
    pass


class _Unresolved(Exception):
    """Two walls that should share a crease do not agree about it."""


class _Piece:
    """A smooth piece of an outline from one parameter of its curve to another,
    or a corner that opens, whose parameter is the angle of the normal.

    `side` is 1 where points move to the left of the piece's direction, -1 to
    the right.
    """

    def __init__(self, kind, curve, start, end, side, point=None):
        self.kind, self.curve, self.start, self.end, self.side, self.point = kind, curve, start, end, side, point
        self.low, self.high = min(start, end), max(start, end)
        self.sense = 1 if end > start else -1

    def at(self, parameter):
        """The point, direction, normal, speed, and curvature towards the normal."""
        if self.kind == "corner":
            normal = math.cos(parameter), math.sin(parameter)
            return self.point, (-normal[1] * self.sense, normal[0] * self.sense), normal, 0.0, 0.0
        point, first, second = gp_Pnt2d(), gp_Vec2d(), gp_Vec2d()
        self.curve.D2(parameter, point, first, second)
        (a, b), (c, d) = first.Coord(), second.Coord()
        speed = math.hypot(a, b)
        if speed < 1e-12:
            raise TaperError(STOPS)
        along = a / speed * self.sense, b / speed * self.sense
        bend = (a * d - b * c) / speed ** 3 * self.sense * self.side
        return point.Coord(), along, (-along[1] * self.side, along[0] * self.side), speed, bend

    def inset(self, parameter, distance):
        (x, y), _, (a, b), _, _ = self.at(parameter)
        return x + distance * a, y + distance * b

    def breaks(self):
        """The parameters inside the piece at which its curve is less than smooth."""
        if self.kind != "curve":
            return []
        curve, smooth = Geom2dAdaptor_Curve(self.curve, self.low, self.high), GeomAbs_Shape.GeomAbs_CN
        count = curve.NbIntervals(smooth)
        values = TColStd_Array1OfReal(1, count + 1)
        curve.Intervals(values, smooth)
        margin = 1e-9 * (self.high - self.low)
        return [value for value in map(values.Value, range(2, count + 1)) if self.low + margin < value < self.high - margin]


def _fit(function, error, low, high, breaks, least=1e-4):
    """A quintic spline through `function`, an array for each parameter, as
    knots, multiplicities and poles. `error` tells how far off a parameter's
    values are. At `breaks`, only the first derivative is continuous. No span
    gets shorter than the `least` part of the whole."""
    degree, corners = 5, {low: 6, high: 6} | {value: 4 for value in breaks}
    spans, known = sorted(corners), {}

    def value(parameter):
        if parameter not in known:
            known[parameter] = np.asarray(function(parameter), dtype=float)
        return known[parameter]
    while True:
        multiplicities = [corners.get(knot, 1) for knot in spans]
        knots = np.repeat(spans, multiplicities)
        nodes = np.array([knots[index + 1:index + 1 + degree].mean() for index in range(len(knots) - degree - 1)])
        nodes[0], nodes[-1] = low, high
        if np.diff(nodes).min() <= 0:
            raise _Unresolved("fit")
        spline = make_interp_spline(nodes, np.array([value(node) for node in nodes.tolist()]), k=degree, t=knots)
        halved, worst = [], 0.0
        for first, last in zip(spans, spans[1:]):
            tests = [first + (last - first) * part for part in (0.13, 0.37, 0.61, 0.89)]
            miss = max(error(test, spline(test).tolist()) for test in tests)
            worst = max(worst, miss)
            if miss > FIT_TOLERANCE_MM and last - first > least * (high - low):
                halved.append((first + last) / 2)
        if not halved or len(spans) > MAX_SPANS:
            if worst > MAX_FIT_ERROR_MM:
                raise _Unresolved("fit")
            return spans, multiplicities, np.asarray(spline.c)
        spans = sorted(spans + halved)


def _turn(first, second):
    """The angle from one direction to another."""
    return math.atan2(first[0] * second[1] - first[1] * second[0], first[0] * second[0] + first[1] * second[1])


def _least(function, low, high):
    """Where a function with one minimum between two values has it."""
    for _ in range(50):
        first, second = low + (high - low) * 0.382, low + (high - low) * 0.618
        if function(first) > function(second):
            low = first
        else:
            high = second
    return (low + high) / 2


def _reals(values):
    array = TColStd_Array1OfReal(1, len(values))
    for index, value in enumerate(values, 1):
        array.SetValue(index, float(value))
    return array


def _integers(values):
    array = TColStd_Array1OfInteger(1, len(values))
    for index, value in enumerate(values, 1):
        array.SetValue(index, int(value))
    return array


def _spline3d(knots, multiplicities, poles):
    points = TColgp_Array1OfPnt(1, len(poles))
    for index, pole in enumerate(poles, 1):
        points.SetValue(index, gp_Pnt(*map(float, pole)))
    return Geom_BSplineCurve(points, _reals(knots), _integers(multiplicities), 5)


def _spline2d(knots, multiplicities, poles):
    points = TColgp_Array1OfPnt2d(1, len(poles))
    for index, pole in enumerate(poles, 1):
        points.SetValue(index, gp_Pnt2d(*map(float, pole)))
    return Geom2d_BSplineCurve(points, _reals(knots), _integers(multiplicities), 5)


class _Wall:
    """The surface that a piece makes: its parameters are the piece's own and
    the way along the slope, each up to a sign and an offset."""

    def __init__(self, surface, flat, across=(1, 0.0), along=(1, 0.0)):
        self.surface, self.flat, self.across, self.along = surface, flat, across, along

    def place(self, parameter, way):
        return self.across[0] * parameter + self.across[1], self.along[0] * way + self.along[1]

    def row(self, way):
        """The curve at one way, by the piece's parameter."""
        return Geom2d_Line(gp_Pnt2d(*self.place(0, way)), gp_Dir2d(self.across[0], 0))

    def column(self, parameter):
        """The curve of one point, by its way."""
        return Geom2d_Line(gp_Pnt2d(*self.place(parameter, 0)), gp_Dir2d(0, self.along[0]))


class _Taper:
    def __init__(self, face, height, inset, density=1):
        face = TopoDS.Face(face.Oriented(TopAbs_FORWARD))
        self.plane = BRepAdaptor_Surface(face, False).Plane()
        position = self.plane.Position()
        self.origin = np.array(position.Location().Coord())
        self.right, self.forward = (np.array(direction.Coord()) for direction in (position.XDirection(), position.YDirection()))
        self.up = np.cross(self.right, self.forward) * math.copysign(1, height)
        self.height, self.reach = abs(height), abs(inset)
        self.slope = math.hypot(self.height, self.reach)  # The full way.
        self.flipped, self.density = height < 0, density
        self.builder, self.vertices, self.creases = BRep_Builder(), [], {}
        self.outlines, self.pieces = [], []
        for outline in self._outlines(face, 1 if inset > 0 else -1):
            self._add_corners(outline)

    # The profile.

    def _outlines(self, face, side):
        result, wires = [], TopoDS_Iterator(face)
        while wires.More():
            outline, edges = [], BRepTools_WireExplorer(TopoDS.Wire(wires.Value()), face)
            while edges.More():
                outline += self._split(edges.Current(), face, side)
                edges.Next()
            wires.Next()
            if not outline:
                raise TaperError("The outline of a tapered extrusion must be closed.")
            if len(outline) == 1:
                whole, = outline
                stops = whole.start, (whole.start + whole.end) / 2, whole.end
                outline = [_Piece(whole.kind, whole.curve, *ends, whole.side) for ends in zip(stops, stops[1:])]
            result.append(outline)
        return result

    def _split(self, edge, face, side):
        """An edge's pieces, along its outline."""
        adaptor = BRepAdaptor_Curve2d(edge, face)
        curve, first, last = adaptor.Curve(), adaptor.FirstParameter(), adaptor.LastParameter()
        if isinstance(curve, Geom2d_TrimmedCurve):
            curve = curve.BasisCurve()
        kind = {GeomAbs_Line: "line", GeomAbs_Circle: "circle"}.get(adaptor.GetType(), "curve")
        stops = [first, last]
        if kind == "curve":
            stops = self._stops(curve, first, last, side if edge.Orientation() == TopAbs_FORWARD else -side)
        elif kind == "circle" and last - first > 2 * math.pi - 1e-9:
            stops = [first + (last - first) * part / 3 for part in range(4)]
        if edge.Orientation() == TopAbs_REVERSED:
            stops.reverse()
        return [_Piece(kind, curve, *ends, side) for ends in zip(stops, stops[1:])]

    def _stops(self, curve, first, last, side):
        """The parameters between which a curve makes one piece each: its ends,
        kinks, and where its curvature is greatest or zero. So no crease
        begins inside a piece, and no piece crosses itself."""
        whole, margin = _Piece("curve", curve, first, last, side), 1e-7 * (last - first)
        fixed = [first, *(value for value in whole.breaks() if abs(
            _turn(whole.at(value - margin)[1], whole.at(value + margin)[1])) > KINK_ANGLE), last]
        stops, cut = set(fixed), MAT2d_CutCurve(Geom2d_TrimmedCurve(curve, first, last))
        if not cut.UnModified():
            stops.update(cut.Value(index).LastParameter() for index in range(1, cut.NbCurves()))
        stops = sorted(stops)
        for ends in list(zip(stops, stops[1:])):
            stops += self._sharpest(_Piece("curve", curve, *ends, side))
        stops.sort()

        # The creases of two sharp bends that are too near each other can't be told apart.
        def sharpness(value):
            return whole.at(value)[4]
        index = 1
        while index < len(stops):
            before, after = stops[index - 1:index + 1]
            sharpest = max(sharpness(before), sharpness(after))
            loose = [value for value in (before, after) if value not in fixed]
            if loose and sharpest * self.reach > 1 and \
                    math.dist(whole.at(before)[0], whole.at(after)[0]) * sharpest < 2e-3:
                stops.remove(min(loose, key=sharpness))
                index = max(index - 1, 1)
            else:
                index += 1
        return stops

    def _sharpest(self, piece):
        """The sharpest bends inside a piece that comes near itself, which the kernel's list of vertices lacks."""
        grid = sorted({piece.low, piece.high, *piece.breaks(), *np.linspace(piece.low, piece.high, 129).tolist()})
        points, _, normals, _, bends = map(np.array, zip(*map(piece.at, grid)))
        offsets = points[None] - points[:, None]
        ahead = np.einsum("ijk,ik->ij", offsets, normals)
        if not (2 * ahead * self.reach > 0.99 * (offsets ** 2).sum(axis=2) + 1e-9 * self.reach).any():
            return []
        found = [_least(lambda value: -piece.at(value)[4], grid[index - 1], grid[index + 1]) for index in range(1, len(grid) - 1)
                 if bends[index] > 0 and bends[index] >= max(bends[index - 1], bends[index + 1])]
        margin = 1e-3 * (piece.high - piece.low)
        return [value for value in found if piece.low + margin < value < piece.high - margin]

    def _add_corners(self, outline):
        """Number the pieces of an outline, with one more for each corner that opens."""
        # A corner narrower than a vertex at the top counts as smooth as well.
        loop, smooth = [], max(SMOOTH_ANGLE, min(2 * VERTEX_DISTANCE_MM / self.reach, SMALL_ANGLE))
        for piece, after in zip(outline, outline[1:] + outline[:1]):
            loop.append(piece)
            point, along, normal, _, _ = piece.at(piece.end)
            other, turned, _, _, _ = after.at(after.start)
            if math.dist(point, other) > MAX_EDGE_TOLERANCE_MM:
                raise TaperError("The outline of a tapered extrusion must be closed.")
            angle = _turn(along, turned)
            if abs(angle) > math.pi - 1e-3:
                # The curves tell on which side of them the profile is.
                before, beyond = (np.subtract(near.at(near.start + (near.end - near.start) * part)[0], point)
                                  for near, part in ((piece, 0.99), (after, 0.01)))
                angle = math.copysign(angle, beyond[0] * before[1] - beyond[1] * before[0])
            piece.turn = angle * piece.side
            piece.closes = piece.turn > smooth
            if piece.turn < -smooth:
                start = math.atan2(normal[1], normal[0])
                corner = _Piece("corner", None, start, start + angle, piece.side, point)
                corner.closes = False
                loop.append(corner)
        indices = list(range(len(self.pieces), len(self.pieces) + len(loop)))
        for index, before, after in zip(indices, indices[-1:] + indices[:-1], indices[1:] + indices[:1]):
            piece = loop[index - indices[0]]
            piece.index, piece.before, piece.after = index, before, after
            piece.bend = max(piece.at(value)[4] for value in np.linspace(piece.low, piece.high, 17).tolist())
        self.pieces += loop
        self.outlines.append(loop)

    # The limits.

    def _sample(self):
        """Points along the outlines, near enough together to find every piece that may end another's way."""
        lengths = []
        for piece in self.pieces:
            steps = [piece.at(value)[3] for value in np.linspace(piece.low, piece.high, 17).tolist()]
            lengths.append(float(np.mean(steps)) * (piece.high - piece.low))
        spacing = max(self.reach / 4 / self.density, sum(lengths) / MAX_SAMPLES)
        points, owners, values, bends = [], [], [], []
        for piece, length in zip(self.pieces, lengths):
            count = max(16 * self.density, math.ceil(length / spacing))
            if piece.kind == "corner":
                count = 4 * self.density
            piece.samples = np.linspace(piece.start, piece.end, count + 1).tolist()
            piece.first = len(points)
            for value in piece.samples:
                point, _, _, _, bend = piece.at(value)
                points.append(point)
                owners.append(piece.index)
                values.append(value)
                bends.append(bend)
        self.points, self.owners, self.values = np.array(points), np.array(owners), np.array(values)
        steps = np.hypot(*np.diff(self.points, axis=0).T)
        self.gaps = np.array([steps[piece.first:piece.first + len(piece.samples) - 1].max() for piece in self.pieces])
        self.tree = cKDTree(self.points)
        near, count = 2 * (self.reach + spacing), min(48, len(points))
        distances, others = self.tree.query(self.points, count, distance_upper_bound=near)
        found = np.isfinite(distances)
        # Whether nothing can end a sample's way.
        self.free = ((np.array(bends) * self.reach < 0.99) & ~found[:, -1]
                     & (~found | (np.append(self.owners, -1)[others] == self.owners[:, None])).all(axis=1)).tolist()

    @staticmethod
    def _turned(point, normal, corner, inset):
        """What _meet tells of a corner, from the inset at which the way from `point` meets one of its ways."""
        angle = math.atan2(point[1] + inset * normal[1] - corner.point[1], point[0] + inset * normal[0] - corner.point[0])
        middle = (corner.low + corner.high) / 2
        angle += 2 * math.pi * round((middle - angle) / (2 * math.pi))
        outside = max(corner.low - angle, angle - corner.high, 0)
        return None if outside > 1e-6 else (inset, min(max(angle, corner.low), corner.high), outside > 0)

    def _meet(self, point, normal, piece, guess):
        """The inset at which the way from `point` meets that from a point of
        `piece`, that point's parameter, and whether it is an end of the piece, or None."""
        if piece.kind == "corner":
            x, y = piece.point[0] - point[0], piece.point[1] - point[1]
            ahead = x * normal[0] + y * normal[1]
            if ahead <= 0:
                return None
            return self._turned(point, normal, piece, (x * x + y * y) / (2 * ahead))

        def inset_at(value):
            place = piece.at(value)[0]
            x, y = place[0] - point[0], place[1] - point[1]
            ahead, square = x * normal[0] + y * normal[1], x * x + y * y
            return square / (2 * ahead) if ahead > 0 and square > 1e-18 else math.inf

        def settle(value):
            step, scale = math.inf, abs(piece.low) + abs(piece.high)
            for _ in range(40):
                place, along, other, speed, bend = piece.at(value)
                x, y = place[0] - point[0], place[1] - point[1]
                ahead, square = x * normal[0] + y * normal[1], x * x + y * y
                if ahead <= 0 or square <= 1e-18:
                    break
                # From the center of the circle that touches `point` and passes through the place: it has to be square to the piece.
                x, y = x - square / (2 * ahead) * normal[0], y - square / (2 * ahead) * normal[1]
                miss = x * along[0] + y * along[1]
                slope = 1 + bend * (x * other[0] + y * other[1]) - miss * (along[0] * normal[0] + along[1] * normal[1]) / ahead
                if slope <= 0:
                    slope = 1  # Not near the nearest yet: go towards it.
                following = min(max(value - piece.sense * miss / (slope * speed), piece.low), piece.high)
                before, step, value = step, abs(following - value), following
                if step <= 1e-14 * scale or before <= step <= 1e-10 * scale:  # The rest is rounding.
                    return value
            return None
        start = inset_at(guess)
        if math.isinf(start):
            return None
        value, noise = settle(guess), 1e-9 + 1e-13 / max(math.dist(piece.at(guess)[0], point), 1e-13)
        found = math.inf if value is None else inset_at(value)
        if not found <= start * (1 + noise) or value in (piece.low, piece.high) and piece.bend * found > 0.99:
            # Not the nearest, or an end beside which there may be a nearer place: search around the guess.
            width = (piece.high - piece.low) / 8
            tries = np.linspace(max(guess - width, piece.low), min(guess + width, piece.high), 65).tolist()
            insets = [math.inf, *map(inset_at, tries), math.inf]
            for index, attempt in enumerate(tries, 1):
                if not insets[index - 1] >= insets[index] <= insets[index + 1] or math.isinf(insets[index]):
                    continue
                settled = settle(attempt)
                if settled is None or inset_at(settled) > insets[index] * (1 + noise):
                    settled = _least(inset_at, tries[max(index - 2, 0)], tries[min(index, 64)])
                if inset_at(settled) < found:
                    value, found = settled, inset_at(settled)
        if math.isinf(found):
            return None
        clamped = value in (piece.low, piece.high)
        if clamped:
            # The nearest is the end of the piece: the way ends there only if the circle touches it, not where it crosses.
            place, along, _, _, _ = piece.at(value)
            x, y = place[0] - point[0] - found * normal[0], place[1] - point[1] - found * normal[1]
            if abs(x * along[0] + y * along[1]) > 1e-7 * found:
                return None
        return found, value, clamped

    def _met(self, piece, parameter, other, guess):
        """What _meet tells of the way from a point of a piece. Near a joint
        where rounding hides it, it follows from the curvature up to the joint."""
        point, _, normal, _, bend = piece.at(parameter)
        ahead = abs(parameter - piece.end) < abs(parameter - piece.start)
        joint = piece if ahead else self.pieces[piece.before]
        joined = other.index == (piece.after if ahead else piece.before)
        if joined and joint.closes:
            # Where two sides close in a tip, they are nearly opposite each other before they meet.
            opposite = self._across(piece, parameter, ahead)[1]
            gap = math.dist(point, other.at(opposite)[0])
            if gap < 1e-8:
                return gap / 2, opposite, False
            if joint.turn < SMALL_ANGLE:
                return self._beside(piece, parameter, other, ahead, joint.turn) or self._meet(point, normal, other, guess)
        if not joined or joint.closes:
            return self._meet(point, normal, other, guess)
        if piece.kind == "corner":
            return self._beyond(piece, parameter, other, ahead) or self._meet(point, normal, other, guess)
        if other.kind == "corner":
            inset = self._past(piece, parameter, piece.end if ahead else piece.start)
            if inset is None:
                return self._meet(point, normal, other, guess)
            return None if math.isinf(inset) else self._turned(point, normal, other, inset)
        beside = self._beside(piece, parameter, other, ahead)
        met = beside or self._meet(point, normal, other, guess)
        if beside or met is None:
            return met
        place, _, _, _, bent = other.at(met[1])
        if math.dist(point, place) > 1e-4 / max(1 / self.reach, bend, bent):
            return met
        return (1 / max(bend, bent), *met[1:]) if max(bend, bent) > 0 else None

    @staticmethod
    def _bending(piece, begin, end):
        """Distances from one point of a piece to places up to another, the
        curvatures there, the weights to integrate them, and the last distance."""
        places = [piece.at(begin + (end - begin) * node)[3:] for node in GAUSS_NODES.tolist()]
        rates = np.array([place[0] for place in places]) * abs(end - begin)
        return GAUSS_STEPS @ rates, np.array([place[1] for place in places]), rates * GAUSS_WEIGHTS, rates @ GAUSS_WEIGHTS

    def _past(self, piece, parameter, end):
        """The radius of the circle that touches a piece in a point and passes
        through its end, or None if that isn't very near."""
        _, _, _, speed, bend = piece.at(parameter)
        size = 1 / max(bend, 1 / self.reach)
        if abs(parameter - end) * speed > 1.01e-3 * size:
            return None
        if parameter == end:
            return 1 / bend if bend > 0 else math.inf
        distances, bends, steps, length = self._bending(piece, end, parameter)
        total = (distances * bends * steps).sum()
        return float(length ** 2 / 2 / total) if total > 0 else math.inf

    def _beyond(self, corner, parameter, other, ahead):
        """What _meet tells of a corner's way and a near point of the piece beside
        it: the circle through the corner that touches the piece in that point
        leaves the corner at that way's angle."""
        turn, begin, inward = (abs(corner.end - parameter), other.start, other.sense) if ahead else \
            (abs(parameter - corner.start), other.end, -other.sense)
        *_, pace, bend = other.at(begin)
        if bend <= 0 or turn == 0:
            return (1 / bend, begin, False) if bend > 0 else None

        def lean(distance):
            places, bends, steps, length = self._bending(other, begin, begin + inward * distance)
            return ((2 * places / length - 1) * bends * steps).sum() - turn
        far = min(1e-3 * min(1 / bend, self.reach) / pace, abs(other.end - other.start))
        if lean(far) <= 0 or lean(1e-6 * far) >= 0:
            return None
        there = begin + inward * brentq(lean, 1e-6 * far, far, xtol=1e-12 * far)
        return self._past(other, there, begin), there, False

    def _beside(self, piece, parameter, other, ahead, turn=0.0):
        """What _meet would tell of a point near a joint that is smooth or
        closes by a small `turn`: two places of the outline so near each other
        that one circle touches both."""
        ends = (piece.end, other.start) if ahead else (piece.start, other.end)
        (*_, speed, bend), (*_, pace, bent) = piece.at(ends[0]), other.at(ends[1])
        size = 1 / max(bend, bent, 1 / self.reach)
        if max(bend, bent, turn) <= 0 or abs(parameter - ends[0]) * speed > 5e-3 * size:
            return None
        if parameter == ends[0]:
            return 0.0 if turn else 1 / max(bend, bent), ends[1], False
        near, sharp, weights, length = self._bending(piece, ends[0], parameter)
        inward = other.sense if ahead else -other.sense

        def lean(distance):
            places, bending, steps, reached = self._bending(other, ends[1], ends[1] + inward * distance)
            middle = (reached - length) / 2
            return ((places - middle) * bending * steps).sum() - ((near + middle) * sharp * weights).sum() - middle * turn
        far = min(1e-2 * size / pace, abs(other.end - other.start))
        if lean(far) >= 0 or lean(1e-6 * far) <= 0:
            return None
        there = ends[1] + inward * brentq(lean, 1e-6 * far, far, xtol=1e-9 * far)
        places, bending, steps, reached = self._bending(other, ends[1], there)
        total = ((reached - places) * bending * steps).sum() + ((reached + near) * sharp * weights).sum() + reached * turn
        return (float((length + reached) ** 2 / 2 / total), there, False) if total > 0 else None

    def _across(self, piece, parameter, ahead):
        """The piece beyond an end of `piece`, and a point on it as far from that end as `parameter` is."""
        end = piece.end if ahead else piece.start
        joint = piece if ahead else self.pieces[piece.before]
        other = self.pieces[piece.after if ahead else piece.before]
        if piece.kind == "corner":
            return None
        if other.kind == "corner":
            return other, other.start if ahead else other.end
        distance = abs(parameter - end) * piece.at(end)[3]
        if distance > 4 * self.reach and not joint.closes:
            return None
        start = other.start if ahead else other.end
        inward = other.sense if ahead else -other.sense
        speed = other.at(start)[3]
        return other, min(max(start + inward * distance / speed, other.low), other.high)

    def limit(self, piece, parameter):
        """How far the point at `parameter` moves in, what ends its way, and the parameter there."""
        point, _, normal, _, bend = piece.at(parameter)
        best = self.reach, TOP, None
        near = np.asarray(self.tree.query_ball_point(point, 2 * self.reach + self.gaps.max()), dtype=np.int64)
        near = near[self.owners[near] != piece.index]
        candidates = []
        offsets, owners = self.points[near] - point, self.owners[near]
        ahead = offsets @ np.asarray(normal)
        clear = ahead > 1e-8
        insets = (offsets[clear] ** 2).sum(axis=1) / (2 * ahead[clear])
        order = np.argsort(insets, kind="stable")
        _, positions = np.unique(owners[clear][order], return_index=True)
        for position in np.sort(positions).tolist():
            sample = near[clear][order[position]]
            candidates.append((self.pieces[self.owners[sample]], float(self.values[sample])))
        for ahead in (False, True):
            across = self._across(piece, parameter, ahead)
            if across is not None:
                candidates.insert(0, across)
        if bend > 0 and 1 / bend < best[0]:
            best = 1 / bend, APEX, None
            if piece.kind == "curve":
                # Rounding hides the crease beside its beginning.
                near_end = abs(parameter - piece.end) < abs(parameter - piece.start)
                across = self._across(piece, parameter, near_end)
                if across is None:
                    raise _Unresolved("curvature")
                best = 1 / bend, across[0].index, across[1]
        meetings, radius, within = [], None, ()
        for other, guess in candidates:
            if radius != (radius := min([best[0], *(meeting[0] for meeting in meetings)])):
                # Only a piece that comes into the largest circle so far can make it smaller.
                squares = ((offsets - radius * np.asarray(normal)) ** 2).sum(axis=1)
                within = set(owners[squares < (radius * (1 + 1e-6) + self.gaps[owners]) ** 2].tolist())
            if other.index not in within:
                continue
            met = self._met(piece, parameter, other, guess)
            # All ways of an arc end in its center, where they also meet those beside it.
            if met is not None and met[0] < (best[0] if best[1] != APEX or piece.kind != "circle" else best[0] * (1 - 1e-9)):
                meetings.append((met[0], other.index, *met[1:]))
        if not meetings:
            return best
        # Pieces that share an end meet the way at nearly one inset: the piece inside which it is met is the right one.
        most = min(meetings)[0] * (1 + 1e-7)
        return min((meeting for meeting in meetings if meeting[0] <= most), key=lambda meeting: (meeting[3], meeting[0]))[:3]

    # The creases.

    def vertex(self, place, inset):
        """The number of the vertex at a point of the plane and an inset."""
        position = *place, inset * self.height / self.reach
        for index, (other, _) in enumerate(self.vertices):
            if math.dist(position, other) < VERTEX_DISTANCE_MM:
                return index
        vertex = TopoDS_Vertex()
        self.builder.MakeVertex(vertex, self.place(*position), EDGE_TOLERANCE_MM)
        self.vertices.append((position, vertex))
        return len(self.vertices) - 1

    def place(self, x, y, z):
        return gp_Pnt(*(self.origin + x * self.right + y * self.forward + z * self.up).tolist())

    def _joint(self, piece):
        """The limit at the end of a piece, where the next one begins."""
        if piece.closes:
            return 0.0
        after = self.pieces[piece.after]
        return min(self.limit(piece, piece.end)[0], self.limit(after, after.start)[0])

    def _runs(self, piece):
        """What ends the ways from a piece, from its start to its end: each
        with its first and last parameter, and known (parameter, parameter there)."""
        length = piece.end - piece.start
        # A corner's crease with the piece beside it can take up very little of its turn.
        margin = 1e-9 * length if piece.kind == "corner" else \
            length * min(max(1e-7, 1e-6 / max(abs(length) * piece.at(piece.start)[3], 1e-6)), 1e-3)
        # The crease that begins in a smooth joint can take up next to nothing of one of its pieces, so begin in the joint.
        margins = [0.0 if "corner" not in (first.kind, second.kind) and not first.closes else margin
                   for first, second in ((self.pieces[piece.before], piece), (piece, self.pieces[piece.after]))]
        stops = [piece.start + margins[0], *piece.samples[1:-1], piece.end - margins[1]]
        found = [(stop, self.reach, TOP, None) if self.free[index] else (stop, *self.limit(piece, stop))
                 for index, stop in enumerate(stops, piece.first)]
        runs = []

        def add(entry):
            if not runs or runs[-1][0] != entry[2]:
                if len(runs) > MAX_RUNS:
                    raise _Unresolved("runs")
                runs.append([entry[2], []])
            runs[-1][1].append((entry[0], entry[3]))

        def refine(first, last):
            """Add entries between two that end otherwise, up to where that changes."""
            while abs(last[0] - first[0]) > 1e-13 * (abs(first[0]) + abs(last[0]) + abs(piece.end - piece.start)):
                middle = (first[0] + last[0]) / 2
                entry = middle, *self.limit(piece, middle)
                if entry[2] == first[2]:
                    first = entry
                elif entry[2] == last[2]:
                    last = entry
                else:
                    refine(first, entry)
                    first = entry
            add(first)
            add(last)
        for first, last in zip(found, found[1:]):
            add(first)
            if first[2] != last[2]:
                refine(first, last)
        add(found[-1])
        return runs

    def _chain(self, piece):
        """What the end of a piece's wall is made of, from its start to its end:
        what ends the ways there, the first and last parameter, their
        vertices, and known (parameter, parameter there)."""
        runs, result = self._runs(piece), []
        first = piece.peak
        for position, (label, known) in enumerate(runs):
            start = piece.start if not position else known[0][0]
            end = piece.end if position == len(runs) - 1 else known[-1][0]
            if position == len(runs) - 1:
                last = self.pieces[piece.after].peak
            else:
                # At the top it is known, where rounding would leave a gap.
                inset = self.reach if TOP in (label, runs[position + 1][0]) else self.limit(piece, end)[0]
                last = self.vertex(piece.inset(end, inset), inset)
            if first == last and label != APEX and abs(end - start) < 1e-3 * abs(piece.end - piece.start):
                continue
            result.append((label, start, end, first, last, known))
            first = last
        return result

    def _crease(self, piece, other, start, end, first, last, known):
        """The edge in which the ways from two pieces end."""
        low, high = min(start, end), max(start, end)
        ends = (first, last) if end > start else (last, first)
        known = sorted((value, there) for value, there in known if there is not None)
        guesses = [list(values) for values in zip(*known)]
        joints = {}
        for joint, theirs in ((piece.start, other.end), (piece.end, other.start)):
            neighbor = piece.before if joint == piece.start else piece.after
            if neighbor == other.index and joint in (low, high):
                joints[joint] = theirs

        def meet(value):
            if value in joints:
                vertex = self.vertices[ends[0] if value == low else ends[1]][0]
                return *vertex, joints[value]
            point, _, normal, _, _ = piece.at(value)
            guess = float(np.interp(value, *guesses))
            met = self._met(piece, value, other, guess)
            if met is None:
                raise _Unresolved("crease")
            inset, there, _ = met
            return (point[0] + inset * normal[0], point[1] + inset * normal[1], inset * self.height / self.reach, there)
        there = [meet(low)[3], meet(high)[3]]
        breaks = {value for value in piece.breaks() if low < value < high}
        margin = 1e-6 * abs(there[1] - there[0])
        for value in other.breaks():
            if min(there) + margin < value < max(there) - margin:
                breaks.add(brentq(lambda mine: meet(mine)[3] - value, low, high, xtol=1e-12))
        margin, spaced = 1e-6 * (high - low), []
        for value in sorted(breaks):
            if value - (spaced[-1] if spaced else low) > margin and high - value > margin:
                spaced.append(value)
        if piece.kind == other.kind == "line":
            begin, finish = (self.vertices[index][0] for index in ends)
            return self._line(begin, finish, ends)

        def gap(value, fitted):
            x, y, z, there = fitted
            inset = z * self.reach / self.height
            return max(math.dist((x, y), piece.inset(value, inset)),
                       math.dist((x, y), other.inset(min(max(there, other.low), other.high), inset)))
        knots, multiplicities, poles = _fit(meet, gap, low, high, spaced)
        curve = _spline3d(knots, multiplicities, self.origin + poles[:, :3] @ np.array((self.right, self.forward, self.up)))
        ways = poles[:, 2] * self.slope / self.height
        # A quintic spline reproduces its own parameter: its poles are the averages of the knots.
        repeated = np.repeat(knots, multiplicities)
        own = np.array([repeated[index + 1:index + 6].mean() for index in range(len(poles))])
        uses = []
        for wall, values in ((piece.wall, own), (other.wall, poles[:, 3])):
            if not wall.flat:
                uses.append((wall, _spline2d(knots, multiplicities, np.column_stack(wall.place(values, ways)))))
        return self._edge(curve, low, high, ends, uses)

    # The solid.

    def _line(self, begin, finish, ends, uses=()):
        first, last = self.place(*begin), self.place(*finish)
        return self._edge(Geom_Line(first, gp_Dir(gp_Vec(first, last))), 0.0, first.Distance(last), ends, uses)

    def _edge(self, curve, low, high, ends, uses):
        """An edge along a curve, None for one without length, with its curves on the walls that `uses` lists."""
        edge, builder = TopoDS_Edge(), self.builder
        if curve is None:
            builder.MakeEdge(edge)
        else:
            gap = EDGE_TOLERANCE_MM
            for wall, flat in uses:
                for part in range(65):
                    value = low + (high - low) * part / 64
                    there = wall.surface.Value(*flat.Value(value).Coord())
                    gap = max(gap, 1.1 * there.Distance(curve.Value(value)))
            if gap > MAX_EDGE_TOLERANCE_MM:
                raise _Unresolved("gap")
            builder.MakeEdge(edge, curve, gap)
            for index, value in zip(ends, (low, high)):
                vertex = self.vertices[index][1]
                distance = 1.1 * curve.Value(value).Distance(self.place(*self.vertices[index][0]))
                if distance > MAX_EDGE_TOLERANCE_MM:
                    raise _Unresolved("vertex")
                builder.UpdateVertex(vertex, max(distance, gap))
        for wall, flat in uses:
            builder.UpdateEdge(edge, flat, wall.surface, TopLoc_Location(), EDGE_TOLERANCE_MM)
        builder.Range(edge, low, high)
        if curve is None:
            builder.Degenerated(edge, True)
        for index, orientation in zip(ends, (TopAbs_FORWARD, TopAbs_REVERSED)):
            builder.Add(edge, self.vertices[index][1].Oriented(orientation))
        return edge

    def _wall(self, piece):
        lean = math.atan2(self.reach, self.height)
        if piece.kind == "line":
            point, along, _, _, _ = piece.at(piece.start)
            across = along[0] * self.right + along[1] * self.forward
            top = np.array(self.place(*piece.inset(piece.start, self.reach), self.height).Coord())
            start = np.array(self.place(*point, 0).Coord())
            normal = np.cross(across, top - start)
            return _Wall(Geom_Plane(gp_Pln(gp_Ax3(gp_Pnt(*start.tolist()), gp_Dir(*normal.tolist()), gp_Dir(*across.tolist())))), True)
        if piece.kind == "curve":
            def ends(value):
                point, _, normal, _, _ = piece.at(value)
                return *point, *normal

            def error(value, fitted):
                exact = ends(value)
                return math.dist(exact[:2], fitted[:2]) + self.reach * math.dist(exact[2:], fitted[2:])
            knots, multiplicities, poles = _fit(ends, error, piece.low, piece.high, piece.breaks(), 1e-9)
            axes = np.array((self.right, self.forward))
            bottom = self.origin + poles[:, :2] @ axes
            top = bottom + self.reach * poles[:, 2:] @ axes + self.height * self.up
            points = TColgp_Array2OfPnt(1, len(poles), 1, 2)
            for column, row in enumerate((bottom, top), 1):
                for index, pole in enumerate(row.tolist(), 1):
                    points.SetValue(index, column, gp_Pnt(*pole))
            return _Wall(Geom_BSplineSurface(points, _reals(knots), _reals((0, self.slope)), _integers(multiplicities),
                                             _integers((2, 2)), 5, 1), False)
        if piece.kind == "corner":
            axis, start, turn, radius, grows, way = self.up, self.right, self.forward, self.reach, True, -self.slope
            center = self.place(*piece.point, self.height)
        else:
            circle = GeomAPI.To3d_s(piece.curve, self.plane).Circ()
            start, turn = (np.array(direction.Coord()) for direction in (circle.Position().XDirection(),
                                                                         circle.Position().YDirection()))
            grows, radius, center, way = piece.at(piece.start)[4] < 0, circle.Radius(), circle.Location(), 0.0
            axis = self.up if grows else -self.up
        position = gp_Ax3(center, gp_Dir(*axis.tolist()), gp_Dir(*start.tolist()))
        sign = 1 if np.dot(position.YDirection().Coord(), turn) > 0 else -1
        turns = -2 * math.pi * math.floor(min(sign * piece.low, sign * piece.high) / (2 * math.pi) + 1e-9)
        return _Wall(Geom_ConicalSurface(position, lean, radius), False, (sign, turns), (1 if grows else -1, way))

    def _top(self, piece, low, high, ends):
        uses = [] if piece.wall.flat else [(piece.wall, piece.wall.row(self.slope))]
        if piece.kind == "line":
            return self._line(*(self.vertices[index][0] for index in ends), ends)
        if piece.kind == "curve":
            curve = piece.wall.surface.VIso(self.slope)
        else:
            if piece.kind == "corner":
                center, start, turn, radius = piece.point, self.right, self.forward, 0.0
                center = self.place(*center, self.height)
            else:
                circle = GeomAPI.To3d_s(piece.curve, self.plane).Circ()
                start, turn = (np.array(direction.Coord()) for direction in (circle.Position().XDirection(),
                                                                             circle.Position().YDirection()))
                center = circle.Location().Translated(gp_Vec(*(self.height * self.up).tolist()))
                radius = circle.Radius()
            radius += self.reach if piece.kind == "corner" or piece.at(piece.start)[4] < 0 else -self.reach
            curve = Geom_Circle(gp_Circ(gp_Ax2(center, gp_Dir(*np.cross(start, turn).tolist()), gp_Dir(*start.tolist())), radius))
        return self._edge(curve, low, high, ends, uses)

    def _face(self, surface, wires, reverse, tolerance=EDGE_TOLERANCE_MM):
        face = TopoDS_Face()
        self.builder.MakeFace(face, surface, tolerance)
        for edges in wires:
            wire = TopoDS_Wire()
            self.builder.MakeWire(wire)
            for edge, forward in edges:
                self.builder.Add(wire, edge.Oriented(TopAbs_FORWARD if forward else TopAbs_REVERSED))
            wire.Closed(True)
            self.builder.Add(face, wire)
        return face.Oriented(TopAbs_REVERSED) if reverse != self.flipped else face

    def _level(self, z):
        return Geom_Plane(gp_Pln(gp_Ax3(self.place(0, 0, z), gp_Dir(*np.cross(self.right, self.forward).tolist()),
                                        gp_Dir(*self.right.tolist()))))

    def _base(self):
        """The outline's face. Its edges are the pieces', as the kernel finds
        where two edges cross but not where one crosses itself, and no piece does."""
        for piece in self.pieces:
            piece.foot = self.vertex(piece.at(piece.start)[0], 0.0)
        for walls in (False, True):  # A curve that crosses itself or stops may have no wall.
            for piece in self.pieces:
                piece.wall = self._wall(piece) if walls else None
                ends = piece.foot, self.pieces[piece.after].foot
                uses = [(piece.wall, piece.wall.row(0.0))] if walls and not piece.wall.flat else []
                curve = None if piece.kind == "corner" else GeomAPI.To3d_s(piece.curve, self.plane)
                piece.base = self._edge(curve, piece.low, piece.high, ends[::piece.sense], uses), piece.sense > 0
            wires = [[piece.base for piece in outline if piece.kind != "corner"] for outline in self.outlines]
            face = self._face(self._level(0), wires, True)
            if not walls and not BRepCheck_Analyzer(face).IsValid():
                raise TaperError(CROSSES)
            for piece in self.pieces:
                speeds = [piece.at(value)[3] for value in (piece.low, (piece.low + piece.high) / 2, piece.high)]
                if min(speeds) < 1e-6 * max(speeds):
                    raise TaperError(STOPS)
        return face

    def solid(self):
        base = self._base()
        self._sample()
        for piece in self.pieces:
            # The way from the joint of this piece and the next: where it ends, and its edge.
            after, inset = self.pieces[piece.after], self._joint(piece)
            after.peak, after.rib = after.foot, None
            if inset > VERTEX_DISTANCE_MM:
                after.peak = self.vertex(piece.inset(piece.end, inset), inset)
                uses = [(wall, wall.column(value)) for wall, value in ((piece.wall, piece.end), (after.wall, after.start))
                        if not wall.flat]
                after.rib = self._line(self.vertices[after.foot][0], self.vertices[after.peak][0], (after.foot, after.peak), uses)
        faces, tops = [base], {}
        for piece in self.pieces:
            loop = self._around(piece, tops)
            point, across, along = gp_Pnt(), gp_Vec(), gp_Vec()
            piece.wall.surface.D1(*piece.wall.place((piece.low + piece.high) / 2, 1e-3 * self.slope), point, across, along)
            direction = piece.at((piece.low + piece.high) / 2)[1]
            ahead = np.cross(direction[0] * self.right + direction[1] * self.forward, self.up)
            outward = np.dot(np.cross(across.Coord(), along.Coord()), ahead) > 0
            if not outward:
                loop = [(edge, not forward) for edge, forward in reversed(loop)]
            faces.append(self._face(piece.wall.surface, [loop], not outward))
        if any(count != 2 for _, count in self.creases.values()):
            raise _Unresolved("creases")
        faces += [self._face(self._level(self.height), wires, False) for wires in self._sections(tops)]
        shell, solid = TopoDS_Shell(), TopoDS_Solid()
        self.builder.MakeShell(shell)
        for face in faces:
            self.builder.Add(shell, face)
        shell.Closed(True)
        self.builder.MakeSolid(solid)
        self.builder.Add(solid, shell)
        return solid

    def _around(self, piece, tops):
        """The edges around a piece's wall, along the piece first; collect those of the top."""
        chain = []
        for label, start, end, first, last, known in self._chain(piece):
            low, high = min(start, end), max(start, end)
            ends = (first, last) if end > start else (last, first)
            if label == TOP:
                edge = self._top(piece, low, high, ends)
                if first in tops:
                    raise _Unresolved("top")
                tops[first] = last, (edge, end > start), piece, start, end
                chain.append((edge, end > start))
            elif label == APEX:
                inset = 1 / piece.at(piece.start)[4]
                chain.append((self._edge(None, low, high, ends, [(piece.wall, piece.wall.row(inset * self.slope / self.reach))]),
                              end > start))
            else:
                key = frozenset((piece.index, label)), frozenset((first, last))
                if key not in self.creases:
                    along, across = piece, self.pieces[label]
                    own, theirs = (abs(values[-1] - values[0]) for values in zip(*known))
                    if label in (piece.before, piece.after) and (
                            piece.kind == "corner" or theirs * across.at(across.start)[3] > 10 * own * piece.at(piece.start)[3]):
                        # Near their joint this piece's parameter hardly changes, so go along the other one.
                        start = across.end if label == piece.before and start == piece.start else known[0][1]
                        end = across.start if label == piece.after and end == piece.end else known[-1][1]
                        along, across, known = across, piece, [(there, value) for value, there in known]
                    edge = self._crease(along, across, start, end, first, last, known)
                    self.creases[key] = [(edge, first if end > start else last), 1]
                else:
                    self.creases[key][1] += 1
                edge, begin = self.creases[key][0]
                chain.append((edge, begin == first))
        ribs = (self.pieces[piece.after].rib, True), (piece.rib, False)
        loop = [piece.base, ribs[0], *((edge, not forward) for edge, forward in reversed(chain)), ribs[1]]
        return [(edge, forward) for edge, forward in loop if edge is not None]

    def _sections(self, tops):
        """The top edges as faces, each a list of outlines with its outer one first."""
        loops = []
        while tops:
            begin = vertex = next(iter(tops))
            edges, corners = [], []
            while True:
                if vertex not in tops:
                    raise _Unresolved("top")
                vertex, edge, piece, start, end = tops.pop(vertex)
                edges.append(edge)
                corners += [piece.inset(value, self.reach) for value in np.linspace(start, end, 17)[:-1].tolist()]
                if vertex == begin:
                    break
            corners = np.array(corners)
            x, y = corners.T
            loops.append((edges, corners, (x * np.roll(y, -1) - y * np.roll(x, -1)).sum() / 2))
        outer = sorted((loop for loop in loops if loop[2] > 0), key=lambda loop: loop[2])
        faces = [[edges] for edges, _, _ in outer]
        for edges, corners, area in loops:
            if area > 0:
                continue
            for face, (_, around, _) in zip(faces, outer):
                (x, y), (a, b) = corners[0], around.T
                c, d = np.roll(a, -1), np.roll(b, -1)
                crossing = (b > y) != (d > y)
                if np.count_nonzero(crossing & (x < a + (c - a) * (y - b) / np.where(crossing, d - b, 1))) % 2:
                    face.append(edges)
                    break
            else:
                raise _Unresolved("hole")
        return faces


def tapered_prism(face, height, inset):
    """The solid from a flat face to `height` along its plane's normal, whose
    section there is the face inset by `inset`, or outset where negative.

    It ends lower where the inset closes the face before that height.
    """
    if not height or not inset:
        raise TaperError("A tapered extrusion needs a distance.")
    if not BRepCheck_Analyzer(face).IsValid():
        raise TaperError(CROSSES)
    try:
        for density in (1, 4):
            try:
                solid = _Taper(face, height, inset, density).solid()
            except _Unresolved:
                continue
            if BRepCheck_Analyzer(solid).IsValid():
                return solid
    except Standard_Failure:
        pass
    raise TaperError("The walls of this tapered extrusion meet in a way that LAD can't build. Use a smaller taper or height, "
                     "or draw the outline with fewer spline points and without sharp bends.")


class SplineTaper:
    """Stands in for the kernel's LocOpe_DPrism where an outline has splines."""

    def __init__(self, face, height, angle):
        self.solid = tapered_prism(face, height * math.cos(angle), height * math.sin(angle))

    def Shape(self):
        return self.solid


def spline_feature(base, face, sketch, angle, additive, modify):
    """Stands in for the kernel's BRepFeat_MakeDPrism, which ends at a face or
    passes through a solid, where an outline has splines. CadQuery uses it for
    straight cuts and extrusions too: another operation makes those safely."""
    if angle:
        raise TaperError("LAD can taper an outline with splines only over a set distance, with extrude or cutBlind, "
                         "such as cutBlind(-10, taper=2). To cut through a solid, use a distance that passes its far side.")
    plane = BRepAdaptor_Surface(TopoDS.Face(face), False).Plane().Position()
    return BRepFeat_MakePrism(base, face, sketch, plane.XDirection().Crossed(plane.YDirection()), additive, modify)
