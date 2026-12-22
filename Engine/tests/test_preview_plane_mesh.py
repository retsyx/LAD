"""Preview meshes of planes with thousands of trim nodes, such as perforated plates."""
from collections import Counter
from fractions import Fraction
import math
from pathlib import Path
import sys
import unittest
from unittest import mock

import cadquery as cq
import numpy as np
import OCP.BRepMesh as BRepMesh
from OCP.BRep import BRep_Tool
from OCP.IMeshData import IMeshData_Failure
from OCP.IMeshTools import IMeshTools_MeshAlgoType, IMeshTools_Parameters
from OCP.Poly import Poly_Triangle
from OCP.TopAbs import TopAbs_EDGE
from OCP.TopExp import TopExp
from OCP.TopLoc import TopLoc_Location
from OCP.TopTools import TopTools_IndexedMapOfShape
from OCP.TopoDS import TopoDS

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker

WATSON = IMeshTools_MeshAlgoType.IMeshTools_MeshAlgoType_Watson
DELABELLA = IMeshTools_MeshAlgoType.IMeshTools_MeshAlgoType_Delabella


def circle(x, y, radius):
    return cq.Wire.makeCircle(radius, cq.Vector(x, y, 0), cq.Vector(0, 0, 1))


def polygon(points):
    return cq.Wire.makePolygon([cq.Vector(x, y, 0) for x, y in points], close=True)


def rectangle(width, height):
    return polygon([(-width / 2, -height / 2), (width / 2, -height / 2), (width / 2, height / 2), (-width / 2, height / 2)])


def slot(x, y, length, radius):
    a, b = x - length / 2, x + length / 2
    points = [cq.Vector(*point, 0) for point in ((a, y - radius), (b, y - radius), (b + radius, y), (b, y + radius),
                                                 (a, y + radius), (a - radius, y))]
    return cq.Wire.assembleEdges([cq.Edge.makeLine(points[0], points[1]),
                                  cq.Edge.makeThreePointArc(points[1], points[2], points[3]),
                                  cq.Edge.makeLine(points[3], points[4]),
                                  cq.Edge.makeThreePointArc(points[4], points[5], points[0])])


def plate(outline, holes, thickness=3):
    return cq.Solid.extrudeLinear(outline, holes, cq.Vector(0, 0, thickness))


def grid(count, diameter, pitch):
    """A square plate of `count` rows and columns of round holes."""
    offsets = [(index - (count - 1) / 2) * pitch for index in range(count)]
    return plate(rectangle((count + 1) * pitch, (count + 1) * pitch),
                 [circle(x, y, diameter / 2) for x in offsets for y in offsets])


def rings(count):
    """A round plate with `count` rings of 6, 12, 18, ... round holes."""
    return plate(circle(0, 0, 5 * count + 4), [
        circle(5 * ring * math.cos(math.pi * index / (3 * ring)), 5 * ring * math.sin(math.pi * index / (3 * ring)), 1.5)
        for ring in range(1, count + 1) for index in range(6 * ring)])


def rim(gap):
    """A round plate with 40 holes `gap` from its rim."""
    angles = [math.pi * index / 20 + .3 for index in range(40)]
    return plate(circle(0, 0, 120), [circle((117 - gap) * math.cos(angle), (117 - gap) * math.sin(angle), 3) for angle in angles])


def gear(teeth):
    """An outline of alternating arcs, without holes."""
    radius, step = 2 * teeth / math.pi, math.pi / teeth

    def at(angle, distance):
        return cq.Vector(distance * math.cos(angle), distance * math.sin(angle), 0)
    return plate(cq.Wire.assembleEdges([
        cq.Edge.makeThreePointArc(at(index * step, radius), at((index + .5) * step, radius + (-1) ** index),
                                  at((index + 1) * step, radius)) for index in range(2 * teeth)]), [])


