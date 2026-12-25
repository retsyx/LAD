"""mesh-api.md is all a design agent learns about mesh edits: its examples build, and refused edits name the key."""
import copy
import json
import math
from pathlib import Path
import re
import sys
import tempfile
import unittest

import cadquery as cq

ENGINE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ENGINE))
import mesh_edits
from mesh_edits import compile_edit, EditError
from mesh_compare import check_requirements, REQUIREMENT_KEYS
from mesh_fit import fit as fit_evidence
from mesh_tools import open_reference
from test_mesh_fit import arc, ctx, cylinder_wall, evidence, globe, grid
from test_mesh_profile_fit import drilled_plate, turned
from test_mesh_recognition import context as recognized, mesh_for, screw_mesh
import worker


CONTEXT = {'id': 'context-1', 'units': 'mm', 'max_deviation': .01, 'measure_shape': worker._shape_measurements, 'measure_bounds': worker.exact_bounds}
EMPTY = {'id': 'r0', 'script': None, 'state': {'body_ids': []}}
DOCUMENT = (ENGINE / 'mesh-api.md').read_text()
PROGRAM = ('plate_solid = cq.Solid.makeBox(4, 5, 6)\npin_solid = cq.Solid.makeCylinder(1, 2, cq.Vector(9, 9, 0))\n'
           'result = cq.Compound.makeCompound([plate_solid, pin_solid])\n')
# The keys that the compiler takes at all, each of which the document gives.
TAKEN = {key for place in (mesh_edits._GROUP, mesh_edits._CONSTRUCTION, mesh_edits._EDGE, mesh_edits._PARAMETER, mesh_edits._REQUIREMENT, ('closed', 'role', 'points', 'segments'),
                           ('family', 'geometry', 'fit_candidate', 'member_id', 'realization'), ('mode',),
                           *(place for table in (mesh_edits._OPERATIONS, mesh_edits._DATUMS, mesh_edits._SOLIDS, mesh_edits._DECISIONS, mesh_edits._EXTENTS,
                                                 mesh_edits._SEGMENTS, REQUIREMENT_KEYS) for place in table.values())) for key in place}
# Other names for some of them, keys that LAD writes itself, and what it keeps of a copied fit without reading it.
OTHER_NAMES = {'body_id', 'edge_anchors', 'height', 'value', 'through'}
NOT_WRITTEN = {'program', 'programPath', 'observed_interval'}
COPIED = {'kind', *mesh_edits._COPIED_LOOP, *(key for keys in mesh_edits._COPIED.values() for key in keys)}


def examples():
    """Every JSON value in the document's code blocks: a whole block, or one on each of its lines."""
    found = []
    for block in re.findall(r'^```json\n(.*?)^```$', DOCUMENT, re.M | re.S):
        try:
            found.append(json.loads(block))
        except json.JSONDecodeError:
            found += [json.loads(line) for line in block.splitlines()]
    return found


EXAMPLES = examples()
EDITS = [value for value in EXAMPLES if value.get('kind') in ('body', 'construction') or value.get('operation') == 'group']
TOOLS = [value for value in EXAMPLES if 'family' in value]
REQUIREMENTS = next(value for value in EXAMPLES if 'active_invariants' in value)


def fitted(identity='fit-...', member='member-...', *others):
    """The candidate that the cut of the examples names: the wall of a bore."""
    bore = {'id': member, 'family': 'cylinder', 'geometry': {'kind': 'cylinder', 'origin': [10, 10, 4], 'axis': [0, 0, 1], 'radius': 3},
            'observed_extent': {'axial_interval': [-4, 4]}}
    return {'id': identity, 'members': [bore, *others]}


def staged(edit):
    """An edit as the app passes it on: a program comes from its file, not from the JSON."""
    return type(edit)({**edit, 'program': PROGRAM}) if edit.get('operation') == 'program_replace' else edit


def compiled(edit, revision=EMPTY, fit=fitted()):
    return compile_edit(CONTEXT, revision, staged(edit), lambda identity, *_: fit if identity == fit['id'] else None)


def following(plan):
    return {'id': 'r1', 'script': plan['script'], 'state': copy.deepcopy(plan['state'])}


def build(plan):
    return worker.build_shape({'title': 'Example', 'summary': 'An example of the document', 'units': 'mm', 'script': plan['script']})


def as_edit(tool):
    """An edit with an example tool: a body where its family is a solid, and a construction otherwise."""
    if tool['family'] in mesh_edits._SOLIDS:
        return {'kind': 'body', 'operation': 'create', 'tool': tool}
    return {'kind': 'construction', 'operation': 'add', 'construction_id': 'datum', 'tool': tool}


def revisions():
    """Each example edit with the revision it applies to: the one that the edits before it leave."""
    revision = EMPTY
    for edit in EDITS:
        yield edit, revision
        revision = following(compiled(edit, revision))


class Reading(dict):
    """An edit that remembers which keys the compiler looks for."""
    looked_for = set()

    def get(self, key, default=None):
        self.looked_for.add(key)
        return super().get(key, default)

    def __getitem__(self, key):
        self.looked_for.add(key)
        return super().__getitem__(key)

    def __contains__(self, key):
        self.looked_for.add(key)
        return super().__contains__(key)

    @classmethod
    def of(cls, value):
        if isinstance(value, dict):
            return cls({key: cls.of(item) for key, item in value.items()})
        return [cls.of(item) for item in value] if isinstance(value, list) else value


def places(value, path=()):
    """The path of every key and list element inside a JSON value."""
    for key in value if isinstance(value, dict) else range(len(value)) if isinstance(value, list) else ():
        yield (*path, key)
        yield from places(value[key], (*path, key))


def path_name(path):
    """How a refusal names the place at a path. An edit in a group is named by its index instead."""
    inner = path[2:] if len(path) > 2 and path[0] == 'edits' else path
    return ''.join(f'[{key}]' if isinstance(key, int) else f'.{key}' for key in inner).lstrip('.')


def changed(value, path, *replacement):
    """A copy of a JSON value with the value at a path replaced, or left out."""
    value = copy.deepcopy(value)
    inner = value
    for key in path[:-1]:
        inner = inner[key]
    if replacement:
        inner[path[-1]] = replacement[0]
    else:
        del inner[path[-1]]
    return value


