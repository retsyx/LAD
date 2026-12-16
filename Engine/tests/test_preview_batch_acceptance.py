"""Batch acceptance of healthy faces matches the per-face audit exactly."""
from collections import Counter
from pathlib import Path
import math
import sys
import unittest
from unittest import mock

import cadquery as cq
import numpy as np
from OCP.BRep import BRep_Tool
from OCP.BRepLib import BRepLib_ToolTriangulatedShape
from OCP.BRepMesh import BRepMesh_IncrementalMesh
from OCP.Poly import Poly_Triangle, Poly_Triangulation
from OCP.TopAbs import TopAbs_Orientation
from OCP.TopLoc import TopLoc_Location
from OCP.gp import gp_Ax1, gp_Ax2, gp_Ax3, gp_Dir, gp_Pnt, gp_Trsf, gp_Vec

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker


def located_parts():
    """Identity, translated and rotated placements of shared solids."""
    box = cq.Solid.makeBox(2, 3, 4)
    turned = cq.Location(cq.Vector(0, 9, 0), cq.Vector(1, 1, 0), 35)
    return cq.Compound.makeCompound([box, box.moved(cq.Location((5, 0, 0))), box.moved(turned)])


def curved_parts():
    """Pole, apex and seam boundaries, including collapsed native edges."""
    block = cq.Solid.makeBox(4, 4, 4, cq.Vector(40, 0, 0))
    return cq.Compound.makeCompound([
        cq.Solid.makeSphere(3),
        cq.Solid.makeCone(3, 0, 5, cq.Vector(10, 0, 0)),
        cq.Solid.makeCylinder(2, 5, cq.Vector(20, 0, 0)),
        cq.Solid.makeTorus(4, 1, cq.Vector(32, 0, 0)),
        block.fillet(1, block.Edges()),
    ])


def located_curved_parts():
    """Seamed faces of rotated and reversed instances share one triangulation."""
    cylinder = cq.Solid.makeCylinder(2, 5)
    turned = cq.Location(cq.Vector(9, 0, 0), cq.Vector(1, 1, 0), 35)
    flipped = cq.Shape.cast(cylinder.moved(cq.Location((0, 0, 9))).wrapped.Reversed())
    return cq.Compound.makeCompound([cylinder, cylinder.moved(turned), flipped])


def plain(preview):
    """A preview with its display arrays as lists, for comparison."""
    return {key: value.tolist() if isinstance(value, np.ndarray) else value for key, value in preview.items()}


