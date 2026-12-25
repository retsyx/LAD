"""Exact preview measurements reuse native integrals without losing semantics."""
import math
from pathlib import Path
import sys
import unittest

import cadquery as cq
import numpy as np
from OCP.BRep import BRep_Builder, BRep_Tool
from OCP.BRepAdaptor import BRepAdaptor_Curve
from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeEdge, BRepBuilderAPI_MakeFace
from OCP.BRepMesh import BRepMesh_IncrementalMesh
from OCP.Poly import Poly_Triangle, Poly_Triangulation
from OCP.TopAbs import TopAbs_INTERNAL
from OCP.TopoDS import TopoDS_Face, TopoDS_Wire
from OCP.gp import gp_Pln, gp_Pnt

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker
from worker import _shape_measurements, edge_metadata, face_metadata, part_metadata


def chord_length(edge, count=1_000):
    """An edge's length from its points alone: the chords between equal
    parameter steps, extrapolated from two step sizes."""
    curve = BRepAdaptor_Curve(edge.wrapped)
    points = np.array([curve.Value(value).Coord()
                       for value in np.linspace(curve.FirstParameter(), curve.LastParameter(), 2 * count + 1)])
    coarse, fine = (np.linalg.norm(np.diff(points[::step], axis=0), axis=1).sum() for step in (2, 1))
    return (4 * fine - coarse) / 3


def ellipse_length(a, b):
    """A whole ellipse's length, by the arithmetic-geometric mean of its semiaxes."""
    total, power, square = a * a, 0.5, a * a - b * b
    while power * square > 1e-17 * total:
        total -= power * square
        square = ((a - b) / 2) ** 2
        a, b, power = (a + b) / 2, math.sqrt(a * b), 2 * power
    return 2 * math.pi * total / a


