"""The worker publishes display arrays as packed binary sections."""
from array import array
import json
from pathlib import Path
import sys
import tempfile
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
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
