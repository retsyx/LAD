"""Trimmed curved faces retain complete, outward display coverage."""
from collections import Counter
import copy
import math
from pathlib import Path
import sys
import unittest
from unittest import mock

import cadquery as cq
import numpy as np
import OCP.BRepMesh as worker_mesh
from scipy.spatial import cKDTree
from OCP.BRep import BRep_Tool
from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeFace
from OCP.BRepGProp import BRepGProp_Face
from OCP.BRepPrimAPI import BRepPrimAPI_MakePrism
from OCP.GeomAPI import GeomAPI_PointsToBSplineSurface, GeomAPI_ProjectPointOnSurf
from OCP.Poly import Poly_Triangulation, Poly_Triangle
from OCP.TColgp import TColgp_Array2OfPnt
from OCP.TopLoc import TopLoc_Location
from OCP.TopoDS import TopoDS
from OCP.gp import gp_Pnt, gp_Vec

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker
import test_geometry_tolerance as geometry_tolerance
from test_step_copies import holed_ball_volume


def trimmed_shell(radius=3, reduced=False, twisted_bore=False):
    """The pole-adjacent rear opening that exposed incomplete OCCT meshes."""
    worker.configure_threads(2)
    axis = cq.Vector(0, np.sin(np.radians(55)), np.cos(np.radians(55)))
    sphere = cq.Solid.makeSphere(50, angleDegrees1=-90, angleDegrees2=90)
    lower = sphere.intersect(cq.Solid.makeBox(120, 120, 15, cq.Vector(-60, -60, -40)))
    upper = sphere.rotate((0, 0, 0), (1, 0, 0), -55).intersect(
        cq.Solid.makeBox(120, 120, 85, cq.Vector(-60, -60, -25)))
    upper = upper.cut(cq.Solid.makeCylinder(28.18, 40, axis.multiply(36), axis))
    body = lower.fuse(cq.Solid.makeCylinder(35, 6, cq.Vector(0, 0, -40))).fuse(upper)
    bottom = [face for face in body.Faces()
              if face.geomType() == 'PLANE' and abs(face.Center().z + 40) < .001]
    body = body.hollow(bottom, -2).Solids()[0]
    if not reduced:
        ring = cq.Solid.makeCylinder(34, 2, cq.Vector(0, 0, -40)).cut(
            cq.Solid.makeCylinder(30, 4, cq.Vector(0, 0, -41)))
        body = body.fuse(ring)
    if twisted_bore:
        body = body.fuse(cq.Solid.makeCylinder(35, 16, cq.Vector(0, 0, -40)))
        body = body.fuse(cq.Solid.makeCylinder(43, 1.2, cq.Vector(0, 0, -25.2)))
        profile = cq.Workplane('XY', origin=(0, 0, -40)).moveTo(-1.146108, 0).ellipse(30.069444, 29.742879)
        body = body.cut(profile.twistExtrude(16, 1440, combine=False).val())
    if not reduced:
        body = body.cut(cq.Solid.makeCylinder(22.5, 12, axis.multiply(28), axis))
    slot = cq.Workplane('XY').box(15, 200, 8.5).edges('|Y').fillet(radius).val()
    body = body.cut(slot.translate((0, -100, -19.75))).clean()
    worker.validate_shape(body)
    body._lad_parts = [{'id': 'holder', 'name': 'Holder', 'solidIndices': [0], 'children': None}]
    return body


