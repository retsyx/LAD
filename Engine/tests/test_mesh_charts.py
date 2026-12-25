"""Whole-array surface enclosures and face coverage against exact arithmetic."""
from fractions import Fraction
import math
from pathlib import Path
import sys
import unittest

import cadquery as cq
import numpy as np

sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parents[1])]
from mesh_bounds import _Face, _box
from mesh_charts import Chart, outline_of
from mesh_intervals import Intervals
from scalar_enclosures import SLACK, ExactSurface, evaluate, spline_derivative_bounds
from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeFace
from OCP.Geom import Geom_BezierSurface, Geom_BSplineSurface
from OCP.gp import gp_Pnt
from OCP.TColgp import TColgp_Array2OfPnt
from OCP.TColStd import TColStd_Array1OfInteger, TColStd_Array1OfReal, TColStd_Array2OfReal


def _poles(count_u, count_v, height, weights):
    poles, values = TColgp_Array2OfPnt(1, count_u, 1, count_v), TColStd_Array2OfReal(1, count_u, 1, count_v)
    for i in range(count_u):
        for j in range(count_v):
            poles.SetValue(i + 1, j + 1, gp_Pnt(10 * i / (count_u - 1), 8 * j / (count_v - 1), height * math.sin(2.1 * i + 1.3 * j)))
            values.SetValue(i + 1, j + 1, 1 + weights * ((3 * i + 5 * j) % 4))
    return poles, values


def bezier_face(weights=.15):
    surface = Geom_BezierSurface(*_poles(4, 3, .8, weights))
    return cq.Face(BRepBuilderAPI_MakeFace(surface, 1e-9).Face())


def spline_face(weights=.1, multiplicity=1):
    """A bicubic surface over uneven knots; multiplicity 3 puts a crease across it."""
    def axis(knots, repeats):
        values, times = TColStd_Array1OfReal(1, len(knots)), TColStd_Array1OfInteger(1, len(knots))
        for i, (knot, repeat) in enumerate(zip(knots, repeats), 1):
            values.SetValue(i, knot)
            times.SetValue(i, repeat)
        return values, times
    u, v = axis((0, .3, 1, 1.4), (4, multiplicity, 1, 4)), axis((-1, .1, 2), (4, 1, 4))
    poles, values = _poles(5 + multiplicity, 5, .5, weights)
    surface = Geom_BSplineSurface(poles, values, u[0], v[0], u[1], v[1], 3, 3)
    return cq.Face(BRepBuilderAPI_MakeFace(surface, 1e-9).Face())


def kind_of(shape, kind):
    return max((face for face in shape.Faces() if face.geomType() == kind), key=lambda face: face.Area())


def faces():
    """One face or more of every supported surface, in awkward places."""
    turned = cq.Location(cq.Vector(31.7, -12.3, 7.9), cq.Vector(1, 2, 3), 37)
    cone = cq.Solid.makeCone(5, 0, 7)
    bored = cq.Workplane("XY").box(20, 14, 6).faces(">Z").workplane().hole(5).val()
    result = {
        "plane": kind_of(bored, "PLANE"), "bore": kind_of(bored, "CYLINDER"),
        "cylinder": kind_of(cq.Solid.makeCylinder(4, 9), "CYLINDER"),
        "cone with tip": kind_of(cone, "CONE"), "cone": kind_of(cq.Solid.makeCone(5, 2, 7), "CONE"),
        "sphere": cq.Solid.makeSphere(6, angleDegrees1=-90, angleDegrees2=90).Faces()[0],
        "torus": cq.Solid.makeTorus(9, 2.5).Faces()[0],
        "bezier": bezier_face(), "spline": spline_face(), "polynomial spline": spline_face(0), "creased spline": spline_face(.1, 3)}
    for name in ("plane", "cylinder", "cone with tip", "sphere", "torus", "spline"):
        result["moved " + name] = result[name].moved(turned)
    result["mirrored sphere"] = result["moved sphere"].mirror("XZ").Faces()[0]
    return result


def chart_of(face, working=.1):
    return Chart(_Face(face, working), _box(face, working), working, lambda: None)


