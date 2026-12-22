"""Exact preview measurements reuse native integrals without losing semantics."""
import math
from pathlib import Path
import sys
import unittest

import cadquery as cq
import numpy as np
from OCP.BRep import BRep_Builder
from OCP.BRepMesh import BRepMesh_IncrementalMesh
from OCP.Poly import Poly_Triangle, Poly_Triangulation
from OCP.TopAbs import TopAbs_EDGE
from OCP.TopExp import TopExp_Explorer
from OCP.TopoDS import TopoDS_Face
from OCP.gp import gp_Pnt

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker
from worker import _shape_measurements, _wire_length, edge_metadata, face_metadata, part_metadata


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
                        self.assertEqual(metadata["perimeter"], sum(wire.Length() for wire in candidate.Wires()))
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
                    self.assertEqual(metadata["length"], candidate.Length())
                    self.assertEqual(metadata["startPoint"], list(candidate.startPoint().toTuple()))
                    self.assertEqual(metadata["endPoint"], list(candidate.endPoint().toTuple()))
                    self.assertEqual(metadata["closed"], candidate.IsClosed())
        self.assertTrue({"LINE", "CIRCLE", "ELLIPSE", "BSPLINE"} <= types)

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

    def test_wire_integrals_retain_single_curves_closed_seams_holes_and_composite_boundaries(self):
        annulus = cq.Workplane("XY").circle(5).circle(2).extrude(1).val()
        cylinder = cq.Solid.makeCylinder(3, 5)
        side = next(face for face in cylinder.Faces() if face.geomType() == "CYLINDER")
        seam_wire = side.Wires()[0]
        explorer = TopExp_Explorer(seam_wire.wrapped, TopAbs_EDGE)
        occurrences = []
        while explorer.More():
            occurrences.append(explorer.Current())
            explorer.Next()
        self.assertTrue(any(first.IsSame(second) for index, first in enumerate(occurrences)
                            for second in occurrences[index + 1:]),
                        "The cylindrical face fixture must retain both occurrences of its seam.")
        annular_face = next(face for face in annulus.Faces() if len(face.Wires()) == 2)
        self.assertEqual(face_metadata(annular_face.wrapped, 0, 0)["perimeter"],
                         sum(wire.Length() for wire in annular_face.Wires()))
        wires = [cq.Wire.assembleEdges([cq.Edge.makeCircle(3)]),
                 cq.Wire.assembleEdges([cq.Edge.makeCircle(3, angle1=20, angle2=160)]), seam_wire]
        for solid in self.solids() + [annulus]:
            wires.extend(wire for face in solid.Faces() for wire in face.Wires())
        for index, wire in enumerate(wires):
            with self.subTest(wire=index):
                self.assertEqual(_wire_length(wire.wrapped), wire.Length(),
                                 "Use the same native integration path, not a sum of separately integrated edges.")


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
