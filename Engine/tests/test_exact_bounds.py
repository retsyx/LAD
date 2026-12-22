"""Exact bounds hold a trimmed part tightly, whatever its surfaces and pose."""
import math
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import cadquery as cq
import numpy as np
from OCP.gp import gp_Ax2, gp_Dir, gp_Pnt, gp_Trsf

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker

RADIUS, HEIGHT = 80.0, 12.0


def spline_surface(points, udegree, vdegree):
    """A B-spline surface with uniform knots, creased where a degree is 1."""
    from OCP.Geom import Geom_BSplineSurface
    from OCP.TColgp import TColgp_Array2OfPnt
    from OCP.TColStd import TColStd_Array1OfInteger, TColStd_Array1OfReal
    poles = TColgp_Array2OfPnt(1, len(points), 1, len(points[0]))
    for row, line in enumerate(points, 1):
        for column, point in enumerate(line, 1):
            poles.SetValue(row, column, gp_Pnt(*point))
    knots = []
    for count, degree in ((len(points), udegree), (len(points[0]), vdegree)):
        values = TColStd_Array1OfReal(1, count - degree + 1)
        multiplicities = TColStd_Array1OfInteger(1, count - degree + 1)
        for index in range(1, count - degree + 2):
            values.SetValue(index, index - 1.0)
            multiplicities.SetValue(index, degree + 1 if index in (1, count - degree + 1) else 1)
        knots.append((values, multiplicities))
    return Geom_BSplineSurface(poles, knots[0][0], knots[1][0], knots[0][1], knots[1][1], udegree, vdegree)


def surface_face(surface):
    from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeFace
    return cq.Face(BRepBuilderAPI_MakeFace(surface, 1e-7).Face())


def bowl(inner, outer):
    """A slab between two equal paraboloids z = r²/80, cut to a disk or ring."""
    from OCP.Geom import Geom_BezierSurface
    from OCP.TColgp import TColgp_Array2OfPnt
    poles = TColgp_Array2OfPnt(1, 3, 1, 3)
    for row, x in enumerate((-40, 0, 40), 1):
        for column, y in enumerate((-40, 0, 40), 1):
            squares = sum(1600 if value else -1600 for value in (x, y))  # x² and y² over [-40, 40] in Bernstein form.
            poles.SetValue(row, column, gp_Pnt(x, y, squares / RADIUS))
    slab = cq.Solid.extrudeLinear(surface_face(Geom_BezierSurface(poles)), cq.Vector(0, 0, HEIGHT))
    trim = cq.Workplane().circle(outer)
    if inner:
        trim = trim.circle(inner)
    return cq.Workplane(obj=slab).intersect(trim.extrude(100, both=True)).val()


def bowl_reach(direction, inner, outer):
    """How far a bowl reaches along a direction, in closed form."""
    level, steep = math.hypot(direction[0], direction[1]), direction[2]
    radii = [inner, outer]
    if steep < 0:
        radii.append(min(max(-level * RADIUS / (2 * steep), inner), outer))
    return max(level * r + steep * r * r / RADIUS for r in radii) + max(0.0, steep * HEIGHT)


def poses(count, seed):
    """Random rotations and shifts, every third also mirrored."""
    random = np.random.default_rng(seed)
    for index in range(count):
        axis = random.normal(size=3)
        pose = cq.Location(cq.Vector(*random.uniform(-30, 30, 3).tolist()), cq.Vector(*(axis / np.linalg.norm(axis)).tolist()),
                           float(random.uniform(0, 360))).wrapped.Transformation()
        if index % 3 == 2:
            mirror = gp_Trsf()
            mirror.SetMirror(gp_Ax2(gp_Pnt(1, 2, 3), gp_Dir(*random.normal(size=3).tolist())))
            pose = pose.Multiplied(mirror)
        yield pose, np.array([[pose.Value(row, column) for column in range(1, 5)] for row in range(1, 4)])