class PreviewBatchAcceptanceTests(unittest.TestCase):
    def setUp(self):
        worker.configure_threads(2)

    def test_batch_acceptance_matches_the_per_face_audit(self):
        for build in (located_parts, curved_parts, located_curved_parts):
            with self.subTest(build.__name__):
                audit = worker._preview_face_triangles
                with mock.patch.object(worker, "_preview_face_triangles", side_effect=audit) as audited:
                    batched = worker.make_preview(build())
                faces = len(batched["topology"]["faces"])
                self.assertLess(audited.call_count, faces, "Healthy faces are accepted without the per-face audit.")
                with mock.patch.object(worker, "_preview_accept_faces", return_value={}):
                    per_face = worker.make_preview(build())
                self.assertEqual(plain(batched), plain(per_face))

    def test_located_instances_share_native_reads(self):
        audit = worker._preview_face_triangles
        with mock.patch.object(worker, "_preview_face_triangles", side_effect=audit) as audited:
            worker.make_preview(located_curved_parts())
        self.assertEqual(audited.call_count, 0, "Every instance's faces pass batch acceptance.")

    def test_first_pass_accepts_every_group_in_one_pass(self):
        shape = cq.Compound.makeCompound([cq.Solid.makeBox(2, 3, 4), cq.Solid.makeCylinder(2, 5, cq.Vector(9, 0, 0)),
                                          cq.Solid.makeCone(3, 1, 4, cq.Vector(20, 0, 0))])
        self.assertEqual(len(worker._preview_solid_groups(worker._shape_entities(shape, "Solid"))), 3)
        accept = worker._preview_accept_faces
        with mock.patch.object(worker, "_preview_accept_faces", side_effect=accept) as accepted:
            batched = worker.make_preview(shape)
        self.assertEqual(accepted.call_count, 1)
        with mock.patch.object(worker, "_preview_accept_faces", return_value={}):
            per_face = worker.make_preview(shape)
        self.assertEqual(plain(batched), plain(per_face))

    def test_solid_groups_from_edges_match_groups_from_faces_and_edges(self):
        box = cq.Solid.makeBox(1, 1, 1)
        split = cq.Solid.makeBox(2, 1, 1).split(cq.Face.makePlane(4, 4, basePnt=(1, .5, .5), dir=(1, 0, 0)))
        solids = worker._shape_entities(cq.Compound.makeCompound(
            [box, box.moved(cq.Location((3, 0, 0))), cq.Solid.makeSphere(1).translate((8, 0, 0)),
             *worker._shape_entities(split, "Solid")]), "Solid")
        faces = [worker._preview_solid_faces(solid) for solid in solids]
        self.assertEqual(worker._preview_solid_groups(solids, faces), [[0, 1], [2], [3, 4]])
        self.assertEqual(worker._preview_solid_groups(solids), [[0, 1], [2], [3, 4]])

    def test_node_and_normal_reads_match_per_node_transforms(self):
        for build in (located_parts, located_curved_parts):
            with self.subTest(build.__name__):
                shape = build()
                BRepMesh_IncrementalMesh(shape.wrapped, 0.05, False, 0.3, True)
                forms, entries = Counter(), []
                for key, face in enumerate(worker._shape_entities(shape, "Face")):
                    location = TopLoc_Location()
                    poly = BRep_Tool.Triangulation_s(face.wrapped, location)
                    transform = location.Transformation()
                    forms[transform.Form()] += 1
                    nodes = range(1, poly.NbNodes() + 1)
                    self.assertEqual(worker._preview_face_points(poly, location).tolist(),
                                     [list(poly.Node(index).Transformed(transform).Coord()) for index in nodes])
                    entries.append((key, face.wrapped, [edge.wrapped for edge in worker._shape_entities(face, "Edge")]))
                self.assertGreater(len(forms), 1 if build is located_curved_parts else 2,
                                   "Identity, translated and rotated placements are all covered.")
                # Instances share one reading of their triangulation, its
                # normals and trim polygons; each matches its own native
                # per-face reading, including each edge's own polygon.
                accepted = worker._preview_accept_faces(entries, [0, 0])
                self.assertEqual(len(accepted), len(entries))
                for key, face, edges in entries:
                    read = accepted[key]
                    self.assertEqual(read.points.tobytes(),
                                     worker._preview_face_points(read.poly, read.location).tobytes())
                    self.assertEqual(read.normals.tobytes(),
                                     worker._preview_face_normals(face, read.poly, read.location).tobytes())
                    # The per-face audit reuses the triangles and UV nodes read.
                    cells = [[node - 1 for node in read.poly.Triangle(index).Get()]
                             for index in range(1, read.poly.NbTriangles() + 1)]
                    if face.Orientation() == TopAbs_Orientation.TopAbs_REVERSED:
                        cells = [[a, c, b] for a, b, c in cells]
                    self.assertEqual(read.native.tolist(), cells)
                    self.assertEqual(read.uv.tobytes(), np.asarray(
                        [read.poly.UVNode(index).Coord() for index in range(1, read.poly.NbNodes() + 1)]).tobytes())
                    for position, edge in enumerate(edges):
                        polygon = BRep_Tool.PolygonOnTriangulation_s(edge, read.poly, read.location)
                        nodes = None if polygon is None else polygon.Nodes()
                        expected = None if nodes is None else [nodes.Value(index) - 1
                                                               for index in range(nodes.Lower(), nodes.Upper() + 1)]
                        actual = read.polygon(position)
                        self.assertEqual(None if actual is None else actual.tolist(), expected)

    def test_large_spline_triangulations_take_normals_evaluated_in_numpy(self):
        # A rational periodic torus, a located instance of it and a sphere
        # whose poles have only limit normals, which OpenCascade computes.
        torus = cq.Solid.makeTorus(5, 2).toNURBS()
        turned = cq.Location(cq.Vector(0, 30, 0), cq.Vector(1, 1, 0), 35)
        shape = cq.Compound.makeCompound([torus, torus.moved(turned),
                                          cq.Solid.makeSphere(3).toNURBS().translate((20, 0, 0))])
        BRepMesh_IncrementalMesh(shape.wrapped, 0.01, False, 0.1, True)
        entries = [(key, face.wrapped, [edge.wrapped for edge in worker._shape_entities(face, "Edge")])
                   for key, face in enumerate(worker._shape_entities(shape, "Face"))]
        with mock.patch.object(worker, "_preview_spline_unit_normals",
                               wraps=worker._preview_spline_unit_normals) as evaluated:
            accepted = worker._preview_accept_faces(entries, [0, 0])
        self.assertEqual(len(accepted), len(entries))
        deferred = [shared for call in evaluated.call_args_list for shared, _ in call.args[0]]
        self.assertEqual(len(deferred), 2, "Instances share one evaluation of their triangulation.")
        self.assertEqual(sorted(shared.normals is None for shared in deferred), [False, True])
        for key, face, edges in entries:
            read = accepted[key]
            # ComputeNormals stores single-precision normals.
            np.testing.assert_allclose(read.normals, worker._preview_face_normals(face, read.poly, read.location),
                                       rtol=0, atol=1e-6)

    def test_linear_placements_share_products_bit_for_bit(self):
        # Rotations that differ only by offset, including negative zero
        # offsets, share one native product of matrix and node.
        cylinder = cq.Solid.makeCylinder(2, 5).wrapped
        placements = []
        for angle in (35, 120):
            for offset in ((9, 0, 0), (-0.0, 4, -0.0), (0.0, -0.0, 0.0), (-3e-9, 1e12, -0.0)):
                trsf = gp_Trsf()
                trsf.SetRotation(gp_Ax1(gp_Pnt(), gp_Dir(1, 1, 0)), math.radians(angle))
                trsf.SetTranslationPart(gp_Vec(*offset))
                placements.append(trsf)
        shape = cq.Compound.makeCompound([cq.Shape.cast(cylinder.Moved(TopLoc_Location(trsf)))
                                          for trsf in placements])
        BRepMesh_IncrementalMesh(shape.wrapped, 0.05, False, 0.3, True)
        entries = [(key, face.wrapped, [edge.wrapped for edge in worker._shape_entities(face, "Edge")])
                   for key, face in enumerate(worker._shape_entities(shape, "Face"))]
        instances = {}
        accepted = worker._preview_accept_faces(entries, [0, 0], instances)
        self.assertEqual(len(accepted), len(entries))
        for key, face, edges in entries:
            read = accepted[key]
            self.assertEqual(read.points.tobytes(), worker._preview_face_points(read.poly, read.location).tobytes())
            self.assertEqual(read.normals.tobytes(),
                             worker._preview_face_normals(face, read.poly, read.location).tobytes())
        for shared in instances.values():
            self.assertEqual(len(shared.products), 2, "Each rotation's product is computed once.")
            self.assertEqual(len({key for key, _ in shared.turned}), 2)

    def test_linear_products_match_per_node_transforms_for_every_linear_form(self):
        rng = np.random.default_rng(11)
        nodes = rng.normal(scale=40, size=(200, 3))
        nodes[:20], nodes[20:40] = 0.0, -0.0
        nodes.flags.writeable = False
        poly = Poly_Triangulation(len(nodes), 0, False)
        for index, point in enumerate(nodes.tolist(), 1):
            poly.SetNode(index, gp_Pnt(*point))
        axis = gp_Ax1(gp_Pnt(1, -2, 3), gp_Dir(0.3, -0.5, 0.8))
        scale = gp_Trsf()
        scale.SetScale(gp_Pnt(2, 0, 1), -1.5)
        transforms = []
        for build in (lambda trsf: trsf.SetRotation(axis, 0.7), lambda trsf: trsf.SetMirror(axis),
                      lambda trsf: trsf.SetMirror(gp_Ax2(gp_Pnt(1, 1, 1), gp_Dir(1, 2, 3))),
                      lambda trsf: trsf.SetTransformation(gp_Ax3(gp_Pnt(4, 5, 6), gp_Dir(0, 1, 1)))):
            trsf = gp_Trsf()
            build(trsf)
            transforms += [trsf, scale.Multiplied(trsf)]
        # Unit normals as gp_Dir builds them from stored single-precision vectors.
        stored = rng.normal(size=(200, 3)).astype(np.float32)
        directions = worker._preview_unit_normals(stored)
        directions.flags.writeable = False
        kinds = Counter()
        for trsf in transforms:
            shared = worker._PreviewTriangulation(None)
            shared.nodes, shared.normals = nodes, directions
            for offset in ((-0.0, -0.0, -0.0), (0.0, 7.5, -0.0), (-1e-300, 0.0, 3e15)):
                trsf.SetTranslationPart(gp_Vec(*offset))
                location = TopLoc_Location(trsf)
                placement = worker._PreviewPlacement(location)
                kinds[placement.kind] += 1
                expected = [list(poly.Node(index).Transformed(trsf).Coord()) for index in range(1, len(nodes) + 1)]
                self.assertEqual(shared.points(poly, placement).tobytes(), np.asarray(expected).tobytes())
                turned = [list(gp_Dir(*vector).Transformed(trsf).Coord()) for vector in stored.astype(float).tolist()]
                self.assertEqual(shared.unit_normals(placement, False).tobytes(), np.asarray(turned).tobytes())
                self.assertEqual(shared.unit_normals(placement, True).tobytes(), (-np.asarray(turned)).tobytes())
            self.assertLessEqual(len(shared.products), 1)
        self.assertEqual(kinds["linear"], 3 * len(transforms))

    def test_fused_multiply_add_rounds_once(self):
        rng = np.random.default_rng(3)
        count = 200_000
        signed_zeros = np.array([0.0, -0.0, 1.0, -1.0, 6.123233995736766e-17])
        cases = [
            (rng.uniform(-1, 1, count), rng.uniform(-500, 500, count), rng.uniform(-500, 500, count)),
            (rng.uniform(-1, 1, count) * 2.0 ** rng.integers(-60, 10, count),
             rng.uniform(-1, 1, count) * 2.0 ** rng.integers(-30, 20, count),
             rng.uniform(-1, 1, count) * 2.0 ** rng.integers(-80, 20, count)),
            (rng.choice(signed_zeros, count), rng.choice(signed_zeros, count), rng.choice(signed_zeros, count)),
            # Integer products whose sums tie halfway between doubles.
            (rng.integers(1, 2 ** 26, count).astype(float), rng.integers(1, 2 ** 27, count).astype(float),
             rng.integers(-2 ** 52, 2 ** 52, count) * 2.0 ** rng.integers(0, 3, count)),
        ]
        a, b = cases[0][:2]
        cases.append((a, b, -(a * b)))  # Exact cancellation.
        cases.append((a, b, -(a * b) * (1 + rng.integers(-3, 4, count) * 2.0 ** -52)))
        for a, b, c in cases:
            expected = np.array(list(map(math.fma, a.tolist(), b.tolist(), c.tolist())))
            self.assertEqual(worker._preview_fma(a, b, c).tobytes(), expected.tobytes())

    def test_batch_arithmetic_rounds_as_this_opencascade_build(self):
        rng = np.random.default_rng(7)
        trsf = gp_Trsf()
        trsf.SetRotation(gp_Ax1(gp_Pnt(1, 2, 3), gp_Dir(-0.2, 0.9, 0.4)), 1.234)
        rows = [trsf.Value(row, column) for row in (1, 2, 3) for column in (1, 2, 3)]
        points = rng.uniform(-1000, 1000, (5_000, 3))
        moved = [gp_Pnt(*point).Transformed(trsf) for point in points.tolist()]
        native = np.array([(point.X(), point.Y(), point.Z()) for point in moved])
        rows = np.repeat(np.array(rows)[:, None], len(points), axis=1)
        batch = worker._preview_matrix_product(points, rows) + np.array(trsf.TranslationPart().Coord())
        self.assertEqual(batch.tobytes(), native.tobytes(),
                         "Fused where this build fuses its multiply-adds, plain where it does not.")

    def test_bulk_triangulation_reads_match_native_reads(self):
        shape = curved_parts()
        BRepMesh_IncrementalMesh(shape.wrapped, 0.05, False, 0.3, True)
        polys = []
        for face in worker._shape_entities(shape, "Face"):
            poly = BRep_Tool.Triangulation_s(face.wrapped, TopLoc_Location())
            BRepLib_ToolTriangulatedShape.ComputeNormals_s(face.wrapped, poly)
            polys.append(poly)
        # Without UV nodes, with one zero normal that forms no direction.
        bare = Poly_Triangulation(4, 2, False)
        for index, point in enumerate([(0, 0, 0), (1, 0, 0), (0, 1, 0), (1, 1, .5)], 1):
            bare.SetNode(index, gp_Pnt(*point))
        bare.SetTriangle(1, Poly_Triangle(1, 2, 3))
        bare.SetTriangle(2, Poly_Triangle(2, 4, 3))
        bare.AddNormals()
        for index in (1, 2, 4):
            bare.SetNormal(index, gp_Dir(.3, -.4, .5 + index))
        unread = Poly_Triangulation(3, 1, False)
        for index, point in enumerate([(0, 0, 0), (2, 0, 0), (0, 2, 0)], 1):
            unread.SetNode(index, gp_Pnt(*point))
        unread.SetTriangle(1, Poly_Triangle(1, 3, 2))
        polys += [bare, unread]

        def exact(values):
            return np.asarray(values, dtype=float).tobytes()
        directionless = 0
        for poly, (nodes, uv, cells, stored) in zip(polys, worker._preview_read_triangulations(polys), strict=True):
            count = range(1, poly.NbNodes() + 1)
            self.assertEqual(nodes.tobytes(), exact([poly.Node(index).Coord() for index in count]))
            self.assertEqual(cells.tolist(), [list(poly.Triangle(index).Get()) for index in range(1, poly.NbTriangles() + 1)])
            if poly.HasUVNodes():
                self.assertEqual(uv.tobytes(), exact([poly.UVNode(index).Coord() for index in count]))
            else:
                self.assertIsNone(uv)
            if not poly.HasNormals():
                self.assertIsNone(stored)
                continue
            unit = worker._preview_unit_normals(stored)
            for index in count:
                try:
                    expected = poly.Normal(index).Coord()
                except Exception:
                    self.assertTrue(np.isnan(unit[index - 1]).all(), "A zero normal has no direction.")
                    directionless += 1
                    continue
                self.assertEqual(unit[index - 1].tobytes(), exact(expected))
        self.assertEqual(directionless, 1)

    def test_coverage_audit_flags_exactly_the_defective_faces(self):
        # A unit square of two facets with its four native trim segments, a
        # strip closed by a seam whose two polygons share their nodes, and
        # the same square with a zero-length boundary edge collapsing a node.
        square = (np.array([[0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0]], dtype=float),
                  np.array([[0, 1, 2], [0, 2, 3]]), np.array([[0, 1], [1, 2], [2, 3], [3, 0]]), np.empty((0, 2), int))
        strip = (np.array([[0, 0, 0], [1, 0, 0], [0, 0, 1], [1, 0, 1]], dtype=float),
                 np.array([[0, 1, 3], [0, 3, 2], [1, 0, 2], [1, 2, 3]]),
                 np.array([[0, 2], [1, 3], [2, 0], [3, 1]]), np.array([[0, 2], [1, 3], [2, 0], [3, 1]]))
        pole = (np.array([[0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0], [0, 1, 0]], dtype=float),
                np.array([[0, 1, 2], [0, 2, 3], [0, 3, 4]]), np.array([[0, 1], [1, 2], [2, 3], [3, 4], [4, 0]]),
                np.empty((0, 2), int))
        flipped = (square[0], np.array([[0, 1, 2], [0, 3, 2]]), *square[2:])
        cases = {"healthy": (square, False), "seam": (strip, False), "collapsed": (pole, False),
                 "missing facet": ((square[0], square[1][:1], *square[2:]), True),
                 "doubled facet": ((square[0], square[1][[0, 1, 1]], *square[2:]), True),
                 "flipped facet": (flipped, True),
                 "open seam": ((*strip[:3], np.empty((0, 2), int)), True),
                 "unmatched segment": ((*square[:2], np.array([[0, 1], [1, 2], [2, 3], [3, 0], [1, 3]]),
                                        square[3]), True)}
        for name, ((xyz, cells, native, seams), expected) in cases.items():
            with self.subTest(name):
                defective = worker._preview_coverage_defects(xyz, cells, np.array([0, len(xyz)]), native, seams)
                self.assertEqual(defective.tolist(), [expected])
        # Faces audited together are flagged as each alone.
        xyz, cells, native, seams, offsets = [], [], [], [], [0]
        for (points, triangles, segments, seam_segments), _ in cases.values():
            xyz.append(points)
            cells.append(triangles + offsets[-1])
            native.append(segments + offsets[-1])
            seams.append(seam_segments + offsets[-1])
            offsets.append(offsets[-1] + len(points))
        defective = worker._preview_coverage_defects(np.concatenate(xyz), np.concatenate(cells), np.array(offsets),
                                                     np.concatenate(native), np.concatenate(seams))
        self.assertEqual(defective.tolist(), [expected for _, expected in cases.values()])

    def test_coverage_audit_of_many_faces_matches_each_face_alone(self):
        def grid(size, origin):
            """A planar grid of size x size squares with its boundary trim segments."""
            line = np.arange(size + 1)
            u, v = np.meshgrid(line, line, indexing="ij")
            xyz = np.stack((u.ravel() + origin, v.ravel(), np.zeros(u.size)), axis=1).astype(float)
            corner = (u[:-1, :-1] * (size + 1) + v[:-1, :-1]).ravel()
            cells = np.concatenate((np.stack((corner, corner + size + 1, corner + size + 2), axis=1),
                                    np.stack((corner, corner + size + 2, corner + 1), axis=1)))
            loop = np.concatenate((line * (size + 1), size * (size + 1) + line[1:],
                                   (size + 1) ** 2 - 1 - line[1:] * (size + 1), size - line[1:-1]))
            return xyz, cells, np.stack((loop, np.roll(loop, -1)), axis=1)
        # Faces spanning several runs of 2**15 nodes, one larger than a run.
        faces = [grid(size, 1000 * index) for index, size in enumerate([20, 190, 3] + [40] * 30)]
        for index in (1, 5, 20, 32):
            xyz, cells, native = faces[index]
            faces[index] = (xyz, np.delete(cells, index % len(cells), axis=0), native)
        offsets = np.cumsum([0] + [len(xyz) for xyz, _, _ in faces])
        self.assertGreater(len(faces[1][0]), 2 ** 15)
        empty = np.empty((0, 2), dtype=np.int64)
        alone = [worker._preview_coverage_defects(xyz, cells, np.array([0, len(xyz)]), native, empty)[0]
                 for xyz, cells, native in faces]
        self.assertEqual(alone, [index in (1, 5, 20, 32) for index in range(len(faces))])
        together = worker._preview_coverage_defects(
            np.concatenate([xyz for xyz, _, _ in faces]),
            np.concatenate([cells + offset for (_, cells, _), offset in zip(faces, offsets)]), offsets,
            np.concatenate([native + offset for (_, _, native), offset in zip(faces, offsets)]), empty)
        self.assertEqual(together.tolist(), alone)

    def test_batched_uv_midpoints_match_numpy_mean(self):
        uv = np.random.default_rng(7).normal(scale=1e3, size=(64, 2))
        for nodes in ((3, 17), (2, 40, 63), (0, 1), (5, 6, 7)):
            total = uv[nodes[0]]
            for node in nodes[1:]:
                total = total + uv[node]
            np.testing.assert_array_equal(total / len(nodes), uv[list(nodes)].mean(axis=0))


if __name__ == "__main__":
    unittest.main()
