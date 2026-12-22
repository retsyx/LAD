"""Closest points across the gaps of OpenCascade's extrema solver.

Each pose puts an edge of one convex part against a curved face of another at a
known gap, with the outward directions there opposed. Parallel planes through
the two points then separate the parts, so the points are the closest ones and
the gap is the exact distance.
"""
import json
import math
from pathlib import Path
import sys
import tempfile
import unittest

import cadquery as cq
from OCP.BRepBuilderAPI import BRepBuilderAPI_NurbsConvert
from OCP.BRepTools import BRepTools
from OCP.gp import gp_Ax1, gp_Ax3, gp_Dir, gp_Pnt, gp_Trsf

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from worker import CONTACT_DISTANCE, _shape_entities, posed_solids, run, write_brep


def turned(outline):
    """A solid turned around Z from an outline in the XZ plane."""
    return outline.close().revolve(360, (0, 0, 0), (0, 1, 0)).val()


def half(solid):
    """The half of a turned solid from 250° to 430°."""
    cutter = cq.Workplane().box(100, 200, 100).translate((50, 0, 0)).rotate((0, 0, 0), (0, 0, 1), -20).val()
    return solid.intersect(cutter).clean().Solids()[0]


def spot(angle, tilt, radius, height):
    """A point of a turned solid with the outward direction there."""
    angle, tilt = math.radians(angle), math.radians(tilt)
    return ((radius * math.cos(angle), radius * math.sin(angle), height),
            (math.cos(tilt) * math.cos(angle), math.cos(tilt) * math.sin(angle), math.sin(tilt)))


def rim_spot(angle, tilt):
    return spot(angle, tilt, 18 + 6 * math.cos(math.radians(tilt)), 6 * math.sin(math.radians(tilt)))


def ball_spot(angle, tilt):
    return spot(angle, tilt, 15 * math.cos(math.radians(tilt)), 15 * math.sin(math.radians(tilt)))


def cone_spot(angle, height):
    return spot(angle, math.degrees(math.atan2(10, 16)), 11 - height * 10 / 16, height)


def facing(point, outward, target, normal, spin):
    """The placement that moves a point to a target and turns its outward
    direction against a normal, spun around that."""
    end = gp_Ax3(gp_Pnt(*target), gp_Dir(*normal).Reversed())
    end.Rotate(gp_Ax1(end.Location(), end.Direction()), spin)
    placement = gp_Trsf()
    placement.SetDisplacement(gp_Ax3(gp_Pnt(*point), gp_Dir(*outward)), end)
    return placement


def matrix(placement):
    return [placement.Value(row, column) for row in range(1, 4) for column in range(1, 5)] + [0, 0, 0, 1]


WHEEL = turned(cq.Workplane("XZ").moveTo(0, -6).lineTo(18, -6).threePointArc((24, 0), (18, 6)).lineTo(0, 6))
CONE = turned(cq.Workplane("XZ").moveTo(0, -8).lineTo(16, -8).lineTo(6, 8).lineTo(0, 8))
CYLINDER = turned(cq.Workplane("XZ").moveTo(0, -8).lineTo(14, -8).lineTo(14, 8).lineTo(0, 8))
BALL = turned(cq.Workplane("XZ").moveTo(0, -15).threePointArc((15, 0), (0, 15)))
RIM = [rim_spot(angle, tilt) for angle in (15, 130, 275) for tilt in (-70, -40, -15, 20, 60)]

# Parts with a point inside an edge and the outward direction there.
BLOCK = cq.Workplane().box(10, 14, 8).val(), (1, -7, -4), (0, -0.6, -0.8)
DISC = CYLINDER, (0, 14, -8), (0, 0.6, -0.8)
OVAL = cq.Workplane().ellipse(10, 6).extrude(4, both=True).val(), (0, 6, -4), (0, 0.6, -0.8)


def slice_part():
    """A slice of a disc whose arcs run from 290° to 440°, at 320° of one."""
    arc = cq.Edge.makeCircle(20, cq.Vector(0, 0, -3), angle1=290, angle2=440)
    sides = [cq.Edge.makeLine(cq.Vector(0, 0, -3), end) for end in (arc.startPoint(), arc.endPoint())]
    solid = cq.Solid.extrudeLinear(cq.Wire.assembleEdges([sides[0], arc, sides[1]]), [], cq.Vector(0, 0, 6))
    return solid, *spot(320, math.degrees(math.asin(-0.8)), 20, -3)


