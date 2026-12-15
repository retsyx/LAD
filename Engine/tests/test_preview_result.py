"""The worker publishes display arrays as packed binary sections."""
from array import array
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker
from worker import ModelError, write_preview_result


class PreviewResultTests(unittest.TestCase):
    def read(self, folder):
        result = json.loads((folder / "result.json").read_text())
        data = (folder / "mesh.bin").read_bytes() if (folder / "mesh.bin").exists() else b""

        def section(name, code):
            spec = result["meshBuffers"]["sections"][name]
            values = array(code)
            values.frombytes(data[spec["offset"]:spec["offset"] + spec["count"] * 4])
            return values.tolist()
        return result, section

    def test_moves_display_arrays_into_packed_sections(self):
        preview = {"vertices": [[0, 0, 0], [1, 0, 0], [0, 1, 0]], "normals": [[0, 0, 1]] * 3,
                   "triangles": [[0, 1, 2]], "edges": [[0, 0, 0, 1, 0, 0]], "triangleSolids": [0],
                   "triangleFaces": [0], "edgeSolids": [0], "edgeFeatures": [0], "solids": 1, "bounds": [0, 0, 0, 1, 1, 0]}
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            write_preview_result(preview, folder)
            result, section = self.read(folder)
            for key in ("vertices", "normals", "triangles", "edges", "triangleSolids", "triangleFaces", "edgeSolids", "edgeFeatures"):
                self.assertNotIn(key, result)
            self.assertEqual(result["solids"], 1)
            self.assertEqual(result["meshBuffers"]["path"], "mesh.bin")
            self.assertEqual(section("positions", "f"), [0, 0, 0, 1, 0, 0, 0, 1, 0])
            self.assertEqual(section("normals", "f"), [0, 0, 1] * 3)
            self.assertEqual(section("triangles", "I"), [0, 1, 2])
            self.assertEqual(section("edges", "f"), [0, 0, 0, 1, 0, 0])
            self.assertEqual(section("triangleSolids", "i"), [0])
            self.assertEqual(section("edgeFeatures", "i"), [0])
            self.assertFalse((folder / "mesh.bin.tmp").exists())
            self.assertIn("vertices", preview, "The caller's preview is not modified.")

    def test_numpy_arrays_pack_to_the_same_bytes_as_lists(self):
        rng = np.random.default_rng(5)
        rows = {"vertices": rng.normal(scale=1e3, size=(5, 3)), "normals": rng.normal(size=(5, 3)),
                "triangles": np.asarray([[0, 1, 2], [2, 3, 4]]), "edges": rng.normal(scale=1e-3, size=(2, 6)),
                "triangleSolids": np.asarray([0, 1]), "triangleFaces": np.asarray([3, 4]),
                "edgeSolids": np.asarray([0, 0]), "edgeFeatures": np.asarray([1, 2])}
        published = []
        for preview in ({**rows, "solids": 2}, {**{key: value.tolist() for key, value in rows.items()}, "solids": 2}):
            with tempfile.TemporaryDirectory() as directory:
                folder = Path(directory)
                write_preview_result(preview, folder)
                published.append(((folder / "result.json").read_bytes(), (folder / "mesh.bin").read_bytes()))
        self.assertEqual(published[0], published[1], "float64 rounds to float32 alike in NumPy and array.")

    def test_large_topologies_encode_in_parallel_to_the_same_text(self):
        rng = np.random.default_rng(11)
        count = worker.PREVIEW_JSON_PARALLEL_FACES

        def topology():
            values = rng.normal(scale=10.0 ** rng.integers(-9, 9, size=(count, 1)), size=(count, 3)).tolist()
            return {"vertices": [{"id": {"kind": "vertex", "localIndex": index}, "position": position}
                                 for index, position in enumerate(values)],
                    "edges": [{"id": index, "polyline": [values[index % count], values[-1 - index % count]], "closed": index % 2 == 0,
                               "name": "\u00e9dge \U0001f600 \"quoted\"", "pair": (index, None)}
                              for index in range(2 * count + 3)],
                    "faces": [{"type": "PLANE", "area": value[0], "normal": value} for value in values],
                    "parts": [{"solidIndex": 0, "bounds": [0.1, -0.0, 1e300, 5e-324, 2.0 ** 60, 7]}]}
        options = {"separators": (",", ":"), "allow_nan": False, "check_circular": False}
        result = {"topology": topology(), "parts": [{"name": "Part \u2603"}], "bounds": [0.5, 2.5e-17], "solids": 1}
        expected = json.dumps(result, **options)
        encode = json.dumps

        def parts_only(value, **arguments):
            self.assertIsNot(value, result, "A large topology must not be encoded whole.")
            return encode(value, **arguments)
        with mock.patch.object(worker.json, "dumps", side_effect=parts_only):
            self.assertEqual(worker._preview_json(result), expected)
        self.assertEqual(json.dumps(result, **options), expected, "Encoding must leave the result unchanged.")
        # NumPy floats print alike but cannot be marshalled; text and errors
        # match those of encoding the whole result at once.
        result["topology"]["faces"][5]["area"] = np.float64(0.1)
        self.assertEqual(worker._preview_json(result), json.dumps(result, **options))
        result["topology"]["edges"][-1]["polyline"][0][1] = float("nan")
        with self.assertRaisesRegex(ValueError, "Out of range float values are not JSON compliant"):
            worker._preview_json(result)
        small = {"topology": {"faces": [{"area": 1.5}] * 3}, "solids": 1}
        self.assertEqual(worker._preview_json(small), json.dumps(small, **options))

    def test_rejects_array_rows_with_the_wrong_width(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            with self.assertRaises(ModelError):
                write_preview_result({"vertices": np.zeros((2, 2))}, folder)
            self.assertEqual(list(folder.iterdir()), [], "A malformed preview publishes nothing.")

    def test_results_without_display_arrays_write_only_json(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            write_preview_result({"solids": 0}, folder)
            self.assertEqual(json.loads((folder / "result.json").read_text()), {"solids": 0})
            self.assertFalse((folder / "mesh.bin").exists())
            self.assertFalse((folder / "mesh.bin.tmp").exists())

    def test_rejects_rows_with_the_wrong_width(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            with self.assertRaises(ModelError):
                write_preview_result({"vertices": [[0, 0, 0], [1, 0]]}, folder)
            self.assertEqual(list(folder.iterdir()), [], "A malformed preview publishes nothing.")


if __name__ == "__main__":
    unittest.main()
