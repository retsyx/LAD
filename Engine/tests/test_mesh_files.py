"""The STL and OBJ files that other programs write, and damaged ones."""
import math
from pathlib import Path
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
from worker import ModelError, import_input_asset, read_mesh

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
                polygons = read_mesh(self.folder / "mesh.stl", "stl")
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
        for data, message in ((b'{"vertices": [\n[0, 0,]]}', "line 2, column 6"), (b'{"a": "\xfc"}', "not UTF-8 text at byte 7"),
                              (b'{"vertices": [[0, 0, 0], [1, 0]], "triangles": [[0, 1, 1]]}', "three numbers for each vertex")):
            with self.subTest(message), self.assertRaisesRegex(ValueError, message) as caught:
                self.reference(data, "mesh.json")
            self.assertNotRegex(str(caught.exception), "codec|Expecting|Illegal|sequence")


if __name__ == "__main__":
    unittest.main()