class ExactBoundsTests(unittest.TestCase):
    def assert_bounds_hold(self, shape, nodes=None, count=12, margin=0.02):
        """The shape's bounds hold points of it, by default a fine mesh's
        nodes, and reach no more than a margin farther."""
        if nodes is None:
            nodes = np.array([node.toTuple() for node in shape.copy().tessellate(margin / 4, 0.05)[0]])
        for pose, matrix in poses(count, 3):
            placed = nodes @ matrix[:, :3].T + matrix[:, 3]
            bounds = worker.exact_bounds(shape.moved(cq.Location(pose)))
            beyond = [*(placed.min(axis=0) - bounds[:3]), *(bounds[3:] - placed.max(axis=0))]
            with self.subTest(pose=np.round(matrix, 3).tolist()):
                self.assertGreater(min(beyond), -2e-4, "The part reaches beyond its bounds.")
                self.assertLess(max(beyond), margin, "The bounds reach beyond the part.")

    def test_trimmed_bezier_bowls_match_their_closed_form_in_any_pose(self):
        for inner, outer in ((0, 30), (9, 30), (22, 30), (0, 12)):
            shape = bowl(inner, outer)
            self.assertIn("BEZIER", [face.geomType() for face in shape.Faces()])
            for pose, matrix in poses(30, 7):
                bounds = worker.exact_bounds(shape.moved(cq.Location(pose)))
                for axis, (row, shift) in enumerate(zip(matrix[:, :3], matrix[:, 3])):
                    with self.subTest(inner=inner, outer=outer, axis=axis, pose=np.round(matrix, 3).tolist()):
                        self.assertAlmostEqual(bounds[axis], shift - bowl_reach(-row, inner, outer), delta=2e-5)
                        self.assertAlmostEqual(bounds[axis + 3], shift + bowl_reach(row, inner, outer), delta=2e-5)

    def test_cut_ellipsoid_reaches_the_end_of_its_long_axis(self):
        ellipsoid = cq.Workplane().sphere(1).val().transformGeometry(cq.Matrix([[20, 0, 0, 0], [0, 10, 0, 0], [0, 0, 10, 0]]))
        flat = cq.Workplane(obj=ellipsoid).cut(cq.Workplane().box(100, 100, 100).translate((0, 0, -54))).val()
        for actual, expected in zip(worker.exact_bounds(flat), (-20, -10, -4, 20, 10, 10)):
            self.assertAlmostEqual(actual, expected, delta=1e-6)

    def test_tilted_round_sheet_excludes_the_corners_cut_from_its_surfaces(self):
        points = [[cq.Vector(x * 10 - 40, y * 10 - 40, ((x * 10 - 40) ** 2 + (y * 10 - 40) ** 2) / 80) for y in range(9)]
                  for x in range(9)]
        sheet = cq.Workplane(obj=cq.Face.makeSplineApprox(points).thicken(2)).intersect(
            cq.Workplane().circle(30).extrude(100, both=True)).val()
        self.assertEqual({face.geomType() for face in sheet.Faces()}, {"BSPLINE", "OFFSET", "CYLINDER"})
        self.assert_bounds_hold(sheet)

    def test_large_spline_and_offset_surfaces_are_sampled_like_small_ones(self):
        random = np.random.default_rng(8)
        points = [[(60 * (i / 13 - 0.5), 60 * (j / 15 - 0.5), float(random.uniform(-1.5, 1.5))) for j in range(16)]
                  for i in range(14)]
        sheet = cq.Workplane(obj=surface_face(spline_surface(points, 3, 3)).thicken(1)).intersect(
            cq.Workplane().circle(26).extrude(50, both=True)).val()
        with patch.object(worker, "_spline_heights", wraps=worker._spline_heights) as sampled:
            self.assert_bounds_hold(sheet, count=6, margin=0.05)
        self.assertEqual({bool(call.args[3]) for call in sampled.call_args_list}, {False, True},
                         "The fixture must sample a spline surface and one offset from it.")

    def test_spline_samples_match_native_values_any_number_of_periods_away(self):
        from OCP.BRepAdaptor import BRepAdaptor_Surface
        from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeFace
        from OCP.Geom import Geom_ToroidalSurface
        from OCP.GeomConvert import GeomConvert
        from OCP.gp import gp_Ax3
        torus = GeomConvert.SurfaceToBSplineSurface_s(Geom_ToroidalSurface(gp_Ax3(), 20, 6))
        self.assertTrue(torus.IsUPeriodic() and torus.IsVPeriodic() and torus.IsURational())
        surface = BRepAdaptor_Surface(BRepBuilderAPI_MakeFace(torus, 5.0, 9.0, -7.5, -3.0, 1e-7).Face())
        us, vs = np.linspace(5, 9, 23).tolist(), np.linspace(-7.5, -3, 19).tolist()
        native = np.array([[surface.Value(u, v).Coord() for v in vs] for u in us])
        sampled = worker._spline_heights(surface.BSpline(), us, vs)
        for axis in range(3):
            for sign in (-1.0, 1.0):
                heights = sign * native[..., axis]
                row, column, part = sampled(axis, sign, -math.inf)
                self.assertEqual((row, column, part.shape), (0, 0, heights.shape))
                np.testing.assert_allclose(part, heights, atol=1e-12)
                level = float(np.quantile(heights, 0.9))
                row, column, part = sampled(axis, sign, level)
                rows, columns = slice(row, row + part.shape[0]), slice(column, column + part.shape[1])
                np.testing.assert_allclose(part, heights[rows, columns], atol=1e-12)
                heights[rows, columns] = -math.inf
                self.assertLessEqual(heights.max(), level, "Samples past the level must not be left out.")

    def test_trimmed_round_and_revolved_faces_hold_their_mesh_in_any_pose(self):
        def slab(angle, axis, move):
            return cq.Workplane().box(70, 70, 70).rotate((0, 0, 0), axis, angle).translate(move)
        lens = cq.Workplane().sphere(20).intersect(cq.Workplane().sphere(20).translate((9, 13, 25)))
        ring = cq.Workplane("XZ").center(4, 0).circle(3.9).revolve(360, (-4, 0, 0), (-4, 1, 0)).cut(
            slab(28, (1, 0.5, 0), (3, -4, 37)))
        barrel = (cq.Workplane("XZ").moveTo(10, 0).threePointArc((18, 9), (12, 20)).lineTo(9, 20).lineTo(9, 0).close()
                  .revolve(250, (0, 0, 0), (0, 1, 0)).cut(slab(28, (1, 0.5, 0), (10, -10, 54))))
        for kind, part in (("SPHERE", lens), ("TORUS", ring), ("REVOLUTION", barrel)):
            with self.subTest(kind):
                self.assertIn(kind, [face.geomType() for face in part.val().Faces()])
                self.assert_bounds_hold(part.val(), margin=0.05)

    def test_creased_surface_peaks_on_its_creases(self):
        random = np.random.default_rng(4)
        points = [[(50 * (i / 4 - 0.5), 50 * (j / 4 - 0.5), float(random.uniform(-6, 6))) for j in range(5)]
                  for i in range(5)]
        roof = cq.Workplane(obj=cq.Solid.extrudeLinear(surface_face(spline_surface(points, 1, 1)), cq.Vector(0, 0, 40))).intersect(
            cq.Workplane().circle(20).circle(8).extrude(100, both=True)).val()
        # Between creases the surface is a saddle, so it peaks at a pole or on its trims.
        angles = np.linspace(0, 2 * math.pi, 100_001)
        x, y = np.concatenate([radius * np.stack((np.cos(angles), np.sin(angles))) for radius in (8, 20)], axis=1)
        cells = [np.clip((values / 50 + 0.5) * 4, 0, 4) for values in (x, y)]
        corners = [np.minimum(cell.astype(int), 3) for cell in cells]
        heights = np.array(points)[..., 2]
        z = sum(heights[corners[0] + i, corners[1] + j] * np.abs(1 - i - cells[0] + corners[0]) * np.abs(1 - j - cells[1] + corners[1])
                for i in (0, 1) for j in (0, 1))
        inside = [point for line in points for point in line if 8 < math.hypot(*point[:2]) < 20]
        self.assertTrue(inside)
        bottom = np.concatenate((np.stack((x, y, z), axis=1), inside))
        self.assert_bounds_hold(roof, np.concatenate((bottom, bottom + (0, 0, 40))))

    def test_edge_bend_within_a_sliver_of_its_parameters_is_measured(self):
        from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeEdge
        from OCP.Geom import Geom_BSplineCurve
        from OCP.TColgp import TColgp_Array1OfPnt
        from OCP.TColStd import TColStd_Array1OfInteger, TColStd_Array1OfReal
        poles = TColgp_Array1OfPnt(1, 5)
        for index, point in enumerate(((0, 0, 0), (25, 0, 0), (50, 0, 0), (55, 20, 0), (60, 0, 0)), 1):
            poles.SetValue(index, gp_Pnt(*point))
        knots, multiplicities = TColStd_Array1OfReal(1, 3), TColStd_Array1OfInteger(1, 3)
        for index, (knot, multiplicity) in enumerate(((0, 3), (0.9999, 2), (1, 3)), 1):
            knots.SetValue(index, knot)
            multiplicities.SetValue(index, multiplicity)
        edge = cq.Edge(BRepBuilderAPI_MakeEdge(Geom_BSplineCurve(poles, knots, multiplicities, 2)).Edge())
        for actual, expected in zip(worker.exact_bounds(edge), (0, 0, 0, 60, 10, 0)):
            self.assertAlmostEqual(actual, expected, delta=1e-6)

    def test_every_measurement_of_a_trimmed_part_agrees(self):
        location = cq.Location((4, -7, 2), (1, 2, 0.4), 44)
        shape, pose = bowl(9, 30).moved(location), location.wrapped.Transformation()
        bounds = worker.exact_bounds(shape)
        for axis in range(3):
            row = [pose.Value(axis + 1, column) for column in (1, 2, 3)]
            self.assertAlmostEqual(bounds[axis + 3], pose.Value(axis + 1, 4) + bowl_reach(row, 9, 30), delta=2e-5)
        preview = worker.make_preview(shape)
        self.assertEqual(preview["bounds"], bounds)
        self.assertEqual(preview["topology"]["parts"][0]["bounds"], bounds)
        self.assertEqual(worker.part_metadata(shape, 0)["bounds"], bounds)
        nodes = np.array(preview["vertices"])
        self.assertTrue((nodes.min(axis=0) > np.array(bounds[:3]) - 1e-4).all())
        self.assertTrue((nodes.max(axis=0) < np.array(bounds[3:]) + 1e-4).all())
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "part.step"
            worker.write_step([shape], path, cq)
            for actual, expected in zip(worker.exact_bounds(worker.import_step(path, cq)), bounds):
                self.assertAlmostEqual(actual, expected, delta=1e-5)

    def test_shapes_without_faces_or_without_edges_are_measured(self):
        from OCP.BRep import BRep_Builder
        from OCP.Geom import Geom_SphericalSurface
        from OCP.TopoDS import TopoDS_Face
        from OCP.gp import gp_Ax3
        bare = TopoDS_Face()
        BRep_Builder().MakeFace(bare, Geom_SphericalSurface(gp_Ax3(gp_Pnt(1, 2, 3), gp_Dir(1, 2, 3)), 5), 1e-7)
        for shape, expected in ((cq.Vertex.makeVertex(1, 2, 3), (1, 2, 3, 1, 2, 3)),
                                (cq.Edge.makeLine((0, 1, 2), (3, -1, 5)), (0, -1, 2, 3, 1, 5)),
                                (cq.Compound.makeCompound([cq.Vertex.makeVertex(9, 0, 0), cq.Solid.makeSphere(2, angleDegrees1=-90)]),
                                 (-2, -2, -2, 9, 2, 2)),
                                (cq.Face(bare), (-4, -3, -2, 6, 7, 8))):
            with self.subTest(shape.ShapeType()):
                for actual, value in zip(worker.exact_bounds(shape), expected):
                    self.assertAlmostEqual(actual, value, places=12)


if __name__ == "__main__":
    unittest.main()
