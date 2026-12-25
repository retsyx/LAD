"""Moving assembly definitions and exact posed native geometry operations."""
import copy
from decimal import Decimal
from fractions import Fraction
import hashlib
import json
import math
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from worker import (ModelError, build_shape, exact_bounds, make_preview, posed_solids,
                    run, validate_assembly_motion, write_brep)
from assembly_motion import coupled_position


def connector(identity, part, origin=(0, 0, 0)):
    return {"id": identity, "part": part, "origin": list(origin),
            "xAxis": [1, 0, 0], "zAxis": [0, 0, 1]}


def definition():
    return {"grounded": ["base"],
            "connectors": [connector("base-pin", "base", (5, 0, 0)),
                           connector("arm-pin", "arm", (25, 0, 0))],
            "joints": [{"id": "hinge", "name": "Arm hinge", "type": "revolute",
                        "parent": "base-pin", "child": "arm-pin", "limits": [-90, 90]}]}


def physical_parts():
    return [{"id": "group", "name": "Mechanism", "solidIndices": [], "children": [
        {"id": "base", "name": "Base", "solidIndices": [0], "children": None},
        {"id": "arm", "name": "Arm", "solidIndices": [1], "children": None},
        {"id": "link", "name": "Link", "solidIndices": [2], "children": None}]}]


def script_spec(script):
    return {"title": "Moving assembly", "summary": "Exact rigid assembly", "units": "mm", "script": script}


def rotation_y(angle, translation=(0, 0, 0)):
    cosine, sine = math.cos(math.radians(angle)), math.sin(math.radians(angle))
    x, y, z = translation
    return [cosine, 0, sine, x, 0, 1, 0, y, -sine, 0, cosine, z, 0, 0, 0, 1]


