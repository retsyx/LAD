"""The STL and OBJ files that other programs write, and damaged ones."""
import json
import math
from pathlib import Path
import random
import re
import struct
import sys
import tempfile
import unittest
import warnings

import numpy as np

ENGINE = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ENGINE), str(ENGINE / "tests")]
from mesh_files import MeshFileError, read_obj, read_stl
from mesh_tools import open_reference
from test_agent_assets import binary_stl, subdivided_cube_triangles
from worker import GEOMETRY_TOLERANCE_MM, ModelError, import_input_asset, read_mesh

CORNERS = [(0, 0, 0), (2, 0, 0), (2, 2, 0), (0, 2, 0), (0, 0, 2), (2, 0, 2), (2, 2, 2), (0, 2, 2)]
VERTICES = ["v %d %d %d" % corner for corner in CORNERS]
SIDES = [(1, 4, 3, 2), (5, 6, 7, 8), (1, 2, 6, 5), (2, 3, 7, 6), (3, 4, 8, 7), (4, 1, 5, 8)]
FACES = ["f %d %d %d %d" % side for side in SIDES]
CUBE = subdivided_cube_triangles(1)


def text(lines, end="\n"):
    return (end.join(lines) + end).encode()


def ascii_stl(triangles=CUBE, name="cube", end="\n", closing=True):
    lines = ["solid " + name]
    for triangle in triangles:
        lines += ["  facet normal 0 0 0", "    outer loop", *("      vertex %s %s %s" % tuple(corner) for corner in triangle),
                  "    endloop", "  endfacet"]
    return text(lines + ["endsolid " + name] * closing, end)


def rotated(polygons, shift=(0, 0, 0)):
    a, b = 0.7, 0.3
    turn = (np.array([[math.cos(a), -math.sin(a), 0], [math.sin(a), math.cos(a), 0], [0, 0, 1]])
            @ np.array([[1, 0, 0], [0, math.cos(b), -math.sin(b)], [0, math.sin(b), math.cos(b)]]))
    return [(np.array(polygon) @ turn.T + shift).tolist() for polygon in polygons]


def prism(outline, height):
    around = list(zip(outline, outline[1:] + outline[:1]))
    return ([[(x, y, 0) for x, y in outline[::-1]], [(x, y, height) for x, y in outline]]
            + [[(*a, 0), (*b, 0), (*b, height), (*a, height)] for a, b in around])


def sphere(radius, rings, count):
    def point(ring, turn):
        if ring % rings == 0:
            return 0, 0, radius if ring == 0 else -radius
        polar, angle = math.pi * ring / rings, 2 * math.pi * (turn % count) / count
        return radius * math.sin(polar) * math.cos(angle), radius * math.sin(polar) * math.sin(angle), radius * math.cos(polar)
    return [[*dict.fromkeys((point(ring, turn), point(ring + 1, turn), point(ring + 1, turn + 1), point(ring, turn + 1)))]
            for ring in range(rings) for turn in range(count)]


def torus(large, small, rings, count):
    def point(ring, turn):
        a, b = 2 * math.pi * (ring % rings) / rings, 2 * math.pi * (turn % count) / count
        return (large + small * math.cos(a)) * math.cos(b), (large + small * math.cos(a)) * math.sin(b), small * math.sin(a)
    return [[point(ring, turn), point(ring, turn + 1), point(ring + 1, turn + 1), point(ring + 1, turn)]
            for ring in range(rings) for turn in range(count)]


def surface(polygons):
    """The volume that flat polygons enclose, and their area, by the divergence theorem."""
    volume = area = 0
    for first, *others in polygons:
        for b, c in zip(others, others[1:]):
            volume += np.dot(first, np.cross(b, c)) / 6
        area += np.linalg.norm(sum(np.cross(np.subtract(b, first), np.subtract(c, first)) for b, c in zip(others, others[1:]))) / 2
    return volume, area