def layouts():
    """Plates by name, each with thousands of trim nodes on both faces."""
    random = np.random.default_rng(5)
    sizes = random.choice([.4, 1, 1.6, 2.4, 2.9], (8, 8))
    return {
        "square": grid(8, 5, 10), "nearly touching": grid(8, 5.998, 6), "tilted": grid(8, 3, 6)
        .rotate(cq.Vector(), cq.Vector(1, .3, .2), 37).translate((11.1, -7.3, 5.9)),
        "located": grid(8, 3, 6).moved(cq.Location(cq.Vector(3, 4, 5), cq.Vector(1, 1, 0), 33)),
        "hexagonal": plate(rectangle(70, 70), [circle(6 * x + 3 * (y % 2) - 25, 5.196 * y - 20, 2)
                                               for x in range(8) for y in range(8)]),
        "rings": rings(5), "gear": gear(60),
        "mixed": plate(rectangle(60, 60), [circle(6 * x - 21, 6 * y - 21, sizes[x, y]) for x in range(8) for y in range(8)]),
        "slots": plate(rectangle(230, 200), [slot(2 * (row % 3), 3 * row - 90, 190, 1) for row in range(60)]),
        "row": plate(rectangle(400, 8), [circle(6 * index - 190, 0, 2) for index in range(64)]),
    }


def dense_planes(shape):
    """The meshed shape's planes with over a thousand trim nodes."""
    return [face.wrapped for face in shape.Faces() if face.geomType() == "PLANE"
            and sum(len(nodes) - 1 for _, nodes in read_mesh(face.wrapped)[3]) >= 1000]


def native_mesh(shape, retry=False, algorithm=WATSON):
    box, parameters = shape.BoundingBox(), IMeshTools_Parameters()
    parameters.Deflection, parameters.Angle = min(.25, max(.005, box.DiagonalLength / 1000)), .15
    parameters.InParallel, parameters.ControlSurfaceDeflection, parameters.MeshAlgo = True, True, algorithm
    if retry is None:
        return BRepMesh.BRepMesh_IncrementalMesh(shape.wrapped, parameters)
    return worker._PreviewNativeMesh(shape.wrapped, parameters, retry)


def read_mesh(face):
    """A meshed face's UV nodes, positions, triangles and each edge's polygon nodes."""
    location = TopLoc_Location()
    poly = BRep_Tool.Triangulation_s(face, location)
    nodes, triangles = range(1, poly.NbNodes() + 1), range(1, poly.NbTriangles() + 1)
    edges, polygons = TopTools_IndexedMapOfShape(), []
    TopExp.MapShapes_s(face, TopAbs_EDGE, edges)
    for edge in (TopoDS.Edge_s(edges.FindKey(index)) for index in range(1, edges.Extent() + 1)):
        trims = BRep_Tool.PolygonOnTriangulation_s(edge, poly, location)
        polygons.append((edge, [trims.Node(index) - 1 for index in range(1, trims.NbNodes() + 1)]))
    return (np.array([poly.UVNode(index).Coord() for index in nodes]),
            np.array([poly.Node(index).Transformed(location.Transformation()).Coord() for index in nodes]),
            np.array([poly.Triangle(index).Get() for index in triangles]) - 1, polygons)


