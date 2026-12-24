"""Tapered extrusions of outlines with splines, which crash OpenCascade.

Expected volumes come from the distance to the outline: the section at a height
is every point farther inside than the height times the tangent of the taper,
or, where it grows, every point not farther outside.
"""
import math
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

import cadquery as cq
import cadquery.func
import numpy as np
from OCP.BRepAdaptor import BRepAdaptor_Curve
from cadquery.occ_impl import shapes
from scipy.spatial import cKDTree

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import tapers
import worker

AIRFOIL = """import numpy as np
x = (1 - np.cos(np.linspace(0, np.pi, 60))) / 2
y = 0.6 * (0.2969 * np.sqrt(x) - 0.126 * x - 0.3516 * x**2 + 0.2843 * x**3 - 0.1036 * x**4)
points = [(40 * a, 40 * b) for a, b in zip(x[::-1], y[::-1])] + [(40 * a, -40 * b) for a, b in zip(x[1:], y[1:])]
def airfoil(plane):
    return plane.spline(points[:-1] + points[:1]).close()
"""
AIRFOIL_AREA = 2 * 40 ** 2 * 0.6 * (0.2969 * 2 / 3 - 0.126 / 2 - 0.3516 / 3 + 0.2843 / 4 - 0.1036 / 5)
BLOCK = "block = cq.Workplane().box(60, 20, 10, centered=(False, True, False)).translate((-10, 0, -10))\n"
ON_BLOCK = "airfoil(block.faces('>Z').workplane(origin=(0, 0, 0)))"


def specification(script):
    return {"title": "Part", "summary": "Taper test.", "units": "mm", "script": script, "checking": True}


def build(script):
    return worker.build_shape(specification(script), 2)


def volume(shape):
    return worker._shape_measurements(shape, volume=True)[0]


def spline(points, **options):
    return cq.Edge.makeSpline([cq.Vector(*point) for point in points], **options)


def face(*outlines):
    outer, *holes = [cq.Wire.assembleEdges(edges) for edges in outlines]
    return cq.Face.makeFromWires(outer, holes)


def ring(radius, x=0):
    return [spline([(x + radius * math.cos(angle), radius * math.sin(angle)) for angle in np.linspace(0, 2 * math.pi, 9)[:-1]],
                   periodic=True)]


def taper(flat, height, angle):
    """The taper of a face, upwards whichever way the face looks."""
    solid = cq.Shape.cast(tapers.tapered_prism(flat.wrapped, height, height * math.tan(math.radians(angle))))
    return solid if flat.normalAt().z > 0 else solid.mirror("XY")


