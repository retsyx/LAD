"""Malformed native tessellations must not become plausible but incomplete previews."""
import copy
import math
from pathlib import Path
import sys
import unittest
from unittest import mock

import cadquery as cq
import numpy as np
from OCP.BRep import BRep_Tool
from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeFace
from OCP.BRepGProp import BRepGProp_Face
from OCP.BRepMesh import BRepMesh_IncrementalMesh
from OCP.Geom import Geom_BezierSurface
from OCP.Poly import Poly_Triangle, Poly_Triangulation
from OCP.TColgp import TColgp_Array2OfPnt
from OCP.TopLoc import TopLoc_Location
from OCP.gp import gp_Pnt, gp_Pnt2d, gp_Vec

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker


class PreviewMeshSafetyTests(unittest.TestCase):
    def native_triangle(self):
        face = cq.Face.makeFromWires(cq.Wire.makePolygon([
            cq.Vector(0, 0, 0), cq.Vector(1, 0, 0), cq.Vector(0, 1, 0)], close=True))
        BRepMesh_IncrementalMesh(face.wrapped, .01, False, .15, False)
        location = TopLoc_Location()
        poly = BRep_Tool.Triangulation_s(face.wrapped, location)
        self.assertEqual(poly.NbNodes(), 3)
        self.assertEqual(poly.NbTriangles(), 1)
        return face, poly, location

    def audit_face(self, face, poly, location, normals=None):
        points = [list(poly.Node(index).Transformed(location.Transformation()).Coord())
                  for index in range(1, poly.NbNodes() + 1)]
        normals = normals or worker._preview_face_normals(face.wrapped, poly, location).tolist()
        return worker._preview_face_triangles(face.wrapped, poly, location, points, normals,
                                              [edge.wrapped for edge in worker._shape_entities(face, 'Edge')], .01)

    def test_duplicate_outward_triangles_are_rejected(self):
        face, poly, location = self.native_triangle()
        original = poly.Triangle(1).Get()
        poly.ResizeTriangles(2, True)
        poly.SetTriangle(2, Poly_Triangle(*original))
        with self.assertRaisesRegex(worker._PreviewMeshError, 'overlapping|nonmanifold'):
            self.audit_face(face, poly, location)

    def test_nearby_unrelated_node_ids_do_not_replace_native_trim_nodes(self):
        face, poly, location = self.native_triangle()
        original = poly.Triangle(1).Get()
        points = [poly.Node(index).Coord() for index in range(1, 4)]
        poly.ResizeNodes(6, True)
        for index, (x, y, z) in enumerate(points, start=4):
            poly.SetNode(index, gp_Pnt(x + 2e-8, y, z))
        # The triangles use a nearby second set of IDs while the native edge
        # polygons still require the original IDs. Rounding XYZ to seven
        # decimal places would hide every missing native boundary segment.
        poly.SetTriangle(1, Poly_Triangle(*(index + 3 for index in original)))
        normal = list(face.normalAt().toTuple())
        with self.assertRaises(worker._PreviewMeshError):
            self.audit_face(face, poly, location, [normal[:] for _ in range(6)])

    def curved_triangle(self, amplitude, centroid_inward=False, stretch=0):
        # An extruded Bezier graph has no inverted UV mapping, even when its
        # small waves reverse the corner normals relative to a display chord.
        # The cubic's centroid faces the chord; the quartic's faces away.
        # A `stretch` reparameterizes the extrusion unevenly along the same
        # sheet, moving interior UV samples away from the chord's points.
        heights = [0, -2.5, -97 / 6, 3.5, 1] if centroid_inward else [0, -10 / 3, 13 / 3, 1]
        columns = [0, .5 + stretch, 1] if stretch else [0, 1]
        poles = TColgp_Array2OfPnt(1, len(columns), 1, len(heights))
        for u, x in enumerate(columns, 1):
            for v, height in enumerate(heights, 1):
                poles.SetValue(u, v, gp_Pnt(x, amplitude * (v - 1) / (len(heights) - 1),
                                          amplitude * height))
        surface = Geom_BezierSurface(poles)
        face = cq.Face(BRepBuilderAPI_MakeFace(surface, 1e-9).Face())
        poly = Poly_Triangulation(3, 1, True)
        for index, (u, v) in enumerate([(0, 0), (1, 0), (0, 1)], 1):
            poly.SetNode(index, surface.Value(u, v))
            poly.SetUVNode(index, gp_Pnt2d(u, v))
        poly.SetTriangle(1, Poly_Triangle(1, 2, 3))
        points = [list(poly.Node(index).Coord()) for index in range(1, 4)]
        normals = worker._preview_face_normals(face.wrapped, poly, TopLoc_Location()).tolist()
        return face, poly, points, normals

    def triangle_plane(self, points):
        a, b, c = points
        ab = [b[axis] - a[axis] for axis in range(3)]
        ac = [c[axis] - a[axis] for axis in range(3)]
        return [ab[1] * ac[2] - ab[2] * ac[1], ab[2] * ac[0] - ab[0] * ac[2],
                ab[0] * ac[1] - ab[1] * ac[0]]

    def audit_curved_triangle(self, face, poly, points, normals):
        return worker._preview_retriangulate_face(face.wrapped, poly, points, normals, [[0, 1, 2]],
                                                  lambda: {(0, 1), (0, 2), (1, 2)}, .01)

    def triangle_state(self, poly, points, normals):
        return copy.deepcopy((points, normals,
                              [poly.Node(index).Coord() for index in range(1, poly.NbNodes() + 1)],
                              [poly.UVNode(index).Coord() for index in range(1, poly.NbNodes() + 1)],
                              [poly.Triangle(index).Get() for index in range(1, poly.NbTriangles() + 1)]))

    def test_exact_centroid_normal_resolves_misleading_corner_normal_average(self):
        face, poly, points, normals = self.curved_triangle(1e-5)
        plane = self.triangle_plane(points)
        plane = [value / math.hypot(*plane) for value in plane]
        average = [sum(normal[axis] for normal in normals) / 3 for axis in range(3)]
        self.assertLess(sum(a * b for a, b in zip(plane, average)), -.6)
        point, normal = gp_Pnt(), gp_Vec()
        BRepGProp_Face(face.wrapped).Normal(1 / 3, 1 / 3, point, normal)
        self.assertGreater(sum(a * b for a, b in zip(plane, normal.Normalized().Coord())), .8)
        before = self.triangle_state(poly, points, normals)
        self.assertEqual(self.audit_curved_triangle(face, poly, points, normals), [[0, 1, 2]])
        self.assertEqual(self.triangle_state(poly, points, normals), before,
                         'Orientation auditing must preserve exact lighting normals and native nodes.')

    def test_kernel_sized_surface_wrinkle_preserves_existing_chord_and_normals(self):
        face, poly, points, normals = self.curved_triangle(1e-6, centroid_inward=True)
        plane = self.triangle_plane(points)
        longest = max(math.dist(a, b) for a, b in zip(points, points[1:] + points[:1]))
        self.assertLess(math.hypot(*plane) / longest, worker.GEOMETRY_TOLERANCE_MM)
        point, normal = gp_Pnt(), gp_Vec()
        BRepGProp_Face(face.wrapped).Normal(1 / 3, 1 / 3, point, normal)
        self.assertLess(sum(a * b for a, b in zip(plane, normal.Coord())), 0)
        centroid = [sum(point[axis] for point in points) / 3 for axis in range(3)]
        self.assertLess(math.dist(centroid, point.Coord()), worker.GEOMETRY_TOLERANCE_MM)
        before = self.triangle_state(poly, points, normals)
        self.assertEqual(self.audit_curved_triangle(face, poly, points, normals), [[0, 1, 2]])
        self.assertEqual(self.triangle_state(poly, points, normals), before)

    def test_shared_surface_projector_matches_fresh_global_projections(self):
        from OCP.GeomAPI import GeomAPI_ProjectPointOnSurf
        face, _, _, _ = self.curved_triangle(.4, centroid_inward=True)
        located = face.moved(cq.Location((7, -3, 2), (1, 2, 3), 29))
        for candidate in (face, located):
            projector = worker._SurfaceProjector(candidate.wrapped)
            surface = BRep_Tool.Surface_s(candidate.wrapped)
            for point in ([.2, .1, .3], [.9, .35, -.4], [.5, .2, 2.], [-1., .1, .05], [.3, .38, .1]):
                fresh = GeomAPI_ProjectPointOnSurf(gp_Pnt(*point), surface)
                self.assertTrue(fresh.NbPoints())
                self.assertAlmostEqual(projector.lower_distance(point), fresh.LowerDistance(), delta=1e-13,
                                       msg='Reusing one initialised projector must find the same global minimum.')

    def test_suspect_cells_of_one_face_share_one_projector(self):
        import OCP.GeomAPI
        # Samples whose own surface points lie beyond the kernel's precision
        # need global projections to excuse the wrinkle once local steps
        # cannot settle them.
        face, poly, points, normals = self.curved_triangle(1e-6, centroid_inward=True, stretch=.004)
        real = OCP.GeomAPI.GeomAPI_ProjectPointOnSurf
        distance = worker._SurfaceProjector.lower_distance
        with mock.patch('OCP.GeomAPI.GeomAPI_ProjectPointOnSurf', side_effect=real) as constructed, \
                mock.patch.object(worker._SurfaceProjector, 'near_distance', return_value=math.inf), \
                mock.patch.object(worker._SurfaceProjector, 'lower_distance', autospec=True,
                                  side_effect=distance) as projected:
            self.assertEqual(self.audit_curved_triangle(face, poly, points, normals), [[0, 1, 2]])
        self.assertGreater(projected.call_count, 1)
        self.assertEqual(constructed.call_count, 1)

    def test_a_face_audited_again_reuses_its_projector_and_projections(self):
        import OCP.GeomAPI
        face, poly, points, normals = self.curved_triangle(1e-6, centroid_inward=True, stretch=.004)
        expected = self.audit_curved_triangle(face, poly, points, normals)
        projector = worker._SurfaceProjector(face.wrapped)
        real = OCP.GeomAPI.GeomAPI_ProjectPointOnSurf
        with mock.patch('OCP.GeomAPI.GeomAPI_ProjectPointOnSurf', side_effect=real) as constructed, \
                mock.patch.object(worker._SurfaceProjector, 'near_distance', return_value=math.inf):
            first = worker._preview_retriangulate_face(face.wrapped, poly, points, normals, [[0, 1, 2]],
                                                       lambda: {(0, 1), (0, 2), (1, 2)}, .01, projector=projector)
            projected = dict(projector._projected)
            self.assertTrue(projected)
            # Any further projection would fail the audit's surface check.
            projector._projector = mock.Mock(**{'Perform.side_effect': AssertionError('projected again')})
            again = worker._preview_retriangulate_face(face.wrapped, poly, points, normals, [[0, 1, 2]],
                                                       lambda: {(0, 1), (0, 2), (1, 2)}, .01, projector=projector)
        self.assertEqual(first, expected)
        self.assertEqual(again, expected)
        self.assertEqual(constructed.call_count, 1)
        self.assertEqual(projector._projected, projected)
        projector._projector.Perform.assert_not_called()

    def test_wrinkle_within_precision_of_its_surface_points_needs_no_projection(self):
        for stretch in (0, .004):
            face, poly, points, normals = self.curved_triangle(1e-6, centroid_inward=True, stretch=stretch)
            with mock.patch.object(worker._SurfaceProjector, 'lower_distance', autospec=True) as projected:
                self.assertEqual(self.audit_curved_triangle(face, poly, points, normals), [[0, 1, 2]])
            projected.assert_not_called()

    def test_local_surface_distance_bounds_the_global_minimum(self):
        face, _, _, _ = self.curved_triangle(.4, centroid_inward=True, stretch=.004)
        projector = worker._SurfaceProjector(face.wrapped)
        on_surface = list(BRep_Tool.Surface_s(face.wrapped).Value(.3, .6).Coord())
        # Steps from displaced parameters reach the sheet well within the
        # precision the audit asks of a sample.
        self.assertLess(projector.near_distance(on_surface, (.2, .5)), worker.GEOMETRY_TOLERANCE_MM / 100)
        # On a cylinder of radius 2 the true distance is |distance to axis - 2|,
        # which a distance to points of the surface can never undercut.
        cylinder = cq.Solid.makeCylinder(2, 10, cq.Vector(0, 0, -5))
        side = next(face for face in cylinder.Faces() if face.geomType() == 'CYLINDER')
        projector = worker._SurfaceProjector(side.wrapped)
        for point in ([3, 0, 1], [.5, .5, -2], [-1, 2.5, 4], [0, -4, 0], [2, 0, 3], [0, 2.00005, 1], [-1.4142, -1.4142, -3]):
            exact = abs(math.hypot(point[0], point[1]) - 2)
            for start in ((0, 0), (1, -3), (3, 2), (5.5, 4.9)):
                self.assertGreaterEqual(projector.near_distance(point, start), exact - 1e-12)
            if exact < .01:
                # Samples near the surface converge from nearby parameters.
                angle = math.atan2(point[1], point[0]) % (2 * math.pi)
                self.assertAlmostEqual(projector.near_distance(point, (angle + .1, point[2] - .1)), exact, delta=1e-9)

    def test_damped_steps_settle_samples_beside_a_spline_pole(self):
        from OCP.GeomAPI import GeomAPI_PointsToBSplineSurface
        from OCP.GeomLProp import GeomLProp_SLProps
        # A quarter dome whose v = 1 row of points collapses to its apex.
        rows = TColgp_Array2OfPnt(1, 7, 1, 7)
        for i in range(7):
            for j in range(7):
                angle, radius = math.pi / 12 * i, 10 * (1 - j / 6)
                rows.SetValue(i + 1, j + 1, gp_Pnt(radius * math.cos(angle), radius * math.sin(angle),
                                                   math.sqrt(max(0., 100 - radius ** 2))))
        surface = GeomAPI_PointsToBSplineSurface(rows, 3, 3).Surface()
        projector = worker._SurfaceProjector(BRepBuilderAPI_MakeFace(surface, 1e-6).Face())
        limit, stalled = worker.GEOMETRY_TOLERANCE_MM, 0
        for foot in ((.1, .9), (.5, .95), (.9, .98)):
            point = list(surface.Value(*foot).Coord())
            normal = GeomLProp_SLProps(surface, *foot, 1, 1e-9).Normal().Coord()
            for start in ((0., .99), (.5, .995), (1., .999)):
                # Beside the apex one parameter barely moves the surface point,
                # and undamped steps from there stall.
                if projector.near_distance(point, start) > limit:
                    stalled += 1
                    self.assertLessEqual(projector.near_distance(point, start, limit=limit), limit)
                self.assertLessEqual(projector.lower_distance(point), limit)
                # Off the surface, damped steps still bound the global minimum from above.
                away = [a + 3 * limit * b for a, b in zip(point, normal)]
                self.assertGreaterEqual(projector.near_distance(away, start, limit=limit),
                                        projector.lower_distance(away) - 1e-12)
        self.assertGreater(stalled, 0, 'The fixture must stall undamped steps.')

    def test_above_tolerance_curved_fold_remains_rejected(self):
        face, poly, points, normals = self.curved_triangle(1e-3, centroid_inward=True)
        plane = self.triangle_plane(points)
        longest = max(math.dist(a, b) for a, b in zip(points, points[1:] + points[:1]))
        self.assertGreater(math.hypot(*plane) / longest, worker.GEOMETRY_TOLERANCE_MM)
        with self.assertRaises(worker._PreviewMeshError):
            self.audit_curved_triangle(face, poly, points, normals)

    def test_centroid_normal_does_not_hide_large_display_surface_deflection(self):
        face, poly, points, normals = self.curved_triangle(1)
        plane = self.triangle_plane(points)
        point, normal = gp_Pnt(), gp_Vec()
        BRepGProp_Face(face.wrapped).Normal(1 / 3, 1 / 3, point, normal)
        self.assertGreater(sum(a * b for a, b in zip(plane, normal.Coord())), 0)
        centroid = [sum(point[axis] for point in points) / 3 for axis in range(3)]
        self.assertGreater(math.dist(centroid, point.Coord()), .01)
        with self.assertRaises(worker._PreviewMeshError):
            self.audit_curved_triangle(face, poly, points, normals)

    def test_reversed_uv_winding_is_rejected_even_for_a_kernel_sized_sliver(self):
        face, poly, location = self.native_triangle()
        points = [[0., 0., 0.], [1., 0., 0.], [0., 1e-6, 0.]]
        for index, point in enumerate(points, 1):
            poly.SetNode(index, gp_Pnt(*point))
            poly.SetUVNode(index, gp_Pnt2d(point[0], point[1]))
        normals = [list(face.normalAt().toTuple()) for _ in points]
        with self.assertRaises(worker._PreviewMeshError):
            worker._preview_retriangulate_face(face.wrapped, poly, points, normals, [[0, 2, 1]], lambda: set(), .01)

    def test_narrow_chord_displaced_from_exact_surface_is_rejected(self):
        face, poly, points, normals = self.curved_triangle(1e-6, centroid_inward=True)
        for index, point in enumerate(points, 1):
            point[2] += .001
            poly.SetNode(index, gp_Pnt(*point))
        plane = self.triangle_plane(points)
        longest = max(math.dist(a, b) for a, b in zip(points, points[1:] + points[:1]))
        self.assertLess(math.hypot(*plane) / longest, worker.GEOMETRY_TOLERANCE_MM)
        with self.assertRaises(worker._PreviewMeshError):
            self.audit_curved_triangle(face, poly, points, normals)

    def test_metric_passes_proposing_only_across_flipped_cells_match_full_passes(self):
        # A wavy sheet over a sheared grid with random diagonals, whose
        # inward cells come from vertex normals facing away, repaired over
        # many passes. Passes after the first propose flips across every
        # edge again or only across edges the last flips touched.
        for seed in range(3):
            rng = np.random.default_rng(seed)
            size = 60
            u, v = (grid.ravel() for grid in np.meshgrid(np.arange(size, dtype=float), np.arange(size, dtype=float),
                                                         indexing="ij"))
            uv = np.stack((u, v), axis=1)
            xyz = np.stack((u + 7 * v, v, .3 * np.sin(.7 * u) * np.cos(.5 * v)), axis=1)
            normals = np.tile([0.0, 0.0, 1.0], (len(u), 1))
            normals[rng.random(len(u)) < .3] = [.6, .2, -.3]
            cells, boundary = [], set()
            for i in range(size - 1):
                for j in range(size - 1):
                    a, b, c, d = i * size + j, (i + 1) * size + j, (i + 1) * size + j + 1, i * size + j + 1
                    cells += [[a, b, c], [a, c, d]] if rng.random() < .5 else [[a, b, d], [b, c, d]]
                boundary |= {(i, i + 1), ((size - 1) * size + i, (size - 1) * size + i + 1),
                             (i * size, (i + 1) * size), (i * size + size - 1, (i + 1) * size + size - 1)}
            full = worker._preview_metric_triangles(xyz, normals, uv, cells, boundary, 1, rebuild=10 ** 9)
            self.assertGreater(np.count_nonzero(np.any(full != np.asarray(cells), axis=1)), 1000)
            for rebuild in (0, 8):
                np.testing.assert_array_equal(
                    worker._preview_metric_triangles(xyz, normals, uv, cells, boundary, 1, rebuild=rebuild), full)

    def test_grossly_folded_candidate_bounds_native_orientation_work(self):
        face, seed, points, normals = self.curved_triangle(1e-3, centroid_inward=True)
        count = worker.MAX_PREVIEW_EXACT_ORIENTATION_CELLS + 1
        poly = Poly_Triangulation(count * 3, count, True)
        triangles = []
        for cell in range(count):
            triangle = [cell * 3 + index for index in range(3)]
            triangles.append(triangle)
            for index in range(3):
                poly.SetNode(triangle[index] + 1, seed.Node(index + 1))
                poly.SetUVNode(triangle[index] + 1, seed.UVNode(index + 1))
            poly.SetTriangle(cell + 1, Poly_Triangle(*(node + 1 for node in triangle)))
        # A failed native candidate can contain widespread folds. Retrying
        # another mesher must not first project every cell onto the surface.
        with mock.patch('OCP.BRepGProp.BRepGProp_Face') as native_surface:
            with self.assertRaisesRegex(worker._PreviewMeshError, 'bounded.*budget'):
                worker._preview_retriangulate_face(face.wrapped, poly, points * count, normals * count,
                                                   triangles, lambda: set(), .01)
            native_surface.assert_not_called()

    def sphere_patch(self, span, location=None):
        radius = 1000.
        z = math.sqrt(radius * radius - span * span)
        points = [[span, 0, z], [0, span, z], [-span, 0, z]]
        normals = [[value / radius for value in point] for point in points]
        sphere = cq.Solid.makeSphere(radius, angleDegrees1=-90, angleDegrees2=90)
        if location is not None:
            sphere = sphere.located(location)
            transform = location.wrapped.Transformation()
            points = [list(gp_Pnt(*point).Transformed(transform).Coord()) for point in points]
            normals = [list(gp_Vec(*normal).Transformed(transform).Coord()) for normal in normals]
        return worker._shape_entities(sphere, 'Face')[0], points, normals

    def test_large_gently_curved_patch_still_obeys_absolute_surface_deflection(self):
        face, points, normals = self.sphere_patch(100)
        before = copy.deepcopy((points, normals))
        centroid = [sum(point[axis] for point in points) / 3 for axis in range(3)]
        self.assertGreater(1000 - math.hypot(*centroid), 4)
        with self.assertRaisesRegex(worker._PreviewMeshError, 'deflection'):
            worker._preview_patch_triangles([0, 1, 2], points, normals, face.wrapped, .25)
        self.assertEqual((points, normals), before)

    def test_small_located_patch_retains_existing_node_positions_and_indices(self):
        face, points, normals = self.sphere_patch(5, cq.Location((12, -7, 3), (1, 2, 0), 37))
        before = copy.deepcopy((points, normals))
        triangles = worker._preview_patch_triangles([0, 1, 2], points, normals, face.wrapped, .25)
        self.assertEqual(len(triangles), 1)
        self.assertEqual(set(triangles[0]), {0, 1, 2})
        self.assertEqual((points, normals), before)

    def test_crossing_patch_boundary_is_rejected(self):
        face, _, _ = self.native_triangle()
        points = [[0., 0., 0.], [3., 0., 0.], [0., 2., 0.], [3., 2., 0.], [1., 3., 0.]]
        normals = [[0., 0., 1.] for _ in points]
        with self.assertRaisesRegex(worker._PreviewMeshError, 'crossing'):
            worker._preview_patch_triangles(list(range(5)), points, normals, face.wrapped, .01)


if __name__ == '__main__':
    unittest.main()