class DocumentTests(unittest.TestCase):
    def test_every_example_edit_builds_what_it_says(self):
        bore, round_edge = 9*math.pi*8, (1-math.pi/4)*8
        plate = 20*20*8-bore
        knob = 25*math.pi*4+18*math.pi
        volumes = {'create': plate+bore, 'cut': plate, 'fillet': plate-round_edge, 'update_parameters': plate-round_edge+2*20*8,
                   'add': plate-round_edge+2*20*8, 'group': plate-round_edge+2*20*8+knob, 'program_replace': 4*5*6+2*math.pi}
        self.assertEqual([edit['operation'] for edit in EDITS], list(volumes))
        for edit, revision in revisions():
            with self.subTest(operation=edit['operation']):
                self.assertAlmostEqual(build(compiled(edit, revision)).Volume(), volumes[edit['operation']], places=6)

    def test_every_example_tool_builds_what_it_says(self):
        # A helical body has the same section at every height: the turns that its polygon covers at each radius.
        helix = 6*2*math.pi/2*(5*(25-16)/2-(125-64)/3)
        volumes = {'box': 20*20*8, 'cylinder': 9*math.pi*6, 'cone': math.pi*4/3*(9+3+1), 'sphere': 36*math.pi, 'torus': 10*math.pi**2,
                   'concentric_spherical_shell': 4*math.pi/3*(125-64), 'extrusion': (12.5-1)*math.pi*5, 'revolution': 7*math.pi,
                   'helical_sweep': helix}
        solids = [tool for tool in TOOLS if as_edit(tool)['kind'] == 'body']
        self.assertEqual([tool['family'] for tool in solids], list(volumes))
        for tool in solids:
            with self.subTest(family=tool['family']):
                volume = volumes[tool['family']]
                self.assertAlmostEqual(build(compiled(as_edit(tool))).Volume(), volume, delta=1e-5*volume)

    def test_example_constructions_are_kept_without_a_body(self):
        datums = [tool for tool in TOOLS if as_edit(tool)['kind'] == 'construction']
        self.assertEqual([tool['family'] for tool in datums], ['plane', 'circle'])
        solids = [{key: tool[key] for key in ('family', 'geometry')} for tool in TOOLS if tool['family'] in ('cylinder', 'cone', 'sphere')]
        self.assertEqual(len(solids), 3)
        closed = next({'family': 'profile', 'geometry': tool['geometry']['profile']} for tool in TOOLS if tool['family'] == 'extrusion')
        for tool in (*datums, *solids, closed, changed(closed, ('geometry', 'loops', 0, 'closed'), False)):
            with self.subTest(family=tool['family']):
                plan = compiled({'kind': 'construction', 'operation': 'add', 'construction_id': 'datum', 'tool': tool})
                self.assertIsNone(plan['script'])
                self.assertEqual(plan['constructions']['datum']['family'], tool['family'])

    def test_example_requirements_hold_for_the_example_part(self):
        steps = revisions()
        edit, revision = next(item for item in steps if item[0]['operation'] == 'cut')
        plan = compiled({**edit, **REQUIREMENTS}, revision)
        self.assertEqual(plan['active_invariants'], REQUIREMENTS['active_invariants'])
        results = check_requirements(CONTEXT, {'shape': build(plan)}, plan['active_invariants'])
        self.assertEqual({result['id']: result['status'] for result in results},
                         {record['id']: 'pass' for record in REQUIREMENTS['active_invariants']})
        named = {'policy': {'requirement_definitions': {'bore': REQUIREMENTS['active_invariants'][-1]}}, **CONTEXT}
        self.assertEqual(check_requirements(named, {'shape': build(plan)}, ['bore'])[0]['status'], 'pass')

    def test_every_key_and_name_the_compiler_knows_is_in_the_document(self):
        Reading.looked_for.clear()
        for edit, revision in revisions():
            compiled(Reading.of(staged(edit)), revision)
        for tool in TOOLS:
            compiled(Reading.of(as_edit(tool)))
        whole = {'kind': 'body', 'operation': 'create', 'tool': {'fit_candidate': 'fit-...', 'extent': {'mode': 'observed'}}}
        compiled(Reading.of(whole))
        check_requirements(CONTEXT, {'shape': cq.Solid.makeBox(1, 1, 1)}, Reading.of(REQUIREMENTS['active_invariants']))
        self.assertGreater(len(Reading.looked_for), 60)
        self.assertEqual(Reading.looked_for - OTHER_NAMES - NOT_WRITTEN - TAKEN, set())
        self.assertEqual(TAKEN - Reading.looked_for, {'name', 'description', 'note'})
        names = TAKEN | {*mesh_edits._OPERATIONS, *mesh_edits._SOLIDS, *mesh_edits._DATUMS, *mesh_edits._EXTENTS, *mesh_edits._SEGMENTS, *REQUIREMENT_KEYS}
        self.assertEqual({name for name in names if not re.search(f'[`"{{,]{re.escape(name)}["`:]', DOCUMENT)}, set())

    def test_optional_keys_have_the_defaults_shown(self):
        prose = re.search(r'^- Optional are (.*?)\n- ', DOCUMENT, re.M | re.S).group(1)
        optional = set()
        for tool in TOOLS:
            edit = as_edit(tool)
            whole = compiled(edit)
            for path in places(edit['tool']):
                if not isinstance(path[-1], str):
                    continue
                try:
                    without = compiled(changed(edit, ('tool', *path)))
                except EditError:
                    continue
                optional.add(path[-1])
                with self.subTest(family=tool['family'], key=path[-1]):
                    self.assertEqual((without['script'], without['constructions']), (whole['script'], whole['constructions']))
        self.assertEqual(optional, set(re.findall('`([a-z_]+)`', prose)))

    def test_the_geometry_of_every_fit_can_be_copied_into_a_tool(self):
        section = lambda context, heights: evidence(context, {'kind': 'section', 'planes': [{'origin': [0, 0, z], 'normal': [0, 0, 1]} for z in heights]})
        flat, strip = [ctx(*grid([[[x, 0, z] for x in range(5)] for z in (0, height)], closed=False)) for height in (7, .02)]
        disc = ctx(arc(5, 0, 32), [[0, i, i+1] for i in range(1, 31)])
        plate = ctx(*drilled_plate([[0, 0], [9, 0], [9, 7], [0, 7]], [[[3, 3], [5, 3], [4, 5]]], 'as drawn'))
        cup = ctx(*turned([[0, 0], [5, 0], [5, 4], [0, 4]], 48))
        ball = lambda radius: cq.Solid.makeSphere(radius, angleDegrees1=-90, angleDegrees2=90)
        opening = cq.Workplane('XZ', origin=(0, -25, -5)).rect(8, 5).extrude(-25).edges('|Y').fillet(1.25).val()
        hollow, ring, screw = recognized(mesh_for(ball(20).cut(ball(17)).cut(opening).clean())), recognized(mesh_for(cq.Solid.makeTorus(10, 2))), recognized(screw_mesh())
        found = lambda context, family: evidence(context, {'kind': 'recognize', 'scope': 'all', 'families': [family]})
        sources = {'plane': (flat, None), 'line': (strip, None), 'circle': (disc, None), 'cylinder': (ctx(*cylinder_wall()), None),
                   'cone': (ctx(*cylinder_wall(top_radius=1)), None), 'sphere': (ctx(*globe(5, 32)), None), 'profile': (plate, section(plate, [3])),
                   'extrusion': (plate, section(plate, [1, 3])), 'revolution': (cup, None),
                   **{family: (context, found(context, family)) for family, context in (
                       ('torus', ring), ('helical_sweep', screw), ('rounded_rectangle_extrusion', hollow), ('concentric_spherical_shell', hollow))}}
        self.assertEqual(set(sources), {*mesh_edits._SOLIDS, *mesh_edits._DATUMS} - {'box', 'axis'})
        for family, (context, record) in sources.items():
            result = fit_evidence(context, [record or evidence(context)], families=[family])
            self.assertTrue(result['payload'], (family, result['diagnostics']))
            candidate = {**result['payload'][0], 'id': 'fit'}
            member = candidate['members'][0]
            self.assertEqual((member['family'], member['geometry']['kind']), (family, family))
            decisions = {'extent': {'mode': 'full'} if family == 'torus' else {'mode': 'bounded', 'interval': [0, 1]}, 'material': 'between_surfaces', 'angle_degrees': 90,
                         'loop_roles': ['outer', 'hole'][:len(member['geometry'].get('profile', member['geometry']).get('loops', []))]}
            choices = {key: decisions[key] for key in mesh_edits._DECISIONS.get(family, ())}
            for kind, operation, tool in (('body', 'create', choices), ('construction', 'add', {})):
                if family not in (mesh_edits._SOLIDS if kind == 'body' else mesh_edits._DATUMS):
                    continue
                with self.subTest(family=family, kind=kind):
                    edit = {'kind': kind, 'operation': operation, **({'construction_id': 'datum'} if kind == 'construction' else {})}
                    fitted_plan, copied_plan = [compiled({**edit, 'tool': {**source, **tool}}, fit=candidate) for source in
                                                ({'fit_candidate': 'fit'}, {'family': family, 'geometry': member['geometry']})]
                    self.assertEqual(copied_plan['script'], fitted_plan['script'])
                    geometry = lambda plan: plan['constructions'].get('datum', {}).get('geometry')
                    self.assertEqual(geometry(copied_plan), geometry(fitted_plan))

    def test_a_leaning_x_direction_and_the_default_of_a_revolution_about_x_are_as_said(self):
        def same(tool, other):
            first, second = [build(compiled(as_edit(value))) for value in (tool, other)]
            return first.cut(second).Volume()+second.cut(first).Volume() < 1e-6*first.Volume()
        tools = {tool['family']: tool for tool in TOOLS}
        tools['revolution'] = {**tools['revolution'], 'angle_degrees': 90}
        turned = [(tools[family], ('geometry', 'x_direction')) for family in ('box', 'revolution', 'helical_sweep')]
        for tool, path in (*turned, (tools['extrusion'], ('geometry', 'profile', 'x_direction'))):
            with self.subTest(family=tool['family']):
                along = changed(tool, path, [.6, .8, 0])
                self.assertTrue(same(along, changed(tool, path, [.6, .8, 5])))
                self.assertFalse(same(along, tool))
        about_x = changed(tools['revolution'], ('geometry', 'axis'), [1, 0, 0])
        self.assertTrue(same(changed(about_x, ('geometry', 'x_direction')), changed(about_x, ('geometry', 'x_direction'), [0, 1, 0])))


