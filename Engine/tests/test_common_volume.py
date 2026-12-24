"""The common volume of a clearance check, against the parts' exact forms."""
import json
import math
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock

import cadquery as cq
import numpy as np
from OCP.BRepBuilderAPI import BRepBuilderAPI_NurbsConvert
from OCP.ShapeAnalysis import ShapeAnalysis_ShapeTolerance
from OCP.TopTools import TopTools_ListOfShape

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker


def turned(outline):
    """A solid turned around Z from an outline in the XZ plane."""
    return outline.close().revolve(360, (0, 0, 0), (0, 1, 0)).val()


# Each part with whether points are inside it.
WHEEL = (turned(cq.Workplane("XZ").moveTo(0, -6).lineTo(18, -6).threePointArc((24, 0), (18, 6)).lineTo(0, 6)),
         lambda x, y, z: (abs(z) <= 6) & (np.hypot(x, y) <= 18 + np.sqrt(np.maximum(0, 36 - z * z))))
TORUS = cq.Solid.makeTorus(14, 5), lambda x, y, z: (np.hypot(x, y) - 14) ** 2 + z * z <= 25
OVAL = (cq.Workplane().ellipse(16, 9).extrude(6, both=True).val(),
        lambda x, y, z: (abs(z) <= 6) & ((x / 16) ** 2 + (y / 9) ** 2 <= 1))
RING = (cq.Workplane().circle(17).circle(11).extrude(5, both=True).val(),
        lambda x, y, z: (abs(z) <= 5) & (np.hypot(x, y) <= 17) & (np.hypot(x, y) >= 11))
BALL = (turned(cq.Workplane("XZ").moveTo(0, -15).threePointArc((15, 0), (0, 15))),
        lambda x, y, z: x * x + y * y + z * z <= 225)
BLOCK = cq.Workplane().box(40, 40, 40).val()
ROD = cq.Workplane().circle(5).extrude(20, both=True).val()
SOCKET = cq.Workplane().box(40, 40, 40).cut(cq.Workplane().sphere(15)).cut(
    cq.Workplane().box(50, 50, 30).translate((0, 0, 20))).val()


def placed(offset=(0, 0, 0), axis=(0, 0, 1), angle=0):
    return cq.Location(cq.Vector(*offset), cq.Vector(*axis), angle)


def matrix(placement):
    placement = placement.wrapped.Transformation()
    return [placement.Value(row, column) for row in range(1, 4) for column in range(1, 5)] + [0, 0, 0, 1]


def common_volume(first, second, placement, step=0.25):
    """The volume inside both parts, summed over a grid."""
    axis = np.arange(-25 + step / 2, 25, step)
    points = np.array(np.meshgrid(axis, axis, axis)).reshape(3, -1)
    points = points[:, first(*points)]
    inverse = np.array(matrix(placement.inverse)).reshape(4, 4)
    return second(*(inverse[:3, :3] @ points + inverse[:3, 3:])).sum() * step ** 3