class PreviewPropertyTests(unittest.TestCase):
    @staticmethod
    def solids():
        hollow = cq.Workplane("XY").rect(8, 6).circle(1).extrude(3).val()
        curved = cq.Workplane("XY").box(8, 6, 4).edges().fillet(0.6).val().toNURBS()
        rotated = cq.Solid.makeCylinder(3, 5).located(cq.Location((12, -7, 4), (1, 2, 0), 37))
        return [hollow, curved, rotated, cq.Solid.makeTorus(5, 1),
                cq.Solid.makeSphere(3, angleDegrees1=-90, angleDegrees2=90)]

    def assert_point_equal(self, actual, expected):
        self.assertEqual(len(actual), 3)
        for value, reference in zip(actual, expected):
            self.assertTrue(math.isclose(value, reference, rel_tol=1e-12, abs_tol=1e-12),
                            f"Exact centroid changed: {actual} != {expected}")

    def test_face_area_and_centroid_match_cadquery_for_curves_holes_locations_and_reversals(self):
        types = set()
        for owner, solid in enumerate(self.solids()):
            for local, face in enumerate(solid.Faces()):
                types.add(face.geomType())
                for candidate in [face, cq.Face(face.wrapped.Reversed())]:
                    with self.subTest(owner=owner, face=local, type=candidate.geomType()):
                        metadata = face_metadata(candidate.wrapped, owner, local)
                        self.assertEqual(metadata["area"], candidate.Area())
                        self.assert_point_equal(metadata["center"], candidate.Center().toTuple())
                        # Only a seam is on a face twice, and it bounds nothing.
                        edges = [edge for wire in candidate.Wires() for edge in wire if not BRep_Tool.Degenerated_s(edge.wrapped)]
                        lengths = [chord_length(edge) for edge in edges if sum(edge.isSame(other) for other in edges) == 1]
                        self.assertEqual("perimeter" in metadata, bool(lengths))
                        self.assertAlmostEqual(metadata.get("perimeter", 0), sum(lengths), places=7)
                        self.assertEqual(metadata["id"], {"kind": "face", "solidIndex": owner, "localIndex": local})
                        self.assertEqual(metadata["type"], candidate.geomType())
                        if metadata["type"] == "PLANE":
                            self.assertEqual(metadata["normal"], list(candidate.normalAt().toTuple()))
        self.assertTrue({"PLANE", "CYLINDER", "BSPLINE", "TORUS", "SPHERE"} <= types)

    def test_a_face_without_a_surface_is_not_described(self):
        poly = Poly_Triangulation(3, 1, False)
        for index, point in enumerate([(0, 0, 0), (1, 0, 0), (0, 1, 0)], 1):
            poly.SetNode(index, gp_Pnt(*point))
        poly.SetTriangle(1, Poly_Triangle(1, 2, 3))
        face = TopoDS_Face()
        BRep_Builder().MakeFace(face, poly)
        with self.assertRaisesRegex(Exception, "GeomAdaptor_Surface"):
            face_metadata(face, 0, 0)

    def test_edge_measurements_match_cadquery_for_curves_orientations_and_locations(self):
        types = set()
        edges = [cq.Edge.makeEllipse(4, 2), cq.Edge.makeEllipse(4, 2, angle1=30, angle2=200)]
        for solid in self.solids():
            edges.extend(solid.Edges())
        for index, edge in enumerate(edges):
            for candidate in [edge, cq.Edge(edge.wrapped.Reversed())]:
                with self.subTest(edge=index, type=candidate.geomType()):
                    types.add(candidate.geomType())
                    metadata = edge_metadata(candidate.wrapped, 1, index, [])
                    self.assertEqual(metadata["id"], {"kind": "edge", "solidIndex": 1, "localIndex": index})
                    self.assertEqual(metadata["type"], candidate.geomType())
                    self.assertAlmostEqual(metadata["length"], chord_length(candidate), places=7)
                    self.assertEqual(metadata["startPoint"], list(candidate.startPoint().toTuple()))
                    self.assertEqual(metadata["endPoint"], list(candidate.endPoint().toTuple()))
                    self.assertEqual(metadata["closed"], candidate.IsClosed())
        self.assertTrue({"LINE", "CIRCLE", "ELLIPSE", "BSPLINE"} <= types)

    def test_a_point_inside_a_curve_tells_its_two_sides_apart(self):
        # Both halves of a circle and of an ellipse, and a parabola and its
        # mirror image, share their ends; straight edges are their ends.
        def parabola(height):
            return cq.Edge.makeBezier([cq.Vector(-4, 0), cq.Vector(0, 2 * height), cq.Vector(4, 0)])
        cases = [(cq.Edge.makeCircle(4, angle1=0, angle2=180), (0, 4, 0)), (cq.Edge.makeCircle(4, angle1=180, angle2=360), (0, -4, 0)),
                 (cq.Edge.makeCircle(4), (-4, 0, 0)),
                 (cq.Edge.makeEllipse(4, 2, angle1=0, angle2=180), (0, 2, 0)), (cq.Edge.makeEllipse(4, 2, angle1=180, angle2=360), (0, -2, 0)),
                 (parabola(3), (0, 3, 0)), (parabola(-3), (0, -3, 0)), (cq.Edge.makeLine(cq.Vector(-4, 0), cq.Vector(4, 0)), None)]
        # A quarter turn about z and an offset: (x, y, z) becomes (10 - y, 20 + x, 30 + z).
        placement = cq.Location((10, 20, 30), (0, 0, 1), 90)
        for index, (edge, point) in enumerate(cases):
            for candidate in (edge, cq.Edge(edge.wrapped.Reversed())):
                with self.subTest(case=index):
                    here, there = (edge_metadata(item.wrapped, 0, 0, []).get("middle") for item in (candidate, candidate.moved(placement)))
                    if point is None:
                        self.assertEqual((here, there), (None, None))
                        continue
                    x, y, z = point
                    self.assertLess(math.dist(here, point), 1e-12)
                    self.assertLess(math.dist(there, (10 - y, 20 + x, 30 + z)), 1e-12)

    def test_part_volume_and_centroid_match_cadquery_with_cavities_and_located_solids(self):
        for index, solid in enumerate(self.solids()):
            with self.subTest(part=index):
                metadata = part_metadata(solid, index)
                self.assertEqual(metadata["solidIndex"], index)
                self.assertEqual(metadata["volume"], solid.Volume())
                self.assertEqual(metadata["area"], solid.Area())
                self.assert_point_equal(metadata["centroid"], solid.Center().toTuple())
                self.assertEqual(len(metadata["bounds"]), 6)
        hollow = self.solids()[0]
        volume, centroid = _shape_measurements(hollow, volume=True)
        self.assertAlmostEqual(volume, (8 * 6 - math.pi) * 3, places=10)
        self.assert_point_equal(centroid, [0, 0, 1.5])

    def test_coarse_display_triangulation_does_not_approximate_measurements(self):
        for solid in self.solids():
            expected_volume = solid.Volume()
            expected_center = solid.Center().toTuple()
            expected_faces = [(face.Area(), face.Center().toTuple()) for face in solid.Faces()]
            mesher = BRepMesh_IncrementalMesh(solid.wrapped, 0.6, False, 0.8, True)
            self.assertTrue(mesher.IsDone())
            actual_volume, actual_center = _shape_measurements(solid, volume=True)
            self.assertEqual(actual_volume, expected_volume)
            self.assert_point_equal(actual_center, expected_center)
            for face, (area, center) in zip(solid.Faces(), expected_faces):
                actual_area, actual_center = _shape_measurements(face)
                self.assertEqual(actual_area, area)
                self.assert_point_equal(actual_center, center)


