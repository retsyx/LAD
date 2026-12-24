"""Design programs run as ordinary Python in a module of their own."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker

FUTURE = "from __future__ import annotations\n"
# Each program is right in a file of its own; its box has a volume of 24.
PROGRAMS = {
    "dataclass": """
from dataclasses import dataclass, field, fields
from typing import ClassVar
@dataclass(frozen=True)
class Size:
    count: ClassVar[int] = 1
    width: float
    depth: float = 3
    height: 'float' = field(default=4.0, kw_only=True)
assert [item.name for item in fields(Size)] == ['width', 'depth', 'height'], fields(Size)
size = Size(2)
result = cq.Solid.makeBox(size.width, size.depth, size.height)
""",
    "named tuple": """
from typing import NamedTuple
class Size(NamedTuple):
    width: float
    depth: float = 3
result = cq.Solid.makeBox(*Size(2), 4)
""",
    "type hints": """
import typing
class Size: pass
class Block:
    size: Size
    height: float
def make(block: Block) -> cq.Solid: ...
assert typing.get_type_hints(Block) == {'size': Size, 'height': float}
assert typing.get_type_hints(make) == {'block': Block, 'return': cq.Solid}
result = cq.Solid.makeBox(2, 3, 4)
""",
    "enum": """
import enum
@enum.global_enum
class Side(enum.IntEnum):
    WIDTH = 2
    DEPTH = 3
result = cq.Solid.makeBox(WIDTH, DEPTH, 4)
""",
    "pickle": """
import pickle
class Size:
    def __init__(self, *sides): self.sides = sides
result = cq.Solid.makeBox(*pickle.loads(pickle.dumps(Size(2, 3, 4))).sides)
""",
    "own module": """
import sys
module = sys.modules[__name__]
assert module.cq is cq and module.lad is lad and __name__ == '__lad_model__'
module.height = 4
result = cq.Solid.makeBox(2, 3, height)
""",
}


def build(script):
    return worker.build_shape({"title": "Program", "summary": "Ordinary Python", "units": "mm", "script": script})


class ProgramModuleTests(unittest.TestCase):
    def test_programs_run_as_ordinary_python(self):
        for name, program in PROGRAMS.items():
            for future in ("", FUTURE):
                with self.subTest(program=name, future=bool(future)):
                    self.assertAlmostEqual(build(future + program).Volume(), 24, places=9)

    def test_only_the_programs_own_future_import_makes_annotations_text(self):
        program = "def make(width: float): ...\nassert make.__annotations__ == {'width': EXPECTED}, make.__annotations__\n" \
                  "result = cq.Solid.makeBox(1, 1, 1)"
        build(program.replace("EXPECTED", "float"))
        build(FUTURE + program.replace("EXPECTED", "'float'"))

    def test_nothing_of_a_program_reaches_the_next(self):
        class_of = "from dataclasses import dataclass\n@dataclass\nclass Size:\n    width: float = {}\n"
        with self.assertRaisesRegex(worker.ModelError, "at line 6: ValueError: too thin"):
            build(class_of.format(1) + "leftover = 1\nraise ValueError('too thin')")
        self.assertNotIn("__lad_model__", sys.modules)
        shape = build("import sys\nassert 'leftover' not in vars(sys.modules[__name__])\n" + class_of.format(2)
                      + "result = cq.Solid.makeBox(Size().width, 1, 1)")
        self.assertAlmostEqual(shape.Volume(), 2, places=9)
        self.assertNotIn("__lad_model__", sys.modules)


if __name__ == "__main__":
    unittest.main()
