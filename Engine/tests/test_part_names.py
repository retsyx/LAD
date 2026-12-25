"""Names, IDs and nesting of parts, by the rules the app holds them to."""
import hashlib
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from worker import ModelError, build_shape, make_preview, validate_assembly_motion, validate_parts

CASES = json.loads(Path(__file__).with_name("part-name-cases.json").read_text(encoding="utf-8"))
PERSIAN, HINDI = "نمی\u200cخواهم", "क\u094d\u200dष"


def text(case):
    return case["text"] * case.get("repeat", 1)


def characters(ranges):
    for item in ranges:
        first, _, last = item.partition("..")
        yield from map(chr, range(int(first, 16), int(last or first, 16) + 1))


def built(script):
    return make_preview(build_shape({"units": "mm", "script": script}))


def named(name, identity="part"):
    return built(f"result = cq.Assembly().add(cq.Solid.makeBox(1, 2, 3), name={name!r}, metadata={{'lad_id': {identity!r}}})")


def flattened(parts):
    return [found for part in parts for found in (part, *flattened(part["children"] or []))]


class SharedPartNameCaseTests(unittest.TestCase):
    """The same cases as the app's PartNamingTests."""

    def rules(self, kind):
        def part(value):
            validate_parts([{"id": "a", "name": "A", "solidIndices": [0], kind: value}], 1)

        def motion(**changes):
            validate_assembly_motion(
                {"grounded": ["a"], "connectors": [{"id": "p", "part": "a", "origin": [0, 0, 0]}, {"id": "q", "part": "b", "origin": [0, 0, 0]}],
                 "joints": [{"id": "j", "type": "revolute", "parent": "p", "child": "q", "name": "J", **changes}]},
                [{"id": identity, "name": identity, "solidIndices": [index], "children": None} for index, identity in enumerate("ab")])
        return part, lambda value: motion(**{kind: value})

    def test_names_and_ids_follow_the_shared_cases(self):
        for kind, cases in (("name", CASES["names"]), ("id", CASES["ids"])):
            for rule in self.rules(kind):
                for case in cases["accepted"]:
                    with self.subTest(kind=kind, accepted=case):
                        rule(text(case))
                for case in cases["refused"]:
                    with self.subTest(kind=kind, refused=case), self.assertRaises(ModelError):
                        rule(text(case))

    def test_only_the_listed_characters_are_refused(self):
        refused, accepted = set(characters(CASES["refusedCharacters"])), set(characters(CASES["acceptedCharacters"]))
        rule = self.rules("name")[0]

        def refuses(char):
            try:
                rule(f"a{char}b")
            except ModelError:
                return True
            return False

        every = {chr(code) for code in range(0x110000) if not 0xD800 <= code <= 0xDFFF}
        self.assertLess(accepted, every - refused)
        self.assertEqual({char for char in every if refuses(char)}, refused)