class AssemblyDefinitionTests(unittest.TestCase):
    def test_build_emits_detached_world_frames_without_changing_built_geometry(self):
        motion = definition()
        script = f"""
motion = {motion!r}
result = cq.Assembly(name='Mechanism', loc=cq.Location((5,0,0)), metadata={{'lad_motion':motion}})
result.add(cq.Solid.makeBox(1,2,3), name='Base', metadata={{'lad_id':'base'}})
result.add(cq.Solid.makeBox(2,3,4), name='Arm', loc=cq.Location((20,0,0)), metadata={{'lad_id':'arm'}})
"""
        shape = build_shape(script_spec(script))
        preview = make_preview(shape)
        self.assertEqual(preview["assemblyMotion"]["grounded"], ["base"])
        self.assertEqual(preview["assemblyMotion"]["connectors"], motion["connectors"])
        self.assertEqual(preview["assemblyMotion"]["joints"][0]["position"], 0)
        self.assertEqual(preview["bounds"], [5, 0, 0, 27, 3, 4])
        self.assertEqual([part["solidIndices"] for part in preview["parts"][0]["children"]], [[0], [1]])
        plain = make_preview(build_shape(script_spec("result = cq.Solid.makeBox(1,2,3)")))
        self.assertNotIn("assemblyMotion", plain)

    def test_closed_loop_and_multiple_grounded_parts_are_retained_for_native_solver(self):
        motion = definition()
        motion["grounded"].append("arm")
        motion["connectors"].append(connector("link-pin", "link"))
        motion["joints"] += [
            {"id": "slider", "type": "slider", "parent": "arm-pin", "child": "link-pin", "position": 3},
            {"id": "closure", "type": "fixed", "parent": "link-pin", "child": "base-pin"}]
        actual = validate_assembly_motion(motion, physical_parts())
        self.assertEqual(len(actual["joints"]), 3)
        self.assertEqual(actual["joints"][1]["name"], "slider")
        motion["connectors"][0]["origin"][0] = 900
        self.assertEqual(actual["connectors"][0]["origin"][0], 5)

    def test_small_axis_roundoff_is_normalized_to_orthonormal_frames(self):
        motion = definition()
        motion["connectors"][0]["xAxis"] = [1.0000001, 0, 0.0000001]
        motion["connectors"][0]["zAxis"] = [0, 0, 0.9999999]
        frame = validate_assembly_motion(motion, physical_parts())["connectors"][0]
        self.assertEqual(frame["xAxis"], [1, 0, 0])
        self.assertEqual(frame["zAxis"], [0, 0, 1])

    def test_omitted_connector_axes_use_world_x_and_z(self):
        motion = definition()
        del motion["connectors"][1]["xAxis"]
        del motion["connectors"][1]["zAxis"]
        frame = validate_assembly_motion(motion, physical_parts())["connectors"][1]
        self.assertEqual(frame["xAxis"], [1, 0, 0])
        self.assertEqual(frame["zAxis"], [0, 0, 1])

    def test_invalid_frames_references_limits_and_ungrounded_components_fail(self):
        invalid = []

        def changed(change):
            value = definition()
            change(value)
            invalid.append(value)

        changed(lambda value: value.update(grounded=[]))
        changed(lambda value: value.update(grounded=["group"]))
        changed(lambda value: value.update(grounded=["base", "base"]))
        changed(lambda value: value["connectors"][1].update(id="base-pin"))
        changed(lambda value: value["connectors"][1].update(part="missing"))
        changed(lambda value: value["connectors"][1].update(part="group"))
        changed(lambda value: value["connectors"][1].update(origin=[0, float("nan"), 0]))
        changed(lambda value: value["connectors"][1].update(xAxis=[2, 0, 0]))
        changed(lambda value: value["connectors"][1].update(zAxis=[1, 0, 0]))
        changed(lambda value: value["joints"][0].update(parent="missing"))
        changed(lambda value: value["joints"][0].update(child="base-pin"))
        changed(lambda value: value["joints"][0].update(type="ball"))
        changed(lambda value: value["joints"][0].update(position=float("inf")))
        changed(lambda value: value["joints"][0].update(position=True))
        changed(lambda value: value["joints"][0].update(limits=[90, -90]))
        changed(lambda value: value["joints"][0].update(position=91))
        changed(lambda value: value["joints"][0].update(type="fixed"))
        changed(lambda value: value.update(grounded=["link"]))
        changed(lambda value: value["joints"].append(copy.deepcopy(value["joints"][0])))
        changed(lambda value: value.update(joints=value["joints"] * 257))
        for index, value in enumerate(invalid):
            with self.subTest(index=index), self.assertRaises(ModelError):
                validate_assembly_motion(value, physical_parts())

    def test_repeated_and_unknown_parts_and_connectors_are_told_apart(self):
        for change, message in (
                (lambda value: value.update(grounded=["base", "base"]), "The assembly grounds the part 'base' twice."),
                (lambda value: value.update(grounded=["group"]), "The assembly grounds 'group', which is not the ID of a physical part."),
                (lambda value: value["connectors"][1].update(id="base-pin"), "Two assembly connectors have the ID 'base-pin'."),
                (lambda value: value["connectors"][1].update(part="Arm"),
                 "The assembly connector 'arm-pin' is on 'Arm', which is not the ID of a physical part.")):
            value = definition()
            change(value)
            with self.subTest(message), self.assertRaises(ModelError) as raised:
                validate_assembly_motion(value, physical_parts())
            self.assertEqual(str(raised.exception), message)

    def test_positions_that_round_past_a_limit_are_at_it_and_others_fail(self):
        for kind in ("revolute", "slider"):
            for limit in (0, 0.001, 1.1, 110, 28274.333882308138, 1e8):
                for side in (1, -1):
                    def position(value):
                        motion = definition()
                        motion["joints"][0].update(type=kind, position=side * value, limits=sorted((side * limit, -side * 7)))
                        return validate_assembly_motion(motion, physical_parts())["joints"][0]["position"]

                    with self.subTest(kind=kind, limit=limit, side=side):
                        self.assertEqual(position(limit), side * limit)
                        self.assertEqual(position(math.nextafter(limit, math.inf)), side * limit)
                        self.assertEqual(position(limit - 0.0005), side * (limit - 0.0005))
                        with self.assertRaisesRegex(ModelError, "limits must contain the initial position"):
                            position(limit + 1e-5)

    def test_followers_reach_limits_that_match_their_drivers(self):
        for teeth in range(8, 61):
            for limit in (33.3, 75, 110):
                # The follower's exact end, rounded on the way.
                end = -limit * teeth / 25
                motion = coupled_definition({"type": "linear", "ratio": -teeth / 25})
                motion["joints"][0].update(position=limit, limits=[0, limit])
                motion["joints"][1]["limits"] = [end, 0]
                with self.subTest(teeth=teeth, limit=limit):
                    position = validate_assembly_motion(motion, physical_parts())["joints"][1]["position"]
                    self.assertGreaterEqual(position, end)
                    self.assertAlmostEqual(position, end, delta=1e-12)
                    motion["joints"][1]["limits"] = [end + 1e-5, 0]
                    with self.assertRaisesRegex(ModelError, "limits must contain the initial position"):
                        validate_assembly_motion(motion, physical_parts())

    def test_real_numbers_of_any_kind_become_plain_numbers(self):
        import numpy as np
        for five in (5, np.int64(5), np.int16(5), np.float32(5), np.float16(5), np.longdouble(5), np.array(5), np.array(5.0),
                     Decimal(5), Fraction(10, 2)):
            with self.subTest(five=repr(five)):
                motion = coupled_definition({"type": "linear", "ratio": five, "offset": five})
                motion["connectors"][0].update(origin=[five, 0, 0], xAxis=[five / 5, 0, 0])
                motion["joints"][0].update(position=five, limits=[-five, five])
                actual = validate_assembly_motion(motion, physical_parts())
                self.assertEqual(actual["connectors"][0]["origin"], [5, 0, 0])
                self.assertEqual(actual["joints"][0]["limits"], [-5, 5])
                self.assertEqual([joint["position"] for joint in actual["joints"]], [5, 30])
                numbers = [*actual["connectors"][0]["origin"], *actual["connectors"][0]["xAxis"], *actual["joints"][0]["limits"],
                           actual["couplings"][0]["ratio"], actual["couplings"][0]["offset"]]
                self.assertEqual({type(number) for number in numbers}, {float})
                json.dumps(actual, allow_nan=False)

    def test_numpy_arrays_stand_for_lists_of_numbers(self):
        import numpy as np
        drive = np.arange(0, 91, dtype=np.int32)
        for samples in (np.column_stack([drive, drive / 8]), [np.array([angle, angle / 8]) for angle in drive]):
            motion = coupled_definition({"type": "table", "samples": samples})
            motion["connectors"][0].update(origin=np.array([5, 0, 0]), zAxis=np.array([0, 0, 1], dtype=np.float32))
            motion["joints"][0].update(position=np.int64(16), limits=np.array([0, 90]))
            actual = validate_assembly_motion(motion, physical_parts())
            self.assertEqual(actual["connectors"][0]["zAxis"], [0, 0, 1])
            self.assertEqual(actual["couplings"][0]["samples"], [[angle, angle / 8] for angle in range(91)])
            self.assertEqual(actual["joints"][1]["position"], 2)
            json.dumps(actual, allow_nan=False)

    def test_refused_numbers_name_the_value_and_what_is_wrong(self):
        import numpy as np
        huge = "is infinite or too large"
        for value, reason in ((True, "must be a number, not bool"), (np.bool_(True), "must be a number, not bool"),
                              ("5", "must be a number, not str"), (None, "must be a number, not NoneType"),
                              (np.complex128(5), "must be a number, not complex"),
                              (np.array([5]), "must be a number, not an array of shape (1,)"),
                              (math.nan, "must be a number, not NaN"), (np.float32("nan"), "must be a number, not NaN"),
                              (Decimal("sNaN"), "must be a number, not NaN"),
                              (math.inf, huge), (np.float32("-inf"), huge), (10**400, huge), (Decimal("1e400"), huge)):
            for field, change in (("joint position", {"position": value}), ("joint limits[1]", {"limits": [0, value]})):
                motion = definition()
                motion["joints"][0].update(change)
                with self.subTest(value=repr(value)[:20], field=field), self.assertRaises(ModelError) as raised:
                    validate_assembly_motion(motion, physical_parts())
                self.assertEqual(str(raised.exception), f"The assembly {field} {reason}.")
        for origin, reason in ((5, "not int"), ([1, 2], "not 2"), (np.zeros((2, 3)), "not 2"), (zip([1, 2, 3]), "not zip")):
            motion = definition()
            motion["connectors"][0]["origin"] = origin
            with self.subTest(origin=str(origin)[:20]), self.assertRaises(ModelError) as raised:
                validate_assembly_motion(motion, physical_parts())
            self.assertEqual(str(raised.exception), f"The assembly connector origin must be a list of 3 numbers, {reason}.")
        motion = coupled_definition({"type": "table", "samples": zip([0, 90], [0, 5])})
        with self.assertRaisesRegex(ModelError, "coupling samples must be a list, not zip"):
            validate_assembly_motion(motion, physical_parts())

    def test_bad_construction_metadata_rejects_candidate(self):
        script = "result=cq.Assembly(cq.Solid.makeBox(1,2,3), metadata={'lad_motion':{}})"
        with self.assertRaisesRegex(ModelError, "Assembly motion requires"):
            build_shape(script_spec(script))


