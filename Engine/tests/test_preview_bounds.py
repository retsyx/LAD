"""Display tessellation never determines exact design dimensions or detail."""
import math
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

import cadquery as cq
from OCP import BRepMesh

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker


class PreviewBoundsTests(unittest.TestCase):
    @staticmethod
    def fresh_assembly():
        return cq.Compound.makeCompound([
            cq.Solid.makeBox(2, 3, 4).translate((-8, 2, -1)),
            cq.Solid.makeCylinder(3, 5).located(cq.Location((12, -7, 4), (1, 2, 0), 37)),
            cq.Solid.makeSphere(3, angleDegrees1=-90, angleDegrees2=90).translate((2, 8, 1)),
        ])

    @staticmethod
    def native_box(shape):
        box = shape.BoundingBox()
        return [box.xmin, box.ymin, box.zmin, box.xmax, box.ymax, box.zmax]

    def preview_with_deflection(self, shape):
        calls = []

        def capture(original):
            def mesh(native, parameters):
                calls.append((parameters.Deflection, parameters.Relative, parameters.Angle, parameters.InParallel))
                return original(native, parameters)
            return mesh

        # The first native mesh is _PreviewNativeMesh's; retries are BRepMesh_IncrementalMesh's.
        with (patch.object(BRepMesh, "BRepMesh_IncrementalMesh", side_effect=capture(BRepMesh.BRepMesh_IncrementalMesh)),
              patch.object(worker, "_PreviewNativeMesh", side_effect=capture(worker._PreviewNativeMesh))):
            preview = worker.make_preview(shape)
        self.assertEqual(len(calls), 1)
        return preview, calls[0]

    def test_existing_coarse_mesh_does_not_change_bounds_or_requested_display_detail(self):
        clean = self.fresh_assembly()
        expected_bounds = worker.exact_bounds(clean)
        coarse = self.fresh_assembly()
        BRepMesh.BRepMesh_IncrementalMesh(coarse.wrapped, 0.8, False, 0.8, True)
        self.assertGreater(max(abs(a - b) for a, b in zip(self.native_box(coarse), expected_bounds)), 0.01,
                           "The fixture must expose triangulation-dependent bounding boxes.")
        fresh_preview, fresh_detail = self.preview_with_deflection(clean)
        coarse_preview, coarse_detail = self.preview_with_deflection(coarse)
        self.assertEqual(fresh_preview["bounds"], expected_bounds)
        self.assertEqual(coarse_preview["bounds"], expected_bounds)
        self.assertEqual(fresh_detail, coarse_detail,
                         "The same geometry must request the same display detail regardless of a previous coarse mesh.")
        self.assertEqual(fresh_preview["topology"]["parts"], coarse_preview["topology"]["parts"])
        for preview in [fresh_preview, coarse_preview]:
            for point in preview["vertices"]:
                for axis in range(3):
                    self.assertGreaterEqual(point[axis], expected_bounds[axis] - 1e-6)
                    self.assertLessEqual(point[axis], expected_bounds[axis + 3] + 1e-6)

    def test_native_positions_and_bounds_are_reused_once_for_each_located_part(self):
        shape = self.fresh_assembly()
        expected_parts = [worker.exact_bounds(solid) for solid in shape.Solids()]
        original = worker._solid_bounds
        with patch.object(worker, "_solid_bounds", wraps=original) as measured:
            preview = worker.make_preview(shape)
        self.assertEqual(measured.call_count, preview["solids"],
                         "Preview preparation must not repeat exact bounds for global dimensions and part measurements.")
        self.assertEqual([part["bounds"] for part in preview["topology"]["parts"]], expected_parts)
        expected_global = [min(part[axis] for part in expected_parts) for axis in range(3)] + [
            max(part[axis] for part in expected_parts) for axis in range(3, 6)]
        self.assertEqual(preview["bounds"], expected_global)
        expected_vertices = [tuple(vertex.toTuple()) for solid in shape.Solids() for vertex in solid.Vertices()]
        self.assertEqual([tuple(vertex["position"]) for vertex in preview["topology"]["vertices"]], expected_vertices)

    def test_absolute_meshing_deflection_keeps_lower_and_upper_limits(self):
        for size, expected in [(0.1, 0.005), (10, math.sqrt(3) / 100), (1000, 0.25)]:
            with self.subTest(size=size):
                preview, (deflection, relative, angular, parallel) = self.preview_with_deflection(cq.Solid.makeBox(size, size, size))
                self.assertAlmostEqual(deflection, expected, places=14)
                self.assertFalse(relative)
                self.assertEqual(angular, 0.15)
                self.assertTrue(parallel)
                for actual, target in zip(preview["bounds"], [0, 0, 0, size, size, size]):
                    self.assertAlmostEqual(actual, target, places=6)

    @staticmethod
    def bounded_shapes(solid):
        """Part bounds and the kinds of native shapes boxed to measure them."""
        from OCP.BRepBndLib import BRepBndLib
        with patch.object(BRepBndLib, "AddOptimal_s", wraps=BRepBndLib.AddOptimal_s) as bounded:
            bounds = worker._solid_bounds(solid)
        return bounds, [call.args[0].ShapeType().name for call in bounded.call_args_list]

    def test_part_bounds_skip_curved_faces_inside_the_others(self):
        plate = (cq.Workplane("XY").box(20, 14, 6).faces(">Z").workplane().hole(6, 3)
                 .edges("%CIRCLE").edges("<Z").fillet(0.8).val())
        self.assertIn("TORUS", [face.geomType() for face in plate.Faces()],
                      "The fixture must round its pocket's floor with a torus inside the plate's planes.")
        for solid in (plate, plate.located(cq.Location((5, -3, 40), (1, 2, 3), 33))):
            bounds, boxed = self.bounded_shapes(solid)
            self.assertEqual(list(map(repr, bounds)), list(map(repr, worker.exact_bounds(solid))))
            self.assertEqual(boxed, ["TopAbs_COMPOUND"],
                             "Only the faces without a provable reach are bounded, together.")

    def test_part_bounds_measure_curved_faces_that_reach_the_extremes(self):
        rounded = cq.Workplane("XY").box(8, 6, 4).edges().fillet(1.2).val()
        for solid in (rounded, rounded.toNURBS(), cq.Solid.makeTorus(5, 1.5), cq.Solid.makeSphere(3),
                      cq.Solid.makeSphere(3, angleDegrees1=0, angleDegrees2=90).located(
                          cq.Location((12, -7, 4), (1, 2, 0), 37)),
                      rounded.toNURBS().located(cq.Location((-3, 9, 1), (0, 1, 1), 71))):
            with self.subTest(faces=[face.geomType() for face in solid.Faces()]):
                bounds, boxed = self.bounded_shapes(solid)
                self.assertEqual(list(map(repr, bounds)), list(map(repr, worker.exact_bounds(solid))),
                                 "Part bounds must be the native exact bounds bit for bit.")
                self.assertIn("TopAbs_FACE", boxed)
                self.assertNotIn("TopAbs_SOLID", boxed)

    def test_part_bounds_with_opposite_zeros_tying_are_measured_whole(self):
        from OCP.BRepBndLib import BRepBndLib
        from OCP.TopAbs import TopAbs_FACE
        hemisphere = cq.Solid.makeSphere(3, angleDegrees1=0, angleDegrees2=90)
        original = BRepBndLib.AddOptimal_s

        def negative_zero_floor(shape, box, triangulation, tolerance):
            # Only the spherical face is bounded on its own; its floor ties the disk's.
            original(shape, box, triangulation, tolerance)
            if shape.ShapeType() == TopAbs_FACE:
                values = list(box.Get())
                values[2] = -0.0
                box.SetVoid()
                box.Update(*values)

        with (patch.object(BRepBndLib, "AddOptimal_s", side_effect=negative_zero_floor),
              patch.object(worker, "exact_bounds", wraps=worker.exact_bounds) as whole):
            bounds = worker._solid_bounds(hemisphere)
        self.assertEqual(whole.call_count, 1, "Explorer order decides which zero a tie keeps.")
        self.assertEqual(repr(bounds[2]), "0.0")


if __name__ == "__main__":
    unittest.main()
