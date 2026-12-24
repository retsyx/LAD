"""STEP exports keep the names, folders and order of LAD's parts list."""
import json
from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker
from test_step_colors import read_xde_parts

TOKEN = re.compile(r"\s+|('(?:[^']|'')*')|(#\d+|\.\w+\.|[-+]?[\d.]+(?:E[-+]?\d+)?|[\w-]+|[$*])|([()=,;])")
CODES = re.compile(r"(?:''|\\\\)|\\X2\\((?:[0-9A-F]{4})+)\\X0\\|\\X4\\((?:[0-9A-F]{8})+)\\X0\\|[ -&(-\[\]-~]")


def decoded(string):
    """A string of a STEP file by ISO 10303-21 alone, which allows only printable ASCII."""
    content, text, position = re.sub('[\r\n]', '', string)[1:-1], '', 0
    while position < len(content):
        match = CODES.match(content, position)
        if match is None:
            raise AssertionError(f'Not a STEP string at {position}: {string!r}')
        digits, width = match[1] or match[2], 4 if match[1] else 8
        # A character beyond the first 65,536 has no code of four digits, so half a pair is an error.
        text += (''.join(chr(int(digits[at:at + width], 16)) for at in range(0, len(digits), width))
                 if digits else match[0][0])
        position = match.end()
    text.encode('utf-8')
    return text


def entities(path):
    """Every entity of a STEP file as its type and nested parameters."""
    data = path.read_bytes().decode('ascii')
    data, tokens, position = data[data.index('DATA;') + 5:data.rindex('ENDSEC;')], [], 0
    while position < len(data):
        match = TOKEN.match(data, position)
        if match is None:
            raise AssertionError(f'Not STEP: {data[position:position + 40]!r}')
        position = match.end()
        if match.lastindex:
            tokens.append((match.lastindex, match[match.lastindex]))
    found, stream = {}, iter(tokens)

    def values():
        result = []
        for kind, token in stream:
            if kind == 3 and token == ')':
                return result
            if kind == 3 and token == '(':
                result.append(values())
            elif kind != 3:
                result.append(decoded(token) if kind == 1 else token)

    for _, name in stream:
        assert next(stream)[1] == '='
        _, kind = next(stream)
        if kind == '(':
            found[name] = ('', values())
        else:
            assert next(stream)[1] == '('
            found[name] = (kind, values())
        assert next(stream)[1] == ';'
    return found


def step_tree(path):
    """The file's assembly as (name, solids, children), by the text of the file alone."""
    found = entities(path)
    of = lambda kind: [(name, values) for name, (type, values) in found.items() if type == kind]
    names, solids, children = {}, {}, {}
    for name, values in of('PRODUCT_DEFINITION'):
        names[name] = found[found[values[2]][1][2]][1][1]
    shapes = {name: values[2] for name, values in of('PRODUCT_DEFINITION_SHAPE')}
    for _, (shape, representation) in of('SHAPE_DEFINITION_REPRESENTATION'):
        solids[shapes[shape]] = sum(found[item][0] in ('MANIFOLD_SOLID_BREP', 'BREP_WITH_VOIDS')
                                    for item in found[representation][1][1])
    for _, values in of('NEXT_ASSEMBLY_USAGE_OCCURRENCE'):
        if values[1] != names[values[4]]:
            raise AssertionError(f'{names[values[4]]!r} is held as {values[1]!r}')
        children.setdefault(values[3], []).append(values[4])
    held = {child for items in children.values() for child in items}

    def item(name):
        return names[name], solids.get(name, 0), [item(child) for child in children.get(name, [])]

    return [item(name) for name in names if name not in held]


def part(name, *indices):
    return {'name': name, 'solidIndices': list(indices)}


def folder(name, *children, own=()):
    return {'name': name, 'solidIndices': list(own), 'children': list(children)}


def leaf(name, solids=1):
    return name, solids, []


