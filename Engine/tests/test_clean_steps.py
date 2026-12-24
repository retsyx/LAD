"""CadQuery's clean step may not break a solid, and must not change any other result."""
from contextlib import nullcontext
import math
from pathlib import Path
import sys
import unittest
from unittest import mock

import cadquery as cq
import cadquery.func
from cadquery.occ_impl import shapes

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker
from test_candidate_validation import displaced_pcurve_box

BLOCK = "block = cq.Workplane().box(40, 40, 40)\nball = cq.Workplane().sphere(10)\n"


def build(script):
    return worker.build_shape({"title": "Part", "summary": "Clean step test.", "units": "mm", "script": script, "checking": True}, 2)


def volume(shape):
    return worker._shape_measurements(shape, volume=True)[0]


class CleanStepTests(unittest.TestCase):
    def test_dimples_and_bumps_build_on_every_side(self):
        cap = math.pi * (3 * 10 - 1) / 3  # A 10 mm ball's cap of 1 mm height.
        for axis in ("X", "Y", "Z"):
            for side in (-1, 1):
                place = f".translate(cq.Vector(*[{side} * {{}} * (axis == '{axis}') for axis in 'XYZ']))"
                for name, script, expected in (
                        ("dimple", f"result = block.cut(ball{place.format(29)})", 64_000 - cap),
                        ("bump", f"result = block.union(ball{place.format(11)})", 64_000 + cap)):
                    with self.subTest(name=name, axis=axis, side=side):
                        self.assertAlmostEqual(volume(build(BLOCK + script)), expected, places=4)

    def test_a_ball_and_a_turned_box_of_similar_size(self):
        # The ball reaches 4 mm out of each side of the box, but not over its edges.
        caps = 6 * math.pi * 4 ** 2 * (3 * 16 - 4) / 3
        for turn in (0, 45, 75):
            box = f"box = cq.Workplane().box(24, 24, 24).rotate((0, 0, 0), (1, 2, 3), {turn})\n"
            for operation, expected in (("union", 24 ** 3 + caps), ("cut", caps)):
                with self.subTest(turn=turn, operation=operation):
                    solid = build(f"{box}result = cq.Workplane().sphere(16).{operation}(box)")
                    self.assertAlmostEqual(sum(map(volume, solid.Solids())), expected, places=2)

    def test_a_kept_solid_has_its_own_tolerances_and_can_be_worked_on(self):
        with worker.sound_clean_steps(cq):
            split = cq.Workplane().box(40, 40, 40).cut(cq.Workplane().sphere(10).translate((-29, 0, 0))).val()
        self.assertLess(worker._greatest_tolerance(split), 1e-4)
        self.assertIsNone(worker._boundary_gap(split))
        solid = build(BLOCK + "result = block.cut(ball.translate((-29, 0, 0))).faces('>Z').workplane().hole(6).edges('|Z').fillet(2)")
        cap, corners = math.pi * 29 / 3, 4 * (4 - math.pi) * 40
        self.assertAlmostEqual(volume(solid), 64_000 - cap - math.pi * 9 * 40 - corners, places=3)

    def test_the_free_clean_function_is_guarded_too(self):
        solid = build("from cadquery.func import box, clean, sphere\n"
                      "result = clean(box(40, 40, 40).moved(z=-20).cut(sphere(20).moved(x=-29)))")
        self.assertAlmostEqual(volume(solid), 64_000 - math.pi * 29 / 3, places=4)

    def test_sound_clean_steps_give_the_same_solids_as_before(self):
        script = BLOCK + ("plate = block.union(cq.Workplane().box(40, 40, 40).translate((40, 0, 0)))\n"
                          "plate = plate.cut(ball.translate((69, 0, 0))).faces('>Z').workplane().rarray(12, 12, 2, 2).hole(5)\n"
                          "result = plate.edges('|Z').fillet(3).union(cq.Workplane().cylinder(60, 6).translate((20, 0, 0)))")
        def features(shape):
            return {kind: sorted([entity.geomType(), *(round(value, 7) for value in worker.exact_bounds(entity))]
                                 for entity in worker._shape_entities(shape, kind)) for kind in ("Face", "Edge")}
        guarded = features(build(script))
        with mock.patch.object(worker, "sound_clean_steps", lambda cq: nullcontext()):
            self.assertEqual(guarded, features(build(script)))
        self.assertLess(len(guarded["Face"]), 25, "The clean steps still merge faces.")

    def test_cadquery_is_itself_again_after_a_program(self):
        originals = cq.Shape.clean, shapes.clean, cadquery.func.clean
        build("result = cq.Workplane().box(1, 1, 1)")
        with self.assertRaises(worker.ModelError):
            build("raise ValueError('stopped')")
        self.assertEqual((cq.Shape.clean, shapes.clean, cadquery.func.clean), originals)

    def test_a_failed_exact_check_points_to_the_clean_step(self):
        with self.assertRaisesRegex(worker.ModelError, "clean=False"):
            worker.validate_shape(displaced_pcurve_box(1e-3))
        with worker.validation_scope("input_asset", {"id": "a", "name": "a.brep", "format": "brep"}):
            with self.assertRaises(worker.ModelError) as caught:
                worker.validate_shape(displaced_pcurve_box(1e-3))
        self.assertNotIn("clean=False", str(caught.exception))


if __name__ == "__main__":
    unittest.main()