class CommonVolumeTests(unittest.TestCase):
    def clearance(self, first, second, placements):
        """The clearance of two parts for each placement of the second."""
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            worker.write_brep(cq.Compound.makeCompound([first, second.copy()]), folder / "source.brep")
            request = folder / "request.json"
            request.write_text(json.dumps({
                "brepAsset": "source.brep", "operation": "clearance", "pairs": [[[0], [1]]],
                "poses": [[{"solid": 1, "matrix": matrix(placement)}] for placement in placements]}))
            return [item for item, in worker.run(request, folder / "output", 2)["samples"]]

    def test_an_overlap_is_never_reported_as_contact_or_as_less(self):
        # OpenCascade's Boolean loses all or some of the common volume here.
        for name, (first, inside_first), (second, inside_second), placement in (
                ("wheels", WHEEL, WHEEL, placed((-3.6, 0.4, -4.3), (-0.7, -0.2, 0.7), 58)),
                ("torus and oval", TORUS, OVAL, placed((-3, 4, -3), (1, 0, -0.1), 181)),
                ("tori", TORUS, TORUS, placed((5, 0, 8), (-1, -0.2, -0.1), 3)),
                ("rings", RING, RING, placed((6, -13, 0), (-0.8, -0.2, -0.5), 46)),
                ("one of two lumps of rings", RING, RING, placed((2, -2, 0), (0.7, -0.4, -0.5), 213)),
                ("one of two lumps of tori", TORUS, TORUS, placed((0, -3, -1), (-1, 0, 0.1), 80))):
            with self.subTest(parts=name):
                expected = common_volume(inside_first, inside_second, placement)
                self.assertGreater(expected, 100)
                item, = self.clearance(first, second, [placement])
                self.assertLessEqual(item["distance"], worker.CONTACT_DISTANCE)
                if item["overlapVolume"] is not None:
                    self.assertAlmostEqual(item["overlapVolume"] / expected, 1, delta=0.02)

    def test_a_part_pressed_into_its_own_pocket_is_not_contact(self):
        # OpenCascade's Boolean takes the matching faces for the same here. The
        # volume is the pressed area as seen along the way, times the depth.
        block = cq.Workplane().box(60, 60, 60)
        for name, pocket, part, way, depths, area in (
                ("ring in a groove", block.translate((0, 0, -30)).cut(cq.Workplane(TORUS[0])), TORUS[0],
                 (0, 0, -1), (0.003, 0.01, 0.03), 280 * math.pi),
                ("wheel in a cavity", block.cut(cq.Workplane(WHEEL[0])), WHEEL[0], (0.6, 0.8, 0), (0.1,), 432 + 36 * math.pi)):
            for depth in depths:
                with self.subTest(part=name, depth=depth):
                    item, = self.clearance(pocket.val(), part, [placed([depth * value for value in way])])
                    self.assertLessEqual(item["distance"], worker.CONTACT_DISTANCE)
                    if item["overlapVolume"] is not None:
                        self.assertAlmostEqual(item["overlapVolume"] / (area * depth), 1, delta=0.01)

    def test_a_point_is_inside_only_behind_the_nearest_face(self):
        solid = cq.Shape.cast(BRepBuilderAPI_NurbsConvert(SOCKET.wrapped, True).Shape()).Solids()[0]
        for direction in ((1, 2, -3), (-2, 1, -1)):
            direction = np.array(direction) / np.linalg.norm(direction)
            for distance, inside in ((14.9998, False), (15.0002, True), (19, True)):
                with self.subTest(direction=direction, distance=distance):
                    self.assertEqual(worker._behind_nearest_face(solid, distance * direction, cq), inside)

    def test_contact_and_overlap_keep_their_volumes(self):
        bore = cq.Workplane().box(40, 40, 40).cut(cq.Workplane().circle(5).extrude(40, both=True)).val()
        for name, first, second, placement, volume in (
                ("flush faces", BLOCK, BLOCK, placed((7, 5, 40), angle=20), 0),
                ("an edge on a face", BLOCK, BLOCK, placed((0, 0, 20 + 20 * math.sqrt(2)), (1, 0, 0), 45), 0),
                ("parallel rods", ROD, ROD, placed((6, 8, 7), angle=70), 0),
                ("crossed rods", ROD, ROD, placed((10, 0, 3), (1, 0, 0), 65), 0),
                ("a rod on a face", BLOCK, ROD, placed((3, 2, 25), (1, 0, 0), 90), 0),
                ("a rod in a bore", bore, ROD, placed((0, 0, 7), angle=33), 0),
                ("a ball on a face", BLOCK, BALL[0], placed((3, 2, 35), (1, 2, 3), 50), 0),
                ("a ball in a socket", SOCKET, BALL[0], placed(angle=40), 0),
                ("a rod in a block", BLOCK, ROD, placed((3, 2, 10)), 25 * math.pi * 30),
                ("a rod inside a block", BLOCK.scale(2), ROD, placed((3, 2, 1), (1, 2, 3), 50), 25 * math.pi * 40),
                ("a slight overlap", BLOCK, BLOCK, placed((0, 0, 39.99)), 16)):
            with self.subTest(parts=name):
                item, = self.clearance(first, second, [placement])
                self.assertLessEqual(item["distance"], worker.CONTACT_DISTANCE)
                self.assertIsNotNone(item["overlapVolume"])
                self.assertAlmostEqual(item["overlapVolume"], volume, places=5)

    def test_a_common_shape_that_lacks_an_overlap_is_noticed(self):
        nothing = cq.Compound.makeCompound([]).wrapped
        for name, first, second, placement, overlaps in (
                ("blocks", BLOCK, BLOCK, placed((30, 25, 10), (1, 2, 3), 20), True),
                ("a corner in a face", BLOCK, BLOCK, placed((0, 0, 20 + 20 * math.sqrt(3) - 0.05), (1, -1, 0),
                                                           math.degrees(math.acos(1 / math.sqrt(3)))), True),
                ("a rod through a block", BLOCK, ROD, placed((18, 0, 0), (1, 0, 0), 80), True),
                ("a slight overlap", BLOCK, BLOCK, placed((3, 2, 39.99), angle=10), True),
                ("a ball pressed into its socket", SOCKET, BALL[0], placed((0, 0, -0.01)), True),
                ("a ball in its socket", SOCKET, BALL[0], placed(angle=40), False),
                ("flush faces", BLOCK, BLOCK, placed((7, 5, 40), angle=20), False),
                ("parallel rods", ROD, ROD, placed((6, 8, 7), angle=70), False)):
            with self.subTest(parts=name):
                second = second.moved(placement)
                common = worker.common_shape(first, second)
                volume = worker._shape_measurements(cq.Shape.cast(common.Shape()), volume=True)[0]
                self.assertFalse(worker.lost_overlap(common, volume, [first], [second], cq))
                emptied = SimpleNamespace(Shape=lambda: nothing, SectionEdges=common.SectionEdges)
                self.assertEqual(worker.lost_overlap(emptied, 0, [first], [second], cq), overlaps)
        # Without the curves, and with a common shape that has no volume.
        flat = SimpleNamespace(Shape=lambda: BLOCK.Faces()[0].wrapped, SectionEdges=TopTools_ListOfShape)
        for depth, overlaps in ((0.01, True), (0, False)):
            pressed = BALL[0].moved(placed((0, 0, -depth)))
            self.assertEqual(worker.lost_overlap(flat, 0, [SOCKET], [pressed], cq), overlaps)

    def test_an_inside_out_common_solid_is_not_contact(self):
        placement = placed((30, 25, 10), (1, 2, 3), 20)
        with mock.patch("worker.common_shape", side_effect=lambda first, second, whole=worker.common_shape:
                        self.reversed_result(whole(first, second))):
            item, = self.clearance(BLOCK, BLOCK, [placement])
        self.assertIsNone(item["overlapVolume"])

    def reversed_result(self, common):
        shape = common.Shape().Reversed()
        return SimpleNamespace(Shape=lambda: shape, SectionEdges=common.SectionEdges, IsDone=common.IsDone,
                               IsDeleted=common.IsDeleted)

    def test_a_common_shape_leaves_both_parts_as_they_are(self):
        # A ball of the bore's size slides through it.
        bore = cq.Workplane().box(40, 40, 40).cut(cq.Workplane().circle(15).extrude(40, both=True)).val()
        parts = [worker.apply_geometry_tolerance(part.copy()) for part in (bore, BALL[0])]
        for height in range(-18, 3, 2):
            with self.subTest(height=height):
                common = worker.common_shape(parts[0], parts[1].moved(placed((0, 0, height), (1, 0, 1), 175)))
                self.assertTrue(common.IsDone())
                volume = worker._shape_measurements(cq.Shape.cast(common.Shape()), volume=True)[0]
                self.assertAlmostEqual(volume, 0, places=5)
                for part in parts:
                    self.assertAlmostEqual(ShapeAnalysis_ShapeTolerance().Tolerance(part.wrapped, 1),
                                           worker.GEOMETRY_TOLERANCE_MM)


if __name__ == "__main__":
    unittest.main()
