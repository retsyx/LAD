"""Outlines of flat faces cut out of a reference, against exact areas."""
import hashlib
import json
import math
import os
from fractions import Fraction
from pathlib import Path
import subprocess
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from mesh_inspect import inspect

SQUARE = [(i, j) for i in range(6) for j in range(6)]
L_SHAPE = [(i, j) for i, j in SQUARE if i < 3 or j < 2]
HOLES = [cell for cell in SQUARE if cell not in ((1, 1), (1, 2), (4, 3))]


def prism(cells, height, rng):
    """A prism over unit cells, each face in two triangles. Those of the top come first."""
    vertices, triangles = {}, []

    def quad(*corners):
        a, b, c, d = (vertices.setdefault(corner, len(vertices)) for corner in corners)
        triangles.extend([[a, b, c], [a, c, d]] if rng.random() < .5 else [[a, b, d], [b, c, d]])

    for i, j in cells:
        quad((i, j, 1), (i + 1, j, 1), (i + 1, j + 1, 1), (i, j + 1, 1))
    for i, j in cells:
        quad((i, j, 0), (i, j + 1, 0), (i + 1, j + 1, 0), (i + 1, j, 0))
        for a, b, beyond in (((i, j), (i + 1, j), (i, j - 1)), ((i + 1, j), (i + 1, j + 1), (i + 1, j)),
                             ((i + 1, j + 1), (i, j + 1), (i, j + 1)), ((i, j + 1), (i, j), (i - 1, j))):
            if beyond not in cells:
                quad((*a, 0), (*b, 0), (*b, 1), (*a, 1))
    return np.array(list(vertices), float) * [1, 1, height], np.array(triangles)


def filled(vertices, triangles, rng, count):
    """The mesh with points on some sides that only one neighbour has, and triangles without area that fill the gaps."""
    vertices, triangles, fillers = vertices.tolist(), triangles.tolist(), []
    while len(fillers) < count:
        chosen, turn = rng.integers(len(triangles)), rng.integers(3)
        a, b, c = np.roll(triangles[chosen], turn).tolist()
        share = rng.integers(1, 8) / 8
        point = (np.array(vertices[a]) * (1 - share) + np.array(vertices[b]) * share).tolist()
        if point in vertices:
            continue
        new = len(vertices)
        vertices.append(point)
        triangles[chosen] = [a, new, c]
        triangles.append([new, b, c])
        fillers += [[b, new, a]] + [[a, b, a], [new, new, b]][:rng.integers(3)]
    return np.array(vertices), np.array(triangles + fillers), len(triangles)