class LengthTests(unittest.TestCase):
    """Lengths of curves that one quadrature rule per curve or span misses,
    against closed forms."""

    def assert_length(self, edge, expected):
        located = edge.moved(cq.Location((120, -340, 56), (1, 2, 3), 37))
        for name, candidate in (("alone", edge), ("reversed", cq.Edge(edge.wrapped.Reversed())), ("located", located)):
            with self.subTest(edge=name):
                length = edge_metadata(candidate.wrapped, 0, 0, [])["length"]
                self.assertAlmostEqual(length, expected, places=7)

    def test_ellipses(self):
        self.assertAlmostEqual(ellipse_length(3, 3), 6 * math.pi, places=12)
        for a, b in ((20, 10), (20, 5), (20, 1), (20, 0.05), (4, 2)):
            with self.subTest(ellipse=(a, b)):
                self.assert_length(cq.Edge.makeEllipse(a, b), ellipse_length(a, b))
            for start in (0, 90):
                with self.subTest(ellipse=(a, b), start=start):
                    self.assert_length(cq.Edge.makeEllipse(a, b, angle1=start, angle2=start + 90), ellipse_length(a, b) / 4)

    def test_sharply_bent_splines(self):
        # The parabola y = kx² from -w to w.
        w = 10
        for k in (0.05, 1, 20):
            bezier = cq.Edge.makeBezier([cq.Vector(-w, k * w * w), cq.Vector(0, -k * w * w), cq.Vector(w, k * w * w)])
            expected = w * math.hypot(1, 2 * k * w) + math.asinh(2 * k * w) / (2 * k)
            for name, edge in (("bezier", bezier), ("spline", bezier.toNURBS())):
                with self.subTest(k=k, edge=name):
                    self.assert_length(edge, expected)
        bent = cq.Edge.makeSpline([cq.Vector(0, 0), cq.Vector(1, 50), cq.Vector(2, 0)])
        self.assert_length(bent, chord_length(bent, 100_000))

    def test_perimeters_of_faces_with_such_rims(self):
        plate = cq.Workplane().rect(60, 40).ellipse(20, 5).extrude(3)
        self.assertEqual([round(face_metadata(face.wrapped, 0, 0)["perimeter"] - 200, 7)
                          for face in plate.faces("|Z").vals()], [round(ellipse_length(20, 5), 7)] * 2)
        preview = worker.make_preview(plate.val())
        rims = [edge["length"] for edge in preview["topology"]["edges"] if edge["type"] == "ELLIPSE"]
        self.assertEqual([round(length, 7) for length in rims], [round(ellipse_length(20, 5), 7)] * 2)

    def test_a_perimeter_counts_every_edge_its_wires_run_along(self):
        # Two rectangles whose outlines meet in a corner, as one wire.
        def outline(points):
            corners = [cq.Vertex.makeVertex(*point, 0).wrapped for point in points]
            return [BRepBuilderAPI_MakeEdge(*ends).Edge() for ends in zip(corners, corners[1:] + corners[:1])]
        def face(edges):
            builder, wire = BRep_Builder(), TopoDS_Wire()
            builder.MakeWire(wire)
            for edge in edges:
                builder.Add(wire, edge)
            return BRepBuilderAPI_MakeFace(gp_Pln(), wire).Face()

        first, second = [(0, 0), (3, 0), (3, 4), (0, 4)], [(0, 0), (-5, 0), (-5, -2), (0, -2)]
        prism = cq.Solid.extrudeLinear(cq.Face(face(outline(first) + outline(second))), cq.Vector(0, 0, 2))
        ends = [face for face in prism.Faces() if abs(face.Area() - 22) < 1e-9]
        self.assertEqual([round(face_metadata(end.wrapped, 0, 0)["perimeter"], 9) for end in ends], [28, 28])
        # A line drawn inside a face bounds nothing.
        line = cq.Edge.makeLine(cq.Vector(1, 1), cq.Vector(2, 1)).wrapped.Oriented(TopAbs_INTERNAL)
        marked = face([*outline(first), line])
        self.assertEqual(len(cq.Face(marked).Edges()), 5)
        self.assertAlmostEqual(face_metadata(marked, 0, 0)["perimeter"], 14)