class AssemblyPartNameTests(unittest.TestCase):
    def refused(self, script):
        with self.assertRaises(ModelError) as raised:
            build_shape({"units": "mm", "script": script})
        message, shown = str(raised.exception), raised.exception.shown
        # The user reads another text only where this one names metadata.
        self.assertEqual("lad_" in message, shown is not None, message)
        self.assertNotIn("lad_", shown or "")
        return message

    def test_the_error_names_the_part_and_the_rule(self):
        box = "result = cq.Assembly().add(cq.Solid.makeBox(1, 2, 3), name={!r}, metadata={{'lad_id': {!r}}})"
        for name, identity, message in (
                ("Base plate " * 20, "a", f"The assembly part name '{('Base plate ' * 20)[:47]}…' has 219 characters; the limit is 160."),
                ("Lid\nTop", "a", r"The assembly part name 'Lid\nTop' must be one line of visible text, without the character U+000A."),
                ("Lid\u202epoT", "a", r"The assembly part name 'Lid\u202epoT' must be one line of visible text, without the character "
                                      "U+202E (RIGHT-TO-LEFT OVERRIDE)."),
                ("Lid\ud800", "a", r"The assembly part name 'Lid\ud800' must be one line of visible text, without the character U+D800."),
                ("\u200d", "a", r"The assembly part name '\u200d' must have visible characters."),
                ("Lid", "é" * 513, f"The assembly lad_id '{'é' * 47}…' of 'Lid' takes 1,026 bytes; the limit is 1,024."),
                ("Lid", "a\tb", r"The assembly lad_id 'a\tb' of 'Lid' must be one line of visible text, without the character U+0009.")):
            with self.subTest(name=name, identity=identity):
                self.assertEqual(self.refused(box.format(name, identity)), message)

    def test_a_part_can_be_inside_32_subassemblies(self):
        def nested(depth, body="cq.Assembly(cq.Solid.makeBox(1, 2, 3), name='Screw')"):
            return (f"part = {body}\nfor level in range({depth}):\n    outer = cq.Assembly(name=f'Level {{level}}')\n"
                    "    outer.add(part)\n    part = outer\nresult = cq.Assembly().add(part)")

        parts, depth = built(nested(32))["parts"], 0
        while parts[0]["children"]:
            parts, depth = parts[0]["children"], depth + 1
        self.assertEqual((depth, parts[0]["name"]), (32, "Screw"))
        # Deep enough for CadQuery to run out of stack, too.
        for levels in (33, 600):
            self.assertEqual(self.refused(nested(levels)),
                             "The assembly part 'Screw' is nested too deeply; a part can be inside at most 32 subassemblies.")
        # A subassembly of the two bodies of one part is a level as well.
        bodies = "cq.Assembly(cq.Compound.makeCompound([cq.Solid.makeBox(1, 1, 1), cq.Solid.makeBox(1, 1, 1, cq.Vector(5, 0, 0))]), name='Pair')"
        self.assertEqual(len(flattened(built(nested(31, bodies))["parts"])), 34)
        self.assertIn("nested too deeply", self.refused(nested(32, bodies)))

    def test_a_design_holds_8192_parts_and_subassemblies(self):
        parts = [{"id": "part", "name": "Part", "solidIndices": [0], "children": None}]
        parts += [{"id": f"folder-{index}", "name": "Folder", "solidIndices": [], "children": []} for index in range(8191)]
        self.assertIs(validate_parts(parts, 1), parts)
        parts[1]["children"].append({"id": "last", "name": "Last", "solidIndices": [], "children": []})
        with self.assertRaisesRegex(ModelError, "more than 8,192 parts and subassemblies"):
            validate_parts(parts, 1)

    def test_joiners_stay_in_names_ids_and_joints(self):
        for name in (PERSIAN, HINDI, "👩\u200d🔧 jig", "\u200fבורג (M3)"):
            with self.subTest(name=name):
                self.assertEqual([(part["name"], part["id"]) for part in named(name, name)["parts"]], [(name, name)])
        preview = built(f"""
box = cq.Solid.makeBox(1, 2, 3)
result = cq.Assembly().add(box, name={PERSIAN!r}).add(box, name={HINDI!r}, loc=cq.Location((9, 0, 0)))
result.metadata["lad_motion"] = {{
    "grounded": ["name:{PERSIAN}"],
    "connectors": [{{"id": "p", "part": "name:{PERSIAN}", "origin": [0, 0, 0]}}, {{"id": "q", "part": "name:{HINDI}", "origin": [9, 0, 0]}}],
    "joints": [{{"id": {HINDI!r}, "type": "revolute", "parent": "p", "child": "q"}}]}}
""")
        self.assertEqual([part["id"] for part in preview["parts"]], [f"name:{PERSIAN}", f"name:{HINDI}"])
        self.assertEqual(preview["assemblyMotion"]["joints"][0]["name"], HINDI)

    def test_names_the_app_takes_for_equal_get_ids_of_their_own(self):
        # Swift compares strings by canonical equivalence: é is e and an accent.
        composed, decomposed = "Caf\u00e9", "Cafe\u0301"
        box = f"box = cq.Solid.makeBox(1, 2, 3)\nresult = cq.Assembly().add(box, name={composed!r}, metadata=%s)" \
              f".add(box, name={decomposed!r}, loc=cq.Location((9, 0, 0)), metadata=%s)"
        parts = built(box % ({}, {}))["parts"]
        self.assertEqual([part["name"] for part in parts], [composed, composed])
        self.assertEqual(len({part["id"] for part in parts}), 2)
        self.assertIn("lad_id must be unique", self.refused(box % ({"lad_id": composed}, {"lad_id": decomposed})))
        # Either form means the same part, joint and connector.
        motion = validate_assembly_motion(
            {"grounded": [decomposed], "connectors": [{"id": decomposed, "part": decomposed, "origin": [0, 0, 0]}, {"id": "q", "part": "b", "origin": [0, 0, 0]}],
             "joints": [{"id": decomposed, "type": "revolute", "parent": composed, "child": "q", "position": 4},
                        {"id": "follower", "type": "revolute", "parent": composed, "child": "q"}],
             "couplings": [{"id": "c", "type": "linear", "driver": composed, "follower": "follower", "ratio": 2}]},
            [{"id": composed, "name": "A", "solidIndices": [0], "children": None}, {"id": "b", "name": "B", "solidIndices": [1], "children": None}])
        self.assertEqual([joint["position"] for joint in motion["joints"]], [4, 8])

    def test_ids_made_of_many_long_names_stay_within_the_limit_and_stable(self):
        script = """
box = cq.Solid.makeBox(1, 2, 3)
result = cq.Assembly()
for side in range(2):
    part = cq.Assembly(box, name='Screw', loc=cq.Location((9 * side, 0, 0)))
    for level in range(9):
        outer = cq.Assembly(name=str(level) * 150)
        outer.add(part)
        part = outer
    result.add(part, name=f'Side {side}')
"""
        parts = flattened(built(script)["parts"])
        identities = [part["id"] for part in parts]
        self.assertEqual(len(set(identities)), 20)
        self.assertLessEqual(max(len(identity.encode()) for identity in identities), 1024)
        path = ["Side 0", *(str(level) * 150 for level in reversed(range(8))), "Screw"]
        whole = "path:" + json.dumps(path, separators=(",", ":"))
        self.assertGreater(len(whole), 1024)
        digest = "path:" + hashlib.sha256(whole.encode()).hexdigest()
        self.assertEqual(identities[9], digest)
        # A program can name one of these IDs itself, for another part.
        taken = [part["id"] for part in flattened(built(script + f"result.add(box, name='Spare', metadata={{'lad_id': {digest!r}}})")["parts"])]
        self.assertEqual((len(set(taken)), taken.count(digest)), (21, 1))

    def test_names_guessed_from_variables_never_refuse_a_design(self):
        long = "part_" + "x" * 160
        parts = built(f"{long} = cq.Solid.makeBox(1, 2, 3)\nlid = cq.Solid.makeBox(1, 2, 3, cq.Vector(9, 0, 0))\n"
                      f"result = cq.Compound.makeCompound([{long}, lid])")["parts"]
        self.assertEqual([part["name"] for part in parts], ["Part 1", "Part 2"])


if __name__ == "__main__":
    unittest.main()