def obj(polygons, form="%r"):
    """An OBJ whose faces share the vertices that are written alike."""
    vertices, faces = {}, []
    for polygon in polygons:
        faces.append("f " + " ".join(str(vertices.setdefault("v " + " ".join(form % value for value in corner), len(vertices) + 1))
                                     for corner in polygon))
    return text([*vertices, *faces])


class MeshFileTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)

    def solid(self, data, format="obj"):
        import cadquery as cq
        path = self.folder / ("mesh." + format)
        path.write_bytes(data)
        return import_input_asset(path, format, cq)

    def reference(self, data, name="mesh.stl"):
        path = self.folder / name
        path.write_bytes(data)
        return open_reference(path, units="mm", max_deviation=0.1)[0]


class ObjFileTests(MeshFileTests):
    def test_vertices_with_weights_and_colors(self):
        colors = [" 0.5 0.25 1", " 128 7 255", " 0.5 0.25 1 0.75"]
        for name, vertices in {
            "weight of one": [line + " 1.0" for line in VERTICES],
            "other weights": ["v %d %d %d %s" % (4 * x, 4 * y, 4 * z, "4.0") for x, y, z in CORNERS],
            **{"color" + color: [line + color for line in VERTICES] for color in colors},
        }.items():
            with self.subTest(name):
                solid = self.solid(text(vertices + FACES))
                self.assertAlmostEqual(solid.Volume(), 8, places=9)
                self.assertEqual(len(solid.Faces()), 6)

    def test_what_other_programs_write(self):
        plain = text(VERTICES + FACES)
        for name, data in {
            "continued face": text(VERTICES + ["f %d %d \\\n %d\\\n%d" % side for side in SIDES]),
            "continued vertex": text(["v %d \\\n%d %d" % corner for corner in CORNERS] + FACES),
            "continued with CRLF": text(VERTICES + ["f %d %d \\\r\n%d %d" % side for side in SIDES], "\r\n"),
            "comment ending in a backslash": b"# C:\\models\\\n" + plain,
            "name ending in a backslash": text(VERTICES + ["o C:\\models\\"] + FACES),
            "comment behind a vertex": text([line + " # \\" for line in VERTICES] + FACES),
            "Latin-1 comment": "# W\u00fcrfel\n".encode("latin-1") + plain,
            "Shift JIS name": "o \u8868\n".encode("shift-jis") + plain,
            "byte order mark": b"\xef\xbb\xbf" + plain,
            "UTF-16": plain.decode().encode("utf-16"),
            "CR": plain.replace(b"\n", b"\r"),
            "tabs": plain.replace(b" ", b"\t"),
            "no last line end": plain.rstrip(),
            "texture and normal": text(VERTICES + ["vt 0 0", "vn 0 0 1"] + ["f %d/1/1 %d/1/1 %d/1/1 %d/1/1" % side for side in SIDES]),
            "normal only": text(VERTICES + ["vn 0 0 1"] + ["f %d//1 %d//1 %d//1 %d//1" % side for side in SIDES]),
            "texture only": text(VERTICES + ["vt 0 0"] + ["f %d/1 %d/1 %d/1 %d/1" % side for side in SIDES]),
            "negative indices": text(VERTICES + ["f " + " ".join(str(index - 9) for index in side) for side in SIDES]),
            "other statements": text(["mtllib a.mtl"] + VERTICES + ["o a", "g b c", "s off", "usemtl z", "l 1 2 3", "p 1", "vp 0.1"] + FACES),
            "exponents": text(["v %.6E %.3e %E" % corner for corner in CORNERS] + FACES),
            "unused vertex without a position": text(VERTICES + ["v nan nan nan"] + FACES),
        }.items():
            with self.subTest(name):
                solid = self.solid(data)
                self.assertAlmostEqual(solid.Volume(), 8, places=9)
                self.assertEqual(len(solid.Faces()), 6)

    def test_damage_is_named_with_its_line(self):
        for name, (lines, message) in {
            "decimal comma": (["v 0,5 0 0"], "“0,5” at line 1 is not a number"),
            "missing coordinate": (["v 1 2"], "vertex at line 1 .*three coordinates"),
            "two more values": (["v 1 2 3 4 5"], "vertex at line 1 .*three coordinates"),
            "zero weight": (["v 1 2 3 0"], "line 1 .*weight of zero"),
            "not a number": (["v nan 0 0"] + VERTICES + ["f 1 2 3"], "vertex at line 1 .*invalid or out-of-range"),
            "infinite": (VERTICES + ["v 0 inf 0", "f 1 2 9"], "vertex at line 9 .*invalid or out-of-range"),
            "too far away": (VERTICES + ["v 0 0 1e7", "f 1 2 9"], "vertex at line 9 .*invalid or out-of-range"),
            "index zero": (VERTICES + ["f 0 1 2"], "face at line 9 .*among the 8 before it"),
            "index too large": (VERTICES + ["", "f 1 2 9"], "face at line 10 .*among the 8 before it"),
            "enormous index": (VERTICES + ["f 1 2 " + "9" * 30], "face at line 9 .*among the 8 before it"),
            "negative index too large": (VERTICES + ["f -1 -2 -9"], "face at line 9 .*among the 8 before it"),
            "index with decimals": (VERTICES + ["f 1 2 3.5"], "“3.5” at line 9 is not a vertex number"),
            "two corners": (VERTICES + ["f 1 2"], "face at line 9 .*fewer than three corners"),
            "ending in a continuation": (VERTICES + ["f 1 2 3 \\"], "incomplete.*line 9"),
            "error behind a continuation": (VERTICES + ["f 1 2 \\", "3", "f 1 2 x"], "“x” at line 11"),
            "no faces": (VERTICES, "nonempty"),
            "too many corners": (VERTICES + ["f" + " 1" * 1_000_001], "Line 9 .*more than 1,000,000"),
        }.items():
            data = text(lines).rstrip(b"\n") if name.startswith("ending") else text(lines)
            with self.subTest(name), self.assertRaisesRegex(ModelError, message):
                self.solid(data)

    def test_million_vertex_limit(self):
        with self.assertRaisesRegex(MeshFileError, "limit of 1,000,000 vertices"):
            read_obj(b"v 0 0 0\n" * 1_000_001)


