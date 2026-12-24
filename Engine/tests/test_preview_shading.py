"""Check preview shading against an exact surface at rasterized positions."""
from collections import Counter
from itertools import combinations
from pathlib import Path
import sys
import unittest
from unittest import mock

import cadquery as cq
import numpy as np
from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeEdge, BRepBuilderAPI_MakeFace
from OCP.Geom import Geom_BezierCurve, Geom_BezierSurface
from OCP.Poly import Poly_Triangle, Poly_Triangulation
from OCP.TColgp import TColgp_Array1OfPnt, TColgp_Array2OfPnt
from OCP.TopLoc import TopLoc_Location
from OCP.gp import gp_Pnt, gp_Pnt2d

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker


LENGTH = 6
WIDTH = 18
HEIGHT = 4
RISE = 0.4
DEGREE = 14


class PreviewShadingTests(unittest.TestCase):
    @staticmethod
    def assembly():
        # The Bézier poles produce a straight-to-curved transition with
        # exact height z = HEIGHT + RISE * (x / LENGTH) ** DEGREE.
        poles = TColgp_Array1OfPnt(1, DEGREE + 1)
        for index in range(DEGREE + 1):
            height = HEIGHT + (RISE if index == DEGREE else 0)
            poles.SetValue(index + 1, gp_Pnt(LENGTH * index / DEGREE, 0, height))
        bend = cq.Edge(BRepBuilderAPI_MakeEdge(Geom_BezierCurve(poles)).Edge())
        corners = [(LENGTH, 0, HEIGHT + RISE), (LENGTH, 0, 0), (0, 0, 0), (0, 0, HEIGHT)]
        sides = [cq.Edge.makeLine(cq.Vector(*start), cq.Vector(*end))
                 for start, end in zip(corners, corners[1:])]
        wire = cq.Wire.assembleEdges([bend, *sides])
        part = cq.Solid.extrudeLinear(wire, [], cq.Vector(0, WIDTH, 0)).toNURBS()
        # The assembly's diagonal sets the positional display tolerance.
        distant = cq.Solid.makeBox(1, 1, 1).translate((90, 0, 0))
        return cq.Compound.makeCompound([part, distant])

    @staticmethod
    def exact_normals(x):
        slope = RISE * DEGREE / LENGTH * (x / LENGTH) ** (DEGREE - 1)
        normals = np.stack((-slope, np.zeros_like(slope), np.ones_like(slope)), axis=-1)
        return normals / np.linalg.norm(normals, axis=-1, keepdims=True)

    @staticmethod
    def triangles_of_face(preview, face_index):
        return np.asarray(preview['triangles'])[np.asarray(preview['triangleFaces']) == face_index]

    def bend_shading_error(self, preview, triangles):
        # Sample more than the centroids and midpoints and evaluate the exact
        # tangent at the triangle's physical x coordinate, independently of UV.
        weights = np.asarray([[a / 8, b / 8, (8 - a - b) / 8]
                              for a in range(9) for b in range(9 - a)])
        xyz = weights @ np.asarray(preview['vertices'])[triangles]
        normals = weights @ np.asarray(preview['normals'])[triangles]
        normals /= np.linalg.norm(normals, axis=-1, keepdims=True)
        x, y, _ = xyz.transpose(2, 0, 1)
        bend_interior = ((0.4 * LENGTH < x) & (x < 0.98 * LENGTH)
                         & (0.15 * WIDTH < y) & (y < 0.85 * WIDTH))
        cosines = np.sum(normals * self.exact_normals(x), axis=-1)
        return np.degrees(np.arccos(np.clip(cosines[bend_interior], -1, 1))).max()

    def boundary_segments(self, preview, triangles):
        incidence = Counter(tuple(sorted(edge)) for a, b, c in triangles
                            for edge in ((a, b), (b, c), (c, a)))
        self.assertTrue(all(count <= 2 for count in incidence.values()))
        points = preview['vertices']
        return {tuple(sorted((tuple(points[a]), tuple(points[b]))))
                for (a, b), count in incidence.items() if count == 1}

    def test_refines_lighting_at_the_bend_and_preserves_exact_geometry_and_trim(self):
        with mock.patch.object(worker, '_refine_preview_shading', lambda mesh, tolerance: None):
            baseline = worker.make_preview(self.assembly())
        refined = worker.make_preview(self.assembly())
        for key in ('bounds', 'volume', 'area', 'solids', 'faces', 'topology'):
            self.assertEqual(refined[key], baseline[key], key)
        for key in ('edges', 'edgeSolids', 'edgeFeatures'):
            self.assertEqual(refined[key].tolist(), baseline[key].tolist(), key)

        faces = baseline['topology']['faces']
        bend = max(range(len(faces)), key=lambda index: faces[index]['center'][2])
        self.assertEqual(faces[bend]['type'], 'BSPLINE')
        baseline_triangles = self.triangles_of_face(baseline, bend)
        refined_triangles = self.triangles_of_face(refined, bend)
        self.assertGreater(len(refined_triangles), len(baseline_triangles))
        baseline_error = self.bend_shading_error(baseline, baseline_triangles)
        self.assertGreater(baseline_error, 3, 'The fixture must expose an interior shading error.')
        self.assertLess(self.bend_shading_error(refined, refined_triangles), 0.5 * baseline_error)
        self.assertEqual(self.boundary_segments(refined, refined_triangles),
                         self.boundary_segments(baseline, baseline_triangles))

        normals = np.asarray(refined['normals'])
        self.assertTrue(np.isfinite(normals).all())
        np.testing.assert_allclose(np.linalg.norm(normals, axis=1), 1, rtol=0, atol=1e-7)
        indices = np.unique(refined_triangles)
        x, _, z = np.asarray(refined['vertices'])[indices].T
        np.testing.assert_allclose(z, HEIGHT + RISE * (x / LENGTH) ** DEGREE, rtol=0, atol=1e-9)
        np.testing.assert_allclose(normals[indices], self.exact_normals(x), rtol=0, atol=1e-7)

    @staticmethod
    def ring(radius, z):
        """A closed spline through twelve points on a circle."""
        angles = np.radians(np.arange(0, 360, 30))
        return cq.Edge.makeSpline([cq.Vector(radius * x, radius * y, z)
                                   for x, y in zip(np.cos(angles), np.sin(angles))], periodic=True)

    def funnel(self, bottom, top, height, wall=0):
        """A loft between two rings, whose sections are rings as well."""
        def body(inset):
            return cq.Solid.makeLoft([cq.Wire.assembleEdges([self.ring(*section)])
                                      for section in ((bottom - inset, 0), (top - inset, height))])
        return body(0).cut(body(wall)) if wall else body(0)

    def test_walls_between_rings_of_different_size_follow_the_surface(self):
        # The radius of a ring by angle, relative to its circle.
        x, y = np.asarray([point.toTuple()[:2] for point in self.ring(1, 0).positions(np.linspace(0, 1, 20_001))]).T
        angles, order = np.unique(np.arctan2(y, x), return_index=True)
        relative = np.hypot(x, y)[order]
        # On these sheared surfaces, cells reach far around the wall. The
        # last one also needs chords split that no other diagonal replaces.
        for bottom, top, height, wall in ((12, 28, 30, 2), (12, 28, 60, 0), (6, 14, 30, 0)):
            with self.subTest(bottom=bottom, top=top, height=height):
                with mock.patch.object(worker, '_refine_preview_shading', lambda mesh, tolerance: None):
                    baseline = worker.make_preview(self.funnel(bottom, top, height, wall))
                preview = worker.make_preview(self.funnel(bottom, top, height, wall))
                tolerance = worker._preview_deflection(np.hypot(height, 2 * np.sqrt(2) * top))

                def deviations(preview):
                    weights = np.asarray([[a / 8, b / 8, (8 - a - b) / 8] for a in range(9) for b in range(9 - a)])
                    points = weights @ preview['vertices'][preview['triangles']]
                    points = points[np.ptp(points[..., 2], axis=1) > 1e-6]  # Not the flat ends.
                    shape = np.interp(np.arctan2(points[..., 1], points[..., 0]), angles, relative, period=2 * np.pi)
                    radii = bottom + (top - bottom) * points[..., 2] / height
                    across = np.linalg.norm(points[..., :2], axis=-1)
                    return np.minimum(np.abs(across - radii * shape), np.abs(across - (radii - wall) * shape)) * (
                        height / np.hypot(height, top - bottom))

                self.assertGreater(deviations(baseline).max(), 5 * tolerance)
                self.assertLess(deviations(preview).max(), 1.02 * tolerance)
                self.assertLess(len(preview['triangles']), 1.02 * len(baseline['triangles']))
                # Neighboring faces keep their common points.
                np.testing.assert_array_equal(preview['edges'], baseline['edges'])
                for face in range(preview['faces']):
                    self.assertEqual(self.boundary_segments(preview, self.triangles_of_face(preview, face)),
                                     self.boundary_segments(baseline, self.triangles_of_face(baseline, face)))
                normals = worker._preview_cell_orientation(preview['vertices'], preview['normals'],
                                                           preview['triangles'])[0]
                self.assertGreater(normals.min(), 0.9)

    def test_only_a_side_further_than_the_tolerance_from_the_surface_strays(self):
        # A cell on a cylinder of radius 10 about z, 0.4 rad wide.
        def on_cylinder(angle, z):
            return [10 * np.cos(angle), 10 * np.sin(angle), z, np.cos(angle), np.sin(angle), 0]

        corners = np.asarray([on_cylinder(0, 0), on_cylinder(0.4, 0), on_cylinder(0.4, 5)])[None]
        samples = np.asarray([on_cylinder(0.8 / 3, 5 / 3), on_cylinder(0.2, 0), on_cylinder(0.4, 2.5),
                              on_cylinder(0.2, 2.5)])[None]
        xyz, normals = corners[..., :3], corners[..., 3:]
        sagitta = 10 * (1 - np.cos(0.2))
        plain, strays = worker._preview_shading_scores(xyz, normals, samples, 1.01 * sagitta)
        self.assertFalse(strays.any())
        np.testing.assert_allclose(plain[0, 1:], 1, atol=1e-12)  # The shading is exact there.
        scores, strays = worker._preview_shading_scores(xyz, normals, samples, sagitta / 1.01)
        self.assertEqual(strays.tolist(), [[True, False, True]])
        self.assertEqual(scores[0, [0, 2]].tolist(), plain[0, [0, 2]].tolist())
        np.testing.assert_allclose(scores[0, [1, 3]], np.cos(np.radians(1.01)), atol=1e-12)
        # Beside the chord on the surface is not away from it.
        samples[0, 2] = on_cylinder(0.41, 2.5)
        self.assertFalse(worker._preview_shading_scores(xyz, normals, samples, 0.02)[1][0, 1])

    def test_refinement_ends_beside_an_outline_that_strays(self):
        shape = self.funnel(12, 28, 30)
        solids = worker._shape_entities(shape, 'Solid')
        chunk, = (chunk for chunk in worker._preview_mesh(shape, solids, 0.08)[0]
                  if np.ptp(chunk.points[:, 2]) > 1)
        # The outline's chords, which never split, stray twenty times this tolerance.
        results = []
        for passes in (40, 80):
            with mock.patch.object(worker, 'MAX_PREVIEW_SHADING_PASSES', passes):
                (refined,), _, _ = worker._refine_preview_shading_faces([chunk], 0.004, 10 ** 6, 10 ** 5, 10 ** 4)
            results.append(refined)
        self.assertGreater(len(results[0].points), len(chunk.points))
        self.assertLess(len(results[0].points), 1.2 * len(chunk.points))
        np.testing.assert_array_equal(results[0].triangles, results[1].triangles)

    def test_a_straying_edge_splits_though_others_of_its_face_fold(self):
        # Four strips between parallel chords, each cut by a diagonal, and a separate pair of cells.
        uv = [(x, .1 * level) for level in range(5) for x in (0, 2)] + [(5, 0), (7, 0), (6, 1), (6, -1)]
        cells, owners = [(10, 11, 12), (11, 10, 13)], {(10, 11): [0, 1]}
        for level in range(0, 8, 2):
            cells += [(level, level + 1, level + 3), (level, level + 3, level + 2)]
        for index, cell in enumerate(cells[2:], 2):
            for edge in zip(cell, cell[1:] + cell[:1]):
                owners.setdefault(tuple(sorted(edge)), []).append(index)
        uv = np.asarray(uv, dtype=float)
        xyz, normals = np.column_stack((uv, np.zeros(len(uv)))), np.tile((0., 0, 1), (len(uv), 1))
        # Every edge inside the strips moves past the next one, which moves
        # as well, but the last one past the outline: without its split the
        # one before it folds, and so on.
        proposed = {edge: (1, uv[list(edge)].mean(axis=0)[1] + .06, 0, 0, 0, 1)
                    for edge, sharing in owners.items() if len(sharing) == 2 and edge != (10, 11)}
        self.assertEqual(len(proposed), 7)
        proposed[10, 11] = (6, 0, 0, 0, 0, 1)
        arguments = (xyz, normals, uv, np.asarray(cells), proposed, owners, np.ones(10), np.zeros(10, dtype=int))
        self.assertEqual(worker._preview_shading_split(*arguments), (None, {0}))
        result, unchanged = worker._preview_shading_split(*arguments, straying=set(proposed))
        self.assertEqual(unchanged, set())
        np.testing.assert_array_equal(result[0][len(xyz):], [(6, 0, 0)])
        self.assertEqual(result[4].tolist(), [False, False] + 8 * [True])

    def test_exhausted_shading_budget_retains_the_original_preview(self):
        with mock.patch.object(worker, '_refine_preview_shading', lambda mesh, tolerance: None):
            baseline = worker.make_preview(self.assembly())
        with mock.patch.object(worker, 'MAX_PREVIEW_SHADING_SAMPLES', 0):
            exhausted = worker.make_preview(self.assembly())
        self.assertEqual(exhausted.keys(), baseline.keys())
        for key, value in baseline.items():
            if isinstance(value, np.ndarray):
                self.assertEqual(exhausted[key].tolist(), value.tolist(), key)
            else:
                self.assertEqual(exhausted[key], value, key)

    def test_cells_selecting_at_once_choose_the_edges_selecting_one_by_one_would(self):
        rng = np.random.default_rng(7)
        for trial in range(200):
            count = int(rng.integers(1, 40))
            keys = np.sort(rng.integers(0, 12, size=(count, 3, 2)), axis=-1)
            codes = keys[..., 0] * 100 + keys[..., 1]
            # Every cell sees an edge's cells, sample, score and length alike.
            adjacent = rng.integers(0, 50, size=(1200, 2))[codes]
            eligible, near = (rng.random(1200) < 0.7)[codes], (rng.random(1200) < 0.6)[codes]
            # Coarse values tie scores and lengths.
            dots = np.concatenate((np.round(rng.uniform(0.98, 1.0, size=(count, 1)), 3),
                                   np.round(rng.uniform(0.98, 1.0, size=1200), 3)[codes]), axis=1)
            squared = rng.integers(1, 4, size=1200).astype(float)[codes]
            samples = np.concatenate((rng.random((count, 1, 6)), rng.random((1200, 6))[codes]), axis=1)
            projected = {key: None if rng.random() < 0.3 else (rng.random(6), float(rng.uniform(0.98, 1.0)),
                                                                 rng.random(2))
                         for key in map(tuple, keys.reshape(-1, 2).tolist())}
            for nodes_left in (1, 2, 3, 5, 8, 1000):
                results = []
                for at_once in (None, 0):
                    calls = []

                    def project(key, cells):
                        calls.append((key, cells))
                        return projected[key]
                    selected, owners, parameters = worker._preview_shading_select(
                        keys, codes, adjacent, eligible, near, dots, squared, samples, nodes_left, project, at_once)
                    results.append(([(key, value.tolist()) for key, value in selected.items()],
                                     {key: owners[key] for key in selected},
                                     {key: value.tolist() for key, value in parameters.items()}, calls))
                self.assertEqual(results[0], results[1], (trial, nodes_left))

    def test_block_samples_match_samples_read_one_by_one(self):
        from OCP.gp import gp_Pnt, gp_Vec

        def sample(u, v, point, vector):
            if u in (0.0, 1023.0, 1024.0, 2047.0, 2500.0):
                raise RuntimeError("singular")
            point.SetCoord(u, v, u * v)
            vector.SetCoord(v, -u, 1 / (1 + u))
        parameters = np.column_stack((np.arange(2600.0), np.linspace(-3.0, 7.0, 2600)))
        expected = []
        for u, v in parameters.tolist():
            point, vector = gp_Pnt(), gp_Vec()
            try:
                sample(u, v, point, vector)
            except RuntimeError:
                expected.append([np.nan] * 7)
                continue
            expected.append([*point.Coord(), *vector.Coord(), vector.Magnitude()])
        np.testing.assert_array_equal(worker._preview_surface_samples(sample, parameters), expected)
        self.assertEqual(worker._preview_surface_samples(sample, np.empty((0, 2))).shape, (0, 7))

    def test_cell_splits_match_single_triangle_splits(self):
        # The center cell meets every combination of marked sides and starts.
        cells = np.asarray([(0, 1, 2), (1, 0, 3), (2, 1, 4), (0, 2, 5)])
        edges = sorted({tuple(sorted(pair)) for cell in cells.tolist() for pair in zip(cell, cell[1:] + cell[:1])})
        for count in range(1, len(edges) + 1):
            for marked in combinations(edges, count):
                midpoints = {key: 6 + offset for offset, key in enumerate(marked)}
                expected = [worker._preview_split_triangle(cell, midpoints) for cell in cells.tolist()]
                children, sizes = worker._preview_split_cells(cells, np.asarray(marked), 6)
                self.assertEqual(children.tolist(), [list(child) for group in expected for child in group])
                self.assertEqual(sizes.tolist(), [len(group) for group in expected])

    def test_folded_child_does_not_discard_an_independent_safe_split(self):
        uv = np.asarray([(0, 0), (2, 0), (1, 0.01), (1, -0.01),
                         (5, 0), (7, 0), (6, 0.01), (6, -0.01)])
        xyz = np.column_stack((uv, np.zeros(len(uv))))
        normals = np.tile((0, 0, 1), (len(uv), 1))
        cells = np.asarray([(0, 1, 2), (1, 0, 3), (4, 5, 6), (5, 4, 7)])
        owners = {(0, 1): [0, 1], (4, 5): [2, 3]}
        # Both midpoint projections are near their chords. Only the first
        # crosses the opposite vertex of its narrow upper triangle in XYZ.
        proposed = {(0, 1): (1, 0.02, 0, 0, 0, 1), (4, 5): (6, 0, 0, 0, 0, 1)}
        result, unchanged = worker._preview_shading_split(xyz, normals, uv, cells, proposed, owners, np.ones(4),
                                                          np.zeros(4, dtype=np.int64))
        self.assertIsNotNone(result)
        self.assertEqual(unchanged, set())
        positions, directions, parameters, triangles, kept, parents, faces = result
        self.assertEqual(kept.tolist(), [True, True, False, False])
        self.assertEqual(parents.tolist(), [2, 2, 3, 3])
        self.assertEqual(faces.tolist(), [0])
        np.testing.assert_array_equal(triangles[:2], cells[kept])
        np.testing.assert_array_equal(positions, np.vstack((xyz, (6, 0, 0))))
        np.testing.assert_array_equal(directions, np.vstack((normals, (0, 0, 1))))
        np.testing.assert_array_equal(parameters, np.vstack((uv, (6, 0))))
        self.assertCountEqual([tuple(cell) for cell in triangles],
                              [(0, 1, 2), (1, 0, 3), (4, 8, 6), (8, 5, 6), (5, 8, 7), (8, 4, 7)])
        self.assertEqual(self.boundary_segments({'vertices': positions}, triangles),
                         self.boundary_segments({'vertices': xyz}, cells))

    def test_folded_child_is_retried_at_a_projected_physical_midpoint(self):
        uv = np.asarray([(0, 0), (2, 0), (1, .01), (1, -.01)])
        xyz = np.column_stack((uv, np.zeros(len(uv))))
        normals = np.tile((0, 0, 1), (len(uv), 1))
        cells = np.asarray([(0, 1, 2), (1, 0, 3)])
        owners = {(0, 1): [0, 1]}
        # A small displacement from the chord can fold the narrow child.
        proposed = {(0, 1): (1, .02, 0, 0, 0, 1)}
        signs, faces = np.ones(2), np.zeros(2, dtype=np.int64)
        self.assertEqual(worker._preview_shading_split(xyz, normals, uv, cells, proposed, owners, signs, faces),
                         (None, {0}))

        projected_xyz, projected_uv = (1, 0, 0), (.9, .001)
        project = mock.Mock(return_value=((*projected_xyz, 0, 0, 1), .99, projected_uv))
        result, unchanged = worker._preview_shading_split(xyz, normals, uv, cells, proposed, owners, signs, faces,
                                                          project=project)
        project.assert_called_once_with((0, 1), [0, 1])
        self.assertIsNotNone(result)
        self.assertEqual(unchanged, set())
        positions, directions, parameters, triangles, kept, _, _ = result
        self.assertEqual(kept.tolist(), [False, False])
        np.testing.assert_array_equal(positions, np.vstack((xyz, projected_xyz)))
        np.testing.assert_array_equal(directions, np.vstack((normals, (0, 0, 1))))
        np.testing.assert_array_equal(parameters, np.vstack((uv, projected_uv)))
        self.assertCountEqual([tuple(cell) for cell in triangles],
                              [(0, 4, 2), (4, 1, 2), (1, 4, 3), (4, 0, 3)])
        self.assertEqual(self.boundary_segments({'vertices': positions}, triangles),
                         self.boundary_segments({'vertices': xyz}, cells))

    def test_refines_shared_edge_when_only_the_physical_midpoint_is_close_to_the_surface(self):
        # x = 0.2u + 3.8u³, y = v, z = 0.56u(1−u). Changing u by half
        # reaches the highest bulge at x = .575, far from the physical midpoint.
        poles = TColgp_Array2OfPnt(1, 4, 1, 2)
        x_poles = (0, .2 / 3, .4 / 3, 4)
        z_poles = (0, .56 / 3, .56 / 3, 0)
        for index, (x, z) in enumerate(zip(x_poles, z_poles), 1):
            poles.SetValue(index, 1, gp_Pnt(x, 0, z))
            poles.SetValue(index, 2, gp_Pnt(x, 1, z))
        surface = Geom_BezierSurface(poles)
        face = cq.Face(BRepBuilderAPI_MakeFace(surface, 1e-9).Face())
        location = TopLoc_Location()
        poly = Poly_Triangulation(4, 2, True)
        parameters = np.asarray([(0, .5), (1, .5), (.785, 1), (.785, 0)])
        cells = [[0, 1, 2], [1, 0, 3]]
        for index, (u, v) in enumerate(parameters, 1):
            poly.SetNode(index, surface.Value(u, v))
            poly.SetUVNode(index, gp_Pnt2d(u, v))
        for index, cell in enumerate(cells, 1):
            poly.SetTriangle(index, Poly_Triangle(*(node + 1 for node in cell)))
        positions = [list(poly.Node(index).Coord()) for index in range(1, 5)]
        normals = worker._preview_face_normals(face.wrapped, poly, location)
        chunk = worker._PreviewFace(face.wrapped, [], poly, location, np.asarray(positions), normals, np.asarray(cells))
        midpoint = np.mean(positions[:2], axis=0)
        tolerance = .1
        self.assertGreater(surface.Value(.5, .5).Z(), tolerance)

        # The other diagonal would show this surface as well.
        with mock.patch.multiple(worker, MAX_PREVIEW_SHADING_PASSES=1, MAX_PREVIEW_SHADING_TURNS=0):
            unrefined = worker._refine_preview_shading_faces([chunk], tolerance, 64, 8, 0)[0][0]
            refined = worker._refine_preview_shading_faces([chunk], tolerance, 64, 8, 8)[0][0]
        self.assertIs(unrefined, chunk)
        self.assertEqual(len(refined.points), 5)
        self.assertEqual(refined.points[:4].tolist(), positions)
        self.assertEqual(refined.normals[:4].tolist(), normals.tolist())
        position = refined.points[-1]
        self.assertLess(np.linalg.norm(position - midpoint), tolerance)

        u, v = worker._preview_shading_project_midpoint(surface, parameters[cells].reshape(-1, 2),
                                                        midpoint, tolerance)
        self.assertGreater(u, .75)
        self.assertAlmostEqual(v, .5)
        np.testing.assert_allclose(position, surface.Value(u, v).Coord(), rtol=0, atol=1e-9)
        exact_direction = np.asarray((-.56 * (1 - 2 * u), 0, .2 + 11.4 * u ** 2))
        exact_direction /= np.linalg.norm(exact_direction)
        np.testing.assert_allclose(refined.normals[-1], exact_direction, rtol=0, atol=1e-9)
        self.assertEqual(len(refined.triangles), 4)
        self.assertEqual(self.boundary_segments({'vertices': refined.points}, refined.triangles),
                         self.boundary_segments({'vertices': positions}, cells))

    def test_faces_refined_together_match_faces_refined_alone(self):
        parts = [self.assembly().translate((0, 40 * index, 0)) for index in range(3)]
        shape = cq.Compound.makeCompound(parts)
        solids = worker._shape_entities(shape, 'Solid')
        tolerance = 0.12
        mesh = worker._preview_mesh(shape, solids, tolerance)
        chunks = [chunk for solid in mesh for chunk in solid if len(chunk.triangles) > 8]
        self.assertGreater(len(chunks), 6)
        alone = [worker._refine_preview_shading_faces([chunk], tolerance, 64_000, 8_192, 512)[0][0]
                 for chunk in chunks]
        together = worker._refine_preview_shading_faces(chunks, tolerance, 64_000, 8_192, 512)[0]
        self.assertGreater(sum(refined is not chunk for refined, chunk in zip(alone, chunks)), 2)
        for chunk, single, joint in zip(chunks, alone, together):
            if single is chunk:
                self.assertIs(joint, chunk)
                continue
            for key in ('points', 'normals', 'triangles', 'uv'):
                np.testing.assert_array_equal(getattr(joint, key), getattr(single, key), key)

    def test_a_folding_face_keeps_its_cells_while_another_splits(self):
        uv = np.asarray([(0, 0), (2, 0), (1, .01), (1, -.01), (5, 0), (7, 0), (6, .01), (6, -.01)])
        xyz = np.column_stack((uv, np.zeros(len(uv))))
        normals = np.tile((0, 0, 1), (len(uv), 1))
        cells = np.asarray([(0, 1, 2), (1, 0, 3), (4, 5, 6), (5, 4, 7)])
        owners = {(0, 1): [0, 1], (4, 5): [2, 3]}
        proposed = {(0, 1): (1, .02, 0, 0, 0, 1), (4, 5): (6, 0, 0, 0, 0, 1)}
        result, unchanged = worker._preview_shading_split(xyz, normals, uv, cells, proposed, owners, np.ones(4),
                                                          np.asarray([0, 0, 1, 1]))
        self.assertEqual(unchanged, {0})
        positions, _, _, triangles, kept, parents, faces = result
        self.assertEqual(kept.tolist(), [True, True, False, False])
        self.assertEqual(faces.tolist(), [1])
        np.testing.assert_array_equal(positions, np.vstack((xyz, (6, 0, 0))))
        np.testing.assert_array_equal(triangles[:2], cells[:2])

    def test_single_span_bases_are_bernstein_polynomials(self):
        rng = np.random.default_rng(5)
        for degree in range(1, 15):
            knots = np.repeat([-1.5, 2.5], degree + 1)
            # Parameters beyond the span extend its polynomials.
            parameters = rng.uniform(-2, 3, 200)
            bernstein = worker._preview_spline_local_basis(knots, degree, parameters)
            triangle = worker._preview_spline_local_basis(knots, degree, parameters,
                                                          np.full(len(parameters), degree))
            np.testing.assert_array_equal(bernstein[0], triangle[0])
            for computed, expected in zip(bernstein[1:], triangle[1:]):
                np.testing.assert_allclose(computed, expected, rtol=1e-11, atol=1e-11 * np.abs(expected).max())

    def test_spline_samples_match_native_evaluation(self):
        from OCP.BRepAdaptor import BRepAdaptor_Surface
        from OCP.BRepGProp import BRepGProp_Face
        from OCP.BRepTools import BRepTools
        from OCP.TopAbs import TopAbs_Orientation
        from OCP.TopoDS import TopoDS
        from OCP.gp import gp_Vec
        rng = np.random.default_rng(3)
        # Rational and periodic surfaces, a degree 14 bend, located and
        # reversed faces.
        shape = cq.Solid.makeTorus(5, 2).fuse(cq.Solid.makeSphere(3).translate((0, 0, 4))).toNURBS()
        shape = cq.Compound.makeCompound([shape, self.assembly().translate((0, 0, -20))])
        shape = shape.rotate((0, 0, 0), (1, 1, 0), 30).translate((2, -1, 3))
        faces = [face.wrapped for face in shape.Faces()]
        faces += [TopoDS.Face_s(face.Reversed()) for face in faces]
        samplers = worker._preview_spline_samplers([BRepAdaptor_Surface(face, False) for face in faces])
        checked, dense, rows = 0, 0, []
        for face, sampler in zip(faces, samplers):
            if sampler is None:
                continue
            checked += 1
            dense += sampler.dense
            u0, u1, v0, v1 = BRepTools.UVBounds_s(face)
            parameters = np.column_stack((rng.uniform(u0, u1, 100), rng.uniform(v0, v1, 100)))
            surface = BRepAdaptor_Surface(face, False).BSpline()
            for axis, periodic, period in ((0, surface.IsUPeriodic(), surface.UPeriod),
                                           (1, surface.IsVPeriodic(), surface.VPeriod)):
                if periodic:
                    parameters[:30, axis] += period() * rng.integers(-2, 3, 30)
            rows.append(parameters)
            native = BRepGProp_Face(face)
            sign = -1 if face.Orientation() == TopAbs_Orientation.TopAbs_REVERSED else 1
            expected = []
            for u, v in parameters:
                point, vector = gp_Pnt(), gp_Vec()
                native.Normal(u, v, point, vector)
                expected.append((*point.Coord(), *(sign * value for value in vector.Coord())))
            expected = np.asarray(expected)
            for positions, normals in (sampler.dense_samples(parameters),
                                       worker._preview_spline_patch_samples([(sampler, 100)], parameters)):
                np.testing.assert_allclose(positions, expected[:, :3], rtol=0, atol=1e-9)
                np.testing.assert_allclose(normals, expected[:, 3:], rtol=1e-9, atol=1e-9)
        self.assertGreater(checked, 6)
        self.assertTrue(0 < dense < checked)
        # Each row's values depend on its surface and parameters alone, also
        # among other surfaces' rows.
        present = [sampler for sampler in samplers if sampler is not None]
        which = rng.permutation(np.repeat(np.arange(len(present)), 100))
        parameters = np.empty((len(which), 2))
        for index in range(len(present)):
            parameters[which == index] = rows[index]
        together = worker._preview_spline_samples(present, which, parameters)
        for index, sampler in enumerate(present):
            alone = worker._preview_spline_samples([sampler], np.zeros(100, dtype=np.int64), rows[index])
            for joint, single in zip(together, alone):
                np.testing.assert_array_equal(joint[which == index], single)

if __name__ == '__main__':
    unittest.main()