class PreviewTrimmedSurfaceTests(unittest.TestCase):
    def assert_complete_native_coverage(self, shape, preview):
        points, normals = np.asarray(preview['vertices']), np.asarray(preview['normals'])
        triangles = np.asarray(preview['triangles'])
        face_ids = np.asarray(preview['triangleFaces'])
        self.assertTrue(np.all(np.isfinite(normals)))
        self.assertTrue(np.allclose(np.linalg.norm(normals, axis=1), 1, atol=1e-6))
        offset, face_index, edge_paths = 0, 0, {}
        for solid in worker._shape_entities(shape, 'Solid'):
            edges = worker._shape_entities(solid, 'Edge')
            for face in worker._shape_entities(solid, 'Face'):
                location = TopLoc_Location()
                poly = BRep_Tool.Triangulation_s(face.wrapped, location)
                self.assertIsNotNone(poly, 'Every physical native face needs display triangles.')
                count = poly.NbNodes()
                native = np.asarray([poly.Node(i).Transformed(location.Transformation()).Coord()
                                     for i in range(1, count + 1)])
                np.testing.assert_array_equal(points[offset:offset + count], native)
                owned = triangles[face_ids == face_index]
                self.assertGreater(len(owned), 0)
                local = owned - offset
                self.assertGreater(len(local), 0)
                self.assertTrue(np.all(local >= 0))
                display_count = max(count, int(local.max()) + 1)
                displayed = points[offset:offset + display_count]
                self.assertEqual(len(displayed), display_count)
                self.assertEqual(set(local[local >= count]), set(range(count, display_count)),
                                 'Each appended display vertex must belong to a triangle of this face.')

                # Independently compare lighting and winding to exact surface
                # derivatives, rather than accepting the supplied normals.
                exact = []
                surface = BRepGProp_Face(face.wrapped)
                parameters = [poly.UVNode(node).Coord() for node in range(1, count + 1)]
                if display_count > count:
                    exact_face = BRep_Tool.Surface_s(face.wrapped)
                    projector = GeomAPI_ProjectPointOnSurf()
                    projector.Init(exact_face, *exact_face.Bounds())
                    for position in displayed[count:]:
                        projector.Perform(gp_Pnt(*position))
                        self.assertGreater(projector.NbPoints(), 0)
                        self.assertLessEqual(projector.LowerDistance(), 1e-7)
                        parameters.append(projector.LowerDistanceParameters())
                for node, (u, v) in enumerate(parameters):
                    point, vector = gp_Pnt(), gp_Vec()
                    surface.Normal(u, v, point, vector)
                    actual = normals[offset + node]
                    if vector.Magnitude() > 1e-12:
                        expected = np.asarray(vector.Normalized().Coord())
                        self.assertGreater(np.dot(expected, actual) / np.linalg.norm(actual), 1 - 1e-10)
                    else:
                        self.assertLess(node, count, 'New display vertices must have defined exact normals.')
                        expected = actual
                    exact.append(expected)
                exact = np.asarray(exact)
                corners = displayed[local]
                planes = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
                length = np.linalg.norm(planes, axis=1)
                direction = (planes * exact[local].sum(axis=1)).sum(axis=1)
                self.assertTrue(np.all(direction[length > 1e-12] >= -length[length > 1e-12] * 1e-8))
                self.assertLessEqual(abs(length.sum() / 2 - face.Area()), max(face.Area() * .01, 1e-7),
                                     'Display coverage must retain each analytic face area within tessellation accuracy.')

                # Coincident poles/seams have separate UV nodes. Compare their
                # physical boundaries without rounding or moving coordinates.
                parent = list(range(display_count))

                def root(index):
                    while parent[index] != index:
                        parent[index] = parent[parent[index]]
                        index = parent[index]
                    return index

                for a, b in cKDTree(displayed).query_pairs(1e-12):
                    parent[root(b)] = root(a)

                def edge_key(a, b):
                    return tuple(sorted((root(int(a)), root(int(b)))))

                incidence = Counter()
                for triangle in local:
                    if len({root(int(i)) for i in triangle}) < 3:
                        continue
                    for a, b in zip(triangle, np.roll(triangle, -1)):
                        if root(int(a)) != root(int(b)):
                            incidence[edge_key(a, b)] += 1
                native_boundary = set()
                for edge in worker._shape_entities(face, 'Edge'):
                    edge_index = next(i for i, candidate in enumerate(edges) if edge.isSame(candidate))
                    for native_edge in (edge.wrapped, TopoDS.Edge(edge.wrapped.Reversed())):
                        polygon = BRep_Tool.PolygonOnTriangulation_s(native_edge, poly, location)
                        if polygon is None:
                            continue
                        indices = polygon.Nodes()
                        ids = [indices.Value(i) - 1 for i in range(indices.Lower(), indices.Upper() + 1)]
                        for a, b in zip(ids, ids[1:]):
                            if root(a) != root(b):
                                native_boundary.add(edge_key(a, b))
                        path = [tuple(native[i]) for i in ids]
                        if edge.IsClosed() and path[-1] != path[0]:
                            path.append(path[0])
                        edge_paths.setdefault(edge_index, []).append(path)
                self.assertTrue(all(count <= 2 for count in incidence.values()))
                self.assertTrue(native_boundary <= incidence.keys(), 'A native trim segment disappeared.')
                self.assertTrue({edge for edge, count in incidence.items() if count == 1} <= native_boundary,
                                'A curved face contains an artificial interior crack.')
                offset += display_count
                face_index += 1
        self.assertEqual(offset, len(points))
        for edge_index, edge in enumerate(preview['topology']['edges']):
            if edge.get('seam'):
                self.assertEqual(edge['polyline'], [], 'Seams are not drawn.')
                continue
            displayed = [tuple(point) for point in edge['polyline']]
            self.assertTrue(any(displayed == path or displayed == path[::-1]
                                for path in edge_paths[edge_index]), 'CAD strokes must reuse native boundary nodes.')

    def test_full_three_millimeter_slot_is_complete_at_different_placements_and_scales(self):
        snapshot = geometry_tolerance.GeometryToleranceTests().snapshot
        for label, scale, located in [('original', 1, False), ('half', .5, False),
                                      ('double', 2, False), ('located', 1, True)]:
            with self.subTest(label=label):
                shape = trimmed_shell()
                parts = copy.deepcopy(shape._lad_parts)
                if scale != 1:
                    shape = shape.scale(scale)
                if located:
                    shape = shape.moved(cq.Location((13, -8, 21), (1, 2, 3), 37))
                shape._lad_parts = parts
                before = snapshot(shape)
                preview = worker.make_preview(shape)
                self.assertEqual(snapshot(shape), before, 'Meshing must not alter canonical CAD geometry or identities.')
                self.assertEqual(preview['parts'], parts)
                self.assert_complete_native_coverage(shape, preview)

    def test_one_millimeter_slot_and_reduced_three_millimeter_fixture_remain_complete(self):
        for radius, reduced in [(1, False), (3, True)]:
            with self.subTest(radius=radius, reduced=reduced):
                shape = trimmed_shell(radius, reduced)
                self.assert_complete_native_coverage(shape, worker.make_preview(shape))

    def test_twisted_weight_chamber_bore_has_complete_outward_surface_coverage(self):
        shape = trimmed_shell(twisted_bore=True)
        self.assertTrue(any(face.geomType() == 'BSPLINE' for face in worker._shape_entities(shape, 'Face')))
        snapshot = geometry_tolerance.GeometryToleranceTests().snapshot
        before = snapshot(shape)
        preview = worker.make_preview(shape)
        self.assertEqual(snapshot(shape), before)
        self.assertEqual(preview['parts'], shape._lad_parts)
        self.assert_complete_native_coverage(shape, preview)

    def test_small_relief_in_spherical_shell_retains_complete_outward_coverage(self):
        snapshot = geometry_tolerance.GeometryToleranceTests().snapshot
        for label, scale, located in [('original', 1, False), ('half', .5, False),
                                      ('double', 2, False), ('located', 1, True)]:
            with self.subTest(label=label):
                shape = trimmed_shell(reduced=True)
                parts = copy.deepcopy(shape._lad_parts)
                direction = cq.Vector(0, np.cos(np.radians(15)), -np.sin(np.radians(15)))
                plane = cq.Plane(origin=direction.multiply(8), xDir=(1, 0, 0), normal=direction.multiply(-1))
                relief = cq.Workplane(plane).center(0, 41.1).rect(5, 14.2).extrude(18).val()
                shape = shape.cut(relief)
                if scale != 1:
                    shape = shape.scale(scale)
                if located:
                    shape = shape.moved(cq.Location((13, -8, 21), (1, 2, 3), 37))
                shape._lad_parts = parts
                worker.validate_shape(shape)
                before = snapshot(shape)
                preview = worker.make_preview(shape)
                self.assertEqual(snapshot(shape), before, 'A preview retry must not alter exact geometry or identities.')
                self.assertEqual(preview['parts'], parts)
                self.assert_complete_native_coverage(shape, preview)

    def test_ball_that_needs_several_retries_beside_an_elliptical_hole_is_complete(self):
        # The ball folds at the first settings, and each retry remeshes the hole's extruded side with it.
        ball = cq.Solid.makeSphere(20, angleDegrees1=-90, angleDegrees2=90).cut(
            cq.Solid.makeBox(80, 80, 80, cq.Vector(-40, -40, -96)))
        shape = ball.cut(cq.Workplane('YZ').center(-4, 10).ellipse(4, 2).extrude(40).val())
        self.assertIn('EXTRUSION', [face.geomType() for face in shape.Faces()])
        self.assert_complete_native_coverage(shape, worker.make_preview(shape))

    def assert_encloses(self, preview, volume, tolerance):
        """The triangles close, and enclose `volume` as nearly as facets within `tolerance` of its surface can."""
        points, triangles = np.asarray(preview['vertices']), np.asarray(preview['triangles'])
        _, nodes = np.unique(points, axis=0, return_inverse=True)
        cells = nodes.reshape(-1)[triangles]
        cells = cells[(cells != np.roll(cells, 1, axis=1)).all(axis=1)]
        directed = Counter(map(tuple, np.stack((cells, np.roll(cells, -1, axis=1)), axis=-1).reshape(-1, 2).tolist()))
        self.assertTrue(all(count == directed[b, a] for (a, b), count in directed.items()), 'The preview has a crack.')
        corners = points[triangles]
        planes = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
        self.assertAlmostEqual((corners[:, 0] * planes).sum() / 6, volume,
                               delta=tolerance * np.linalg.norm(planes, axis=1).sum() / 2)

    def test_ball_and_cone_cut_beside_their_pole_are_complete(self):
        # At every native setting a few facets beside the pole face inward.
        def half(solid, cut):
            return solid.cut(cq.Solid.makeBox(100, 100, 100, cq.Vector(cut, -50, -50)))

        radius, cut = 20, .1
        ball = half(cq.Solid.makeSphere(radius, angleDegrees1=-90, angleDegrees2=90), cut)
        preview = worker.make_preview(ball)
        self.assert_complete_native_coverage(ball, preview)
        # A cap of height h of a ball of radius r holds pi h^2 (3r - h) / 3.
        height = radius + cut
        self.assert_encloses(preview, math.pi * height ** 2 * (3 * radius - height) / 3, .06)
        points = np.asarray(preview['vertices'])
        self.assertLess(np.abs(np.linalg.norm(points[points[:, 0] < cut - 1e-9], axis=1) - radius).max(), 1e-9)

        base, height, cut = 10, 20, .02
        cone = half(cq.Solid.makeCone(base, 0, height), cut)
        preview = worker.make_preview(cone)
        self.assert_complete_native_coverage(cone, preview)
        points = np.asarray(preview['vertices'])
        side = points[(points[:, 0] < cut - 1e-9) & (points[:, 2] > 1e-9)]
        self.assertLess(np.abs(np.hypot(side[:, 0], side[:, 1]) - base * (1 - side[:, 2] / height)).max(), 1e-9)

    def test_text_engraved_over_the_pole_of_a_ball_is_complete(self):
        ball = cq.Workplane('XY').sphere(20).cut(cq.Workplane('XY', origin=(0, 0, 18)).text('LAD', 8, 10)).val()
        self.assert_encloses(worker.make_preview(ball), ball.Volume(), .06)

    def test_ball_whose_hole_touches_the_rim_of_its_flat_is_complete(self):
        # The flat's two outlines meet in one point, where the chords of their
        # edges cross. The wedge between the hole and the ball is still solid.
        radius, cut = 20, 16
        rim = math.sqrt(radius ** 2 - cut ** 2)
        for a, b, gap, turn in [(3, 4, 1e-9, 0), (3, 4, 1e-7, 0), (3, 4, -1e-7, 0), (5, 2.5, 0, 30), (3, 3, 1e-7, 0)]:
            with self.subTest(a=a, b=b, gap=gap, turn=turn):
                middle = rim - a + gap
                hole = cq.Workplane().center(middle, 0)
                hole = (hole.circle(a) if a == b else hole.ellipse(a, b)).extrude(100, both=True).val()
                shape = cq.Solid.makeSphere(radius, angleDegrees1=-90, angleDegrees2=90).cut(
                    hole.rotate((0, 0, 0), (0, 0, 1), turn)).cut(
                    cq.Solid.makeBox(80, 80, 80, cq.Vector(-40, -40, -80 - cut)))
                preview = worker.make_preview(shape)
                self.assert_complete_native_coverage(shape, preview)
                self.assert_encloses(preview, holed_ball_volume(radius, cut, middle, a, b), .06)

    def test_edges_that_touch_get_no_more_nodes_than_they_need(self):
        # Healing by the native mesher gave these edges ten times the nodes.
        plate = cq.Workplane().box(60, 40, 5)
        apart, touching = (len(worker.make_preview(plate.cut(
            cq.Workplane().center(24 + gap, 3).ellipse(6, 9).extrude(10, both=True)).val())["triangles"])
            for gap in (-.01, 1e-7))
        self.assertLess(touching, 10 * apart)

    def test_a_hole_that_touches_the_side_along_a_line_is_refused_by_name(self):
        plate = cq.Workplane().box(60, 40, 5)
        for hole in [cq.Workplane().center(24, 3).circle(6).extrude(10),
                     # The native mesher does not finish on this one's side.
                     cq.Workplane().center(24 - 1e-7, 3).ellipse(6, 9).extrude(10, both=True)]:
            with self.assertRaisesRegex(worker.ModelError,
                                        r"touches itself along a line near \[30, 3, [-\d.]+\] mm.*leave a wall"):
                worker.make_preview(plate.cut(hole).val())

    def test_egg_crate_plate_keeps_only_folds_too_narrow_to_see(self):
        # Steep waves in both directions leave slivers that fold at every
        # native setting and however often they are split.
        size, wave, height, thickness, steps = 60, 30, 9, 2, 24
        poles = TColgp_Array2OfPnt(1, steps + 1, 1, steps + 1)
        for i in range(steps + 1):
            for j in range(steps + 1):
                x, y = size * i / steps, size * j / steps
                poles.SetValue(i + 1, j + 1, gp_Pnt(
                    x, y, height * math.sin(2 * math.pi * x / wave) * math.sin(2 * math.pi * y / wave)))
        surface = GeomAPI_PointsToBSplineSurface()
        surface.Interpolate(poles)
        plate = cq.Shape.cast(BRepPrimAPI_MakePrism(BRepBuilderAPI_MakeFace(surface.Surface(), 1e-6).Face(),
                                                    gp_Vec(0, 0, -thickness)).Shape())
        preview = worker.make_preview(plate)
        # Every vertical line through the plate meets it over `thickness`.
        self.assert_encloses(preview, size * size * thickness, .01)
        points, normals = np.asarray(preview['vertices']), np.asarray(preview['normals'])
        triangles = np.asarray(preview['triangles'])
        corners = points[triangles]
        planes = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
        areas = np.linalg.norm(planes, axis=1)
        inward = (areas > 1e-9) & ((planes * normals[triangles].sum(axis=1)).sum(axis=1) < 0)
        longest = np.linalg.norm(corners - np.roll(corners, 1, axis=1), axis=2).max(axis=1)
        deflection = math.dist(points.min(axis=0), points.max(axis=0)) / 1000
        self.assertLess((areas[inward] / longest[inward]).max(initial=0), deflection)
        self.assertLess(areas[inward].sum(), areas.sum() / 1000)

    def test_inward_native_candidates_fail_with_a_scoped_face_diagnostic(self):
        shape = cq.Solid.makeBox(2, 3, 4)

        def poisoned(mesher):
            def mesh(native, parameters):
                # Every native candidate is wound against its exact surface normals.
                result = mesher(native, parameters)
                for face in worker._shape_entities(cq.Shape.cast(native), 'Face'):
                    poly = BRep_Tool.Triangulation_s(face.wrapped, TopLoc_Location())
                    for index in range(1, poly.NbTriangles() + 1):
                        a, b, c = poly.Triangle(index).Get()
                        poly.SetTriangle(index, Poly_Triangle(a, c, b))
                return result
            return mesh

        with (mock.patch.object(worker_mesh, 'BRepMesh_IncrementalMesh',
                                side_effect=poisoned(worker_mesh.BRepMesh_IncrementalMesh)) as candidates,
              mock.patch.object(worker, '_PreviewNativeMesh', side_effect=poisoned(worker._PreviewNativeMesh))):
            with self.assertRaises(worker.ModelError) as caught:
                worker.make_preview(shape)
        self.assertGreater(candidates.call_count, 1, 'A failed display candidate must permit a bounded native retry.')
        self.assertEqual(caught.exception.diagnostic['stage'], 'preview_meshing')
        self.assertEqual(caught.exception.diagnostic['geometryScope'], 'native_candidate')
        self.assertEqual(caught.exception.diagnostic['feature'],
                         {'kind': 'face', 'solidIndex': 0, 'localIndex': 0})
        self.assertIn('face', str(caught.exception))
        self.assertIn('inward surface triangles', str(caught.exception))


if __name__ == '__main__':
    unittest.main()