class StlFileTests(MeshFileTests):
    def test_what_other_programs_write(self):
        binary, plain = binary_stl(CUBE), ascii_stl()
        color = bytearray(binary)
        color[132:134] = b"\xff\xff"
        nan_normal = bytearray(binary)
        nan_normal[84:96] = struct.pack("<3f", math.nan, math.inf, 0)
        for name, data in {
            "binary": binary,
            "binary header that begins with solid": b"solid facet cube".ljust(80) + binary[80:],
            "binary color": bytes(color),
            "binary normal that is not a number": bytes(nan_normal),
            "a line end behind a binary": binary + b"\r\n",
            "text behind a binary": binary + b"Exported on 24 December 2026 by a program that signs its files",
            "zeros behind a binary": binary + bytes(500),
            "ASCII": plain,
            "upper case": plain.upper(),
            "tabs": plain.replace(b" ", b"\t"),
            "CRLF": plain.replace(b"\n", b"\r\n"),
            "CR": plain.replace(b"\n", b"\r"),
            "one line": plain.replace(b"\n", b" "),
            "exponents": ascii_stl([[["%.6E" % value for value in corner] for corner in triangle] for triangle in CUBE]),
            "several solids": ascii_stl(CUBE[:5]) + b"\n" + ascii_stl(CUBE[5:], "rest"),
            "no name": ascii_stl(name=""),
            "Latin-1 name": ascii_stl(name="W\u00fcrfel").decode().encode("latin-1"),
            "byte order mark": b"\xef\xbb\xbf" + plain,
            "UTF-16": plain.decode().encode("utf-16"),
            "normal that is not a number": plain.replace(b"normal 0 0 0", b"normal -nan(ind) nan 1.#QNAN"),
            "text behind the last line": plain + b"\nwritten by a scanner\n",
            "no last line": ascii_stl(closing=False),
        }.items():
            with self.subTest(name):
                solid = self.solid(data, "stl")
                self.assertAlmostEqual(solid.Volume(), 1, places=9)
                self.assertEqual(len(solid.Faces()), 12)
                # The reader for the reconstruction tools finds the same triangles.
                polygons, _ = read_mesh(self.folder / "mesh.stl", "stl")
                self.assertEqual(polygons, np.array(CUBE, float).tolist())
                context = self.reference(data)
                self.assertEqual(context["vertices"][context["triangles"]].tolist(), polygons)

    def test_damage_is_named_with_its_place_by_both_readers(self):
        binary, plain = binary_stl(CUBE), ascii_stl()
        count = lambda value: binary[:80] + struct.pack("<I", value) + binary[84:]
        shift = 84 + 50 * 3 + 12
        coordinate = lambda value: binary[:shift] + struct.pack("<f", value) + binary[shift + 4:]
        last = plain.rindex(b"vertex")
        for name, (data, message) in {
            "truncated facet": (binary[:-1], "incomplete: its 12 triangles need 684 bytes, but it ends at byte 683"),
            "missing facet": (binary[:-50], "incomplete: its 12 triangles need 684 bytes, but it ends at byte 634"),
            "truncated solid header": (b"solid cube".ljust(80) + binary[80:-1], "incomplete.*byte 683"),
            "only a header": (binary[:90], "incomplete.*byte 90"),
            "count too small": (count(10), "count at byte 80 is 10 triangles, but more follow at byte 584"),
            "count too large": (count(13), "incomplete: its 13 triangles"),
            "count of zero": (count(0), "count at byte 80 is 0 triangles, but 600 bytes follow"),
            "no triangles": (binary_stl([]), "nonempty"),
            "not a number": (coordinate(math.nan), "Triangle 4 .*byte 234, .*invalid or out-of-range"),
            "signaling": (binary[:shift] + b"\1\0\x80\x7f" + binary[shift + 4:], "Triangle 4 .*byte 234, .*invalid or out-of-range"),
            "infinite": (coordinate(-math.inf), "Triangle 4 .*byte 234, .*invalid or out-of-range"),
            "ends in a number": (plain[:last + 10], "incomplete: it ends inside a triangle at line 83"),
            "ends in a corner": (plain[:last], "incomplete: it ends inside a triangle at line 82"),
            "ends in a header": (plain[:plain.index(b"outer")], "nonempty|incomplete.*line 2"),
            "ends between triangles": (plain[:plain.rindex(b"  facet")], "incomplete: it ends at line 78 without"),
            "four corners": (plain.replace(b"    endloop", b"      vertex 1 1 1\n    endloop", 1), "Line 7 .*“vertex” stands where “endloop” belongs"),
            "two corners": (b"\n".join(plain.split(b"\n")[:3] + plain.split(b"\n")[4:]), "Line 6 .*“endloop” stands where “vertex” belongs"),
            "four numbers": (plain.replace(b"\n    endloop", b" 1\n    endloop", 1), "Line 6 .*“1” stands where “endloop” belongs"),
            "decimal comma": (plain.replace(b"1.0", b"1,0"), "“1,0” at line [45] is not a number"),
            "corner that is not a number": (plain.replace(b"vertex 1.0 0.0 1.0", b"vertex nan 0.0 1.0", 1), "Triangle 1 .*line 4, .*invalid"),
            "missing facet line": (plain.replace(b"  facet normal 0 0 0\n    outer loop\n", b"", 1), "Line 2 .*incomplete triangle"),
            "empty": (b"solid a\nendsolid a\n", "nonempty"),
            "another kind of file": (b"%PDF-1.7 and so on" * 10, "neither a binary nor an ASCII STL"),
        }.items():
            for reader in (lambda: self.solid(data, "stl"), lambda: self.reference(data)):
                with self.subTest(name, reader="solid" if reader.__code__.co_names[0] == "solid" else "reference"):
                    with self.assertRaisesRegex(ValueError, message) as caught, warnings.catch_warnings():
                        warnings.simplefilter("error")
                        reader()
                    self.assertNotRegex(str(caught.exception), "codec|could not convert|literal|Error")

    def test_reference_json_errors_name_the_place(self):
        # A cube, with one entry changed after another.
        triangles = [side[:3] for side in SIDES] + [(*side[2:], side[0]) for side in SIDES]
        cube = {"vertices": [list(corner) for corner in CORNERS], "triangles": [[number - 1 for number in triangle] for triangle in triangles]}
        context = self.reference(json.dumps(cube).encode(), "mesh.json")
        self.assertEqual((context["vertices"].tolist(), context["triangles"].tolist()), (cube["vertices"], cube["triangles"]))
        point, corners = "three finite numbers [x, y, z]", "three indices of vertices, from 0 to 7"
        cases = [(b'{"vertices": [\n[0, 0,]]}', "line 2, column 6"), (b'{"a": "\xfc"}', "not UTF-8 text at byte 7")]
        for name, wrong, expected in [
                *(("vertices", row, point) for row in ([1, 0], [1, 0, 0, 1], [1, 0, "a"], [1, 0, None], 5, [1, 0, math.nan], [1, 0, -math.inf], [1, 0, 10**400])),
                *(("triangles", row, corners) for row in ([0, 1], [0, 1, 2, 3], [0, 1, 8], [0, 1, -1], [0, 1, 1.5], [0, 1, "2"], [0, 1, None], 5, [0, 1, 2**63], [0, 1, 10**30]))]:
            cases.append((json.dumps({**cube, name: cube[name][:3] + [wrong] + cube[name][4:]}).encode(), f"The mesh JSON's {name}[3] must be {expected}"))
        for name, expected in (("vertices", point), ("triangles", corners)):
            cases += [(json.dumps({**cube, name: [row[:2] for row in cube[name]]}).encode(), f"{name}[0] must be {expected}"),
                      (json.dumps({**cube, name: [row + [1] for row in cube[name]]}).encode(), f"{name}[0] must be {expected}"),
                      *((json.dumps({**cube, name: wrong}).encode(), f"{name} must be a list of 1 to ") for wrong in ([], {}, "x"))]
        cases += [(json.dumps(wrong).encode(), "must be an object with vertices and triangles") for wrong in ([1], {"vertices": []}, {**cube, "units": "mm"})]
        for data, message in cases:
            with self.subTest(data[-80:], message=message), self.assertRaisesRegex(ValueError, re.escape(message)) as caught:
                self.reference(data, "mesh.json")
            self.assertNotRegex(str(caught.exception), "codec|Expecting|Illegal|sequence|convert|shape|numpy")