class ClosestPointTests(unittest.TestCase):
    def assert_crosses_origin(self, shape, kind):
        """An angular range of a curved face goes past 360°, so that the test
        covers the gap."""
        ranges = [BRepTools.UVBounds_s(face.wrapped) for face in shape.Faces() if face.geomType() == kind]
        angles = [bounds[start:start + 2] for bounds in ranges for start in ((0, 2) if kind == "TORUS" else (0,))]
        self.assertTrue(any(first < math.tau - 0.1 and last > math.tau + 0.1 for first, last in angles), angles)

    def placed(self, spots, second, gap, spins=(0.3, 1.4)):
        """Per spot of a first part and spin: poses of both parts with an
        edge of the second at a gap from it, and the closest points."""
        base = cq.Location(cq.Vector(7, -4, 11), cq.Vector(1, 2, -0.5), 50).wrapped.Transformation()
        part, point, outward = second
        poses, closest = [], []
        for origin, normal in spots:
            target = [a + gap * b for a, b in zip(origin, normal)]
            for spin in spins:
                placement = base.Multiplied(facing(point, outward, target, normal, spin))
                poses.append([{"solid": 0, "matrix": matrix(base)}, {"solid": 1, "matrix": matrix(placement)}])
                closest.append([gp_Pnt(*end).Transformed(base).Coord() for end in (origin, target)])
        return poses, closest

    def operation(self, solids, spec):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            write_brep(cq.Compound.makeCompound(solids), folder / "source.brep")
            request = folder / "request.json"
            request.write_text(json.dumps({"brepAsset": "source.brep", **spec}))
            return run(request, folder / "output", 2)

    def assert_closest(self, solids, pose, owners, distance, points, features, gap, expected):
        self.assertAlmostEqual(distance, gap, places=6)
        self.assertAlmostEqual(math.dist(*points), distance, places=6)
        posed = posed_solids(solids, pose, cq)
        for point, feature, owner, true_point in zip(points, features, owners, expected):
            # An edge almost along a ruling leaves the points less certain than
            # the distance.
            self.assertLess(math.dist(point, true_point), 1e-2)
            self.assertEqual(feature["solidIndex"], owner)
            entity = _shape_entities(posed[owner], feature["kind"].capitalize())[feature["localIndex"]]
            self.assertLess(cq.Vertex.makeVertex(*point).distance(entity), 1e-6)

    def check_clearance(self, first, spots, second, gaps=(3.0, 0.01), spins=(0.3, 1.4)):
        solids = [first, second[0]]
        for gap in gaps:
            poses, closest = self.placed(spots, second, gap, spins)
            samples = self.operation(solids, {
                "operation": "clearance", "pairs": [[[0], [1]], [[1], [0]]], "poses": poses})["samples"]
            for index, (pose, sample, expected) in enumerate(zip(poses, samples, closest)):
                for item, owners in zip(sample, ((0, 1), (1, 0))):
                    with self.subTest(gap=gap, pose=index, owners=owners):
                        self.assert_closest(solids, pose, owners, item["distance"], item["closestPoints"],
                                            item["closestFeatures"], gap, [expected[owner] for owner in owners])

    def test_gaps_to_a_rim_turned_from_one_arc(self):
        self.assert_crosses_origin(WHEEL, "TORUS")
        for name, second in (("straight", BLOCK), ("circular", DISC), ("elliptical", OVAL)):
            with self.subTest(edge=name):
                self.check_clearance(WHEEL, RIM, second)

    def test_gaps_to_half_turned_faces(self):
        turns = (275, 300, 345)
        for solid, kind, spots, seconds in (
                (CONE, "CONE", [cone_spot(turn, height) for turn in turns for height in (-5, 0, 5)], (BLOCK, DISC)),
                (CYLINDER, "CYLINDER", [spot(turn, 0, 14, height) for turn in turns for height in (-3, 0, 4)], (OVAL,)),
                (BALL, "SPHERE", [ball_spot(turn, tilt) for turn in turns for tilt in (-50, 10, 40)], (OVAL,))):
            part = half(solid)
            self.assert_crosses_origin(part, kind)
            for index, second in enumerate(seconds):
                with self.subTest(face=kind, edge=index):
                    self.check_clearance(part, spots, second)

    def test_gaps_between_an_arc_and_a_freeform_rim(self):
        slice_ = slice_part()
        first, last = next(edge.bounds() for edge in slice_[0].Edges() if edge.geomType() == "CIRCLE")
        self.assertTrue(first < math.tau - 0.1 and last > math.tau + 0.1, (first, last))
        rim = cq.Shape.cast(BRepBuilderAPI_NurbsConvert(WHEEL.wrapped, True).Shape()).Solids()[0]
        self.check_clearance(rim, RIM[:5], slice_, gaps=(3.0,), spins=(2.5,))

    def test_gaps_to_a_cone_from_beyond_its_apex(self):
        # The cone would end at a height of 17.6. Facing its narrow end, much
        # of the edge is above that.
        self.check_clearance(CONE, [cone_spot(turn, height) for turn in (60, 150, 250) for height in (5, 6.5)], BLOCK,
                             gaps=(27.0, 80.0))

    def test_a_gap_to_one_part_of_a_group(self):
        solids = [cq.Solid.makeBox(5, 5, 5).translate((0, 0, 200)), BLOCK[0], WHEEL]
        for spots in (RIM[2:4], RIM[12:14]):
            poses, closest = self.placed(spots, BLOCK, 3.0)
            for records in poses:
                records[0]["solid"] = 2
            samples = self.operation(solids, {"operation": "clearance", "pairs": [[[0, 2], [1]], [[1], [0, 2]]],
                                              "poses": poses})["samples"]
            for pose, sample, (on_wheel, on_block) in zip(poses, samples, closest):
                for item, owners, expected in zip(sample, ((2, 1), (1, 2)), ((on_wheel, on_block), (on_block, on_wheel))):
                    with self.subTest(owners=owners):
                        self.assert_closest(solids, pose, owners, item["distance"], item["closestPoints"],
                                            item["closestFeatures"], 3.0, expected)

    def test_an_edge_that_enters_a_rim_interferes(self):
        # At one of the spots of RIM, OpenCascade's Boolean finds no overlap.
        poses, _ = self.placed([rim_spot(angle, tilt) for angle in (15, 130) for tilt in (-70, -40, -15, 20, 60)], DISC, -0.05)
        samples = self.operation([WHEEL, DISC[0]], {"operation": "clearance", "pairs": [[[0], [1]]], "poses": poses})["samples"]
        for index, (item,) in enumerate(samples):
            with self.subTest(pose=index):
                self.assertLessEqual(item["distance"], CONTACT_DISTANCE)
                self.assertGreater(item["overlapVolume"], 0)

    def test_measured_distances_of_parts_and_of_selected_features(self):
        solids = [WHEEL, BLOCK[0]]
        poses, closest = self.placed([rim_spot(130, -40), rim_spot(275, 20)], BLOCK, 3.0)
        face = next(index for index, item in enumerate(_shape_entities(WHEEL, "Face")) if item.geomType() == "TORUS")
        point = cq.Vertex.makeVertex(*BLOCK[1])
        edge = next(index for index, item in enumerate(_shape_entities(BLOCK[0], "Edge")) if item.distance(point) < 1e-9)
        for selection in ({"solidIndices": [0, 1]}, {"features": [{"kind": "face", "solidIndex": 0, "localIndex": face},
                                                                  {"kind": "edge", "solidIndex": 1, "localIndex": edge}]}):
            for index, (pose, expected) in enumerate(zip(poses, closest)):
                with self.subTest(selection=list(selection), pose=index):
                    report = self.operation(solids, {"operation": "measure", "solidTransforms": pose, **selection})
                    metrics = {metric["id"]: metric["values"] for metric in report["metrics"]}
                    self.assert_closest(solids, pose, (0, 1), metrics["pair:distance"][0],
                                        [metrics["pair:first"], metrics["pair:second"]],
                                        report["closestFeatures"], 3.0, expected)
                    for value, start, end in zip(metrics["pair:delta"], metrics["pair:first"], metrics["pair:second"]):
                        self.assertAlmostEqual(value, end - start)

    def test_measured_distance_of_a_vertex_and_a_cone(self):
        solids = [CONE, BLOCK[0].translate((40, 0, 14))]
        faces, vertices = _shape_entities(CONE, "Face"), _shape_entities(solids[1], "Vertex")
        cone = next(index for index, face in enumerate(faces) if face.geomType() == "CONE")
        vertex = next(index for index, item in enumerate(vertices) if item.distance(cq.Vertex.makeVertex(35, 7, 10)) < 1e-9)
        slope = math.atan2(10, 16)
        report = self.operation(solids, {"operation": "measure", "features": [
            {"kind": "vertex", "solidIndex": 1, "localIndex": vertex}, {"kind": "face", "solidIndex": 0, "localIndex": cone}]})
        distance = next(metric["values"][0] for metric in report["metrics"] if metric["id"] == "pair:distance")
        self.assertAlmostEqual(distance, (math.hypot(35, 7) - 11) * math.cos(slope) + 10 * math.sin(slope))


if __name__ == "__main__":
    unittest.main()