class STEPNameTests(unittest.TestCase):
    def solids(self, count):
        import cadquery as cq
        # One shape in many places, as a design's copies are, next to others.
        box = cq.Solid.makeBox(2, 3, 4)
        return [box.moved(cq.Location((10 * index, 0, 0), (0, 0, 1), 7 * index)) if index % 3 else
                cq.Solid.makeCylinder(1 + index / 100, 5).moved(cq.Location((10 * index, 0, 0)))
                for index in range(count)]

    def export(self, directory, solids, **fields):
        import cadquery as cq
        worker.write_brep(cq.Compound.makeCompound(solids), directory / 'source.brep')
        request = directory / 'request.json'
        request.write_text(json.dumps({'operation': 'export', 'brepAsset': 'source.brep', **fields}))
        return worker.run(request, directory, 2)

    def exported_tree(self, solids, names, **fields):
        with tempfile.TemporaryDirectory() as directory:
            report = self.export(Path(directory), solids, names=names, **fields)
            self.assertEqual({path.name for path in Path(directory).glob('*.step*')}, {'model.step'})
            return step_tree(Path(report['stepPath']))

    def test_folders_are_nested_assemblies_in_the_order_of_the_parts_list(self):
        names = folder('Lamp',
                       part('Base', 3),
                       folder('Arm', part('Lid', 0), folder('Joint', part('Lid', 4), part('Pin', 1)), part('Lid', 2)),
                       folder('Empty', folder('Emptier')),
                       part('Screws', 6, 5),
                       folder('Arm', part('Base', 7), own=(8,)))
        self.assertEqual(self.exported_tree(self.solids(9), names),
                         [('Lamp', 0, [leaf('Base'),
                                       ('Arm', 0, [leaf('Lid'), ('Joint', 0, [leaf('Lid'), leaf('Pin')]), leaf('Lid')]),
                                       leaf('Screws', 2),
                                       ('Arm', 0, [leaf('Arm'), leaf('Base')])])])

    def test_names_are_written_as_the_step_standard_codes_them(self):
        for name, code in [('Lid', "'Lid'"), ("Bob's \"a/b\"", "'Bob''s \"a/b\"'"), ('a\\b', "'a\\\\b'"),
                           ('Größe', r"'Gr\X2\00F600DF\X0\e'"), ('漢字', r"'\X2\6F225B57\X0\'"),
                           ('é😀', r"'\X2\00E9\X0\\X4\0001F600\X0\'"), ('a\nb', r"'a\X2\000A\X0\b'"), ('', "''")]:
            with self.subTest(name=name):
                self.assertEqual(worker._step_string(name).decode('ascii'), code)

    def test_names_of_every_kind_reach_the_file_as_they_are(self):
        import cadquery as cq
        names = ['Lid', 'Lid', 'a/b', "'", "''", 'end \'', '\\', 'a\\', '\\X2\\0041\\X0\\', '\\S\\a', '\\N\\', '"q"', '$', '*',
                 '#12', ';ENDSEC;', '/* c */', 'é', '漢字', 'שלום עולם', '👨‍👩‍👧', 'line\u2028sep', 'nel\x85x', 'tab\tnew\nline',
                 'نمی\u200cخواهم', 'क\u094d\u200dष', '\u200fבורג (M3)', '🏴\U000e0067\U000e0062\U000e0073\U000e0063\U000e0074\U000e007f',
                 '\ud7ff\ue000\uffff', 'LAD-3', "'LAD-4'", 'Part 1', 'Parts', '',
                 'x' * 400, 'é' * 400, 'aé' * 200, "'" * 400, '\\' * 400, '😀' * 400]
        tree = folder('Étagère «A»', *(part(name, index) for index, name in enumerate(names)))
        solids = self.solids(len(names))
        with tempfile.TemporaryDirectory() as directory:
            report = self.export(Path(directory), solids, names=tree)
            self.assertEqual(step_tree(Path(report['stepPath'])),
                             [('Étagère «A»', 0, [leaf(name) for name in names])])
            self.assertEqual(len(worker.import_step(Path(report['stepPath']), cq).Solids()), len(names))

    def test_selected_and_individual_files_hold_only_their_parts_and_folders(self):
        names = folder('Lamp', part('Base', 0), folder('Arm', part('Lid', 2), folder('Joint', part('Pin', 1))),
                       folder('Rest', part('Screws', 3, 4)))
        solids = self.solids(5)
        self.assertEqual(self.exported_tree(solids, names, solidIndices=[1, 4]),
                         [('Lamp', 0, [('Arm', 0, [('Joint', 0, [leaf('Pin')])]), ('Rest', 0, [leaf('Screws')])])])
        with tempfile.TemporaryDirectory() as directory:
            report = self.export(Path(directory), solids, names=names, solidIndices=[0, 2, 1],
                                 individualParts=[[1], [0], [2]])
            self.assertEqual([step_tree(Path(directory, record['path'])) for record in report['partFiles']],
                             [[('Lamp', 0, [('Arm', 0, [('Joint', 0, [leaf('Pin')])])])],
                              [('Lamp', 0, [leaf('Base')])],
                              [('Lamp', 0, [('Arm', 0, [leaf('Lid')])])]])

    def test_named_exports_keep_geometry_colors_and_transparency(self):
        solids = self.solids(5)
        names = folder('Lamp', part('Last', 4), folder('Arm', part('Pair', 3, 0), part('Second', 2)), part('First', 1))
        colors = [{'solidIndex': index, 'color': {'red': index / 5, 'green': .3, 'blue': .8, 'alpha': 1 - index / 10}}
                  for index in (0, 1, 2, 3)]
        colors[3]['color'] = dict(colors[0]['color'])  # One part has one color.
        with tempfile.TemporaryDirectory() as directory:
            plain = read_xde_parts(self.export(Path(directory), solids, solidColors=colors)['stepPath'])
            named = read_xde_parts(self.export(Path(directory), solids, solidColors=colors, names=names)['stepPath'])
        self.assertEqual(len(named), len(plain))
        # The parts list's own order.
        for restored, index in zip(named, [4, 3, 0, 2, 1]):
            original = plain[index]
            self.assertEqual(restored['color'], original['color'])
            self.assertEqual(worker.exact_bounds(restored['shape']), worker.exact_bounds(original['shape']))
            self.assertEqual([face.Area() for face in restored['shape'].Faces()],
                             [face.Area() for face in original['shape'].Faces()])

    def test_invalid_names_are_refused_before_any_file(self):
        solids = self.solids(2)
        invalid = [None, [], 'Lamp', {}, part('Lamp', 0), part('Lamp', 0, 1, 2), part('Lamp', 0, 0), part('Lamp', 0, True),
                   part('Lamp', 0, '1'), part(None, 0, 1), {'name': 'Lamp'}, {**part('Lamp', 0, 1), 'id': 'a'},
                   folder('Lamp', None), {**part('Lamp', 0, 1), 'children': None},
                   folder('Lamp', part('Base', 0), part('Arm', 0))]
        for names in invalid:
            with (self.subTest(names=names), tempfile.TemporaryDirectory() as directory,
                  mock.patch.object(worker, '_export_assembly', side_effect=AssertionError('No export of invalid names'))):
                with self.assertRaisesRegex(worker.ModelError, 'names of the exported parts'):
                    self.export(Path(directory), solids, names=names)
                self.assertEqual(list(Path(directory).glob('*.step*')), [])

    def test_verification_writes_no_names(self):
        import cadquery as cq
        with (tempfile.TemporaryDirectory() as directory,
              mock.patch.object(worker, '_write_step_names', side_effect=AssertionError('Verification needs no names'))):
            path = Path(directory) / 'candidate.step'
            worker.write_step(self.solids(3), path, cq)
            self.assertEqual(step_tree(path), [('Parts', 0, [leaf('Part 1'), leaf('Part 2'), leaf('Part 3')])])


if __name__ == '__main__':
    unittest.main()