class PreviewPlaneMeshTests(unittest.TestCase):
    def assert_triangulates(self, uv, segments, triangles):
        """Counterclockwise triangles whose boundary is exactly `segments`,
        with the face on their left, cover each point the segments wind
        around once and no other. No free edge has a node of the triangle
        across it well inside its own triangle's circle."""
        a, b, c = np.moveaxis(uv[triangles], 1, 0)
        self.assertTrue(((b - a)[:, 0] * (c - a)[:, 1] - (b - a)[:, 1] * (c - a)[:, 0] > 0).all())
        apex = {}
        for triangle in triangles.tolist():
            for position in range(3):
                edge = triangle[position], triangle[(position + 1) % 3]
                self.assertNotIn(edge, apex, "Two triangles lie on one side of an edge.")
                apex[edge] = triangle[position - 1]
        self.assertEqual({edge for edge in apex if edge[::-1] not in apex}, set(map(tuple, segments)))
        self.assertEqual(set(triangles.ravel().tolist()), set(range(len(uv))))
        inner = np.array([(*edge, node, apex[edge[::-1]]) for edge, node in apex.items() if edge[::-1] in apex]).reshape(-1, 4)
        first, second, *across = (uv[inner[:, column]] for column in range(4))
        angles = [np.arctan2(np.abs((first - node)[:, 0] * (second - node)[:, 1] - (first - node)[:, 1] * (second - node)[:, 0]),
                             ((first - node) * (second - node)).sum(axis=1)) for node in across]
        self.assertTrue((angles[0] + angles[1] < math.pi + 1e-6).all())

    def assert_planes(self, shape, planes):
        """Each plane's mesh covers the face and meets its neighbors node for node."""
        edges, shared = TopTools_IndexedMapOfShape(), {}
        for face in shape.Faces():
            uv, xyz, triangles, polygons = read_mesh(face.wrapped)
            for edge, nodes in polygons:
                shared.setdefault(edges.Add(edge), []).append(xyz[nodes])
            if not any(face.wrapped.IsSame(plane) for plane in planes):
                continue
            directed = {(a, b) for triangle in triangles.tolist() for a, b in zip(triangle, triangle[1:] + triangle[:1])}
            trims = {pair for _, nodes in polygons for pair in zip(nodes, nodes[1:])}
            trims = {pair if pair in directed else pair[::-1] for pair in trims}
            self.assertEqual({node for pair in trims for node in pair}, set(range(len(uv))), "No nodes are added.")
            self.assert_triangulates(uv, trims, triangles)
            corners = xyz[triangles]
            area = np.linalg.norm(np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0]), axis=1).sum() / 2
            self.assertAlmostEqual(area / face.Area(), 1, delta=.01)
        for polygons in shared.values():
            for other in polygons[1:]:
                np.testing.assert_allclose(other, polygons[0], rtol=0, atol=1e-12)

    def setUp(self):
        # How many of the dense planes each meshing pass gave NumPy.
        self.planar, original = [], worker._preview_plane_meshes

        def meshes(faces, planes):
            result = original(faces, planes)
            self.planar.append((len(planes), len(result)))
            return result
        patch = mock.patch.object(worker, "_preview_plane_meshes", meshes)
        patch.start()
        self.addCleanup(patch.stop)

    def test_perforated_plates_never_use_delabella_and_pass_the_first_mesh(self):
        # Delabella took from seconds to minutes on most of these layouts.
        for name, shape in layouts().items():
            self.planar.clear()
            with self.subTest(name), \
                    mock.patch.object(BRepMesh, "BRepMesh_DelabellaMeshAlgoFactory", side_effect=AssertionError("Delabella")), \
                    mock.patch.object(BRepMesh, "BRepMesh_IncrementalMesh", side_effect=AssertionError("a retry")), \
                    mock.patch.object(worker, "MAX_PREVIEW_PLANE_PASSES", 200):
                preview = worker.make_preview(shape)
                self.assertEqual(preview["solids"], 1)
                self.assertEqual(self.planar, [(2, 2)], "NumPy meshes both faces, within a few passes.")
                self.assert_planes(shape, dense_planes(shape))

    def test_a_retry_leaves_the_planes_of_a_perforated_plate_to_numpy(self):
        native = worker._PreviewNativeMesh
        # Delabella did not finish on three rings, which Watson meshes first.
        for name, shape, first in (("grid", grid(8, 5, 10), 2), ("rim", rim(.01), 2), ("rings", rings(3), 0)):
            meshed = []
            self.planar.clear()

            def inward_once(target, parameters, **options):
                """Turn one hole's wall inward in the first pass."""
                result = native(target, parameters, **options)
                meshed.append((parameters.Angle, options))
                if len(meshed) == 1:
                    wall = min((face for face in shape.Faces() if face.geomType() == "CYLINDER"), key=cq.Face.Area)
                    poly = BRep_Tool.Triangulation_s(wall.wrapped, TopLoc_Location())
                    for index in range(1, poly.NbTriangles() + 1):
                        a, b, c = poly.Triangle(index).Get()
                        poly.SetTriangle(index, Poly_Triangle(a, c, b))
                return result
            with self.subTest(name), mock.patch.object(worker, "_PreviewNativeMesh", inward_once), \
                    mock.patch.object(BRepMesh, "BRepMesh_IncrementalMesh", side_effect=AssertionError("Delabella")):
                self.assertEqual(worker.make_preview(shape)["solids"], 1)
                self.assertEqual(meshed, [(0.15, {}), (0.16, {"retry": True})])
                self.assertEqual(self.planar, [(first, first), (2, 2)])
                self.assertEqual(len(dense_planes(shape)), 2)
                self.assert_planes(shape, dense_planes(shape))

    def test_a_retry_meshes_other_faces_as_brepmesh_and_no_dense_plane_with_delabella(self):
        def fixture():
            return cq.Compound.makeCompound([grid(3, 5, 10), cq.Solid.makeSphere(5).translate((40, 0, 0)),
                                             cq.Solid.makeCone(5, 2, 8, cq.Vector(60, 0, 0))])

        def meshes(shape):
            return [(face.wrapped, [part.tolist() for part in read_mesh(face.wrapped)[:3]]) for face in shape.Faces()]
        with mock.patch.object(worker, "PREVIEW_PLANE_MIN_NODES", 500), \
                mock.patch.object(worker, "PREVIEW_RISKY_PLANE_MIN_NODES", 500):
            expected = {}
            for algorithm in (WATSON, DELABELLA):
                shape = fixture()
                native_mesh(shape, None, algorithm)
                expected[algorithm] = meshes(shape)
            for algorithm in (WATSON, DELABELLA):
                for solved in (True, False):
                    shape = fixture()
                    with self.subTest(algorithm=algorithm, solved=solved), mock.patch.object(
                            worker._PreviewPlaneMesh, "triangles", worker._PreviewPlaneMesh.triangles if solved else
                            mock.Mock(side_effect=ValueError)):
                        planes = native_mesh(shape, True, algorithm).planes
                        self.assertEqual(self.planar[-1], (2, 2 * solved))
                        for (face, mesh), (_, watson), (_, same) in zip(meshes(shape), expected[WATSON], expected[algorithm]):
                            if not any(face.IsSame(plane) for plane in planes):
                                self.assertEqual(mesh, same)
                            elif not solved:
                                self.assertEqual(mesh, watson)
                        if solved:
                            self.assert_planes(shape, planes)

    def test_degenerate_trims_triangulate_exactly(self):
        random = np.random.default_rng(11)

        def split(points, most):
            """Collinear nodes along a polygon's sides."""
            return [tuple(np.add(a, np.subtract(b, a) * index / count)) for a, b in zip(points, points[1:] + points[:1])
                    for count in [int(random.integers(1, most + 1))] for index in range(count)]

        def box(x0, y0, x1, y1):
            return [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]

        def lattice():
            """Holes on an integer grid: nodes line up and lie on common circles throughout."""
            yield split(box(0, 0, 66, 66), 9)
            for x in range(1, 65, 8):
                for y in range(1, 65, 8):
                    (x0, x1), (y0, y1) = (sorted(random.choice(8, 2, replace=False).tolist()) for _ in range(2))
                    yield split(box(x + x0, y + y0, x + x1, y + y1), 4)[::-1]

        def touching():
            """Rows of square holes, each meeting the next at a corner."""
            yield box(-2, -2, 42, 14)
            for y in (1, 5, 9):
                for x in range(0, 40, 2):
                    yield [(x, y), (x + 1, y + 1), (x + 2, y), (x + 1, y - 1)]

        def slits(gap):
            """Long holes a small gap apart, turned so that no coordinates repeat."""
            y, holes = 0.0, []
            for _ in range(30):
                y += gap
                holes.append(split(box(random.uniform(.01, 40), y, random.uniform(60, 99.9), y + .5), 30)[::-1])
                y += .5
            for loop in [box(0, 0, 100, y + gap)] + holes:
                yield [(.8 * a - .6 * b + 30, .6 * a + .8 * b - 20) for a, b in loop]

        for name, loops in {"lattice": lattice(), "touching": touching(), "slits": slits(.2), "near slits": slits(1e-4)}.items():
            with self.subTest(name):
                nodes, segments = {}, []
                for loop in loops:
                    indices = [nodes.setdefault(node, len(nodes)) for node in loop]
                    segments += zip(indices, indices[1:] + indices[:1])
                uv, segments = np.array(list(nodes)), np.array(segments)
                triangles = worker._PreviewPlaneMesh(uv, segments).triangles()
                self.assert_triangulates(uv, segments, triangles)
                exact = [tuple(map(Fraction, node)) for node in uv.tolist()]

                def area(indices):
                    points = [exact[index] for index in indices]
                    return sum(a[0] * b[1] - b[0] * a[1] for a, b in zip(points, points[1:] + points[:1]))
                self.assertGreater(min(map(area, triangles.tolist())), 0)
                self.assertEqual(sum(map(area, triangles.tolist())),
                                 sum(exact[a][0] * exact[b][1] - exact[b][0] * exact[a][1] for a, b in segments.tolist()))
                again = worker._PreviewPlaneMesh(uv, segments).triangles()
                np.testing.assert_array_equal(again, triangles)

    def test_trims_that_do_not_bound_a_plane_are_declined(self):
        square = [(0, 0), (10, 0), (10, 10), (0, 10)]
        for name, hole, meetings in (
                ("outside", [(20, 0), (20, 1), (21, 1), (21, 0)], None), ("turned", [(4, 4), (6, 4), (6, 6), (4, 6)], None),
                ("crossing", [(5, 5), (5, 6), (12, 6), (12, 5)], {((1, 2), (5, 6)), ((1, 2), (4, 7))}),
                ("on a side", [(4, 4), (4, 6), (10, 5)], {((1, 2), (6,))}),
                ("along a side", [(3, 0), (3, 2), (6, 2), (6, 0)], {((0, 1), (4,)), ((0, 1), (7,))})):
            uv = np.array(square + hole, dtype=float)
            segments = np.array([(index, (index + 1) % 4) for index in range(4)]
                                + [(4 + index, 4 + (index + 1) % len(hole)) for index in range(len(hole))])
            with self.subTest(name):
                mesh = worker._PreviewPlaneMesh(uv, segments)
                if meetings is None:
                    self.assertRaises(ValueError, mesh.triangles)
                else:
                    self.assertIsNone(mesh.triangles())
                    self.assertEqual({frozenset((tuple(sorted({a, b})), tuple(sorted({c, d})))) for a, b, c, d in mesh.meetings},
                                     set(map(frozenset, meetings)))

    def test_edges_that_nearly_touch_get_the_nodes_that_keep_their_chords_apart(self):
        # The rim's chords cut through the holes. Watson did not finish on them.
        plates = {"rim .01": rim(.01), "rim .0001": rim(.0001), "tilted rim": rim(.01).rotate(cq.Vector(), cq.Vector(1, .3, .2), 37),
                  "located rim": rim(.01).moved(cq.Location(cq.Vector(3, 4, 5), cq.Vector(1, 1, 0), 33)),
                  "holes touching": grid(6, 6, 6), "sides touching": plate(rectangle(240, 6), [
                      circle(6 * index - 117, 0, 3) for index in range(40)]),
                  "rim touching": cq.Workplane().circle(80).extrude(3).faces(">Z").workplane().pushPoints(
                      [(79 * math.cos(math.pi * index / 20), 79 * math.sin(math.pi * index / 20)) for index in range(40)])
                  .hole(2).val()}
        for name, shape in plates.items():
            self.planar.clear()
            with self.subTest(name), \
                    mock.patch.object(BRepMesh, "BRepMesh_IncrementalMesh", side_effect=AssertionError("a retry")):
                self.assertEqual(worker.make_preview(shape)["solids"], 1)
                self.assertEqual(self.planar, [(2, 2)])
                planes = dense_planes(shape)
                self.assertEqual(len(planes), 2)
                self.assert_planes(shape, planes)

    def test_smaller_planes_stay_with_watson_unless_their_chords_cross(self):
        shape, expected = grid(6, 5, 10), grid(6, 5, 10)
        native_mesh(shape)
        native_mesh(expected, None)
        self.assertEqual(self.planar, [(0, 0)])
        self.assertEqual(len(dense_planes(shape)), 2)
        for face, other in zip(dense_planes(shape), dense_planes(expected)):
            for mesh, watson in zip(read_mesh(face)[:3], read_mesh(other)[:3]):
                np.testing.assert_array_equal(mesh, watson)

    def test_a_plane_whose_edges_cross_is_left_without_a_mesh(self):
        shape = plate(rectangle(60, 60), [circle(6 * x - 21, 6 * y - 21, 2) for x in range(6) for y in range(6)]
                      + [polygon([(29.5, -25), (30.02, 0), (29.5, 25)])])
        with mock.patch.object(BRepMesh, "BRepMesh_DelabellaMeshAlgoFactory", side_effect=AssertionError("Delabella")):
            mesher = native_mesh(shape)
        self.assertEqual(self.planar, [(2, 0)])
        self.assertTrue(mesher.GetStatusFlags() & int(IMeshData_Failure))
        for plane in mesher.planes:
            self.assertIsNone(BRep_Tool.Triangulation_s(plane, TopLoc_Location()))


if __name__ == "__main__":
    unittest.main()