class SeamPerimeterTests(unittest.TestCase):
    """A smooth seam bounds nothing, wherever it is and whatever else does. A
    face that meets itself at an angle is bounded there on both sides."""

    def assert_perimeters(self, shape, kind, expected):
        """The perimeters of a shape's faces of a type, None for a face
        without one, alone, moved, reversed and in a preview."""
        located = shape.moved(cq.Location((12, -7, 4), (1, 2, 0), 37))
        reversed_faces = [cq.Face(face.wrapped.Reversed()) for face in shape.Faces()]
        for name, faces in (("alone", shape.Faces()), ("located", located.Faces()), ("reversed", reversed_faces)):
            described = [face_metadata(face.wrapped, 0, 0) for face in faces]
            with self.subTest(path=name):
                self.check(described, kind, expected)
        # Located instances share what the first one's description reads.
        preview = worker.make_preview(cq.Compound.makeCompound([shape, shape.moved(cq.Location((90, 0, 0)))]))
        with self.subTest(path="preview"):
            self.check(preview["topology"]["faces"], kind, expected * 2)

    def check(self, described, kind, expected):
        actual = [item.get("perimeter") for item in described if item["type"] == kind]
        self.assertEqual([value is None for value in actual], [value is None for value in expected])
        for value, reference in zip(actual, expected):
            if reference is not None:
                self.assertAlmostEqual(value, reference, places=6)

    @staticmethod
    def drilled_rim(radius, drill):
        """The length of a hole's rim on a cylinder that it enters squarely."""
        angles = 2 * math.pi * np.arange(2_000) / 2_000
        across = drill * np.cos(angles)
        depth = across * drill * np.sin(angles) / np.sqrt(radius**2 - across**2)
        return np.hypot(drill, depth).mean() * 2 * math.pi

    def test_complete_round_faces(self):
        plate = cq.Workplane().box(40, 40, 10).faces(">Z").workplane().hole(10).val()
        self.assert_perimeters(plate, "CYLINDER", [20 * math.pi])
        self.assert_perimeters(cq.Solid.makeCone(6, 2, 5), "CONE", [16 * math.pi])
        self.assert_perimeters(cq.Solid.makeCone(6, 0, 5), "CONE", [12 * math.pi])
        self.assert_perimeters(cq.Solid.makeSphere(3, angleDegrees1=-90, angleDegrees2=90), "SPHERE", [None])
        self.assert_perimeters(cq.Solid.makeTorus(5, 1), "TORUS", [None])
        self.assert_perimeters(cq.Workplane().ellipse(20, 5).extrude(8).val(), "EXTRUSION", [2 * ellipse_length(20, 5)])
        self.assert_perimeters(cq.Solid.makeCylinder(4, 9).toNURBS().Solids()[0], "BSPLINE", [16 * math.pi, 8 * math.pi, 8 * math.pi])

    def test_faces_that_meet_themselves(self):
        # The closed outline bends by this much at its ends.
        points = [(0, 0), (-8, 2.4), (-14, 0), (-8, -2.4), (0, 0)]
        for degrees, creased in ((120, True), (1.05, True), (0.95, False), (0, False)):
            turn = math.radians(degrees) / 2
            outline = cq.Edge.makeSpline([cq.Vector(*point) for point in points], tangents=[
                cq.Vector(-math.sin(turn), math.cos(turn)), cq.Vector(math.sin(turn), math.cos(turn))])
            around = chord_length(outline)
            for name, height, shape, kind in (
                    ("extruded", 20, cq.Solid.extrudeLinear(cq.Wire.assembleEdges([outline]), [], cq.Vector(0, 0, 20)), "EXTRUSION"),
                    ("lofted", 20, cq.Solid.makeLoft([cq.Wire.assembleEdges([edge]) for edge in (
                        outline, outline.translate(cq.Vector(0, 0, 20)))], True), None)):
                with self.subTest(degrees=degrees, shape=name):
                    kind = kind or next(face.geomType() for face in shape.Faces() if face.geomType() != "PLANE")
                    self.assert_perimeters(shape, kind, [2 * around + 2 * height * creased])
                    seams = [edge.get("seam") for edge in worker.make_preview(shape)["topology"]["edges"] if not edge["closed"]]
                    self.assertEqual(seams, [None if creased else True])

    def test_round_faces_with_holes_across_and_beside_the_seam(self):
        rims = 2 * 2 * math.pi * 12
        for name, turn, count in (("beside", 90, 1), ("across", 0, 1), ("both", 0, 2)):
            drill = cq.Workplane("YZ").circle(3).extrude(20, both=count == 2).rotate((0, 0, 0), (0, 0, 1), turn)
            post = cq.Workplane().circle(12).extrude(15, both=True).cut(drill).val()
            with self.subTest(holes=name):
                wall = next(face for face in post.Faces() if abs(face_metadata(face.wrapped, 0, 0).get("radius", 0) - 12) < 1e-9)
                self.assertAlmostEqual(face_metadata(wall.wrapped, 0, 0)["perimeter"],
                                       rims + count * self.drilled_rim(12, 3), places=4)

    def test_partial_faces_that_end_at_the_seam(self):
        # Halves of one cylinder's surface, split where its seam is.
        shape = cq.Workplane().circle(5).extrude(8).val()
        cutter = cq.Face.makePlane(40, 40, cq.Vector(), cq.Vector(0, 1, 0))
        halves = shape.split(cutter).Solids()
        self.assertEqual(len(halves), 2)
        walls = [face for half in halves for face in half.Faces() if face.geomType() == "CYLINDER"]
        self.assertTrue(all(any(BRep_Tool.IsClosed_s(edge.wrapped, wall.wrapped) for edge in wall.Edges()) for wall in walls),
                        "The halves must keep their edges on the closed surface's seam.")
        for half in halves:
            self.assert_perimeters(half, "CYLINDER", [10 * math.pi + 16])
        quarter = cq.Workplane().moveTo(5, 0).circle(2).extrude(3).intersect(cq.Workplane().rect(5, 5).extrude(3).translate((7.5, 2.5, 0))).val()
        self.assert_perimeters(quarter, "CYLINDER", [2 * math.pi + 6])