class RefusalTests(unittest.TestCase):
    def refusal(self, edit, revision=EMPTY, fit=fitted()):
        with self.assertRaises(EditError) as caught:
            compiled(edit, revision, fit)
        return str(caught.exception)

    def test_a_missing_or_wrong_key_is_named_with_its_operation(self):
        wrong = (None, 'x', 5, -5, 0, True, [], [1], {}, {'a': 1}, {'parameter': 'new'}, 10**400, math.inf, math.nan, [None]*3, ['a', 'b'], [[]], [{}])
        cases = [*revisions(), *((as_edit(tool), EMPTY) for tool in TOOLS)]
        cases.append(({**EDITS[1], 'feature_id': 'bore', **REQUIREMENTS}, cases[1][1]))
        refused = 0
        for edit, revision in cases:
            for path in places(edit):
                key = path[-1] if isinstance(path[-1], str) else [key for key in path if isinstance(key, str)][-1]
                # The names in these objects are the agent's own, so their object is named.
                known = {key, path[-2]} if len(path) > 1 and path[-2] in ('values', 'body_bindings') else {key}
                for replacement in (*[()][:isinstance(path[-1], str)], *((value,) for value in wrong)):
                    try:
                        compiled(changed(edit, path, *replacement), revision)
                    except EditError as error:
                        refused += 1
                        message = str(error)
                        label = re.match(r'(group|operation \d+(: [a-z_]+)?): ', message)
                        self.assertTrue(label, message)
                        self.assertRegex(message, 'must | has no "|does not exist|exists already|is not a parameter|differs from')
                        rest = message[label.end():]
                        self.assertTrue(any(name in rest for name in known) or replacement and any(name in rest for name in self.inside(edit, path)),
                                        (path, replacement, message))
                    # Any other exception reaches the agent without the key, and fails this test.
        self.assertGreater(refused, 3000)

    @staticmethod
    def inside(edit, path):
        """The keys that belong inside the value at a path, of which one can be the first that is missing."""
        for key in path:
            edit = edit[key]
        return {key for place in places(edit) for key in place if isinstance(key, str)}

    def test_what_is_expected_is_said(self):
        plate = following(compiled(EDITS[0]))
        fixed = following(compiled(changed(EDITS[0], ('tool', 'geometry', 'size', 0, 'fixed'), True)))
        held = following(compiled({**EDITS[0], **REQUIREMENTS}))
        box, cylinder, cone, _, torus, shell, extrusion, revolution, helix = (as_edit(tool) for tool in TOOLS[:9])
        geometry, extent, profile = ('tool', 'geometry'), ('tool', 'extent'), ('tool', 'geometry', 'profile')
        cut, fillet, replace = EDITS[1], EDITS[2], EDITS[-1]
        circle = extrusion['tool']['geometry']['profile']['loops'][1]['segments'][0]
        outline = fitted('outline', 'shape')
        outline['members'][0].update(family='profile', geometry={'loops': [
            {'closed': True, 'role': 'outer', 'points': [[0, 0], [9, 0], [9, 9], [0, 9]]},
            {'closed': True, 'role': 'unclassified_nested_or_disconnected', 'points': [[3, 3], [5, 3], [5, 5]]}]}, observed_extent={})
        profile_cut = {'kind': 'body', 'operation': 'cut', 'target_body': 'body-main',
                       'tool': {'fit_candidate': 'outline', 'extent': {'mode': 'through_all'}}}
        joint = fitted('fit-...', 'wall', {'id': 'floor', 'family': 'plane', 'geometry': {'origin': [0, 0, 0], 'normal': [0, 0, 1]}})
        cases = [
            (changed(cylinder, (*geometry, 'radius')), 'operation 0: create: tool.geometry.radius is missing; it must be a positive number'),
            (changed(cylinder, (*geometry, 'radius'), -1), 'operation 0: create: tool.geometry.radius must be a positive number'),
            (changed(cone, (*geometry, 'slope')), 'tool.geometry.slope is missing; it must be a number'),
            (changed(cylinder, (*geometry, 'axis'), [0, 0, 0]), 'tool.geometry.axis must be a direction [x, y, z] other than zero'),
            (changed(cylinder, (*geometry, 'origin'), [0, 'a', 0]), 'tool.geometry.origin[1] must be a number'),
            (changed(box, (*geometry, 'size'), [1, 2, -3]), 'tool.geometry.size must be three positive numbers [x, y, z]'),
            (changed(box, (*geometry, 'z_direction'), [2, 0, 0]), 'tool.geometry.x_direction, by default [1, 0, 0], must not be parallel to tool.geometry.z_direction'),
            (changed(torus, extent), 'tool.extent is missing; it must be {"mode":"full"}'),
            (changed(torus, (*geometry, 'minor_radius'), 6), 'tool.geometry.minor_radius must be below major_radius'),
            (changed(shell, ('tool', 'material')), 'tool.material is missing; it must be between_surfaces'),
            (changed(shell, (*geometry, 'inner_radius'), 6), 'tool.geometry.inner_radius must be below outer_radius'),
            (changed(revolution, ('tool', 'angle_degrees')), 'tool.angle_degrees is missing; it must be the angle to turn, above 0 and at most 360'),
            (changed(revolution, ('tool', 'angle_degrees'), 361), 'tool.angle_degrees must be the angle to turn, above 0 and at most 360'),
            (changed(revolution, (*profile, 'loops', 0, 'points', 0), [-1, 0]), 'tool.geometry.profile.loops[0] must not cross the axis: the first coordinate of its points or segments is a radius'),
            (changed(revolution, (*profile, 'loops', 0), {'closed': True, 'segments': [{**circle, 'center': [1, 4], 'radius': 2}]}), 'tool.geometry.profile.loops[0] must not cross the axis'),
            (changed(revolution, (*geometry, 'x_direction'), [0, 0, -2]), 'tool.geometry.x_direction must not be parallel to tool.geometry.axis'),
            (changed(revolution, (*profile, 'origin'), [0, 0, 50]), 'tool.geometry.profile.origin must be left out: the loops of a revolution give the radius towards tool.geometry.x_direction and the height along tool.geometry.axis, both from tool.geometry.origin; change these instead'),
            (changed(helix, (*geometry, 'handedness')), 'tool.geometry.handedness is missing; it must be left or right'),
            (changed(helix, (*geometry, 'pitch'), 1), 'tool.geometry.profile.loops[0].points must have positive radii and extend along the axis by less than the pitch'),
            (changed(helix, (*profile, 'origin'), [0, 0, 1]), 'tool.geometry.profile must have one loop with points'),
            (changed(helix, extent, {'mode': 'through_all'}), 'tool.extent.mode must be bounded, depth or observed; through_all needs a body to cut or intersect and is not for a helical_sweep'),
            (changed(extrusion, (*geometry, 'profile')), 'tool.geometry.profile is missing; it must be an object with loops'),
            (changed(extrusion, (*profile, 'loops', 0, 'closed'), False), 'tool.geometry.profile.loops[0].closed must be true'),
            (changed(extrusion, (*profile, 'loops', 0, 'segments')), 'tool.geometry.profile.loops[0].segments is missing; it must be a list of 1 to 1024 lines and arcs or one circle, unless points gives a polygon'),
            (changed(extrusion, (*profile, 'loops', 0, 'segments', 1, 'mid')), 'tool.geometry.profile.loops[0].segments[1].mid is missing; it must be two numbers [x, y]'),
            (changed(extrusion, (*profile, 'loops', 0, 'segments', 1, 'kind'), 'spline'), 'tool.geometry.profile.loops[0].segments[1].kind must be line, arc or circle'),
            (changed(extrusion, (*profile, 'loops', 0, 'segments', 0, 'end'), [7, 6]), 'tool.geometry.profile.loops[0].segments[0].end must equal the start of segments[1]'),
            (changed(extrusion, (*profile, 'loops', 0, 'segments', 0), circle), 'tool.geometry.profile.loops[0].segments[0] must be alone in a closed loop, because it is a circle'),
            (changed(extrusion, (*profile, 'loops', 1, 'segments', 0, 'center')), 'tool.geometry.profile.loops[1].segments[0].center is missing; it must be two numbers [x, y]'),
            (changed(extrusion, (*profile, 'loops', 1, 'segments', 0, 'radius')), 'tool.geometry.profile.loops[1].segments[0].radius is missing; it must be a positive number'),
            ({'kind': 'construction', 'operation': 'add', 'construction_id': 'arc', 'tool': {'family': 'profile', 'geometry': {'loops': [{'closed': False, 'segments': [circle]}]}}},
             'tool.geometry.loops[0].segments[0] must be alone in a closed loop, because it is a circle'),
            (changed(extrusion, (*profile, 'loops', 0, 'role'), 'hole'), 'tool.geometry.profile.loops[1].role is missing; it must be outer or hole'),
            (changed(changed(extrusion, (*profile, 'loops', 0, 'role'), 'hole'), (*profile, 'loops', 1, 'role'), 'hole'), 'tool.geometry.profile.loops must have the role outer exactly once'),
            (changed(cylinder, extent), 'tool.extent is missing; it must be an object with the mode bounded, depth or observed'),
            (changed(cylinder, extent, {'mode': 'all'}), 'tool.extent.mode must be bounded, depth or observed'),
            (changed(cylinder, extent, {'mode': 'observed'}), 'tool.extent.mode must be bounded or depth, because no observed interval of this tool is known'),
            (changed(cylinder, extent, {'mode': 'bounded'}), 'tool.extent.interval is missing; it must be two increasing coordinates along the axis'),
            (changed(cylinder, extent, {'mode': 'bounded', 'interval': [2, 1]}), 'tool.extent.interval must be two increasing coordinates along the axis'),
            (changed(cylinder, extent, {'mode': 'depth'}), 'tool.extent.depth is missing; it must be a positive number'),
            (changed(cylinder, ('tool', 'family')), 'tool.family is missing; it must be one of box, cylinder, cone'),
            (changed(cylinder, ('tool', 'family'), 'pipe'), 'tool.family must be one of box, cylinder, cone'),
            (changed(cylinder, ('tool', 'realization'), 5), 'tool.realization must be one of box, cylinder, cone'),
            (changed(cylinder, ('tool', 'geometry')), 'tool.geometry is missing; it must be an object with the dimensions of the cylinder'),
            (changed(EDITS[4], ('tool', 'family'), 'box'), 'operation 0: add: tool.family must be one of plane, line'),
            (changed(EDITS[4], ('construction_id',)), 'operation 0: add: construction_id is missing; it must be a name of 1 to 200 printable characters'),
            (changed(EDITS[4], ('operation',), 'cut'), 'operation must be add for the kind construction'),
            (changed(box, (*geometry, 'size', 0), {'parameter': 'width'}), "tool.geometry.size[0].value is missing; it must be the first value of the new parameter 'width'"),
            (changed(box, (*geometry, 'size', 0), {'value': 5}), 'tool.geometry.size[0].parameter is missing; it must be a name'),
            (changed(box, (*geometry, 'size', 0), {'parameter': 'width', 'value': 5, 'maximum': 9}), 'tool.geometry.size[0].maximum: a parameter has no "maximum"; it takes parameter, value, min, max, fixed'),
            (changed(box, (*geometry, 'size', 0), {'parameter': 'width', 'value': 5, 'max': 4}), "tool.geometry.size[0]: the value 5 of the parameter 'width' must be at most its max 4"),
            (changed(box, (*geometry, 'size', 0), {'parameter': 'width', 'value': 5, 'fixed': 1}), 'tool.geometry.size[0].fixed must be true or false'),
            (changed(box, ('operation',), 'drill'), 'operation must be one of create, fuse, cut'),
            (changed(box, ('kind',)), 'kind is missing; it must be body or construction'),
            ({'operation': 'group'}, 'group: edits is missing; it must be a list of 1 to 64 edits'),
            ({'operation': 'group', 'edits': [box, 5]}, 'group: edits[1] must be an object with kind and operation'),
            ({'edits': [box]}, 'operation is missing; it must be group for an edit with edits'),
            ({'operation': 'group', 'edits': [box, {**changed(cylinder, (*geometry, 'radius')), 'target_body': 'pin'}]}, 'operation 1: create: tool.geometry.radius is missing'),
            ({'operation': 'group', 'edits': [box], 'constraints': [{'kind': 'volume'}]}, 'group: constraints[0].id is missing; it must be a name'),
            ({**cut, 'active_invariants': [{'id': 'one-body', 'kind': 'body_count', 'count': 2}]}, "active_invariants[0] differs from the existing requirement 'one-body', which an edit cannot change", held),
            ({**box, 'active_invariants': [5]}, "active_invariants[0] must be an object with id and kind, or the ID of one of the policy's requirement_definitions"),
            (changed(replace, ('body_bindings',)), 'operation 0: program_replace: body_bindings is missing; it must be an object that gives the Python variable of each body in body_ids: plate, pin'),
            (changed(replace, ('body_bindings', 'pin')), 'body_bindings must be an object that gives the Python variable of each body in body_ids: plate, pin'),
            (changed(replace, ('body_bindings', 'pin'), 'a.b'), 'body_bindings.pin must be the name of a Python variable'),
            (changed(replace, ('body_ids',), ['pin', 'pin']), 'body_ids must not name a body twice'),
            (changed(replace, ('body_ids',), ['b' * 161]), 'body_ids[0] must be a name of 1 to 160 printable characters'),
            (changed(box, ('target_body',), 'b' * 161), 'target_body must be a name of 1 to 160 printable characters'),
            ({'operation': 'group', 'edits': [{'kind': 'body', 'operation': 'program_replace'}]}, 'operation 0: program_replace: program_replace takes the file at programPath only outside a group'),
            (changed(cut, ('tool', 'extent', 'mode'), 'depth'), 'operation 0: cut: tool.extent.depth is missing', plate),
            (changed(cut, ('target_body',)), 'operation 0: cut: target_body is missing', plate),
            (changed(cut, ('target_body',), 'lid'), "target_body 'lid' does not exist; the bodies are: body-main", plate),
            (changed(cut, ('feature_id',), 'base'), "feature_id 'base' exists already; give another", plate),
            (changed(cut, ('tool', 'fit_candidate'), 'member-...'), 'tool.fit_candidate must be the id of a candidate that lad_mesh_fit returned', plate),
            (changed(cut, ('tool', 'member_id'), 'x'), 'tool.member_id must be the id of one member of fit-...: member-... (cylinder)', plate),
            (changed(cut, ('tool', 'member_id')), 'tool.member_id is missing; it must be the id of one member of fit-...: wall (cylinder), floor (plane)', plate, joint),
            (changed(cut, ('tool', 'member_id'), 'floor'), 'The family of the fitted member must be one of box, cylinder', plate, joint),
            (changed(changed(cut, ('tool', 'realization'), 'sphere'), ('tool', 'extent')), 'fit-... geometry.center is missing; it must be three numbers [x, y, z]', plate),
            (profile_cut, 'outline geometry.loops[1].role must be outer or hole; tool.loop_roles gives the roles of all loops', plate, outline),
            (changed(profile_cut, ('tool', 'loop_roles'), ['hole']), 'tool.loop_roles must be a list with outer once and hole for every other loop', plate, outline),
            (EDITS[0], "target_body 'body-main' exists already; give another", plate),
            (changed(EDITS[0], ('target_body',), 'lid'), "feature_id 'base' exists already; give another", plate),
            (changed(changed(EDITS[0], ('target_body',), 'lid'), ('tool', 'geometry', 'size', 0, 'value'), 21), "tool.geometry.size[0].value differs from that of the existing parameter 'base-width'", plate),
            (changed(fillet, ('radius',)), 'operation 0: fillet: radius is missing; it must be a positive number', plate),
            (changed(fillet, ('edges',)), 'edges is missing; it must be a list of 1 to 256 objects with point and max_distance', plate),
            (changed(fillet, ('edges', 0, 'max_distance')), 'edges[0].max_distance is missing; it must be a positive number', plate),
            (changed(fillet, ('edges', 0, 'point')), 'edges[0].point is missing; it must be three numbers [x, y, z]', plate),
            (changed(fillet, ('edges', 0, 'adjacent_surfaces'), 'plane'), 'edges[0].adjacent_surfaces must be a list with the surface types of the faces at the edge', plate),
            (changed(EDITS[3], ('values',)), 'operation 0: update_parameters: values is missing; it must be an object', plate),
            (EDITS[3], 'values cannot change, because no body of this revision was built with parameters'),
            (EDITS[3], 'values.base-width cannot change, because the parameter is fixed', fixed),
            (changed(EDITS[3], ('values',), {'width': 3}), 'values.width is not a parameter of the program, which has: base-width', plate),
            (changed(EDITS[3], ('values',), {'base-width': 41}), "values.base-width: the value 41 of the parameter 'base-width' must be at least its min 1 and at most its max 40", plate),
        ]
        for edit, expected, *base in cases:
            with self.subTest(expected=expected):
                self.assertIn(expected, self.refusal(edit, *base))
        with self.assertRaises(EditError) as caught:
            compile_edit(CONTEXT, EMPTY, {'kind': 'body', 'operation': 'program_replace'})
        self.assertIn('programPath is missing; it must be the path of a file with the complete Python program', str(caught.exception))
        with self.assertRaises(EditError) as caught:
            compile_edit(CONTEXT, EMPTY, {'kind': 'body', 'operation': 'program_replace', 'program': 'a = 1\nresult = (\n'})
        self.assertIn('programPath: line 2 is not valid Python', str(caught.exception))

    def test_every_misspelled_key_is_refused_with_its_path(self):
        cut, revision = next(item for item in revisions() if item[0]['operation'] == 'cut')
        misspelled = 0
        for edit, revision in (*revisions(), *((as_edit(tool), EMPTY) for tool in TOOLS), ({**cut, **REQUIREMENTS}, revision),
                               ({'operation': 'group', 'edits': [cut], 'constraints': REQUIREMENTS['active_invariants']}, revision)):
            for path in places(edit):
                if not isinstance(path[-1], str) or len(path) > 1 and path[-2] in ('values', 'body_bindings'):
                    continue  # A name that the agent gave.
                misspelled += 1
                value = edit
                for key in path:
                    value = value[key]
                wrong = (*path[:-1], path[-1]+'s')
                with self.subTest(path=wrong):
                    message = self.refusal(changed(changed(edit, path), wrong, value), revision)
                    # What a place takes is unknown without its kind, operation, family, fit or mode, so that key is named.
                    if path[-1] in ('kind', 'operation', 'family', 'fit_candidate', 'mode') and ' has no ' not in message:
                        self.assertRegex(message, re.escape(path_name(path))+' (is missing|names a fit)|tool.extent must be {"mode"')
                    else:
                        self.assertIn(f': {path_name(wrong)}: ', message)
                        self.assertIn(f' has no "{wrong[-1]}"; it takes ', message)
        self.assertGreater(misspelled, 200)

    def test_no_key_is_ignored_where_it_does_nothing(self):
        # A key that is read refuses this value, and one that is not read is refused itself.
        nonsense, extra = {'a': 1}, 0
        for edit, revision in (*revisions(), *((as_edit(tool), EMPTY) for tool in TOOLS)):
            objects = [()] + [path for path in places(edit) if path[-1] not in ('values', 'body_bindings')]
            for path in objects:
                value = edit
                for key in path:
                    value = value[key]
                if not isinstance(value, dict):
                    continue
                for key in sorted((TAKEN | OTHER_NAMES | NOT_WRITTEN | COPIED | {'made_up'}) - set(value)):
                    extra += 1
                    try:
                        compiled(changed(edit, (*path, key), nonsense), revision)
                    except EditError:
                        continue
                    if value.get('operation') == 'program_replace' and key in ('program', 'programPath'):
                        continue  # The app's own.
                    self.assertIn('geometry', path, (key, value))
                    tool = edit
                    for step in path[:path.index('geometry')]:
                        tool = tool[step]
                    # The one loop of an example needs no role.
                    self.assertIn(key, {'kind', 'role', *mesh_edits._COPIED_LOOP, *mesh_edits._COPIED.get(tool['family'], ())}, (path, value))
        self.assertGreater(extra, 3000)

    def test_what_a_place_takes_depends_on_its_kind(self):
        plate = following(compiled(EDITS[0]))
        box, cylinder, cone, sphere, torus, _, extrusion, revolution, _ = (as_edit(tool) for tool in TOOLS[:9])
        geometry, extent, loop = ('tool', 'geometry'), ('tool', 'extent'), ('tool', 'geometry', 'profile', 'loops', 0)
        cut, fillet, update, add, group, replace = EDITS[1:]
        for edit, expected, *base in [
                ({**cut, 'radius': 3}, 'operation 0: cut: radius: cut has no "radius"; it takes kind, operation, target_body, feature_id, tool, constraints, active_invariants, completion_obligations', plate),
                ({**fillet, 'tool': {}}, 'tool: fillet has no "tool"; it takes kind, operation, target_body, feature_id, radius, edges, ', plate),
                (changed(fillet, ('edges', 0, 'radius'), 1), 'edges[0].radius: an edge has no "radius"; it takes point, max_distance, adjacent_surfaces', plate),
                ({**update, 'target_body': 'body-main'}, 'target_body: update_parameters has no "target_body"; it takes kind, operation, values, ', plate),
                ({**add, 'target_body': 'body-main'}, 'target_body: construction has no "target_body"; it takes kind, operation, construction_id, tool, '),
                (changed(add, extent, {'mode': 'observed'}), 'tool.extent: a construction has no "extent"; it takes family, geometry'),
                ({**group, 'kind': 'body'}, 'group: kind: group has no "kind"; it takes operation, edits, constraints, active_invariants, completion_obligations'),
                ({**replace, 'feature_id': 'new'}, 'feature_id: program_replace has no "feature_id"; it takes kind, operation, body_ids, body_bindings, '),
                ({**box, 'program': PROGRAM}, 'programPath: create has no "programPath"; it takes '),
                (changed(box, extent, {'mode': 'depth', 'depth': 1}), 'tool.extent: box has no "extent"; it takes family, geometry, realization'),
                (changed(sphere, ('tool', 'material'), 'between_surfaces'), 'tool.material: sphere has no "material"; it takes family, geometry, realization'),
                (changed(cylinder, (*geometry, 'slope'), 1), 'tool.geometry.slope: cylinder has no "slope"; it takes origin, axis, radius'),
                (changed(cylinder, (*geometry, 'height'), 4), 'tool.geometry.height: cylinder has no "height"; it takes origin, axis, radius'),
                (changed(cylinder, (*extent, 'depth'), 4), 'tool.extent.depth: bounded has no "depth"; it takes mode, interval'),
                (changed(cone, (*extent, 'margin'), 4), 'tool.extent.margin: depth has no "margin"; it takes mode, depth, start'),
                (changed(torus, (*extent, 'depth'), 4), 'tool.extent.depth: full has no "depth"; it takes mode'),
                (changed(cylinder, ('tool', 'member_id'), 'x'), 'tool.member_id: cylinder has no "member_id"; it takes family, geometry, extent, realization'),
                (changed(cut, ('tool', 'family'), 'cylinder'), 'tool.family: a fitted cylinder has no "family"; it takes fit_candidate, member_id, extent, realization', plate),
                (changed(extrusion, (*geometry, 'origin'), [0, 0, 1]), 'tool.geometry.origin: extrusion has no "origin"; it takes direction, profile'),
                (changed(extrusion, (*loop, 'segments', 0, 'mid'), [1, 1]), 'tool.geometry.profile.loops[0].segments[0].mid: line has no "mid"; it takes kind, start, end'),
                (changed(revolution, (*loop, 'segments'), []), 'tool.geometry.profile.loops[0].segments: a loop with points has no "segments"; it takes closed, points, role'),
                (changed(revolution, ('tool', 'geometry', 'profile', 'axis'), [0, 0, 1]), 'tool.geometry.profile.axis: the profile has no "axis"; it takes loops')]:
            with self.subTest(expected=expected):
                self.assertIn(expected, self.refusal(edit, *base))

    def test_requirements_take_the_keys_of_their_kind(self):
        bore = REQUIREMENTS['active_invariants'][-1]
        wrong = {**changed(bore, ('axial_range',)), 'axial_rang': [0, 8]}
        expected = 'active_invariants[0].axial_rang: through_bore has no "axial_rang"; it takes id, kind, mandatory, name, description, note, axis, radius, origin, axial_range, tolerance'
        self.assertIn(expected, self.refusal({**EDITS[0], 'active_invariants': [wrong]}))
        with self.assertRaises(ValueError) as caught:
            open_reference(None, units='mm', max_deviation=.01, policy={'active_invariants': [wrong]})
        self.assertEqual(str(caught.exception), expected)
        for definitions, place in (({'bore': wrong}, '"bore"'), ([wrong], '0')):
            with self.assertRaisesRegex(ValueError, re.escape(f'requirement_definitions[{place}].axial_rang: ')):
                open_reference(None, units='mm', max_deviation=.01, policy={'requirement_definitions': definitions})
        self.assertIn('active_invariants[0].radius: volume has no "radius"', self.refusal({**EDITS[0], 'active_invariants': [{'id': 'a', 'kind': 'volume', 'radius': 1}]}))
        # Texts and other names.
        records = [{**bore, 'name': 'Bore', 'description': 'For the pin', 'note': 'H7', 'mandatory': False, 'through': True}, {'id': 'one', 'kind': 'body_count', 'value': 1}]
        plan = compiled({**EDITS[0], 'completion_obligations': records})
        self.assertEqual(plan['completion_obligations'], records)
        # What a revision has already is not judged again.
        kept = following(plan)
        kept['state']['active_invariants'] = [wrong]
        self.assertEqual(compiled(EDITS[3], kept)['active_invariants'], [wrong])

    def test_a_requirement_that_cannot_be_checked_names_its_key(self):
        part = {'shape': cq.Solid.makeBox(20, 20, 8)}
        reason = lambda record: check_requirements(CONTEXT, part, [record])[0]['reason']
        count, bounds, volume, bore = REQUIREMENTS['active_invariants']
        for record, expected in [
                (changed(bore, ('axis',)), 'axis is missing; it must be three numbers [x, y, z]'),
                (changed(bore, ('axis',), [0, 0, 0]), 'axis must not be [0, 0, 0]'),
                (changed(bore, ('axis',), [0, 0, '1']), 'axis must be three numbers [x, y, z]'),
                (changed(bore, ('radius',)), 'radius is missing; it must be a positive number'),
                (changed(bore, ('radius',), [3]), 'radius must be a positive number'),
                (changed(bore, ('radius',), 0), 'radius must be a positive number'),
                (changed(bore, ('radius',), True), 'radius must be a positive number'),
                (changed(bore, ('origin',), None), 'origin must be three numbers [x, y, z]'),
                (changed(bore, ('axial_range',), 8), 'axial_range must be two different numbers'),
                (changed(bore, ('axial_range',), [8, 8]), 'axial_range must be two different numbers'),
                (changed(bore, ('tolerance',), 'loose'), 'tolerance must be a positive number'),
                (changed(bore, ('tolerance',), 0), 'tolerance must be a positive number'),
                (changed(bounds, ('minimum',)), 'minimum is missing; it must be three numbers [x, y, z]'),
                (changed(bounds, ('maximum',), 20), 'maximum must be three numbers [x, y, z]'),
                (changed(bounds, ('maximum',), [20, 20, -1]), 'minimum must not exceed maximum'),
                (changed(volume, ('tolerance',), {}), 'tolerance must be a positive number'),
                (changed(volume, ('minimum',), 'x'), 'minimum must be a number'),
                (changed(volume, ('minimum',), 3001), 'minimum must not exceed maximum'),
                (changed(count, ('count',)), 'count must be a positive integer'),
                (changed(count, ('count',), 1.5), 'count must be a positive integer'),
                (changed(count, ('mandatory',), 'no'), 'mandatory must be true or false'),
                (changed(count, ('kind',)), 'kind is missing; it must be one of body_count, volume, bounds, cylinder, bore, through_bore'),
                (changed(count, ('kind',), ['bore']), 'kind must be one of body_count'),
                (changed(count, ('kind',), 'surface_finish'), 'kind must be one of body_count, volume, bounds, cylinder, bore, through_bore')]:
            with self.subTest(expected=expected, record=record):
                self.assertIn(expected, reason(record))
                # It is refused where it arrives, rather than block every commit after it.
                self.assertIn(f'constraints[0].{expected}', self.refusal({**EDITS[0], 'constraints': [record]}))
                for key, place in (('active_invariants', '[0]'), ('completion_obligations', '[0]'), ('requirement_definitions', '[0]')):
                    with self.assertRaises(ValueError) as caught:
                        open_reference(None, units='mm', max_deviation=.01, policy={key: [record]})
                    self.assertEqual(str(caught.exception).split('; it takes')[0], f'{key}{place}.{reason(record)}')

    def test_the_limits_of_a_policy_are_those_of_the_document_and_checked_on_opening(self):
        settings = {'fit_policy': ('sample_budget', 'max_candidates'), 'query_policy': ('max_triangles', 'max_growth_visits', 'max_planes'),
                    'compare_policy': ('preview_samples', 'final_max_cells', 'native_si_face_budget', 'feature_pair_budget'),
                    'compare_policy.source_audit': ('max_node_pairs', 'max_candidate_pairs', 'max_exact_pairs', 'max_issues')}
        text = DOCUMENT[DOCUMENT.index('`fit_policy` supports'):]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)/'triangle.json'
            path.write_text(json.dumps({'vertices': [[0, 0, 0], [1, 0, 0], [0, 1, 0]], 'triangles': [[0, 1, 2]]}))
            def opened(policy):
                return open_reference(path, units='mm', max_deviation=.01, policy=policy)[0]['policy']
            def refused(policy, expected):
                with self.subTest(policy=policy), self.assertRaises(ValueError) as caught:
                    opened(policy)
                self.assertEqual(str(caught.exception), expected)
            for section, names in settings.items():
                for name in names:
                    low, high = map(int, re.search(rf'`{name}`.*?\((\d+)–(\d+)', text, re.S).groups())
                    def policy(value):
                        for key in reversed((*section.split('.'), name)):
                            value = {key: value}
                        return value
                    for value in (low, high):
                        self.assertEqual(opened(policy(value)), policy(value))
                    for value in (low-1, high+1, float(low), str(low)):
                        refused(policy(value), f'{section}.{name} must be an integer from {low} to {high}')
            whole = {'reference_interpretation': {'material': 'oriented_closed_boundary', 'nesting': 'explicit'}, 'fit_policy': {'distance_tolerance': .1, 'allow_partial': True},
                     'compare_policy': {'sharp_feature_degrees': 20, 'require_material_difference': True, 'polygon_sides': [8, 24]}, 'requirement_definitions': [REQUIREMENTS['active_invariants'][0]],
                     'completion_obligations': ['one-body'], 'active_invariants': REQUIREMENTS['active_invariants']}
            self.assertEqual(opened(whole), whole)
            self.assertEqual(opened({'reference_interpretation': {'material': 'unknown'}})['reference_interpretation'], {'material': 'unknown'})
            fields = 'reference_interpretation, completion_obligations, active_invariants, requirement_definitions, fit_policy, query_policy, compare_policy'
            for name in fields.split(', '):
                self.assertIn(f'`{name}`', DOCUMENT)
            for policy, expected in [
                    ([], f'The policy must be an object with {fields}'),
                    ({'constraints': []}, f'The policy has no "constraints"; it takes {fields}'),
                    ({'seed': 1}, f'The policy has no "seed"; it takes {fields}'),
                    ({'active_invariants': {}}, 'active_invariants must be a list of at most 256 requirements'),
                    ({'active_invariants': [REQUIREMENTS['active_invariants'][0]]*257}, 'active_invariants must be a list of at most 256 requirements'),
                    ({'reference_interpretation': {'material': 'solid', 'nesting': 'explicit'}}, 'reference_interpretation.material must be oriented_closed_boundary or unknown'),
                    ({'reference_interpretation': {'nesting': 'explicit'}}, 'reference_interpretation.material must be oriented_closed_boundary or unknown'),
                    ({'reference_interpretation': {'material': 'oriented_closed_boundary'}}, 'reference_interpretation.nesting must be single_component or explicit'),
                    ({'reference_interpretation': {'materials': 'unknown'}}, 'reference_interpretation has no "materials"; it takes material, nesting'),
                    ({'fit_policy': {'tolerance': 1}}, 'fit_policy has no "tolerance"; it takes sample_budget, max_candidates, distance_tolerance, allow_partial'),
                    ({'fit_policy': {'distance_tolerance': 0}}, 'fit_policy.distance_tolerance must be a positive number'),
                    ({'fit_policy': {'allow_partial': 'yes'}}, 'fit_policy.allow_partial must be true or false'),
                    ({'query_policy': None}, 'query_policy must be an object with max_triangles, max_growth_visits, max_planes'),
                    ({'compare_policy': {'sample_budget': 16}}, 'compare_policy has no "sample_budget"; it takes preview_samples, final_max_cells, native_si_face_budget, feature_pair_budget, sharp_feature_degrees, source_audit, require_material_difference, polygon_sides'),
                    ({'compare_policy': {'sharp_feature_degrees': 180}}, 'compare_policy.sharp_feature_degrees must be between 0 and 180'),
                    ({'compare_policy': {'require_material_difference': 1}}, 'compare_policy.require_material_difference must be true or false'),
                    ({'compare_policy': {'polygon_sides': 8}}, 'compare_policy.polygon_sides must be a list of up to 64 whole numbers from 3'),
                    ({'compare_policy': {'source_audit': {'max_pairs': 1}}}, 'compare_policy.source_audit has no "max_pairs"; it takes max_node_pairs, max_candidate_pairs, max_exact_pairs, max_issues')]:
                refused(policy, expected)

    def test_the_id_of_a_shared_requirement_names_one(self):
        shared = {'requirement_definitions': {'bore': REQUIREMENTS['active_invariants'][-1]}}
        expected = "must be an object with id and kind, or the ID of one of the policy's requirement_definitions, which has "
        for policy, known in ({}, 'no records'), (shared, 'bore'):
            for record in ('boer', 7, None):
                with self.subTest(known=known, record=record):
                    place = 'active_invariants[0] ' + 'is missing; it ' * (record is None)
                    with self.assertRaises(ValueError) as caught:
                        open_reference(None, units='mm', max_deviation=.01, policy={**policy, 'active_invariants': [record]})
                    self.assertEqual(str(caught.exception), place + expected + known)
                    with self.assertRaises(EditError) as caught:
                        compile_edit({**CONTEXT, 'policy': policy}, EMPTY, {**EDITS[0], 'active_invariants': [record]})
                    self.assertIn(place + expected + known, str(caught.exception))
        plan = compile_edit({**CONTEXT, 'policy': shared}, EMPTY, {**EDITS[0], 'active_invariants': ['bore']})
        self.assertEqual(plan['active_invariants'], ['bore'])
        for definitions in ('bore', [{'kind': 'body_count', 'count': 1}], {'bore': 'through_bore'}):
            with self.subTest(definitions=definitions), self.assertRaisesRegex(ValueError, 'requirement_definitions must be an object with the records by ID, or a list of records with an id'):
                open_reference(None, units='mm', max_deviation=.01, policy={'requirement_definitions': definitions})


if __name__ == '__main__':
    unittest.main()