def coupled_definition(coupling):
    """Two wheels on a grounded base; the link follows the arm."""
    motion = definition()
    motion["connectors"] += [connector("base-link", "base", (40, 0, 0)), connector("link-axis", "link", (40, 0, 0))]
    motion["joints"].append({"id": "index", "name": "Link index", "type": "revolute",
                             "parent": "base-link", "child": "link-axis"})
    motion["couplings"] = [{"id": "drive", "driver": "hinge", "follower": "index", **coupling}]
    return motion


GENEVA_LIKE = {"type": "table", "samples": [[0, 0], [120, 0], [240, -60]], "period": 360, "advance": -60}


class AssemblyCouplingTests(unittest.TestCase):
    def test_linear_and_periodic_couplings_normalize_and_derive_follower_positions(self):
        linear = coupled_definition({"type": "linear", "ratio": -0.5, "offset": 2})
        linear["joints"][0]["position"] = 40
        actual = validate_assembly_motion(linear, physical_parts())
        self.assertEqual(actual["couplings"], [{"id": "drive", "type": "linear", "driver": "hinge",
                                                "follower": "index", "ratio": -0.5, "offset": 2}])
        self.assertEqual(actual["joints"][1]["position"], -18)
        periodic = coupled_definition(GENEVA_LIKE)
        periodic["joints"][0].update(position=60, limits=[-720, 720])
        actual = validate_assembly_motion(periodic, physical_parts())
        self.assertEqual(actual["couplings"][0]["period"], 360)
        self.assertEqual(actual["couplings"][0]["samples"], [[0, 0], [120, 0], [240, -60]])
        self.assertEqual(actual["joints"][1]["position"], 0)
        plain = validate_assembly_motion(definition(), physical_parts())
        self.assertEqual(plain["couplings"], [])

    def test_coupled_positions_repeat_each_period_with_its_advance(self):
        coupling = {"id": "drive", "driver": "hinge", "follower": "index", **GENEVA_LIKE}
        closed = dict(coupling, samples=GENEVA_LIKE["samples"] + [[360, -60]])
        for driver, expected in ((0, 0), (60, 0), (180, -30), (240, -60), (360, -60), (540, -90),
                                 (720, -120), (-180, 30), (-360, 60), (1e6, coupled_position(coupling, 1e6))):
            with self.subTest(driver=driver):
                self.assertAlmostEqual(coupled_position(coupling, driver), expected, places=9)
                self.assertAlmostEqual(coupled_position(closed, driver), expected, places=9)
        bounded = {"type": "table", "samples": [[0, 0], [10, 5], [20, 0]]}
        self.assertEqual([coupled_position(bounded, value) for value in (0, 5, 10, 15, 20)], [0, 2.5, 5, 2.5, 0])
        self.assertEqual(coupled_position({"type": "linear", "ratio": 2, "offset": -1}, 3), 5)

    def test_matching_follower_positions_are_accepted_and_contradictions_rejected(self):
        motion = coupled_definition({"type": "linear", "ratio": 2})
        motion["joints"][0]["position"] = 10
        motion["joints"][1]["position"] = 20
        self.assertEqual(validate_assembly_motion(motion, physical_parts())["joints"][1]["position"], 20)
        motion["joints"][1]["position"] = 21
        with self.assertRaisesRegex(ModelError, "must match its coupling"):
            validate_assembly_motion(motion, physical_parts())

    def test_invalid_couplings_fail(self):
        invalid = []

        def changed(coupling, change=None):
            value = coupled_definition(coupling)
            if change:
                change(value)
            invalid.append(value)

        linear = {"type": "linear", "ratio": 1}
        changed(linear, lambda value: value.update(couplings={}))
        changed({"type": "gear", "ratio": 1})
        changed({"type": "linear"})
        changed({"type": "linear", "ratio": 0})
        changed({"type": "linear", "ratio": float("nan")})
        changed({"type": "linear", "ratio": 1, "samples": [[0, 0], [1, 1]]})
        changed(linear, lambda value: value["couplings"][0].update(driver="missing"))
        changed(linear, lambda value: value["couplings"][0].update(follower="hinge"))
        changed(linear, lambda value: value["couplings"][0].pop("driver"))
        changed(linear, lambda value: value["couplings"].append(dict(value["couplings"][0])))
        changed(linear, lambda value: value["couplings"].append(dict(value["couplings"][0], id="again")))
        changed(linear, lambda value: value["couplings"].append(
            {"id": "back", "type": "linear", "driver": "index", "follower": "hinge", "ratio": 1}))
        changed(linear, lambda value: (value["joints"][1].update(type="fixed"),))
        changed({"type": "table", "samples": [[0, 0]]})
        changed({"type": "table", "samples": [[0, 0], [0, 1]]})
        changed({"type": "table", "samples": [[0, 0], [1]]})
        changed({"type": "table", "samples": [[0, 0], [1, 1]] * 2049})
        changed({"type": "table", "samples": [[0, 0], [360, 1]], "period": 360, "advance": 0})
        changed({"type": "table", "samples": [[0, 0], [361, 1]], "period": 360})
        changed({"type": "table", "samples": [[0, 0], [1, 1]], "period": 0})
        changed({"type": "table", "samples": [[0, 0], [1, 1]], "advance": 1})
        changed({"type": "table", "samples": [[0, 0], [90, 1]]})
        changed({"type": "table", "samples": [[0, 0], [90, 1]]},
                lambda value: value["joints"][0].update(limits=[-10, 90]))
        changed(linear, lambda value: value["joints"][1].update(limits=[5, 10]))
        for index, value in enumerate(invalid):
            with self.subTest(index=index), self.assertRaises(ModelError):
                validate_assembly_motion(value, physical_parts())

    def test_nonperiodic_table_accepts_driver_limits_within_its_samples(self):
        motion = coupled_definition({"type": "table", "samples": [[-90, 0], [0, 10], [90, 0]]})
        motion["joints"][0].update(position=45)
        self.assertEqual(validate_assembly_motion(motion, physical_parts())["joints"][1]["position"], 5)