class PolygonTests(MeshFileTests):
    def test_rounded_polygons_give_closed_solids(self):
        outlines = {
            "box": prism([(0, 0), (30, 0), (30, 20), (0, 20)], 10),
            "concave prism": prism([(0, 0), (20, 0), (20, 5), (5, 5), (5, 20), (0, 20)], 7),
            "star": prism([((4 + 6 * (index % 2)) * math.cos(index * math.pi / 7), (4 + 6 * (index % 2)) * math.sin(index * math.pi / 7))
                           for index in range(14)], 7),
            "sphere": sphere(5, 12, 16),
            "torus": torus(20, 5, 12, 24),
        }
        for name, polygons in outlines.items():
            for decimals in (3, 4, 5, 6):
                for shift in ((0, 0, 0), (300, -200, 100)):
                    with self.subTest(name, decimals=decimals, shift=shift):
                        placed = rotated(polygons, shift)
                        volume, area = surface(placed)
                        solid = self.solid(obj(placed, f"%.{decimals}f"))
                        self.assertEqual(len(solid.Solids()), 1)
                        self.assertTrue(solid.isValid())
                        # Rounding moves no point of the surface farther than this.
                        self.assertAlmostEqual(solid.Volume(), volume, delta=area * 0.5 * 10 ** -decimals * math.sqrt(3) * 1.5)
                        if decimals > 3:
                            self.assertEqual(len(solid.Faces()), len(polygons))
                            self.assertEqual({face.geomType() for face in solid.Faces()}, {"PLANE"})
                        else:
                            self.assertGreater(len(solid.Faces()), len(polygons))

    def test_single_precision_and_significant_digits_far_from_the_origin(self):
        box = prism([(0, 0), (30, 0), (30, 20), (0, 20)], 10)
        for name, shift, form, step in (("single at 2 m", (2e3, -1e3, 500), "%.6f", 2 ** -13), ("single at 30 m", (3e4, 1e4, -2e4), "%.6f", 2 ** -9),
                                        ("six digits", (800, 0, 0), "%g", 1e-3)):
            with self.subTest(name):
                placed = np.array(rotated(box, shift)).astype(np.float32).astype(float).tolist()
                solid = self.solid(obj(placed, form))
                self.assertAlmostEqual(solid.Volume(), 6000, delta=2200 * step * 2)
                self.assertLessEqual(len(solid.Faces()), 12)

    def test_very_small_and_very_large_solids(self):
        for name, size, form in (("0.01 mm", 1e-3, "%.7f"), ("400 m", 1e4, "%.3f")):
            with self.subTest(name):
                polygons = rotated([[[size * value for value in corner] for corner in side] for side in prism([(0, 0), (30, 0), (30, 20), (0, 20)], 10)])
                self.assertAlmostEqual(self.solid(obj(polygons, form)).Volume() / (6000 * size ** 3), 1, places=4)

    def test_rounding_never_refuses_a_flat_polygon(self):
        import cadquery as cq
        from worker import _polygon_faces
        chance = random.Random(1)
        for decimals in (3, 4, 5):
            for _ in range(60):
                count, size = chance.choice((4, 4, 5, 8, 30)), chance.uniform(2, 60)
                angles = sorted(2 * math.pi * (index + chance.uniform(0, 0.6)) / count for index in range(count))
                outline = [(size * math.cos(angle), size * math.sin(angle), 0) for angle in angles]
                turn = np.linalg.qr(np.array([[chance.gauss(0, 1) for _ in range(3)] for _ in range(3)]))[0]
                mesh = read_obj(obj([(np.array(outline) @ turn).tolist()], f"%.{decimals}f"))
                faces = _polygon_faces(mesh.polygons[0], mesh, 1e-7, cq)
                self.assertIn(len(faces), (1, count - 2))
                self.assertAlmostEqual(sum(face.Area() for face in faces), surface([outline])[1], delta=count * size * 10 ** -decimals)

    def test_polygons_that_are_not_flat_are_refused(self):
        def lifted(gap, form):
            corners = [[10 * value / 2 for value in corner] for corner in CORNERS]
            corners[6][2] += gap
            return obj([[corners[index - 1] for index in side] for side in SIDES], form)

        # A corner raised by a gap leaves a square's best plane by a quarter of it.
        for form, gap in (("%.4f", 0.002), ("%.3f", 0.02), ("%.2f", 0.04), ("%g", 0.5), ("%g", 1), ("%.17g", 1.23456789012e-4)):
            with self.subTest(form=form, gap=gap), self.assertRaisesRegex(ModelError, "face at line [0-9]+ .*not flat: .* mm from a common plane"):
                self.solid(lifted(gap, form))
        for form, gap in (("%.4f", 0.0003), ("%.3f", 0.003)):
            with self.subTest(form=form, gap=gap):
                self.assertAlmostEqual(self.solid(lifted(gap, form)).Volume(), 1000, delta=100 * gap)

    def test_faces_with_holes_are_one_outline(self):
        outer, hole = [(0, 0), (30, 0), (30, 30), (0, 30)], [(10, 10), (10, 20), (20, 20), (20, 10)]
        bridged = [*outer, outer[0], *hole, hole[0]]
        polygons = prism(bridged, 5)[:2] + prism(outer, 5)[2:] + prism(hole, 5)[2:]
        for name, data, faces in (("exact", obj(polygons), 10), ("four decimals", obj(rotated(polygons), "%.4f"), 10),
                                  ("three decimals", obj(rotated(polygons, (100, 200, 300)), "%.3f"), None)):
            with self.subTest(name):
                solid = self.solid(data)
                self.assertAlmostEqual(solid.Volume(), 800 * 5, delta=4)
                if faces:
                    self.assertEqual(len(solid.Faces()), faces)
                    self.assertEqual(sorted(len(face.innerWires()) for face in solid.Faces())[-2:], [1, 1])

    def test_repeated_and_straight_corners(self):
        for name, first in {"repeated": "f 1 1 4 3 2", "closing": "f 1 4 3 2 1", "straight": "f 1 9 4 3 2", "spike": "f 1 9 1 4 3 2"}.items():
            with self.subTest(name):
                solid = self.solid(text(VERTICES + ["v 0 1 0", first] + FACES[1:]))
                self.assertAlmostEqual(solid.Volume(), 8, places=9)
                self.assertEqual(len(solid.Faces()), 6)

    def test_crossing_outlines_are_refused(self):
        for name, first in {"crossing": "f 1 3 4 2", "twice around": "f 1 4 3 2 1 4 3 2", "no area": "f 1 2 3 2"}.items():
            with self.subTest(name), self.assertRaisesRegex(ModelError, "face at line 9 .*crosses or touches itself"):
                self.solid(text(VERTICES + [first] + FACES[1:]))

    def test_split_keeps_corners_direction_and_outline(self):
        from worker import _split_polygon
        comb = [(x + dx, y) for x in range(0, 40, 4) for dx, y in ((0, 0), (1, 9), (2, 9), (3, 0))] + [(40, 0), (40, -3), (0, -3)]
        outer, hole = [(0, 0), (30, 0), (30, 30), (0, 30)], [(10, 10), (10, 20), (20, 20), (20, 10)]
        middles = [(0, 0), (5, 0), (10, 0), (10, 5), (10, 10), (0, 10)]
        for name, outline in {"comb": comb[::-1], "hole": [*outer, outer[0], *hole, hole[0]], "straight corners": middles}.items():
            for direction in (1, -1):
                with self.subTest(name, direction=direction):
                    flat = np.array([(x, y, 0.0) for x, y in outline[::direction]])
                    double = np.cross(flat, np.roll(flat, -1, axis=0)).sum(axis=0)[2]
                    normal = np.array([0, 0, math.copysign(1, double)])
                    polygon = flat.tolist()
                    triangles = _split_polygon(polygon, flat, normal, 1e-7)
                    self.assertEqual(len(triangles), len(outline) - 2)
                    self.assertTrue(all(corner in polygon for triangle in triangles for corner in triangle))
                    areas = [np.cross(np.subtract(b, a), np.subtract(c, a)) @ normal for a, b, c in triangles]
                    self.assertGreater(min(areas), 0)
                    self.assertAlmostEqual(sum(areas), abs(double), places=9)
                    # Every edge is one of the outline or lies between two triangles.
                    edges = [(tuple(a), tuple(b)) for triangle in triangles for a, b in zip(triangle, triangle[1:] + triangle[:1])]
                    around = list(zip(map(tuple, polygon), map(tuple, polygon[1:] + polygon[:1])))
                    self.assertEqual(sorted(edge for edge in edges if edge[::-1] not in edges),
                                     sorted(edge for edge in around if edge[::-1] not in around))

    def test_flat_faces_with_rounded_corners_stay_within_the_boundary_tolerance(self):
        from worker import _greatest_tolerance
        for decimals in (3, 4):
            solid = self.solid(obj(rotated(sphere(5, 12, 16)), f"%.{decimals}f"))
            self.assertLessEqual(_greatest_tolerance(solid), GEOMETRY_TOLERANCE_MM * 1.01)


if __name__ == "__main__":
    unittest.main()