def rotation(rng):
    w, x, y, z = (lambda q: q / np.linalg.norm(q))(rng.normal(size=4))
    return np.array([[1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
                     [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
                     [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)]])


def half_space(normal, point):
    normal = [Fraction(float(x)) for x in normal]
    return normal, sum(a * Fraction(float(b)) for a, b in zip(normal, point))


def box_sides(low, high):
    axes = np.eye(3)
    return [half_space(axis, low) for axis in axes] + [half_space(-axis, high) for axis in axes]


def exact_area(faces, normal, half_spaces=()):
    """Area on a plane of triangles cut by half spaces, in rational arithmetic."""
    total = np.zeros(3)
    for face in faces:
        polygon = [[Fraction(float(x)) for x in corner] for corner in face]
        for direction, offset in half_spaces:
            kept, distances = [], [sum(a * b for a, b in zip(direction, p)) - offset for p in polygon]
            for i, point in enumerate(polygon):
                a, b = distances[i - 1], distances[i]
                if (a >= 0) != (b >= 0):
                    kept.append([p + a / (a - b) * (q - p) for p, q in zip(polygon[i - 1], point)])
                if b >= 0:
                    kept.append(point)
            polygon = kept
        for p, q in zip(polygon[1:], polygon[2:]):
            u, v = ([a - b for a, b in zip(point, polygon[0])] for point in (p, q))
            total += [float(u[k - 2] * v[k - 1] - u[k - 1] * v[k - 2]) / 2 for k in range(3)]
    return abs(float(total @ normal))


def outline_area(section):
    """Area within closed curves, less that of the holes in them."""
    loops = [np.array(curve["parameters"])[:-1] for curve in section["curves"]]
    total = 0.
    for loop in loops:
        x, y = (loop - loop[0]).T
        probe, depth = (loop[0] + loop[1]) / 2, 0
        for other in loops:
            if other is not loop:
                a, b = other, np.roll(other, -1, axis=0)
                crossed = (a[:, 1] > probe[1]) != (b[:, 1] > probe[1])
                depth += sum(p[0] + (probe[1] - p[1]) * (q[0] - p[0]) / (q[1] - p[1]) > probe[0]
                             for p, q in zip(a[crossed], b[crossed]))
        total += (-1) ** depth * abs(float(x @ np.roll(y, -1) - y @ np.roll(x, -1))) / 2
    return total


def fitted_plane(points):
    center = points.mean(axis=0)
    return {"origin": center.tolist(), "normal": np.linalg.svd(points - center)[2][2].tolist()}


class SectionTests(unittest.TestCase):
    def open(self, vertices, triangles, allowance=.03):
        source = {"vertices": np.asarray(vertices).tolist(), "triangles": np.asarray(triangles).tolist()}
        self.records = {}
        self.context = {"id": "ctx", "source_hash": hashlib.sha256(json.dumps(source).encode()).hexdigest(),
                        **source, "units": "mm", "max_deviation": allowance}

    def ask(self, kind, status="ok", **query):
        result = inspect(self.context, {"id": "r0"}, {"kind": kind, **query}, self.records.get)
        self.assertEqual(result["status"], status, result["diagnostics"])
        self.records[result["payload"]["id"]] = result["payload"]
        return result["payload"]

    def section(self, selection, plane, **options):
        return self.ask("section", selection=selection, plane=plane, **options)["sections"][0]

    def assert_outline(self, selection, plane, area, size, loops=None):
        section = self.section(selection, plane)
        self.assertTrue(section["curves"])
        self.assertTrue(all(curve["closed"] for curve in section["curves"]))
        self.assertEqual(section["branches"], [])
        self.assertAlmostEqual(outline_area(section) / size ** 2, area / size ** 2, places=9)
        if loops is not None:
            self.assertEqual(len(section["curves"]), loops)

    def test_a_clipped_level_face_keeps_its_outline(self):
        # At height 0 rounding moves no point off the plane, so only the points on shared edges can part.
        for height in (0, .1, 7.3):
            vertices, triangles = prism(SQUARE, 1, np.random.default_rng(4))
            self.open(vertices + [0, 0, height - 1], triangles)
            face = list(range(2 * len(SQUARE)))
            clip = self.ask("select", triangle_ids=face, box={"min": [.17, .31, -9], "max": [4.43, 3.77, 9], "mode": "clip"})
            plane = {"origin": [0, 0, height], "normal": [0, 0, 1]}
            self.assert_outline(clip["id"], plane, 4.26 * 3.46, 6, loops=1)

    def test_clipped_faces_in_any_pose_close_with_their_exact_area(self):
        for case in range(12):
            rng = np.random.default_rng(case)
            cells, loops = ((SQUARE, 1), (L_SHAPE, 1), (HOLES, 3))[case % 3]
            size, offset = ((1, 0), (90, 40), (1500, 300), (60, 900))[case % 4]
            vertices, triangles = prism(cells, 2, rng)
            turn = rotation(rng)
            points = (vertices * size / 6 @ turn.T + rng.uniform(-offset, offset, 3)).astype(np.float32).astype(float)
            self.open(points, triangles, 3e-4 * size)
            face, corners = list(range(2 * len(cells))), points[triangles[:2 * len(cells)]]
            plane = fitted_plane(np.unique(corners.reshape(-1, 3), axis=0))
            typed = {key: [round(x, 5) for x in value] for key, value in plane.items()}
            normal, middle = np.array(plane["normal"]), corners.reshape(-1, 3).mean(axis=0)
            area = lambda *sides: exact_area(corners, normal, sides)
            select = lambda low, high: self.ask("select", triangle_ids=face, box={"min": low.tolist(), "max": high.tolist(), "mode": "clip"})["id"]
            combine = lambda operation, *parts: self.ask("combine", selections=list(parts), operation=operation)["id"]
            first = middle + size * np.array([rng.uniform(-.4, -.15, 3), rng.uniform(.15, .4, 3)])
            second = middle + size * np.array([rng.uniform(-.3, -.1, 3), rng.uniform(.2, .45, 3)])
            one, two = select(*first), select(*second)
            shared = area(*box_sides(*first), *box_sides(*second))
            expected = [("whole", {"triangle_ids": face}, area()), ("box", one, area(*box_sides(*first))),
                        ("two boxes", combine("intersection", one, two), shared),
                        ("less a box", combine("difference", {"triangle_ids": face}, one), area() - area(*box_sides(*first))),
                        ("either box", combine("union", one, two), area(*box_sides(*first)) + area(*box_sides(*second)) - shared)]
            # Planes across the face: anywhere, through a vertex, and along a line of the mesh.
            corner = corners[rng.integers(len(corners)), 0]
            for name, point, across in (("split", middle, np.cross(normal, rng.normal(size=3))),
                                        ("through a vertex", corner, np.cross(normal, rng.normal(size=3))),
                                        ("along an edge", middle + turn[:, 0] * (corner - middle).dot(turn[:, 0]), turn[:, 0])):
                separator = {"origin": point.tolist(), "normal": across.tolist()}
                across = across / np.linalg.norm(across)
                for part in self.ask("partition", selection=one, separator=separator)["regions"]:
                    tid = np.array([member["triangle_id"] for member in part["source_members"]])
                    side = np.sign((np.array(part["measurements"]["centroid"]) - point) @ across)
                    if part["measurements"]["area"] > 1e-4 * size ** 2:
                        expected.append((name, {"source_members": part["source_members"]},
                                         area(*box_sides(*first), half_space(side * across, point))))
            for name, selection, exact in expected:
                for kind, given in (("fitted", plane), ("typed", typed)):
                    with self.subTest(case=case, selection=name, plane=kind):
                        self.assert_outline(selection, given, exact, size, loops if name == "whole" else None)

    def test_a_face_keeps_its_outline_with_the_walls_around_it(self):
        for case in range(6):
            rng = np.random.default_rng(case)
            cells = (SQUARE, L_SHAPE, HOLES)[case % 3]
            vertices, triangles = prism(cells, 2, rng)
            points = (vertices * 10 @ rotation(rng).T + rng.uniform(-50, 50, 3)).astype(np.float32).astype(float)
            self.open(points, triangles)
            corners = points[triangles[:2 * len(cells)]]
            plane = fitted_plane(np.unique(corners.reshape(-1, 3), axis=0))
            normal, middle = np.array(plane["normal"]), corners.reshape(-1, 3).mean(axis=0)
            low, high = middle - rng.uniform(15, 25, 3), middle + rng.uniform(15, 25, 3)
            with self.subTest(case=case):
                self.assert_outline("all", plane, exact_area(corners, normal), 60)
                clip = self.ask("select", box={"min": low.tolist(), "max": high.tolist(), "mode": "clip"})["id"]
                self.assert_outline(clip, plane, exact_area(corners, normal, box_sides(low, high)), 60)

    def test_a_part_cut_at_the_section_plane_keeps_its_outline_there(self):
        # The cut puts new corners on the walls, which rounding leaves on either side of the plane.
        for case in range(20):
            rng = np.random.default_rng(case)
            vertices, triangles = prism(HOLES, 2, rng)
            points = vertices * [1.5, .7, 3.1] + rng.uniform(-30, 30, 3).round(2)
            if case % 2:
                points[:, 2] = points[:, 2].astype(np.float32)
            self.open(points, triangles)
            low, high = points.min(axis=0), points.max(axis=0)
            height = round(rng.uniform(low[2] + .1, high[2] - .1), 2)
            for name, bottom, top in (("below", low[2] - 1, height), ("above", height, high[2] + 1), ("between", height - .05, height)):
                box = {"min": [*low[:2].tolist(), float(bottom)], "max": [*high[:2].tolist(), float(top)], "mode": "clip"}
                with self.subTest(case=case, height=height, part=name):
                    self.assert_outline({"box": box}, {"origin": [0, 0, height], "normal": [0, 0, -2]}, 33 * 1.05, 6, loops=3)

    def test_a_part_cut_at_the_section_plane_and_in_pieces_keeps_its_outline_in_any_pose(self):
        for case in range(9):
            rng = np.random.default_rng(case)
            cells, loops = ((SQUARE, 1), (L_SHAPE, 1), (HOLES, 3))[case % 3]
            size, turn = (1, .01, 200)[case % 3], rotation(rng)
            shift = rng.uniform(-1, 1, 3) * size * (0, 10, 500)[case % 4 % 3]
            vertices, triangles = prism(cells, 2, rng)
            self.open(vertices * size @ turn.T + shift, triangles, .001 * size)
            place = lambda x, y, z: (turn @ [x, y, z] * size + shift).tolist()
            split = lambda part, plane: [{"source_members": region["source_members"]} for region in self.ask("partition", selection=part, separator=plane)["regions"]]
            normal, height = turn[:, 2], rng.uniform(.2, 1.8)
            plane = {"origin": place(0, 0, height), "normal": normal.tolist()}
            # The same plane, given by another of its points and a longer normal.
            again = {"origin": place(*rng.uniform(-4, 4, 2), height), "normal": (-7 * normal).tolist()}
            above, below = split("all", plane)
            pieces = [above, below]
            for _ in range(2):
                cut = {"origin": place(*rng.uniform(1.5, 4.5, 2), 1), "normal": rng.normal(size=3).tolist()}
                pieces = [half for piece in pieces for half in split(piece, cut)]
            pieced = self.ask("combine", selections=pieces)["id"]
            elsewhere = {**plane, "origin": place(0, 0, height * .37)}
            for name, part, given in (("above", above, plane), ("below", below, plane), ("below", below, again), ("below, lower", below, elsewhere),
                                      ("pieced", pieced, plane), ("pieced", pieced, again), ("pieced, lower", pieced, elsewhere)):
                with self.subTest(case=case, part=name, plane=given):
                    self.assert_outline(part, given, len(cells) * size ** 2, size * 6, loops)

    def test_a_corner_a_rounding_error_off_the_plane_is_not_in_it(self):
        # Of a clipped triangle too, only the corners that clipping made count as in the plane they were cut at.
        for third, points, curves in ((1 + math.ulp(1.), 0, 0), (1., 1, 0), (1 - 1e-9, 0, 1)):
            self.open([[0, 0, 2], [2, 0, 2], [1, 0, third]], [[0, 1, 2]])
            clipped = {"box": {"min": [0, -1, 0], "max": [2, 1, 1.5], "mode": "clip"}}
            for region in ("all", clipped):
                section = self.section(region, {"origin": [0, 0, 1], "normal": [0, 0, 1]})
                self.assertEqual((len(section["points"]), len(section["curves"])), (points, curves))

    def test_triangles_without_area_do_not_break_an_outline(self):
        # They lie between a long side and the shorter ones that cover it, or have a corner twice.
        for case in range(12):
            rng = np.random.default_rng(case)
            cells, loops = ((SQUARE, 1), (L_SHAPE, 1), (HOLES, 3))[case % 3]
            vertices, triangles, solid = filled(*prism(cells, 2, rng), rng, 40)
            height, turn = (1, .1, 7.3, 31.71)[case % 4], np.eye(3) if case % 3 else rotation(rng)
            points = vertices * [1, 1, height] @ turn.T + rng.integers(-9, 9, 3) / 4
            self.open(points, triangles, .001 * height)
            cap = np.flatnonzero((vertices[triangles][:, :, 2] == 2).all(axis=1))
            normal, corner = turn[:, 2], points[triangles[cap[0], 0]]
            top = {"origin": corner.tolist(), "normal": normal.tolist()}
            middle = {"origin": (corner - normal * height * rng.uniform(.2, 1.8)).tolist(), "normal": normal.tolist()}
            across = {"origin": (corner + turn[:, 0] / 3).tolist(), "normal": (turn[:, 0] + rng.normal() * turn[:, 1]).tolist()}
            halves = [{"source_members": region["source_members"]} for region in self.ask("partition", triangle_ids=cap.tolist(), separator=across)["regions"]]
            pieced = self.ask("combine", selections=halves)["id"]
            for name, selection, plane in (("all", "all", top), ("cap", cap.tolist(), top), ("cap in pieces", pieced, top), ("middle", "all", middle),
                                           ("cap without them", cap[cap < solid].tolist(), top), ("middle without them", list(range(solid)), middle)):
                with self.subTest(case=case, selection=name):
                    self.assert_outline(selection, plane, len(cells), 6, loops)

    def test_a_selected_face_without_the_other_side_of_a_filled_gap_ends_there(self):
        # A square of a large triangle and two small ones, between which one without area lies on the diagonal.
        self.open([[0, 0, 1], [2, 0, 1], [2, 2, 1], [0, 2, 1], [1, 1, 1]], [[0, 1, 2], [0, 4, 3], [4, 2, 3], [0, 2, 4]])
        plane = {"origin": [0, 0, 1], "normal": [0, 0, 1]}
        for selection, area in (([0], 2), ([0, 3], 2), ([1], 1), ([0, 1], 3), ([0, 1, 3], 3), ([1, 2], 2), ([0, 1, 2], 4)):
            with self.subTest(selection=selection):
                self.assert_outline(selection, plane, area, 2, loops=1)
        self.assertEqual(self.section([3], plane)["curves"], [])

    def test_parts_that_touch_at_a_corner_stay_apart(self):
        # Two opposite quarters of a square: their outlines share one point, where neither can be followed further.
        vertices, triangles = prism([(0, 0)], 1, np.random.default_rng(1))
        self.open(vertices, triangles)
        box = lambda low, high: {"box": {"min": [*low, .5], "max": [*high, 2], "mode": "clip"}, "triangle_ids": [0, 1]}
        both = self.ask("combine", selections=[box((0, 0), (.3, .4)), box((.3, .4), (1, 1))])["id"]
        section = self.section(both, {"origin": [0, 0, 1], "normal": [0, 0, 1]})
        self.assertEqual([[round(x, 12) for x in event["position"]] for event in section["branches"]], [[.3, .4, 1]])
        self.assertEqual(sorted(len(curve["points"]) >= 4 and curve["closed"] for curve in section["curves"]), [True, True])
        self.assertAlmostEqual(outline_area(section), .3 * .4 + .7 * .6)

    def test_a_section_near_a_face_is_not_its_outline(self):
        # A frustum: its section below the top face is larger than that face.
        rng = np.random.default_rng(2)
        vertices, triangles = prism(SQUARE, 2, rng)
        vertices[:, :2] = 3 + (vertices[:, :2] - 3) * (1 - .25 * vertices[:, 2:])
        self.open(vertices, triangles)
        face = {"triangle_ids": list(range(2 * len(SQUARE)))}
        at = lambda height: {"origin": [0, 0, height], "normal": [0, 0, 1]}
        for depth in (1e-3, .01, .02, .5):
            section = self.section("all", at(2 - depth))
            self.assertEqual(section["coplanar_regions"], [])
            self.assertAlmostEqual(outline_area(section), 36 * (.5 + .25 * depth) ** 2, places=9)
        self.assertEqual(self.section("all", at(2.001))["curves"], [])
        # The face alone lies in every plane within the allowance, and the section says how far off it is.
        close = self.section(face, at(1.98))
        self.assertAlmostEqual(outline_area(close), 9)
        self.assertAlmostEqual(close["coplanar_deviation"], .02)
        self.assertNotIn("coplanar_deviation", self.section(face, at(2)))
        self.assertEqual(self.section(face, at(1.96))["curves"], [])

    def test_a_cap_within_the_allowance_of_a_plane_is_still_cut(self):
        # Rings on a sphere of radius 50. The plane cuts it 0.01 below the pole, where the cap is flatter than the allowance.
        steps, radii = 48, [0, .5, 1, 1.5, 3, 6, 12]
        rings = [[(r * math.cos(2 * math.pi * k / steps), r * math.sin(2 * math.pi * k / steps), math.sqrt(2500 - r * r)) for k in range(steps)] for r in radii[1:]]
        vertices = [(0, 0, 50), *(point for ring in rings for point in ring)]
        triangles = [[0, 1 + k, 1 + (k + 1) % steps] for k in range(steps)]
        for ring in range(len(rings) - 1):
            for k in range(steps):
                a, b = 1 + ring * steps + k, 1 + ring * steps + (k + 1) % steps
                triangles += [[a, a + steps, b + steps], [a, b + steps, b]]
        self.open(vertices, triangles)
        curve, = self.section("all", {"origin": [0, 0, 49.99], "normal": [0, 0, 1]})["curves"]
        self.assertTrue(curve["closed"])
        # On each meridian the section lies on the chord between the rings above and below it.
        low, high = math.sqrt(2500 - 1), math.sqrt(2500 - .25)
        self.assertAlmostEqual(max(math.hypot(x, y) for x, y, _ in curve["points"]), .5 + .5 * (high - 49.99) / (high - low), places=9)

    def test_a_plane_slightly_tilted_against_a_face_is_reported(self):
        vertices, triangles = prism(SQUARE, 2, np.random.default_rng(3))
        self.open(vertices, triangles)
        face = {"triangle_ids": list(range(2 * len(SQUARE)))}
        tilted = {"origin": [3, 3, 2], "normal": [.02, 0, 1]}
        result = inspect(self.context, {"id": "r0"}, {"kind": "section", "selection": face, "plane": tilted})
        self.assertEqual((result["status"], [item["code"] for item in result["diagnostics"]]), ("partial", ["SECTION_CROSSES_FLAT_REGION"]))
        self.assertIn("0.06 mm", result["diagnostics"][0]["message"])
        self.assertFalse(result["payload"]["sections"][0]["curves"][0]["closed"])
        # A deliberate cut across the face, or the same plane through the body, has nothing to report.
        self.section(face, {"origin": [3, 3, 2], "normal": [1, 0, .3]})
        self.section("all", {**tilted, "origin": [3, 3, 1]})

    def test_a_section_has_the_same_evidence_id_in_every_process(self):
        # Six triangles that each touch the plane with one corner. Their order must not follow Python's hash seed.
        script = """if True:
            import sys
            sys.path.insert(0, sys.argv[1])
            from mesh_inspect import inspect
            vertices = [point for i in range(6) for point in ([i, 0, 0], [i, 1, 1], [i + .5, 1, 1])]
            context = {"id": "ctx", "source_hash": "source", "vertices": vertices, "triangles": [[3 * i, 3 * i + 1, 3 * i + 2] for i in range(6)]}
            payload = inspect(context, {"id": "r0"}, {"kind": "section", "plane": {"origin": [0, 0, 0], "normal": [0, 0, 1]}})["payload"]
            print(payload["id"], len(payload["sections"][0]["points"]))"""
        engine = str(Path(__file__).resolve().parents[1])
        answers = {subprocess.run([sys.executable, "-B", "-c", script, engine], env={**os.environ, "PYTHONHASHSEED": seed},
                                  capture_output=True, text=True, check=True).stdout for seed in "123"}
        self.assertEqual([answer.split()[1] for answer in answers], ["6"])


if __name__ == "__main__":
    unittest.main()