class NativePoseTests(unittest.TestCase):
    def native_operation(self, folder, shape, spec):
        write_brep(shape, folder / "source.brep")
        request = folder / "request.json"
        request.write_text(json.dumps({"brepAsset": "source.brep", **spec}))
        return run(request, folder / "output", 2)

    def assert_vector(self, actual, expected, places=7):
        self.assertEqual(len(actual), len(expected))
        for a, b in zip(actual, expected):
            self.assertAlmostEqual(a, b, places=places)

    def test_exact_step_pose_preserves_geometry_source_and_subset(self):
        import cadquery as cq
        solids = [cq.Solid.makeBox(1, 2, 3), cq.Solid.makeCylinder(2, 5).translate((10, 0, 0))]
        shape = cq.Compound.makeCompound(solids)
        pose = [{"solid": 1, "matrix": rotation_y(90, (20, 5, 7))}]
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            report = self.native_operation(folder, shape, {"operation": "export", "solidIndices": [1],
                                                          "solidTransforms": pose})
            original_bytes = hashlib.sha256((folder / "source.brep").read_bytes()).digest()
            actual = cq.importers.importStep(report["stepPath"]).val()
            self.assertEqual(len(actual.Solids()), 1)
            self.assertAlmostEqual(actual.Volume(), 20 * math.pi)
            self.assert_vector(actual.Center().toTuple(), [22.5, 5, -3])
            self.assert_vector(exact_bounds(actual), [20, 3, -5, 25, 7, -1])
            self.assertEqual(hashlib.sha256((folder / "source.brep").read_bytes()).digest(), original_bytes)
            self.assert_vector(solids[1].Center().toTuple(), [10, 0, 2.5])

    def test_pose_measurement_returns_exact_sparse_curved_geometry_and_bounds(self):
        import cadquery as cq
        cylinder = cq.Solid.makeCylinder(2, 5).translate((10, 0, 0))
        angle = 45
        pose = [{"solid": 0, "matrix": rotation_y(angle, (20, 5, 7))}]
        curve = next(index for index, edge in enumerate(cylinder.Edges()) if edge.geomType() == "CIRCLE")
        face = next(index for index, face in enumerate(cylinder.Faces()) if face.geomType() == "CYLINDER")
        selected = [{"kind": "edge", "solidIndex": 0, "localIndex": curve},
                    {"kind": "face", "solidIndex": 0, "localIndex": face}]
        with tempfile.TemporaryDirectory() as directory:
            with (mock.patch("worker._preview_mesh", side_effect=AssertionError("No posed tessellation")),
                  mock.patch("worker.write_step", side_effect=AssertionError("No posed STEP serialization"))):
                report = self.native_operation(Path(directory), cylinder, {
                    "operation": "measure", "features": selected, "solidIndices": [0], "solidTransforms": pose})
        self.assertEqual(report["metrics"], [])
        self.assertNotIn("closestPoints", report)
        topology = report["topology"]
        sine = math.sqrt(.5)
        self.assert_vector(topology["edges"][0]["axis"], [sine, 0, sine])
        self.assert_vector(topology["faces"][0]["axis"], [sine, 0, sine])
        self.assertAlmostEqual(topology["edges"][0]["radius"], 2)
        self.assertEqual(topology["edges"][0]["polyline"], [])
        self.assert_vector(topology["parts"][0]["centroid"], [20 + 12.5 * sine, 5, 7 - 7.5 * sine])
        # A rotated cylinder's old AABB would overstate the perpendicular
        # extent. Native bounds use its analytic circular support instead.
        self.assert_vector(topology["parts"][0]["bounds"],
                           [20 + 8 * sine, 3, 7 - 12 * sine,
                            20 + 17 * sine, 7, 7 - 3 * sine])

    def test_posed_pair_distance_and_three_vertex_positions_use_original_topology_ids(self):
        import cadquery as cq
        shape = cq.Compound.makeCompound([cq.Solid.makeBox(1, 2, 3),
                                          cq.Solid.makeBox(1, 2, 3).translate((10, 0, 0))])
        pose = [{"solid": 1, "matrix": rotation_y(0, (5, 4, 0))}]
        with tempfile.TemporaryDirectory() as directory:
            report = self.native_operation(Path(directory), shape, {
                "operation": "measure", "solidIndices": [0, 1], "solidTransforms": pose})
        distance = next(metric["values"][0] for metric in report["metrics"] if metric["id"] == "pair:distance")
        self.assertAlmostEqual(distance, math.hypot(14, 2))
        self.assertEqual(len(report["topology"]["parts"]), 2)
        selected = [{"kind": "vertex", "solidIndex": 1, "localIndex": index} for index in range(3)]
        with tempfile.TemporaryDirectory() as directory:
            report = self.native_operation(Path(directory), shape, {
                "operation": "measure", "features": selected, "solidTransforms": pose})
        self.assertEqual(report["metrics"], [])
        for item, vertex in zip(report["topology"]["vertices"], shape.Solids()[1].Vertices()[:3]):
            expected = vertex.toTuple()
            self.assert_vector(item["position"], [expected[0] + 5, expected[1] + 4, expected[2]])
        self.assertEqual([item["id"] for item in report["topology"]["vertices"]], selected)

    def test_clearance_separates_gaps_contact_and_interference_at_each_pose(self):
        import cadquery as cq
        shape = cq.Compound.makeCompound([cq.Solid.makeBox(1, 1, 1), cq.Solid.makeBox(1, 1, 1).translate((5, 0, 0)),
                                          cq.Solid.makeBox(1, 1, 1).translate((0, 9, 0))])
        poses = [[], [{"solid": 1, "matrix": rotation_y(0, (-4, 0, 0))}],
                 [{"solid": 1, "matrix": rotation_y(0, (-4.5, 0, 0))}]]
        with tempfile.TemporaryDirectory() as directory:
            with mock.patch("worker._preview_mesh", side_effect=AssertionError("No clearance tessellation")):
                report = self.native_operation(Path(directory), shape, {
                    "operation": "clearance", "pairs": [[[0], [1]], [[0, 2], [1]]], "poses": poses})
        gap, touching, overlapping = report["samples"]
        self.assertAlmostEqual(gap[0]["distance"], 4)
        self.assertNotIn("overlapVolume", gap[0])
        self.assert_vector(gap[0]["closestPoints"][0][:1], [1])
        self.assert_vector(gap[0]["closestPoints"][1][:1], [5])
        self.assertAlmostEqual(touching[0]["distance"], 0)
        self.assertAlmostEqual(touching[0]["overlapVolume"], 0)
        self.assertAlmostEqual(overlapping[0]["distance"], 0)
        self.assertAlmostEqual(overlapping[0]["overlapVolume"], 0.5)
        # A grouped side measures the nearest member and its combined overlap.
        self.assertAlmostEqual(overlapping[1]["overlapVolume"], 0.5)
        self.assertAlmostEqual(gap[1]["distance"], 4)

    def assert_on_feature(self, point, feature, solids, pose_offsets=None):
        """The closest point lies on the reported native feature."""
        import cadquery as cq
        from worker import _shape_entities
        self.assertIsNotNone(feature)
        self.assertIn(feature["kind"], ("vertex", "edge", "face"))
        solid = solids[feature["solidIndex"]]
        offset = (pose_offsets or {}).get(feature["solidIndex"], (0, 0, 0))
        entity = _shape_entities(solid, feature["kind"].capitalize())[feature["localIndex"]]
        local = cq.Vertex.makeVertex(*(p - o for p, o in zip(point, offset)))
        self.assertLess(local.distance(entity), 1e-6)

    def test_posed_measurements_and_overlaps_of_many_spanned_splines_are_exact(self):
        import cadquery as cq
        points = [((20 + 1.5 * math.cos(6 * angle)) * math.cos(angle), (20 + 1.5 * math.cos(6 * angle)) * math.sin(angle))
                  for angle in (math.pi * index / 18 for index in range(36))]
        knob = cq.Workplane("XY").spline(points, periodic=True).close().extrude(20).val()
        # A dense polygon's area, independent of OpenCascade's integrals.
        curve = next(edge for edge in knob.Edges() if edge.geomType() == "BSPLINE")
        first, last = curve.bounds()
        samples = [curve.positionAt(first + (last - first) * index / 20_000, mode="parameter") for index in range(20_000)]
        area = abs(sum(a.x * b.y - b.x * a.y for a, b in zip(samples, samples[1:] + samples[:1]))) / 2
        shape = cq.Compound.makeCompound([knob, cq.Solid.makeBox(60, 60, 30, cq.Vector(-30, -30, 15))])
        face = next(index for index, face in enumerate(knob.Faces()) if face.geomType() == "PLANE")
        pose = [{"solid": 0, "matrix": rotation_y(0, (7, 0, 0))}]
        with tempfile.TemporaryDirectory() as directory:
            measured = self.native_operation(Path(directory), shape, {
                "operation": "measure", "features": [{"kind": "face", "solidIndex": 0, "localIndex": face}],
                "solidIndices": [0], "solidTransforms": pose})["topology"]
            overlap = self.native_operation(Path(directory), shape, {
                "operation": "clearance", "pairs": [[[0], [1]]], "poses": [pose]})["samples"][0][0]["overlapVolume"]
        self.assertAlmostEqual(measured["parts"][0]["volume"] / (area * 20), 1, places=5)
        self.assertAlmostEqual(measured["parts"][0]["centroid"][2], 10, places=4)
        self.assertAlmostEqual(measured["faces"][0]["area"] / area, 1, places=5)
        self.assertAlmostEqual(overlap / (area * 5), 1, places=5)

    def test_measurement_and_clearance_name_the_features_owning_closest_points(self):
        import cadquery as cq
        solids = [cq.Solid.makeBox(1, 1, 1), cq.Solid.makeBox(1, 1, 1).translate((5, 0.25, 0.25))]
        shape = cq.Compound.makeCompound(solids)
        pose = [{"solid": 1, "matrix": rotation_y(0, (2, 0, 0))}]
        face = next(index for index, item in enumerate(solids[1].Faces()) if abs(item.Center().x - 5) < 1e-9)
        selected = [{"kind": "face", "solidIndex": 1, "localIndex": face}]
        with tempfile.TemporaryDirectory() as directory:
            report = self.native_operation(Path(directory), shape, {
                "operation": "measure", "features": selected, "solidIndices": [0], "solidTransforms": pose})
        first, second = report["closestFeatures"]
        self.assertEqual(first["solidIndex"], 1, "The measured face's own subshapes own its closest point.")
        self.assertEqual(second["solidIndex"], 0)
        self.assert_on_feature(report["closestPoints"][0], first, solids, {1: (2, 0, 0)})
        self.assert_on_feature(report["closestPoints"][1], second, solids)

        poses = [[], [{"solid": 1, "matrix": rotation_y(0, (-4.5, 0, 0))}]]
        with tempfile.TemporaryDirectory() as directory:
            report = self.native_operation(Path(directory), shape, {
                "operation": "clearance", "pairs": [[[0], [1]]], "poses": poses})
        gap, overlapping = (sample[0] for sample in report["samples"])
        for point, feature in zip(gap["closestPoints"], gap["closestFeatures"]):
            self.assert_on_feature(point, feature, solids)
        self.assertNotIn("interferenceFeatures", gap)
        first_faces, second_faces = overlapping["interferenceFeatures"]
        self.assertEqual({item["solidIndex"] for item in first_faces}, {0})
        self.assertEqual({item["solidIndex"] for item in second_faces}, {1})
        centers = [item.Center().x for item in solids[0].Faces()]
        bounding = {centers[item["localIndex"]] for item in first_faces}
        self.assertIn(1.0, bounding, "The face inside the other part bounds the overlap.")
        self.assertNotIn(0.0, bounding, "The face outside the overlap does not.")

    def test_invalid_clearance_requests_fail_before_measuring(self):
        import cadquery as cq
        shape = cq.Compound.makeCompound([cq.Solid.makeBox(1, 1, 1), cq.Solid.makeBox(1, 1, 1).translate((5, 0, 0))])
        valid = {"operation": "clearance", "pairs": [[[0], [1]]], "poses": [[]]}
        invalid = [dict(valid, pairs=[]), dict(valid, pairs=[[[0], [1]]] * 9), dict(valid, pairs=[[[0]]]),
                   dict(valid, pairs=[[[0], []]]), dict(valid, pairs=[[[0], [0]]]), dict(valid, pairs=[[[0], [2]]]),
                   dict(valid, pairs=[[[0, 0], [1]]]), dict(valid, poses=[]), dict(valid, poses=[[]] * 362),
                   dict(valid, poses=[[{"solid": 1, "matrix": [2] * 16}]]), dict(valid, extra=True)]
        for spec in invalid:
            with self.subTest(spec=spec), tempfile.TemporaryDirectory() as directory, self.assertRaises(ModelError):
                self.native_operation(Path(directory), shape, spec)

    def test_nonrigid_ambiguous_or_nonfinite_poses_fail_before_native_transform(self):
        import cadquery as cq
        solid = cq.Solid.makeBox(1, 2, 3)
        identity = rotation_y(0)
        matrices = []
        for index, value in ((0, 2), (0, -1), (1, .1), (12, .1), (15, 0), (3, float("nan"))):
            matrix = identity.copy()
            matrix[index] = value
            matrices.append(matrix)
        invalid = [[{"solid": 0, "matrix": matrix}] for matrix in matrices]
        invalid += [[{"solid": True, "matrix": identity}], [{"solid": 1, "matrix": identity}],
                    [{"solid": 0, "matrix": identity}] * 2, [{"solid": 0, "matrix": identity[:12]}]]
        for records in invalid:
            with self.subTest(records=records), self.assertRaises(ModelError):
                posed_solids([solid], records, cq)
        self.assertTrue(posed_solids([solid], [{"solid": 0, "matrix": identity}], cq)[0] is solid)


if __name__ == "__main__":
    unittest.main()