class SplineMeasurementTests(unittest.TestCase):
    """Splines of many spans measure as accurately as analytic geometry.

    The references are closed forms of integrals along the outline, summed
    over spline samples too dense to matter, never OpenCascade's integrals.
    """
    @staticmethod
    def foil(chord=100, count=24):
        """One closed spline around a symmetric 12% airfoil."""
        def half(x):
            return 0.6 * (0.2969 * math.sqrt(x) - 0.1260 * x - 0.3516 * x**2 + 0.2843 * x**3 - 0.1036 * x**4)
        stations = [(1 + math.cos(math.pi * index / count)) / 2 for index in range(count + 1)]
        points = ([(chord * x, chord * half(x)) for x in stations]
                  + [(chord * x, -chord * half(x)) for x in reversed(stations[1:-1])])
        return cq.Workplane("XY").spline(points, periodic=True).close()

    @staticmethod
    def knob(count=36, periodic=True):
        points = [((20 + 1.5 * math.cos(6 * angle)) * math.cos(angle), (20 + 1.5 * math.cos(6 * angle)) * math.sin(angle))
                  for angle in (2 * math.pi * index / count for index in range(count))]
        outline = cq.Workplane("XY")
        return (outline.spline(points, periodic=True) if periodic else outline.spline(points + points[:1])).close()

    @staticmethod
    def samples(edge, count=40_000):
        """Midpoints of equal parameter steps, and the outline's derivatives over them."""
        from OCP.BRepAdaptor import BRepAdaptor_Curve
        from OCP.gp import gp_Vec
        curve, point, tangent = BRepAdaptor_Curve(edge.wrapped), gp_Pnt(), gp_Vec()
        first, step = curve.FirstParameter(), (curve.LastParameter() - curve.FirstParameter()) / count
        points, tangents = np.empty((count, 3)), np.empty((count, 3))
        for index in range(count):
            curve.D1(first + (index + 0.5) * step, point, tangent)
            points[index], tangents[index] = point.Coord(), tangent.Coord()
        return points, tangents * step

    def outline(self, wire):
        """The length, area and centroid of a planar outline in XY."""
        points, steps = self.samples(wire.val().Edges()[0])
        cross = points[:, 0] * steps[:, 1] - points[:, 1] * steps[:, 0]
        area = cross.sum() / 2
        return (np.linalg.norm(steps, axis=1).sum(), abs(area),
                [(points[:, axis] * cross).sum() / (3 * area) for axis in (0, 1)])

    def assert_measures(self, shape, volume, area, centroid, tolerance=1e-6):
        """Every path to a design's measurements agrees with the reference."""
        stats = {}
        worker.validate_shape(shape, preview_stats=stats)
        solids, properties = stats["solids"], stats["solidProperties"]
        self.assertTrue(math.isclose(stats["volume"], volume, rel_tol=tolerance), (stats["volume"], volume))
        self.assertTrue(math.isclose(stats["area"], area, rel_tol=tolerance), (stats["area"], area))
        self.assertAlmostEqual(sum(part["volume"] for part in properties), stats["volume"], places=9)
        self.assertAlmostEqual(sum(part["area"] for part in properties), stats["area"], places=9)
        size = max(np.ptp(np.reshape(stats["bounds"], (2, 3)), axis=0))
        mean = np.sum([np.multiply(part["centroid"], part["volume"]) for part in properties], axis=0) / stats["volume"]
        self.assertLess(np.abs(mean - centroid).max(), size * tolerance)
        for index, (solid, part, faces) in enumerate(zip(solids, properties, stats["faceSurfaces"])):
            alone = part_metadata(solid, index)
            self.assertEqual((alone["volume"], alone["area"], alone["centroid"]),
                             (part["volume"], part["area"], part["centroid"]))
            self.assertAlmostEqual(sum(value for value, _ in faces), part["area"], places=9)
            for face, (value, center) in zip(solid.Faces(), faces):
                described = face_metadata(face.wrapped, index, 0)
                self.assertTrue(math.isclose(described["area"], value, rel_tol=1e-9))
                self.assertLess(np.abs(np.subtract(described["center"], center)).max(), size * 1e-7)
        return stats

    def test_extruded_outlines_with_holes_locations_mirrors_and_compounds(self):
        for name, wire in (("foil", self.foil()), ("knob", self.knob()), ("nonperiodic knob", self.knob(periodic=False))):
            length, area, (x, y) = self.outline(wire)
            solid = wire.extrude(30)
            with self.subTest(outline=name):
                self.assert_measures(solid.val(), area * 30, length * 30 + 2 * area, (x, y, 15))
            hole = np.array([30 if name == "foil" else 5, 0])
            drilled = solid.cut(cq.Workplane("XY").center(*hole).circle(3).extrude(30)).val()
            section = area - 9 * math.pi
            center = [*((area * np.array((x, y)) - 9 * math.pi * hole) / section), 15]
            surface = (length + 6 * math.pi) * 30 + 2 * section
            with self.subTest(outline=name, hole=True):
                self.assert_measures(drilled, section * 30, surface, center)
            location = cq.Location((120, -340, 56), (1, 2, 3), 37)
            moved = cq.Vertex.makeVertex(*center).moved(location).toTuple()
            located, mirrored = drilled.moved(location), drilled.mirror("XZ", (0, 50, 0))
            reflected = [center[0], 100 - center[1], center[2]]
            with self.subTest(outline=name, located=True):
                self.assert_measures(located, section * 30, surface, moved)
            with self.subTest(outline=name, mirrored=True):
                self.assert_measures(mirrored, section * 30, surface, reflected)
            with self.subTest(outline=name, compound=True):
                self.assert_measures(cq.Compound.makeCompound([drilled, located, mirrored]), section * 90, surface * 3,
                                     np.mean([center, moved, reflected], axis=0))

    def test_a_preview_shows_the_validated_measurements_and_measures_them_alike_alone(self):
        length, area, (x, y) = self.outline(self.knob())
        solid = self.knob().extrude(30).val()
        shape = cq.Compound.makeCompound([solid, solid.moved(cq.Location((50, 0, 0)))])
        stats = self.assert_measures(shape, area * 60, length * 60 + 4 * area, (x + 25, y, 15))
        validated, direct = worker.make_preview(shape, preview_stats=stats), worker.make_preview(shape)
        for preview in (validated, direct):
            self.assertTrue(math.isclose(preview["volume"], area * 60, rel_tol=1e-6))
            self.assertTrue(math.isclose(preview["area"], length * 60 + 4 * area, rel_tol=1e-6))
            for part in preview["topology"]["parts"]:
                self.assertTrue(math.isclose(part["volume"], area * 30, rel_tol=1e-6))

    def test_ruled_loft_between_scaled_outlines(self):
        wire = self.knob().val()
        _, area, center = self.outline(self.knob())
        scale, height = 0.6, 25
        top = wire.scale(scale).translate(cq.Vector(0, 0, height))
        solid = cq.Solid.makeLoft([wire, top], True)
        # A section's area falls with the square of its scale.
        volume = area * height * (1 + scale + scale**2) / 3
        heights = height * (1 + 2 * scale + 3 * scale**2) / (4 * (1 + scale + scale**2))
        points, steps = self.samples(wire.Edges()[0])
        nodes, weights = np.polynomial.legendre.leggauss(12)
        sides = sum(weight / 2 * np.linalg.norm(np.cross(
            (1 + (scale - 1) * (node + 1) / 2) * steps, points * (scale - 1) + [0, 0, height]), axis=1).sum()
            for node, weight in zip(nodes, weights))
        third = (1 + scale + scale**2 + scale**3) / 4 / ((1 + scale + scale**2) / 3)
        self.assert_measures(solid, volume, sides + area * (1 + scale**2), [*(np.multiply(center, third)), heights])

    def test_revolved_profile(self):
        profile = [(22 + 6 * math.sin(index / 3), 4 * index) for index in range(16)]
        wire = cq.Workplane("XZ").spline(profile)
        points, steps = self.samples(wire.val())
        solid = wire.lineTo(0, 60).lineTo(0, 0).close().revolve(360, (0, 0, 0), (0, 1, 0)).val()
        radius, height = points[:, 0], points[:, 2]
        volume = math.pi * (radius**2 * steps[:, 2]).sum()
        area = 2 * math.pi * (radius * np.linalg.norm(steps, axis=1)).sum() + math.pi * (profile[0][0]**2 + profile[-1][0]**2)
        self.assert_measures(solid, volume, area, (0, 0, math.pi * (radius**2 * height * steps[:, 2]).sum() / volume))

    def test_shelled_outline_has_parallel_walls(self):
        points = [((24 + 2 * math.cos(3 * angle)) * math.cos(angle), (24 + 2 * math.cos(3 * angle)) * math.sin(angle))
                  for angle in (math.pi * index / 12 for index in range(24))]
        wire = cq.Workplane("XY").spline(points, periodic=True).close()
        length, area, _ = self.outline(wire)
        # Walls of 2 mm inside a smooth outline leave an area of A - 2L + 4π.
        inner, depth = area - 2 * length + 4 * math.pi, 18
        solid = wire.extrude(20).faces(">Z").shell(-2).val()
        self.assertIn("OFFSET", {face.geomType() for face in solid.Faces()})
        volume, centroid = _shape_measurements(solid, volume=True)
        self.assertTrue(math.isclose(volume, area * 20 - inner * depth, rel_tol=1e-5), (volume, area * 20 - inner * depth))
        surface = length * 20 + (length - 4 * math.pi) * depth + 2 * area
        self.assertTrue(math.isclose(_shape_measurements(solid)[0], surface, rel_tol=1e-5))
        self.assertAlmostEqual(centroid[2], (area * 200 - inner * depth * 11) / volume, places=3)

    def test_cut_ellipsoid(self):
        sphere = cq.Workplane("XY").sphere(1).val()
        ellipsoid = sphere.transformGeometry(cq.Matrix([[20, 0, 0, 0], [0, 10, 0, 0], [0, 0, 10, 0], [0, 0, 0, 1]]))
        solid = cq.Workplane(obj=ellipsoid).cut(cq.Workplane("XY").box(100, 100, 100).translate((0, 0, -54))).val()
        # Sections above z = -4 are ellipses of area 200π(1 - z²/100).
        volume = 200 * math.pi * (14 - (1000 + 64) / 300)
        moment = 200 * math.pi * ((100 - 16) / 2 - (10_000 - 256) / 400)
        measured, centroid = _shape_measurements(solid, volume=True)
        self.assertTrue(math.isclose(measured, volume, rel_tol=1e-6), (measured, volume))
        self.assertLess(np.abs(np.subtract(centroid, (0, 0, moment / volume))).max(), 1e-5)

    def test_single_span_shapes_keep_one_native_integral(self):
        for solid in PreviewPropertyTests.solids():
            self.assertEqual(worker._spanned_faces(solid)[0], {})


if __name__ == "__main__":
    unittest.main()