class Outline:
    """The outline of a face in the plane z = 0, as close points along each wire."""

    def __init__(self, flat, count=20_000):
        self.loops = []
        for wire in flat.Wires():
            parts = []
            for edge in wire.Edges():
                curve = BRepAdaptor_Curve(edge.wrapped)
                values = np.linspace(curve.FirstParameter(), curve.LastParameter(), count // len(wire.Edges()) + 1)
                parts.append(np.array([curve.Value(value).Coord()[:2] for value in values.tolist()]))
            loop = parts.pop(0)
            if parts and min(math.dist(loop[0], part[end]) for part in parts for end in (0, -1)) < 1e-6 and \
                    min(math.dist(loop[-1], part[end]) for part in parts for end in (0, -1)) > 1e-6:
                loop = loop[::-1]
            while parts:
                part = min(parts, key=lambda part: min(math.dist(loop[-1], part[0]), math.dist(loop[-1], part[-1])))
                parts = [other for other in parts if other is not part]
                loop = np.concatenate([loop, part if math.dist(loop[-1], part[0]) < math.dist(loop[-1], part[-1]) else part[::-1]])
            self.loops.append(loop)
        self.tree = cKDTree(np.concatenate(self.loops))
        areas = [abs(np.sum(loop[:, 0] * np.roll(loop[:, 1], -1) - loop[:, 1] * np.roll(loop[:, 0], -1))) / 2 for loop in self.loops]
        self.area = 2 * max(areas) - sum(areas)
        self.length = sum(np.hypot(*(np.roll(loop, -1, axis=0) - loop).T).sum() for loop in self.loops)

    def grown(self, height, angle):
        """The volume where the section grows and no two of its walls meet."""
        inset = height * math.tan(math.radians(abs(angle)))
        return height * (self.area + self.length * inset / 2 + math.pi * inset ** 2 / 3)

    def volume(self, height, angle, cells=100_000):
        """The volume by summing the distance function over a grid."""
        inset = height * math.tan(math.radians(abs(angle)))
        margin = 1.01 * inset
        (left, bottom), (right, top) = self.tree.mins - margin, self.tree.maxes + margin
        side = math.sqrt((right - left) * (top - bottom) / cells)
        columns, rows = math.ceil((right - left) / side), math.ceil((top - bottom) / side)
        x = left + (np.arange(columns) + 0.5) * (right - left) / columns
        inner = near = 0.0
        for y in (bottom + (np.arange(rows) + 0.5) * (top - bottom) / rows).tolist():
            crossings = []
            for loop in self.loops:
                after = np.roll(loop, -1, axis=0)
                cut = (loop[:, 1] > y) != (after[:, 1] > y)
                (a, b), (c, d) = loop[cut].T, after[cut].T
                crossings.append(a + (y - b) * (c - a) / (d - b))
            inside = np.searchsorted(np.sort(np.concatenate(crossings)), x) % 2 == 1
            reached = np.minimum(self.tree.query(np.column_stack([x, np.full(columns, y)]))[0], inset)
            inner += reached[inside].sum()
            near += (inset - reached).sum()
        # Neither sum jumps at the outline, as one over the outside alone would.
        return (inner if angle > 0 else inner + near) * (right - left) * (top - bottom) / columns / rows / inset * height


class TaperTests(unittest.TestCase):
    def check(self, solid, flat, height, angle, error=2e-4):
        """Whether a solid is the taper of a face in the plane z = 0, upwards."""
        preview = {}
        worker.validate_shape(solid, preview_stats=preview)
        outline, slope = Outline(flat), math.tan(math.radians(abs(angle)))
        self.assertEqual(len(solid.Solids()), 1)
        self.assertAlmostEqual(worker.exact_bounds(solid)[2], 0, places=6)
        self.assertLess(abs(preview["volume"] / outline.volume(height, angle) - 1), error)
        # Every wall is as far from the outline as its height says.
        for edge in solid.Edges():
            curve = BRepAdaptor_Curve(edge.wrapped)
            for part in (0.2, 0.5, 0.9):
                x, y, z = curve.Value(curve.FirstParameter() * (1 - part) + curve.LastParameter() * part).Coord()
                if z > 1e-3 and z < height - 1e-6 or edge.geomType() == "BSPLINE" and z > 1e-3:
                    self.assertAlmostEqual(outline.tree.query((x, y))[0], z * slope, places=4)
        worker.make_preview(solid, preview_stats=preview)
        return outline

    def test_the_airfoil_that_crashed_the_kernel(self):
        namespace = {}
        exec(AIRFOIL, namespace)
        flat = cq.Face.makeFromWires(namespace["airfoil"](cq.Workplane()).wires().val())
        outline = Outline(flat)
        self.assertAlmostEqual(outline.area, AIRFOIL_AREA, places=3)
        for angle in (1, 3, 5, -1, -3, -5):
            with self.subTest(angle=angle):
                solid = build(AIRFOIL + f"result = airfoil(cq.Workplane()).extrude(10, taper={angle})")
                self.check(solid, flat, 10, angle)
                if angle < 0:
                    self.assertAlmostEqual(volume(solid) / outline.grown(10, angle), 1, places=6)
                direct = build(AIRFOIL + f"wire = airfoil(cq.Workplane()).wires().val()\n"
                                         f"result = cq.Solid.extrudeLinear(wire, [], cq.Vector(0, 0, 10), {angle})")
                self.assertEqual(volume(direct), volume(solid))

    def test_the_airfoil_survives_saving(self):
        preview = {}
        solid = worker.build_shape(specification(AIRFOIL + "result = airfoil(cq.Workplane('XZ')).extrude(10, taper=1)"), 2,
                                   preview_stats=preview)
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "part.step"
            worker.write_step(preview["solids"], path, cq)
            worker.validate_step_roundtrip(solid, cq, path, preview_stats=dict(preview))

    def test_both_directions_and_down(self):
        up = volume(build(AIRFOIL + "result = airfoil(cq.Workplane()).extrude(10, taper=2)"))
        down = build(AIRFOIL + "result = airfoil(cq.Workplane()).extrude(-10, taper=2)")
        self.assertAlmostEqual(volume(down), up, places=6)
        self.assertAlmostEqual(worker.exact_bounds(down)[2], -10, places=6)
        both = build(AIRFOIL + "result = airfoil(cq.Workplane()).extrude(10, taper=2, both=True)")
        self.assertAlmostEqual(volume(both), 2 * up, places=4)

    def test_corners_are_rounded_where_they_open_and_mitred_where_they_close(self):
        # A spline and its chord, whose corners close when it shrinks.
        half = face([spline([(0, 0), (8, 5), (0, 10)]), cq.Edge.makeLine(cq.Vector(0, 10), cq.Vector(0, 0))])
        for angle, kinds in ((4, {"PLANE", "BSPLINE"}), (-4, {"PLANE", "BSPLINE", "CONE"})):
            with self.subTest(angle=angle):
                solid = taper(half, 10, angle)
                outline = self.check(solid, half, 10, angle)
                self.assertEqual({side.geomType() for side in solid.Faces()}, kinds)
                if angle < 0:
                    self.assertAlmostEqual(volume(solid) / outline.grown(10, angle), 1, places=6)

    def test_it_makes_what_the_kernel_makes_of_lines_and_arcs(self):
        plane = cq.Workplane()
        rounded = plane.sketch().rect(20, 10).vertices().fillet(2).finalize()._getFaces()[0]
        for name, flat in (("rectangle", face(plane.rect(20, 10).val().Edges())), ("slot", face(plane.slot2D(20, 8).val().Edges())),
                           ("circle", face([cq.Edge.makeCircle(8)])), ("rounded rectangle", rounded)):
            for angle in (4, 20, -4, -20):
                with self.subTest(name=name, angle=angle):
                    own, kernel = taper(flat, 10, angle), cq.Solid.extrudeLinear(flat, cq.Vector(0, 0, 10), angle)
                    self.assertAlmostEqual(volume(own) / volume(kernel), 1, places=6)
                    for kind in ("Faces", "Edges", "Vertices"):
                        self.assertEqual(len(getattr(own, kind)()), len(getattr(kernel, kind)()))

    def test_a_section_that_closes_ends_in_a_ridge_or_a_point(self):
        cone = taper(face([cq.Edge.makeCircle(5)]), 20, 45)
        self.assertAlmostEqual(volume(cone), math.pi * 5 ** 3 / 3, places=6)
        leaf = face([spline([(0, 0), (10, 4), (20, 0)]), spline([(20, 0), (10, -4), (0, 0)])])
        solid = taper(leaf, 30, 20)
        self.check(solid, leaf, 30, 20)
        self.assertAlmostEqual(worker.exact_bounds(solid)[5], 4 / math.tan(math.radians(20)), places=5)

    def test_outlines_with_holes(self):
        # The hole grows as the outline shrinks, so their roundings cancel.
        flat = face(ring(10), ring(3, x=2))
        for angle in (3, 15, -3, -15):
            with self.subTest(angle=angle):
                solid = taper(flat, 5, angle)
                outline = self.check(solid, flat, 5, angle)
                inset = 5 * math.tan(math.radians(angle))
                self.assertAlmostEqual(volume(solid), 5 * (outline.area - outline.length * inset / 2), places=4)

    def test_a_section_that_splits(self):
        waist = face([spline([(-8, 3), (0, 0.6), (8, 3)]), cq.Edge.makeLine(cq.Vector(8, 3), cq.Vector(8, -3)),
                      spline([(8, -3), (0, -0.6), (-8, -3)]), cq.Edge.makeLine(cq.Vector(-8, -3), cq.Vector(-8, 3))])
        solid = taper(waist, 5, 10)
        self.check(solid, waist, 5, 10)
        self.assertEqual(sum(1 for side in solid.Faces() if side.Center().z > 5 - 1e-6), 2)

    def test_a_tip_without_an_angle(self):
        tip = face([spline([(0, 0), (10, 4), (14, 0), (10, -4), (0, 0)], tangents=[cq.Vector(1, 0), cq.Vector(-1, 0)])])
        for angle in (3, -3):
            with self.subTest(angle=angle):
                self.check(taper(tip, 10, angle), tip, 10, angle)

    def test_joints_that_are_nearly_smooth(self):
        # As in fonts, whose points are rounded: the joint at the origin turns by very little, or the curvature jumps there.
        def outline(turn, bend):
            curve = cq.Edge.makeBezier([cq.Vector(*point) for point in (
                (0, 0), (4 * math.cos(turn), 4 * math.sin(turn)), (6, 24 * bend), (10, 9))])
            corners = [(10, 9), (10, 16), (-10, 16), (-10, 0), (0, 0)]
            lines = [cq.Edge.makeLine(cq.Vector(*a), cq.Vector(*b)) for a, b in zip(corners, corners[1:])]
            return face([edge.rotate(cq.Vector(), cq.Vector(0, 0, 1), 20) for edge in (curve, *lines)])
        for turn, bend, height, angle in ((1e-5, 0.1, 10, 5), (1e-4, 0.1, 10, 4), (5e-4, 0.1, 10, 3), (-1e-4, 0.1, 10, -3),
                                          (-2e-5, 0.1, 10, -8), (0, 0.2, 5, math.degrees(math.atan(1.0002)))):
            with self.subTest(turn=turn, angle=angle):
                flat = outline(turn, bend)
                self.check(taper(flat, height, angle), flat, height, angle)

    def test_letters(self):
        letter = max(cq.Workplane().text("S", 10, 1).faces("<Z").vals(), key=lambda side: side.Area())
        flat = cq.Face.makeFromWires(letter.outerWire())
        for angle in (5, -5):
            with self.subTest(angle=angle):
                self.check(taper(flat, 2, angle), flat, 2, angle)

    def test_cuts_to_a_depth(self):
        namespace = {}
        exec(AIRFOIL, namespace)
        outline = Outline(cq.Face.makeFromWires(namespace["airfoil"](cq.Workplane()).wires().val()))
        solid = build(AIRFOIL + BLOCK + f"result = {ON_BLOCK}.cutBlind(-4, taper=2)")
        self.assertAlmostEqual(volume(solid), 12_000 - outline.volume(4, 2), delta=0.1)
        # What the refusal of a cut through the block suggests.
        solid = build(AIRFOIL + BLOCK + f"result = {ON_BLOCK}.cutBlind(-12, taper=-2)")
        self.assertAlmostEqual(volume(solid), 12_000 - outline.grown(10, -2), places=3)

    def test_cuts_through_a_solid_and_up_to_a_face_are_refused_by_line(self):
        up = BLOCK + "block = block.union(block.translate((0, 0, 20))).union(cq.Workplane().box(2, 2, 30).translate((-9, 0, 5)))\n"
        outline = "cq.Face.makeFromWires(airfoil(cq.Workplane()).wires().val())"
        for name, script in (("through", BLOCK + f"result = {ON_BLOCK}.cutThruAll(taper=2)"),
                             ("up to the last face", BLOCK + f"result = {ON_BLOCK}.cutBlind('last', taper=2)"),
                             ("up to the next face", up + "result = airfoil(block.workplane(origin=(0, 0, 0))).extrude('next', taper=2)"),
                             ("feature", BLOCK + f"result = block.val().dprism(None, [{outline}], depth=3, thruAll=False, taper=2)"),
                             ("free function", BLOCK + "from cadquery.func import prism\n"
                                                       f"result = prism(block.val(), None, {outline}, 3, 2.0)")):
            with self.subTest(name=name), self.assertRaises(worker.ModelError) as caught:
                build(AIRFOIL + script)
            line = (AIRFOIL + script).count("\n") + 1
            self.assertIn(f"Python design at line {line}: TaperError: LAD can taper an outline with splines only over a set distance",
                          str(caught.exception))

    def test_straight_cuts_through_a_solid_and_up_to_a_face(self):
        area = Outline(face(ring(6))).area
        ring_on_block = ("import math\nblock = cq.Workplane().box(40, 40, 10)\n"
                         "ring = [(6 * math.cos(k * math.pi / 4), 6 * math.sin(k * math.pi / 4)) for k in range(8)]\n")
        solid = build(ring_on_block + "result = block.faces('>Z').workplane().spline(ring, periodic=True).close().cutThruAll()")
        self.assertAlmostEqual(volume(solid), 16_000 - 10 * area, places=3)
        solid = build(ring_on_block + "block = block.union(block.translate((0, 0, 30))).union(cq.Workplane().box(2, 2, 40).translate((19, 0, 15)))\n"
                                      "result = block.faces('<Z[1]').workplane(origin=(0, 0, 0)).spline(ring, periodic=True).close().extrude('next')")
        self.assertAlmostEqual(volume(solid), 32_000 + 2 * 2 * 20 + 20 * area, places=3)

    def test_outlines_that_cross_themselves_are_refused(self):
        top = [(-8, 3), (-4, 1.2), (0, -5e-4), (4, 1.2), (8, 3)]
        waist = face([spline([*top, (9, 0), *((x, -y) for x, y in top[::-1]), (-9, 0)], periodic=True)])
        self.assertTrue(waist.isValid())  # As the kernel misses it.
        crossing = face([spline([(0, 0), (5, -3), (10, 0)]), spline([(10, 0), (7, -3), (3, 3), (0, 0)])])
        for name, flat in (("one spline", waist), ("two splines", crossing), ("holes", face(ring(10), ring(3, x=2), ring(3, x=-2)))):
            for angle in (5, -5):
                with self.subTest(name=name, angle=angle), self.assertRaisesRegex(tapers.TaperError, "crosses or touches itself"):
                    taper(flat, 10, angle)
        with self.assertRaisesRegex(worker.ModelError, "at line 2: TaperError: The outline of this tapered extrusion crosses"):
            build("plane = cq.Workplane()\nresult = plane.spline([(0, 0), (10, 8), (10, 0), (0, 8)]).close().extrude(5, taper=2)")

    def test_a_spline_that_stops_at_a_point_is_refused(self):
        curve = cq.Edge.makeBezier([cq.Vector(*point) for point in ((0, 0), (10, 10), (0, 10), (10, 0))])
        with self.assertRaisesRegex(tapers.TaperError, "stops at a point"):
            taper(face([curve, cq.Edge.makeLine(cq.Vector(10, 0), cq.Vector(0, 0))]), 5, 2)

    def test_outlines_without_splines_stay_with_the_kernel(self):
        script = ("rounded = cq.Workplane().sketch().rect(20, 10).vertices().fillet(2).finalize().extrude(5, taper=3)\n"
                  "bar = cq.Workplane().ellipse(9, 4).extrude(5, taper=-3)\n"
                  "result = cq.Workplane().box(40, 40, 10).faces('>Z').workplane().slot2D(20, 8).cutThruAll(taper=2)")
        def results():
            namespace = {"cq": cq}
            exec(script, namespace)
            return [[volume(solid), *(sorted([entity.geomType(), *worker.exact_bounds(entity)] for entity in entities)
                                      for entities in (solid.Faces(), solid.Edges()))]
                    for solid in (namespace[name].val() for name in ("rounded", "bar", "result"))]
        kernel = results()
        with worker.safe_tapers(), mock.patch.object(tapers, "tapered_prism", side_effect=AssertionError), \
                mock.patch.object(tapers, "spline_feature", side_effect=AssertionError):
            self.assertEqual(results(), kernel)

    def test_the_kernels_operations_come_back(self):
        before = shapes.LocOpe_DPrism, shapes.BRepFeat_MakeDPrism
        with self.assertRaises(worker.ModelError):
            build("raise ValueError('No design')")
        self.assertEqual((shapes.LocOpe_DPrism, shapes.BRepFeat_MakeDPrism), before)


if __name__ == "__main__":
    unittest.main()