def awkward_parameters(chart, rng, count):
    """Parameters at the ends, the poles, the tip, whole turns and next to them, and at random."""
    u0, u1, v0, v1 = chart.face.bounds
    special = [[u0, u1, u0 * .5 + u1 * .5, 0.0, math.pi, 2 * math.pi, 1e-9, 1e-300],
               [v0, v1, v0 * .5 + v1 * .5, 0.0, math.pi / 2, -math.pi / 2, 1e-9, -1e-300]]
    if chart.spline is not None:
        special = [[u0, u1, *chart.spline.knots[0]], [v0, v1, *chart.spline.knots[1]]]
    columns = []
    for (low, high), values in zip(((u0, u1), (v0, v1)), special):
        values = np.array(values)
        values = np.concatenate((values, np.nextafter(values, np.inf), np.nextafter(values, -np.inf)))
        columns.append(np.where(rng.random(count) < .5, rng.uniform(low, high, count), rng.choice(values, count)))
    uv = np.column_stack(columns)
    return uv


class ChartTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.faces = faces()

    def setUp(self):
        self.enterContext(np.errstate(all="ignore"))
        self.rng = np.random.default_rng(97)

    def test_points_are_enclosed_about_as_tightly_as_one_at_a_time(self):
        for name, face in self.faces.items():
            with self.subTest(name):
                chart, exact = chart_of(face), ExactSurface(face)
                uv = awkward_parameters(chart, self.rng, 120 if chart.spline is not None else 400)
                axes = chart.evaluate(uv)
                size = max(np.abs(np.concatenate([a.lo for a in axes])).max(), 1)
                slack = SLACK * 1000
                beyond = 0
                for i, (u, v) in enumerate(uv.tolist()):
                    # Enclosures of the trims reach a little beyond a spline's
                    # ends, where the scalar evaluation has no control hull.
                    outside = chart.spline is not None and not (chart.spline._low <= (u, v)).all() & ((u, v) <= chart.spline._high).all()
                    beyond += outside
                    scalars = [None] * 3 if outside else evaluate(chart.face, u, v)
                    for axis, value, scalar in zip(axes, exact(u, v), scalars):
                        self.assertLessEqual(Fraction(axis.lo[i]), value + slack)
                        self.assertGreaterEqual(Fraction(axis.hi[i]), value - slack)
                        if scalar is not None:
                            self.assertLessEqual(axis.hi[i] - axis.lo[i], 1.5 * (scalar.hi - scalar.lo) + 1e-15 * size)
                self.assertTrue(chart.spline is None or beyond > 5)

    def test_curvature_bounds_every_point_between_a_triangles_corners(self):
        for name, face in self.faces.items():
            with self.subTest(name):
                chart, exact = chart_of(face), ExactSurface(face)
                spline = chart.spline is not None
                count = 40 if spline else 250
                extent = np.array([chart.face.bounds[1] - chart.face.bounds[0], chart.face.bounds[3] - chart.face.bounds[2]])
                corners = awkward_parameters(chart, self.rng, count)[:, None] + (
                    self.rng.uniform(-1, 1, (count, 3, 2)) * extent * 10.0 ** self.rng.uniform(-5, -.7, (count, 1, 1)))
                if spline:  # A little beyond the ends, as corners outside the trims are.
                    margin = chart.working / chart.metric
                    corners = np.clip(corners, chart.spline._low - margin, chart.spline._high + margin)
                bounds = chart.curvature(corners.min(axis=1), corners.max(axis=1))
                closest = 0.0
                for triangle, bound in zip(corners.tolist(), bounds):
                    if math.isinf(bound):
                        self.assertEqual(name, "creased spline")
                        continue
                    points = [exact(*corner) for corner in triangle]
                    for weights in ((1, 1, 1), (1, 1, 0), (2, 5, 9)):
                        weights = [Fraction(w, sum(weights)) for w in weights]
                        uv = [sum(w * Fraction(corner[i]) for w, corner in zip(weights, triangle)) for i in (0, 1)]
                        chord = [sum(w * point[i] for w, point in zip(weights, points)) for i in range(3)]
                        squared = sum((a - b) ** 2 for a, b in zip(exact(*uv), chord))
                        self.assertLessEqual(squared, Fraction(bound) ** 2 + SLACK * 1000, (triangle, bound))
                        if bound > 1e-9:
                            closest = max(closest, math.sqrt(squared) / bound)
                if "plane" not in name:
                    self.assertGreater(closest, .05 if spline else .75, "The bound is needlessly wide")
                unknown = chart.curvature(np.array([[math.nan, 0.0], [0.0, -math.inf]]), np.array([[0.0, 0.0], [0.0, 0.0]]))
                self.assertTrue(np.isinf(unknown).all())

    def test_spline_derivative_bounds_hold_and_are_no_wider_than_scalar_ones(self):
        for name in ("bezier", "spline", "polynomial spline", "creased spline", "moved spline"):
            with self.subTest(name):
                spline, exact = chart_of(self.faces[name]).spline, ExactSurface(self.faces[name])
                low_end, high_end = np.reshape(spline.bounds, (2, 2)).T
                margin = np.array([.02, .03])
                low = self.rng.uniform(low_end - margin, high_end, (60, 2))
                high = np.minimum(low + self.rng.uniform(0, .6, (60, 1)) ** 2 * (high_end - low_end), high_end + margin)
                bounds = spline.derivative_bounds(low, high, margin)
                crossed = np.zeros(60, dtype=bool)
                if name == "creased spline":
                    self.assertEqual(spline.c0[0], [.3])
                    crossed = (low[:, 0] < .3) & (high[:, 0] > .3)
                    self.assertGreater(crossed.sum(), 3)
                self.assertTrue((np.isinf(bounds[2:]).all(axis=0) == crossed).all())
                for i in range(60):
                    for u, v in self.rng.uniform(low[i], high[i], (3, 2)).tolist() + [low[i].tolist(), high[i].tolist()]:
                        for squared, bound in zip(exact.second_derivatives(u, v), bounds[:, i]):
                            self.assertTrue(math.isinf(bound) or squared <= Fraction(bound) ** 2)
                    if (low[i] >= low_end).all() and (high[i] <= high_end).all() and not crossed[i]:
                        spans = [value for axis in (0, 1) for value in
                                 (max(k for k in spline.knots[axis] if k <= low[i, axis] and k < high_end[axis]), min(k for k in spline.knots[axis] if k >= high[i, axis]))]
                        for bound, scalar in zip(bounds[:, i], spline_derivative_bounds(spline, spans)):
                            self.assertLess(bound / scalar, 1.01)
                            if name == "polynomial spline":
                                self.assertGreater(bound / scalar, .99)
                beyond = spline.derivative_bounds(np.array([low_end - 2 * margin, [math.nan, 0]]), np.array([high_end, high_end]), margin)
                self.assertTrue(np.isinf(beyond).all())

    def test_every_term_of_a_rational_derivative_counts(self):
        # With so few poles the bounds are close enough to need every term.
        flat = np.array([[(0, 0, 0), (0, 3, 0)], [(4, 0, 0), (4, 3, 0)]])
        bent = np.array([[(0, -1, 3), (0, -1, -1)], [(1, 1, -3), (2, 2, 4)]])
        ruled = np.array([[(x, y, z), (x, y, z + 3)] for x, y, z in ((1, -4, 4), (-1, -3, 4), (-3, 2, 3))])
        twisted = np.array([[(1, -2, -3), (-1, -3, -4)], [(3, 4, -1), (-1, 1, -3)]])
        cases = [(flat, [[1, 1], [3, 3]]), (twisted, [[7, 5], [3, 6]]), (bent, [[6, 6], [1, 1]]),
                 (ruled, [[6, 6], [8, 8], [6, 6]])]
        for places, weights in cases + [(places.swapaxes(0, 1), np.transpose(weights)) for places, weights in cases]:
            size = np.shape(weights)
            poles, values = TColgp_Array2OfPnt(1, size[0], 1, size[1]), TColStd_Array2OfReal(1, size[0], 1, size[1])
            for i, j in np.ndindex(*size):
                poles.SetValue(i + 1, j + 1, gp_Pnt(*places[i][j].tolist()))
                values.SetValue(i + 1, j + 1, float(weights[i][j]))
            face = cq.Face(BRepBuilderAPI_MakeFace(Geom_BezierSurface(poles, values), 1e-9).Face())
            spline, exact = chart_of(face).spline, ExactSurface(face)
            bounds = spline.derivative_bounds(np.zeros((1, 2)), np.ones((1, 2)), (0, 0))[:, 0]
            for corner in ((0, 0), (0, 1), (1, 0), (1, 1)):
                for squared, bound in zip(exact.second_derivatives(*corner), bounds):
                    self.assertLessEqual(squared, Fraction(bound) ** 2)
            # Far beyond the ends the weight reaches zero, and nothing is bounded.
            self.assertTrue(np.isinf(spline.derivative_bounds(np.full((1, 2), -9), np.full((1, 2), 10), (9, 9))).any())
            # A little beyond them is no reason for that.
            little = spline.derivative_bounds(np.full((1, 2), -1e-12), np.ones((1, 2)), (9, 9))[:, 0]
            self.assertTrue((little <= bounds * 1.5 + 1e-9).all())

    def test_a_face_counts_as_surrounded_only_if_every_point_of_it_is_covered(self):
        chart = chart_of(self.faces["plane"])
        u0, u1, v0, v1 = chart.face.bounds
        samples = self.rng.uniform((u0, v0), (u1, v1), (6000, 2))
        samples = samples[chart.outline.inside(samples[:, None])]
        self.assertGreater(len(samples), 3000)
        steps = [np.linspace(a - 1, b + 1, n) for a, b, n in ((u0, u1, 12), (v0, v1, 9))]
        grid = np.stack(np.meshgrid(*steps, indexing="ij"), axis=-1).reshape(-1, 2) + self.rng.uniform(-.2, .2, (108, 2))
        cells = np.arange(108).reshape(12, 9)
        full = np.concatenate([np.column_stack([part.ravel() for part in corners]) for corners in
                               ((cells[:-1, :-1], cells[1:, :-1], cells[1:, 1:]), (cells[:-1, :-1], cells[1:, 1:], cells[:-1, 1:]))])

        def covered(points, triangles):
            sides = [(b[:, 0] - a[:, 0]) * (points[:, None, 1] - a[:, 1]) - (b[:, 1] - a[:, 1]) * (points[:, None, 0] - a[:, 0])
                     for a, b in ((triangles[:, i], triangles[:, (i + 1) % 3]) for i in range(3))]
            return ((np.minimum(np.minimum(*sides[:2]), sides[2]) >= -1e-12) | (np.maximum(np.maximum(*sides[:2]), sides[2]) <= 1e-12)).any(axis=1)
        self.assertTrue(chart.covers(outline_of(full), grid))
        # Around the face but not over it, or beside it.
        middle = np.array([u0 + u1, v0 + v1]) / 2
        wide = middle + (grid - middle) * 3
        corners = wide[full]
        apart = ((corners.max(axis=1) < (u0, v0)) | (corners.min(axis=1) > (u1, v1))).any(axis=1)
        self.assertGreater(apart.sum(), 100)
        self.assertTrue(chart.covers(outline_of(full), wide))
        self.assertFalse(chart.covers(outline_of(full[apart]), wide))
        self.assertFalse(chart.covers(outline_of(full), grid + (100, 0)))
        whole = holes = 0
        for trial in range(400):
            triangles, uv = full[self.rng.permutation(len(full))], grid.copy()
            if trial % 4 == 1:  # Left out
                triangles = triangles[self.rng.integers(1, 4):]
            elif trial % 4 == 2:  # Twice over
                triangles = np.concatenate((triangles, triangles[:self.rng.integers(1, 40)]))
            elif trial % 4 == 3:  # Folded, and possibly left out
                uv[self.rng.integers(0, 108, 3)] += self.rng.uniform(-4, 4, (3, 2))
                triangles = triangles[self.rng.integers(0, 2):]
            complete = covered(samples, uv[triangles]).all()
            surrounded = chart.covers(outline_of(triangles), uv)
            self.assertTrue(complete or not surrounded, trial)
            whole += surrounded
            holes += not complete
        self.assertGreater(min(whole, holes), 80)
        self.assertFalse(chart.covers([], grid))

    def test_a_place_in_a_sharp_corner_moves_as_far_inside_as_asked(self):
        for height in (3, .5, .02):
            face = cq.Face.makeFromWires(cq.Wire.makePolygon([(0, 0, 0), (40, 0, 0), (40, height, 0)], close=True))
            chart = chart_of(face)
            clearance = chart.clearance(1e-3)
            for corner in chart.outline.a:
                place = corner[None]
                moved = chart.move(place, chart.trims_near(place, 4 * clearance), clearance, -1)
                self.assertTrue(chart.outline.inside(moved[:, None])[0], (height, corner))
                offsets = ((moved - chart.outline.a) * chart.outward).sum(axis=1)
                self.assertAlmostEqual(np.nanmax(offsets) / -clearance, 1, places=2)

    def test_a_path_around_the_trims_takes_the_short_way_past_their_corners(self):
        chart = chart_of(cq.Workplane().rect(8, 4).extrude(1).faces(">Z").val())
        u0, u1, v0, v1 = chart.face.bounds
        corners = np.array([(u0, v0), (u1, v0), (u1, v1), (u0, v1)])
        sides = np.stack((corners, np.roll(corners, -1, axis=0)), axis=1)
        for eps in (0, 1e-15, 1e-9, 1e-3):
            # Next to each corner, on the one side of it and on the other.
            places = np.concatenate([side[::order][0] + (side[::order][1] - side[::order][0]) * eps for side in sides for order in (1, -1)]).reshape(-1, 2)
            for i, j in ((i, j) for i in range(8) for j in range(8) if i != j):
                beyond, (path,) = chart.around(places, np.array([i]), np.array([j]))
                self.assertEqual((path[0], path[-1]), (i, j))
                passed = np.unique(np.round(beyond[path]), axis=0)
                far = (np.abs(places[i] - places[j]) > 1).sum()
                self.assertEqual(len(passed), 1 + far, (eps, i, j))

    def test_rounded_halves_stay_within_the_given_distance_of_exact_ones(self):
        for name, face in self.faces.items():
            chart = chart_of(face)
            if chart.spline is not None:
                continue
            with self.subTest(name):
                u0, u1, v0, v1 = chart.face.bounds
                corners = self.rng.uniform((u0, v0), (u1, v1), (6, 3, 2))
                aside, _ = chart.slip(corners, 40)
                for triangle in corners.tolist():
                    halves, whole = triangle, [[Fraction(x) for x in corner] for corner in triangle]
                    for _ in range(40):
                        kept, replaced = self.rng.choice(3, 2, replace=False)
                        halves = [[a * .5 + b * .5 for a, b in zip(halves[kept], corner)] if i == replaced else corner for i, corner in enumerate(halves)]
                        whole = [[(a + b) / 2 for a, b in zip(whole[kept], corner)] if i == replaced else corner for i, corner in enumerate(whole)]
                    for a, b in zip(halves, whole):
                        self.assertLessEqual(sum((Fraction(x) - y) ** 2 for x, y in zip(a, b)), Fraction(float(aside)) ** 2)
                # So many halvings that the surface visibly moves.
                aside, moved = chart.slip(corners, 1e11)
                self.assertLess(aside, 1e-2)
                uv = self.rng.dirichlet(np.ones(3), (6, 400)) @ corners
                step = np.spacing(np.abs(corners).max(axis=(0, 1))) * 1e11 * self.rng.choice((-1, 1), uv.shape)
                one, other = (np.stack([axis.mid() for axis in chart.evaluate(places.reshape(-1, 2))], axis=1) for places in (uv, uv + step))
                distance = np.linalg.norm(one - other, axis=1).max()
                self.assertLessEqual(distance, moved)
                self.assertGreater(distance, .3 * moved)

    def test_a_source_triangle_is_bounded_only_over_points_of_the_face(self):
        for name in ("plane", "bore", "cone with tip", "sphere", "torus", "bezier", "moved spline"):
            with self.subTest(name):
                face = self.faces[name]
                # Bounds over a whole knot span are wide for its small triangles.
                chart = chart_of(face, 1 if face.geomType() in ("BEZIER", "BSPLINE") else .1)
                vertices, triangles = face.tessellate(.005, .08)
                points = np.array([vertex.toTuple() for vertex in vertices]) + self.rng.normal(size=(len(vertices), 3)) * .01
                triangles = np.array(triangles)
                base, pole = chart.project(points)
                placed = chart.place(base, pole, triangles)
                enclosed = [Intervals(points[:, i]) for i in range(3)]
                bounds = chart.bound_source(enclosed, placed, len(triangles))
                self.assertGreater(np.isfinite(bounds).mean(), .75)
                compound = cq.Compound.makeCompound([face])
                for index in self.rng.choice(np.flatnonzero(np.isfinite(bounds)), 40):
                    point = self.rng.dirichlet(np.ones(3)) @ points[triangles[index]]
                    self.assertLessEqual(compound.distance(cq.Vertex.makeVertex(*point)), bounds[index] + 1e-9)
                # Beyond the face there is nothing to be close to.
                away = [Intervals(points[:, i] + 2) for i in range(3)]
                self.assertTrue(np.isinf(chart.bound_source(away, chart.place(*chart.project(points + 2), triangles), len(triangles))).any())


if __name__ == "__main__":
    unittest.main()
