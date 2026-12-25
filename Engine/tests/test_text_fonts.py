"""Text in a font without outlines may not crash the kernel, and all other text must stay the same."""
from pathlib import Path
import sys
import unittest

import cadquery as cq
import cadquery.func as functions
from OCP.StdPrs import StdPrs_BRepFont, StdPrs_BRepTextBuilder

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker

EMOJI = "Apple Color Emoji"
EMOJI_FILE = f"/System/Library/Fonts/{EMOJI}.ttc"
NATIVE = ("from OCP.Font import Font_FA_Regular as regular; from OCP.StdPrs import *; "
          "from OCP.NCollection import NCollection_Utf8String as string\n")


def build(script):
    return worker.build_shape({"title": "Text", "summary": "Font test.", "units": "mm", "script": script, "checking": True}, 2)


def measured(shape):
    box = shape.BoundingBox()
    return [len(shape.Faces()), shape.Area(), shape.Volume(), box.xmin, box.xmax, box.ymin, box.ymax, box.zmin, box.zmax]


class TextFontTests(unittest.TestCase):
    def test_every_way_to_make_text_refuses_a_font_without_outlines(self):
        for line in (f"cq.Workplane().text('A', 10, 1, font='{EMOJI}')",
                     f"cq.Workplane().text('\N{GRINNING FACE}', 10, 1, font='{EMOJI}', kind='bold')",
                     f"cq.Workplane().text('A', 10, 1, fontPath='{EMOJI_FILE}')",
                     f"cq.Compound.makeText('A', 10, 1, font='{EMOJI}')",
                     f"cq.func.text('A', 10, '{EMOJI}')",
                     f"cq.func.text('A', 10, path='{EMOJI_FILE}')",
                     f"cq.func.text('A', 10, cq.func.circle(20), False, '{EMOJI}')",
                     f"StdPrs_BRepFont(string('{EMOJI}'), regular, 10.0).Ascender()",
                     f"StdPrs_BRepFont(theFontPath=string('{EMOJI_FILE}'), theSize=10.0).RenderGlyph('A')"):
            with self.subTest(line=line), self.assertRaisesRegex(
                    worker.ModelError, f'at line 2: ValueError: OpenCascade cannot make text in the font ".*{EMOJI}.*with outlines'):
                build(NATIVE + "import cadquery.func; result = " + line)

    def test_a_font_that_a_program_failed_to_open_later_is_refused(self):
        with self.assertRaisesRegex(worker.ModelError, "at line 4: ValueError: OpenCascade cannot make text in this font"):
            build(NATIVE + f"font = StdPrs_BRepFont()\nassert not font.Init(string('{EMOJI}'), regular, 10.0)\n"
                  "result = StdPrs_BRepTextBuilder().Perform(font, string('A'))")

    def test_text_without_a_size_is_refused(self):
        for size in (0, -5):
            with self.subTest(size=size), self.assertRaisesRegex(worker.ModelError, "at line 1: ValueError: The font size of text"):
                build(f"result = cq.Workplane().text('A', {size}, 1)")

    def test_a_program_can_catch_the_error_and_use_another_font(self):
        solid = build(f"try:\n    result = cq.Workplane().text('A', 10, 1, font='{EMOJI}')\n"
                      "except ValueError:\n    result = cq.Workplane().text('A', 10, 1, font='Arial')")
        self.assertEqual(len(solid.Solids()), 1)
        self.assertGreater(solid.Volume(), 1)

    def test_text_in_other_fonts_stays_the_same(self):
        def results():
            shapes = [cq.Compound.makeText(text, 10, 2, font=font, kind=kind)
                      for font in ("Arial", "Times New Roman", "Menlo") for kind in ("regular", "bold", "italic")
                      for text in ("Ag8&", "\u4f60\u597d", "A\N{GRINNING FACE}")]  # Arial's fallback fonts have the second.
            shapes.append(cq.Compound.makeText("Ag8", 10, 2, fontPath="/System/Library/Fonts/Menlo.ttc"))
            shapes.append(functions.text("Ag8", 10, functions.circle(20)))
            return [measured(shape) for shape in shapes]
        kernel = results()
        with worker.safe_text():
            guarded = results()
        for before, after in zip(kernel, guarded, strict=True):
            for expected, value in zip(before, after, strict=True):
                self.assertAlmostEqual(value, expected, places=9)

    def test_the_kernels_classes_come_back(self):
        def methods():
            return vars(StdPrs_BRepFont)["__init__"], vars(StdPrs_BRepTextBuilder)["Perform"]
        before = methods()
        with self.assertRaises(worker.ModelError):
            build("raise ValueError('No design')")
        self.assertEqual(methods(), before)
        self.assertGreater(cq.Workplane().text("A", 10, 1).val().Volume(), 1)


if __name__ == "__main__":
    unittest.main()
