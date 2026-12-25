"""Designs whose usual display mesh would exceed the size limits display more coarsely."""
import math
from pathlib import Path
import sys
import unittest
from unittest import mock

import cadquery as cq
import numpy as np
from OCP.BRepPrimAPI import BRepPrimAPI_MakePrism
from OCP.gp import gp_Vec

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker


def dome(radius=3000):
    """Half a ball with a small hole in its base."""
    return cq.Solid.makeSphere(radius, angleDegrees1=0, angleDegrees2=90).cut(
        cq.Solid.makeCylinder(5, 200, cq.Vector(radius / 3, 0, -50)))


def perforated(count=4):
    """A plate with small holes, whose upper rims are round."""
    return (cq.Workplane().box(5 * count, 5 * count, 3).faces(">Z").workplane().rarray(5, 5, count, count).hole(2)
            .faces(">Z").edges("%CIRCLE").fillet(0.5).val())


class PreviewSizeLimitTests(unittest.TestCase):
    def preview(self, shape, **limits):
        """The preview under the given limits, and the settings it was meshed at."""
        with (mock.patch.multiple(worker, **{"MAX_TRIANGLES": worker.MAX_TRIANGLES, **limits}),
              mock.patch.object(worker, "_preview_mesh", side_effect=worker._preview_mesh) as meshed):
            try:
                preview = worker.make_preview(shape)
            except worker.ModelError as error:
                preview = error
        return preview, [call.args[2:] for call in meshed.call_args_list]

    def points(self, preview, kind):
        """Corners, middles of sides and centers of the triangles on the faces of a type."""
        faces = [index for index, face in enumerate(preview["topology"]["faces"]) if face["type"] == kind]
        corners = preview["vertices"][preview["triangles"][np.isin(preview["triangleFaces"], faces)]]
        return np.concatenate((corners, (corners + corners[:, [1, 2, 0]]) / 2, corners.mean(axis=1)[:, None]), axis=1)

    def test_a_design_within_the_limits_is_meshed_once_at_the_usual_settings(self):
        preview, settings = self.preview(dome(300))
        self.assertEqual(settings, [(0.25, 1)])
        self.assertNotIn("displayDeflection", preview)
        limit = len(preview["triangles"])
        again, settings = self.preview(dome(300), MAX_TRIANGLES=limit)
        self.assertEqual(settings, [(0.25, 1)])
        np.testing.assert_array_equal(again["vertices"], preview["vertices"])

    def test_a_large_round_design_displays_at_a_larger_deflection(self):
        usual, _ = self.preview(dome())
        self.assertGreater(len(usual["triangles"]), 50_000)
        preview, settings = self.preview(dome(), MAX_TRIANGLES=20_000)
        self.assertEqual(settings, [(0.25, 1), (1.0, 1)])
        self.assertEqual(preview["displayDeflection"], 1.0)
        self.assertLessEqual(len(preview["triangles"]), 20_000)
        inside = 3000 - np.linalg.norm(self.points(preview, "SPHERE"), axis=-1)
        self.assertGreater(inside.min(), -1e-6)
        self.assertLess(inside.max(), 2 * 1.0)  # What the viewport allows for.
        # The small hole stays as round as at the usual settings.
        x, y, _ = self.points(preview, "CYLINDER").transpose(2, 0, 1)
        self.assertLess(5 - np.hypot(x - 1000, y).min(), 5 * (1 - math.cos(0.15 / 2)) + 1e-9)
        rims = [[edge["polyline"] for edge in result["topology"]["edges"]
                 if edge["type"] == "CIRCLE" and edge["length"] < 40] for result in (usual, preview)]
        self.assertEqual(rims[0], rims[1])

    def test_a_design_with_many_round_details_displays_at_wider_angles(self):
        usual, _ = self.preview(perforated())
        for name, limits in (("triangles", {"MAX_TRIANGLES": len(usual["triangles"]) // 3}),
                             ("nodes", {"MAX_VERTICES": len(usual["vertices"]) // 3}),
                             ("edges", {"MAX_EDGE_SEGMENTS": len(usual["edges"]) * 2 // 3})):
            with self.subTest(limit=name):
                preview, settings = self.preview(perforated(), **limits)
                # The deflection is a thousandth of its size from the start.
                self.assertEqual(settings, [(settings[0][0], 1), (2 * settings[0][0], 2)])
                self.assertEqual(preview["displayDeflection"], settings[1][0])
                x, y, _ = self.points(preview, "CYLINDER").transpose(2, 0, 1)
                across = np.hypot((x + 10) % 5 - 2.5, (y + 10) % 5 - 2.5)
                self.assertLess(1 - across.min(), 1 - math.cos(0.3 / 2) + 1e-9)
                self.assertEqual(preview["volume"], usual["volume"])

    def test_a_large_scanned_surface_takes_a_coarser_grid(self):
        from test_preview_grid_mesh import waved_face
        surface = waved_face(40, 240, 160, lambda x, y: 3 * math.sin(7 * math.pi * x) * math.sin(3.5 * math.pi * y))
        shape = cq.Solid(BRepPrimAPI_MakePrism(surface.wrapped, gp_Vec(0, 0, -20)).Shape())
        usual, _ = self.preview(shape)
        preview, settings = self.preview(shape, MAX_TRIANGLES=len(usual["triangles"]) * 2 // 3)
        self.assertEqual(len(settings), 2)
        self.assertLess(len(preview["triangles"]), len(usual["triangles"]) / 2)

    def test_a_setting_that_folds_a_face_gives_way_to_the_next(self):
        usual, _ = self.preview(perforated())
        mesh, settings = worker._preview_mesh, []

        def folding(shape, solids, tolerance, widening=1):
            settings.append(widening)
            if widening == 2:
                raise worker.ModelError("folded")
            return mesh(shape, solids, tolerance, widening)
        for limit, reason in ((len(usual["triangles"]) // 2, None), (100, "its 38 faces need more than 100 triangles")):
            settings.clear()
            with (self.subTest(limit=limit), mock.patch.object(worker, "_preview_mesh", folding),
                  mock.patch.object(worker, "MAX_TRIANGLES", limit)):
                if reason is None:
                    self.assertLess(len(worker.make_preview(perforated())["triangles"]), limit)
                else:
                    with self.assertRaisesRegex(worker.ModelError, reason):
                        worker.make_preview(perforated())
                self.assertEqual(settings, [1, 2, 4])

    def test_a_design_within_the_limits_that_folds_fails_with_that_reason(self):
        with (mock.patch.object(worker, "_preview_mesh", side_effect=worker.ModelError("folded")) as meshed,
              self.assertRaisesRegex(worker.ModelError, "folded")):
            worker.make_preview(perforated())
        self.assertEqual(meshed.call_count, 1)

    def test_a_design_that_never_fits_names_its_faces_and_the_limit(self):
        for limits, text in (({"MAX_TRIANGLES": 100}, "its 38 faces need more than 100 triangles"),
                             ({"MAX_EDGE_SEGMENTS": 90}, "its 38 faces need more than 90 edge segments")):
            error, settings = self.preview(perforated(), **limits)
            self.assertIsInstance(error, worker.ModelError)
            self.assertIn(text, str(error))
            self.assertEqual([widening for _, widening in settings], [1, 2, 4])


if __name__ == "__main__":
    unittest.main()
