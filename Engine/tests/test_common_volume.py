"""The common volume of a clearance check."""
from pathlib import Path
import sys
import unittest

import cadquery as cq
from OCP.ShapeAnalysis import ShapeAnalysis_ShapeTolerance

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker


def turned(outline):
    """A solid turned around Z from an outline in the XZ plane."""
    return outline.close().revolve(360, (0, 0, 0), (0, 1, 0)).val()


BALL = turned(cq.Workplane("XZ").moveTo(0, -15).threePointArc((15, 0), (0, 15)))


def placed(offset=(0, 0, 0), axis=(0, 0, 1), angle=0):
    return cq.Location(cq.Vector(*offset), cq.Vector(*axis), angle)


class CommonVolumeTests(unittest.TestCase):
    def test_a_common_shape_leaves_both_parts_as_they_are(self):
        # A ball of the bore's size slides through it.
        bore = cq.Workplane().box(40, 40, 40).cut(cq.Workplane().circle(15).extrude(40, both=True)).val()
        parts = [worker.apply_geometry_tolerance(part.copy()) for part in (bore, BALL)]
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
