"""Reversible program snapshots: staged validity is separate from completion."""
import ast
import copy
import json
import math
from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest import mock

import cadquery as cq

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from mesh_edits import compile_edit, EditError, replaced_names
import worker


CONTEXT = {'id': 'context-1', 'units': 'mm', 'max_deviation': 0.0}


def empty_revision(**state):
    return {'id': 'r0', 'script': None, 'state': {'body_ids': [], **state}}


def next_revision(plan, identity='r1'):
    return {'id': identity, 'script': plan['script'], 'state': copy.deepcopy(plan['state'])}


def box_create(**changes):
    value = {'kind': 'body', 'operation': 'create', 'body_id': 'body-main',
             'tool': {'family': 'box', 'geometry': {'origin': [0, 0, 0], 'size': [10, 10, 5]}}}
    value.update(changes)
    return value


def build(plan, *, step=False):
    # Trusted test fixtures execute through the same native construction entry
    # point. Production runs this entry point in the app's process sandbox.
    shape = worker.build_shape({'title': 'Staged design', 'summary': 'Reconstruction edit preview',
                                'units': 'mm', 'script': plan['script']})
    if step:
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'candidate.step'
            cq.exporters.export(shape, str(path))
            worker.validate_step_roundtrip(shape, cq, path)
    return shape


def square_profile(size=10):
    return {'origin': [0, 0, 0], 'normal': [0, 0, 1], 'x_direction': [1, 0, 0],
            'loops': [{'closed': True, 'points': [[0, 0], [size, 0], [size, size], [0, size]]}]}


class ProgramEditTests(unittest.TestCase):
    def test_first_solid_is_valid_even_with_unbuilt_required_bore_and_zero_final_tolerance(self):
        obligation = {'id': 'future-bore', 'kind': 'bore', 'radius': 1}
        base = empty_revision(completion_obligations=[obligation])
        original = copy.deepcopy(base)
        plan = compile_edit(CONTEXT, base, box_create())
        self.assertEqual(base, original)
        self.assertEqual(plan['completion_obligations'], [obligation])
        self.assertFalse(plan['completion_gate_applied'])
        self.assertEqual(plan['final_acceptance'], 'not_evaluated')
        self.assertTrue(plan['requires_body_validation'])
        self.assertEqual(plan['invalidated_comparisons'], 'all')
        self.assertAlmostEqual(build(plan, step=True).Volume(), 500, places=8)
        self.assertNotIn('commit_eligible', plan, 'Compilation must not impersonate worker/policy validation')

    def test_fit_member_through_bore_uses_target_bounds_not_observed_wall_caps(self):
        base_plan = compile_edit(CONTEXT, empty_revision(), box_create())
        candidate = {'id': 'fit-counterbore', 'evidence_ids': ['wall-1'], 'dependency_fingerprint': 'source-only',
                     'members': [{'id': 'bore', 'family': 'cylinder',
                                  'geometry': {'origin': [5, 5, 2], 'axis': [0, 0, 4], 'radius': 1},
                                  'observed_extent': {'axial_interval': [-.1, .1]}},
                                 {'id': 'shoulder', 'family': 'plane',
                                  'geometry': {'origin': [5, 5, 2], 'normal': [0, 0, 1]}}]}
        resolve = mock.Mock(return_value=candidate)
        plan = compile_edit(CONTEXT, next_revision(base_plan),
                            {'kind': 'body', 'operation': 'cut', 'target_body': 'body-main', 'feature_id': 'bore',
                             'tool': {'fit_candidate': 'fit-counterbore', 'member_id': 'bore',
                                      'extent': {'mode': 'through_all'}}}, resolve)
        resolve.assert_called_once_with('fit-counterbore', 'bore')
        self.assertEqual(plan['dependencies'][0]['member_id'], 'bore')
        self.assertFalse(plan['normalized_edit']['realization']['construction_extent_is_evidence'])
        shape = build(plan, step=True)
        self.assertAlmostEqual(shape.Volume(), 500 - 5 * math.pi, places=7)
        self.assertFalse(shape.isInside(cq.Vector(5, 5, 2.5)))
        for tool in ({'fit_candidate': 'fit-counterbore', 'extent': {'mode': 'through_all'}},
                     {'fit_candidate': 'fit-counterbore', 'member_id': 'missing', 'extent': {'mode': 'through_all'}}):
            with self.assertRaises(EditError) as caught:
                compile_edit(CONTEXT, next_revision(base_plan),
                             {'kind': 'body', 'operation': 'cut', 'target_body': 'body-main', 'tool': tool}, resolve)
            self.assertEqual(caught.exception.code, 'AMBIGUOUS_REBIND')

    def test_atomic_create_fuse_and_cut_is_a_complete_replayable_program(self):
        plan = compile_edit(CONTEXT, empty_revision(),
                            {'operation': 'group', 'active_invariants': [{'id': 'one-body', 'kind': 'body_count', 'count': 1}],
                             'edits': [box_create(),
                                       {'kind': 'body', 'operation': 'fuse', 'target_body': 'body-main',
                                        'tool': {'family': 'cylinder',
                                                 'geometry': {'origin': [5, 5, 4], 'axis': [0, 0, 1], 'radius': 2},
                                                 'extent': {'mode': 'depth', 'depth': 4}}},
                                       {'kind': 'body', 'operation': 'cut', 'target_body': 'body-main',
                                        'tool': {'family': 'cylinder',
                                                 'geometry': {'origin': [5, 5, 0], 'axis': [0, 0, 1], 'radius': 1},
                                                 'extent': {'mode': 'through_all'}}}]})
        self.assertAlmostEqual(build(plan, step=True).Volume(), 500 + 4 * math.pi, places=7)
        self.assertEqual(len(plan['entity_evolution']), 3)
        self.assertEqual(plan['active_invariants'][0]['id'], 'one-body')
        self.assertEqual(plan['script'].count('# LAD complete reconstruction program'), 1)
        self.assertEqual(len([node for node in ast.parse(plan['script']).body if isinstance(node, ast.Assign)
                              and any(isinstance(t, ast.Name) and t.id == '_lad_recon_parameters' for t in node.targets)]), 1)

    def test_parameter_update_replays_all_downstream_operations_without_a_feature_graph(self):
        create = {'kind': 'body', 'operation': 'create', 'body_id': 'main',
                  'tool': {'family': 'cylinder', 'geometry': {'origin': [0, 0, 0], 'axis': [0, 0, 1],
                                                           'radius': {'parameter': 'outer-radius', 'value': 2, 'min': 1, 'max': 4}},
                           'extent': {'mode': 'depth', 'depth': 3}}}
        first = compile_edit(CONTEXT, empty_revision(), create)
        second = compile_edit(CONTEXT, next_revision(first),
                              {'kind': 'body', 'operation': 'cut', 'target_body': 'main',
                               'tool': {'family': 'cylinder', 'geometry': {'origin': [0, 0, 0], 'axis': [0, 0, 1], 'radius': .5},
                                        'extent': {'mode': 'through_all'}}})
        original_script = second['script']
        updated = compile_edit(CONTEXT, next_revision(second),
                               {'kind': 'body', 'operation': 'update_parameters', 'values': {'outer-radius': 3}})
        self.assertEqual(second['script'], original_script)
        self.assertAlmostEqual(build(second).Volume(), (4 - .25) * 3 * math.pi, places=7)
        self.assertAlmostEqual(build(updated, step=True).Volume(), (9 - .25) * 3 * math.pi, places=7)
        self.assertEqual(updated['body_ids'], ['main'])
        for values, code in (({'missing': 3}, 'UNKNOWN_PARAMETER'), ({'outer-radius': 0}, 'CONSTRAINT_CONFLICT'),
                             ({'outer-radius': 5}, 'CONSTRAINT_CONFLICT')):
            with self.assertRaises(EditError) as caught:
                compile_edit(CONTEXT, next_revision(second), {'kind': 'body', 'operation': 'update_parameters', 'values': values})
            self.assertEqual(caught.exception.code, code)

    def test_explicit_fixed_binding_cannot_be_changed(self):
        create = box_create()
        create['tool']['geometry']['size'][0] = {'parameter': 'width', 'value': 10, 'fixed': True}
        first = compile_edit(CONTEXT, empty_revision(), create)
        with self.assertRaises(EditError) as caught:
            compile_edit(CONTEXT, next_revision(first), {'kind': 'body', 'operation': 'update_parameters', 'values': {'width': 12}})
        self.assertEqual(caught.exception.code, 'CONSTRAINT_CONFLICT')

    def test_body_free_construction_is_not_a_fake_empty_solid(self):
        base = empty_revision()
        candidate = {'id': 'axis-fit', 'members': [{'id': 'axis-member', 'family': 'line',
                                                 'geometry': {'origin': [0, 0, 0], 'direction': [0, 0, 1]}}]}
        plan = compile_edit(CONTEXT, base, {'kind': 'construction', 'operation': 'add', 'construction_id': 'axis-main',
                                           'tool': {'fit_candidate': 'axis-fit'}}, lambda *args: candidate)
        self.assertIsNone(plan['script'])
        self.assertEqual(plan['body_ids'], [])
        self.assertFalse(plan['requires_body_validation'])
        self.assertTrue(plan['construction_changed'])
        self.assertEqual(plan['constructions']['axis-main']['family'], 'line')
        profile = square_profile()
        profile['loops'] = [{'closed': False, 'points': [[0, 0], [2, 0], [2, 1]]}]
        second = compile_edit(CONTEXT, next_revision(plan),
                              {'kind': 'construction', 'operation': 'add', 'construction_id': 'open-guide',
                               'tool': {'family': 'profile', 'geometry': profile}})
        self.assertIsNone(second['script'])
        self.assertFalse(second['constructions']['open-guide']['geometry']['loops'][0]['closed'])
        with self.assertRaises(EditError) as caught:
            compile_edit(CONTEXT, next_revision(second),
                         {'kind': 'body', 'operation': 'create', 'tool': {'family': 'extrusion', 'geometry': {'profile': profile},
                                                                        'extent': {'mode': 'depth', 'depth': 2}}})
        self.assertEqual(caught.exception.code, 'INVALID_PROFILE')

    def test_construction_does_not_rebuild_or_replace_an_existing_body(self):
        first = compile_edit(CONTEXT, empty_revision(), box_create())
        revision = next_revision(first)
        plan = compile_edit(CONTEXT, revision,
                            {'kind': 'construction', 'operation': 'add', 'construction_id': 'plane-top',
                             'tool': {'family': 'plane', 'geometry': {'origin': [0, 0, 5], 'normal': [0, 0, 1]}}})
        self.assertEqual(plan['script'], revision['script'])
        self.assertFalse(plan['requires_body_validation'])
        self.assertEqual(plan['body_ids'], ['body-main'])
        self.assertEqual(plan['invalidated_comparisons'], 'none')

    def test_construction_preserves_unwrapped_saved_program_before_later_typed_edit(self):
        revision = {'id': 'saved', 'script': 'result = cq.Solid.makeBox(10,10,5)\n',
                    'state': {'body_ids': ['body-main']}}
        construction = compile_edit(CONTEXT, revision,
                                    {'kind': 'construction', 'operation': 'add', 'construction_id': 'axis',
                                     'tool': {'family': 'line', 'geometry': {'origin': [0,0,0], 'direction': [0,0,1]}}})
        self.assertEqual(construction['script'], revision['script'])
        self.assertFalse(construction['state']['generated_program'])
        cut = compile_edit(CONTEXT, next_revision(construction),
                           {'kind': 'body', 'operation': 'cut', 'target_body': 'body-main',
                            'tool': {'family': 'cylinder', 'geometry': {'origin': [5,5,0], 'axis': [0,0,1], 'radius': 1},
                                     'extent': {'mode': 'through_all'}}})
        self.assertAlmostEqual(build(cut).Volume(), 500-5*math.pi, places=7)

    def test_fitted_profile_loop_roles_are_explicit_and_candidate_is_immutable(self):
        geometry = square_profile()
        geometry['loops'][0]['role'] = 'outer'
        geometry['loops'].append({'closed': True, 'role': 'unclassified_nested_or_disconnected',
                                  'points': [[4,4],[6,4],[6,6],[4,6]]})
        candidate = {'id': 'profile-fit', 'members': [{'id': 'outline', 'family': 'profile', 'geometry': geometry}]}
        original = copy.deepcopy(candidate)
        edit = {'kind': 'body', 'operation': 'create',
                'tool': {'fit_candidate': 'profile-fit', 'realization': 'extrusion',
                         'extent': {'mode': 'depth', 'depth': 2}}}
        with self.assertRaises(EditError) as caught:
            compile_edit(CONTEXT, empty_revision(), edit, lambda *args: candidate)
        self.assertEqual(caught.exception.code, 'AMBIGUOUS_REBIND')
        edit['tool']['loop_roles'] = ['outer', 'hole']
        plan = compile_edit(CONTEXT, empty_revision(), edit, lambda *args: candidate)
        self.assertAlmostEqual(build(plan, step=True).Volume(), 192, places=7)
        self.assertEqual(candidate, original)

    def test_fillet_requires_unique_geometric_adjacency_and_preserves_base_on_failure(self):
        first = compile_edit(CONTEXT, empty_revision(), box_create())
        revision = next_revision(first)
        saved = copy.deepcopy(revision)
        operation = {'kind': 'body', 'operation': 'fillet', 'target_body': 'body-main', 'radius': 1,
                     'edges': [{'point': [0, 0, 2.5], 'max_distance': .01, 'adjacent_surfaces': ['plane', 'plane']}]}
        good = compile_edit(CONTEXT, revision, operation)
        shape = build(good, step=True)
        self.assertGreater(shape.Volume(), 490)
        self.assertLess(shape.Volume(), 500)
        operation['edges'][0]['point'] = [0, 0, 0]
        failed = compile_edit(CONTEXT, revision, operation)
        with self.assertRaisesRegex(worker.ModelError, 'operation 0: fillet.*AMBIGUOUS_REBIND'):
            build(failed)
        self.assertEqual(revision, saved)
        self.assertAlmostEqual(build(first).Volume(), 500, places=7)

    def test_analytic_line_arc_profile_hole_extrudes_and_meridian_revolves(self):
        profile = square_profile()
        profile['loops'].append({'closed': True, 'segments': [
            {'kind': 'arc', 'start': [6, 5], 'mid': [5, 6], 'end': [4, 5]},
            {'kind': 'arc', 'start': [4, 5], 'mid': [5, 4], 'end': [6, 5]}]})
        plan = compile_edit(CONTEXT, empty_revision(),
                            {'kind': 'body', 'operation': 'create', 'tool': {'family': 'extrusion',
                             'geometry': {'profile': profile, 'direction': [0, 0, 1]}, 'extent': {'mode': 'depth', 'depth': 2}}})
        self.assertAlmostEqual(build(plan, step=True).Volume(), 200 - 2 * math.pi, places=7)
        radial = {'loops': [{'closed': True, 'points': [[1, 0], [2, 0], [2, 3], [1, 3]]}]}
        geometry = {'profile': radial, 'origin': [0, 0, 0], 'axis': [0, 0, 1], 'x_direction': [1, 0, 0]}
        edit = {'kind': 'body', 'operation': 'create', 'tool': {'family': 'revolution', 'geometry': geometry, 'angle_degrees': 360}}
        plan = compile_edit(CONTEXT, empty_revision(), edit)
        self.assertAlmostEqual(build(plan, step=True).Volume(), 9 * math.pi, places=7)
        del edit['tool']['angle_degrees']
        with self.assertRaises(EditError) as caught:
            compile_edit(CONTEXT, empty_revision(), edit)
        self.assertEqual(caught.exception.code, 'INSUFFICIENT_EVIDENCE')

    def test_a_circle_is_one_loop_and_one_wall_in_extrusions_and_revolutions(self):
        def circle(x, y, radius, **changes):
            return {'closed': True, 'segments': [{'kind': 'circle', 'center': [x, y], 'radius': radius}], **changes}
        def made(family, loops, **tool):
            geometry = {'profile': {'loops': loops}, **({'origin': [1, 2, 3], 'axis': [0, 0, 1]} if family == 'revolution' else {})}
            return compile_edit(CONTEXT, empty_revision(), {'kind': 'body', 'operation': 'create',
                                                            'tool': {'family': family, 'geometry': geometry, **tool}})
        depth = {'extent': {'mode': 'depth', 'depth': 3}}
        plate = build(made('extrusion', square_profile()['loops'] + [circle(4, 5, 2), circle(8, 2, {'parameter': 'hole', 'value': 1})], **depth), step=True)
        self.assertAlmostEqual(plate.Volume(), 300 - 15 * math.pi, places=7)
        self.assertEqual(sorted(face.geomType() for face in plate.Faces()), ['CYLINDER'] * 2 + ['PLANE'] * 6)
        tube = build(made('extrusion', [circle(4, 5, 2), circle(4, 5, 1)], **depth), step=True)
        self.assertAlmostEqual(tube.Volume(), 9 * math.pi, places=7)
        ring = build(made('revolution', [circle(7, 1, 2)], angle_degrees=360), step=True)
        self.assertAlmostEqual(ring.Volume(), 2 * math.pi**2 * 7 * 4, places=6)
        self.assertEqual([face.geomType() for face in ring.Faces()], ['TORUS'])
        self.assertAlmostEqual(build(made('revolution', [circle(7, 1, 2), circle(7, 1, 1)], angle_degrees=90)).Volume(),
                               2 * math.pi**2 * 7 * 3 / 4, places=6)
        for family, loop in (('revolution', circle(1.5, 0, 2)), ('extrusion', circle(4, 5, 0)), ('extrusion', circle(4, 5, 2, closed=False)),
                             ('extrusion', {'closed': True, 'segments': circle(4, 5, 2)['segments'] * 2})):
            with self.assertRaisesRegex(EditError, 'cross the axis|positive number|alone in a closed loop|must be true'):
                made(family, [loop], **(depth if family == 'extrusion' else {'angle_degrees': 360}))

    def test_a_revolution_starts_at_the_part_of_its_direction_perpendicular_to_the_axis(self):
        def turned(axis, x_direction, angle, size=1):
            loop = {'closed': True, 'points': [[2*size, 0], [5*size, 0], [5*size, 8*size], [2*size, 8*size]]}
            geometry = {'profile': {'loops': [loop]}, 'origin': [1, 2, 3], 'axis': axis}
            if x_direction is not None:
                geometry['x_direction'] = x_direction
            return compile_edit(CONTEXT, empty_revision(), {'kind': 'body', 'operation': 'create', 'tool': {
                'family': 'revolution', 'geometry': geometry, 'angle_degrees': angle}})
        leaning = [math.sin(math.radians(5)), 0, math.cos(math.radians(5))]
        cases = [([0, 0, 1], None, [1, 0, 0]), (leaning, None, [1, 0, 0]), ([-3, 0, 1], None, [0, 1, 0]), ([2, 0, 0], None, [0, 1, 0]),
                 ([0, 0, 1], [1, 0, .1], [1, 0, .1]), ([3, -4, 12], [5, 1, 1], [5, 1, 1]), ([3, -4, 12], [2, -4, 12], [2, -4, 12])]
        for axis, given, start in cases:
            length = math.hypot(*axis)
            along = [v / length for v in axis]
            lean = sum(a * b for a, b in zip(start, along))
            first = [a - lean * b for a, b in zip(start, along)]
            first = [v / math.hypot(*first) for v in first]
            second = [along[1]*first[2]-along[2]*first[1], along[2]*first[0]-along[0]*first[2], along[0]*first[1]-along[1]*first[0]]
            for angle, size in ((360, 1), (180, 1), (90, .01), (90, 100)):
                with self.subTest(axis=axis, x_direction=given, angle=angle, size=size):
                    shape, sweep = build(turned(axis, given, angle, size)), math.radians(angle)
                    self.assertAlmostEqual(shape.Volume() / size**3 / (sweep / 2 * (25 - 4) * 8), 1, places=9)
                    # The centre of an annular sector: 2(R^3-r^3)/3(R^2-r^2) sin(sweep)/sweep, and the same with 1-cos.
                    reach = 2 * (125 - 8) / (3 * (25 - 4)) / sweep
                    expected = [o + size * (4 * w + reach * math.sin(sweep) * u + reach * (1 - math.cos(sweep)) * v)
                                for o, u, v, w in zip((1, 2, 3), first, second, along)]
                    for got, value in zip(cq.Shape.centerOfMass(shape).toTuple(), expected):
                        self.assertAlmostEqual((got - value) / size, 0, places=7)
        with self.assertRaisesRegex(EditError, 'tool.geometry.x_direction must not be parallel to tool.geometry.axis'):
            turned([3, -4, 12], [-6, 8, -24], 360)
        plan = turned([{'parameter': 'lean', 'value': 1}, 0, 1], [0, 0, 1], 360)
        self.assertAlmostEqual(build(plan).Volume(), 168 * math.pi, places=7)
        moved = {**plan, 'script': plan['script'].replace("{'lean': 1.0}", "{'lean': 0.0}").replace("{'lean': 1}", "{'lean': 0}")}
        self.assertNotEqual(moved['script'], plan['script'])
        with self.assertRaisesRegex(Exception, 'x_direction must not be parallel to its axis'):
            build(moved)

    def test_a_frame_in_the_profile_of_a_revolution_is_the_one_of_the_revolution_or_refused(self):
        axis, start = [2 / 7, -3 / 7, 6 / 7], [3 / math.sqrt(13), 2 / math.sqrt(13), 0]
        normal = [start[1]*axis[2]-start[2]*axis[1], start[2]*axis[0]-start[0]*axis[2], start[0]*axis[1]-start[1]*axis[0]]
        geometry = {'origin': [5, 6, 7], 'axis': axis, 'x_direction': start}
        frame = {'origin': [5, 6, 7], 'normal': normal, 'x_direction': start}
        def turned(frame={}, **changes):
            loop = {'closed': True, 'points': [[1, 0], [2, 0], [2, 3], [1, 3]]}
            tool = {'family': 'revolution', 'geometry': {**geometry, 'profile': {**frame, 'loops': [loop]}}, 'angle_degrees': 360}
            tool['geometry'].update(changes)
            return compile_edit(CONTEXT, empty_revision(), {'kind': 'body', 'operation': 'create', 'tool': tool})
        plain = turned()
        shape = build(plain)
        self.assertAlmostEqual(shape.Volume(), 9 * math.pi, places=7)
        for got, o, a in zip(shape.Center().toTuple(), geometry['origin'], axis):
            self.assertAlmostEqual(got, o + 1.5 * a, places=7)
        # A copied fit repeats the frame, maybe rounded.
        self.assertEqual(turned(frame)['script'], plain['script'])
        self.assertEqual(turned({key: [round(v, 4) for v in value] for key, value in frame.items()})['script'], plain['script'])
        upright = {'origin': [0, 0, 0], 'axis': [0, 0, 1], 'x_direction': [1, 0, 0]}
        height = lambda **value: [0, 0, {'parameter': 'height', **value}]
        for frame, changes, key in [
                ({'origin': [0, 0, 50]}, upright, 'origin'),
                ({'normal': [0, 0, 1]}, upright, 'normal'),
                ({'normal': [0, 1, 0]}, upright, 'normal'),
                ({'x_direction': [0, 1, 0]}, upright, 'x_direction'),
                ({'x_direction': [1, 0, 1]}, upright, 'x_direction'),
                (frame, {'origin': [5, 6, 8]}, 'origin'),
                (frame, {'axis': [0, 0, 1]}, 'normal'),
                ({'origin': height(value=0)}, upright, 'origin')]:
            with self.subTest(frame=frame, changes=changes):
                with self.assertRaisesRegex(EditError, f'tool.geometry.profile.{key} must be left out: the loops of a revolution give the radius') as caught:
                    turned(frame, **changes)
                self.assertEqual(caught.exception.code, 'INVALID_PROFILE')
        plan = turned({'origin': height(value=4)}, **{**upright, 'origin': height()})
        self.assertAlmostEqual(build(plan).Center().z, 5.5, places=7)
        plan = compile_edit(CONTEXT, next_revision(plan), {'kind': 'body', 'operation': 'update_parameters', 'values': {'height': 50}})
        self.assertAlmostEqual(build(plan).Center().z, 51.5, places=7)
        # A copied helix, whose profile has the frame of its coordinates, as the ring that a turn of it leaves.
        thread = {**upright, 'pitch': 5, 'handedness': 'right', 'profile': {**square_profile(), 'loops': [{'closed': True, 'points': [[1, 0], [2, 0], [2, 3], [1, 3]]}]}}
        plan = compile_edit(CONTEXT, empty_revision(), {'kind': 'body', 'operation': 'create', 'tool': {
            'family': 'helical_sweep', 'realization': 'revolution', 'geometry': thread, 'angle_degrees': 360}})
        self.assertAlmostEqual(build(plan).Volume(), 9 * math.pi, places=7)

    def test_boxes_and_extrusions_use_the_part_of_their_direction_perpendicular_to_the_normal(self):
        normal, given = [2, -3, 6], [1, 0, 0]
        along = [v / 7 for v in normal]
        first = [a - along[0] * b for a, b in zip(given, along)]
        first = [v / math.hypot(*first) for v in first]
        second = [along[1]*first[2]-along[2]*first[1], along[2]*first[0]-along[0]*first[2], along[0]*first[1]-along[1]*first[0]]
        box = {'family': 'box', 'geometry': {'origin': [1, 2, 3], 'x_direction': given, 'z_direction': normal, 'size': [10, 10, 4]}}
        block = {'family': 'extrusion', 'geometry': {**square_profile(), 'origin': [1, 2, 3], 'normal': normal, 'x_direction': given},
                 'extent': {'mode': 'depth', 'depth': 4}}
        for tool in (box, block):
            with self.subTest(family=tool['family']):
                shape = build(compile_edit(CONTEXT, empty_revision(), {'kind': 'body', 'operation': 'create', 'tool': tool}))
                self.assertAlmostEqual(shape.Volume(), 400, places=7)
                for got, o, u, v, w in zip(shape.Center().toTuple(), (1, 2, 3), first, second, along):
                    self.assertAlmostEqual(got, o + 5*u + 5*v + 2*w, places=7)

    def test_through_all_reaches_through_the_body_from_any_plane_in_any_direction(self):
        """A 3 x 2 hole through a plate of 200 x 200 x 8, drawn far from the origin of its profile."""
        plate = compile_edit(CONTEXT, empty_revision(), box_create(tool={'family': 'box', 'geometry': {'origin': [-100, -100, 0], 'size': [200, 200, 8]}}))
        whole = 200 * 200 * 8
        flat, leaning, upright = [0, 0, 1], [3, 0, 4], [1, 0, 0]
        directions = [[0, 0, 1], [1, 0, 1], [-2, 1, 1], [1, 2, -1], [0, 5, 1], [10, 0, -1]]
        extents = [{'mode': 'through_all'}, {'mode': 'through_all', 'margin': 2}]
        for normal in (flat, leaning, upright):
            across = [normal[2] / math.hypot(*normal), 0, -normal[0] / math.hypot(*normal)]
            for index, direction in enumerate(directions):
                rise = sum(a * b for a, b in zip(normal, direction)) / math.hypot(*normal)
                if rise == 0:
                    continue
                # The body's part of the prism is 8 high and has the same horizontal section all the way up.
                exact = 6 * abs(rise / direction[2]) * 8
                for start in (-30, 70):  # The height of the profile, from which the direction leads to the middle of the plate.
                    for away in ([150, -40], [-90, 300]):
                        middle = [(start - 4) / direction[2] * v + c for v, c in zip(direction, (0, 0, 4))]
                        origin = [m - away[0] * u - away[1] * v for m, u, v in zip(middle, across, (0, 1, 0))]
                        outline = [[away[0] + x, away[1] + y] for x, y in ((-1.5, -1), (1.5, -1), (1.5, 1), (-1.5, 1))]
                        tool = {'family': 'extrusion', 'extent': extents[index % 2], 'geometry': {'direction': direction, 'profile': {
                            'origin': origin, 'normal': normal, 'x_direction': across, 'loops': [{'closed': True, 'points': outline}]}}}
                        operation, volume = ('cut', whole - exact) if start < 0 else ('intersect', exact)
                        with self.subTest(operation=operation, normal=normal, direction=direction, start=start, away=away):
                            plan = compile_edit(CONTEXT, next_revision(plate), {'kind': 'body', 'operation': operation, 'target_body': 'body-main', 'tool': tool})
                            self.assertAlmostEqual(build(plan).Volume(), volume, delta=1e-6)

    def test_through_all_is_refused_along_the_plane_of_the_profile(self):
        base = next_revision(compile_edit(CONTEXT, empty_revision(), box_create()))
        def cut(degrees, extent={'mode': 'through_all'}):
            rise = {'parameter': 'rise', 'value': math.sin(math.radians(degrees))}
            tool = {'family': 'extrusion', 'geometry': {'direction': [math.cos(math.radians(degrees)), 0, rise], 'profile': square_profile(2)}, 'extent': extent}
            tool['geometry']['profile']['origin'] = [0, 4, 0]
            return compile_edit(CONTEXT, base, {'kind': 'body', 'operation': 'cut', 'target_body': 'body-main', 'tool': tool})
        plan = cut(.11)
        self.assertLess(build(plan).Volume(), 500)
        for degrees in (0, .09, -.09):
            with self.assertRaisesRegex(EditError, 'tool.geometry.direction must leave the plane of the profile by at least 0.1 degrees for through_all'):
                cut(degrees)
            updated = compile_edit(CONTEXT, next_revision(plan), {'kind': 'body', 'operation': 'update_parameters', 'values': {'rise': math.sin(math.radians(degrees))}})
            with self.assertRaisesRegex(Exception, '(direction must leave|direction lies in) the profile plane'):
                build(updated)
        # The other extents say how far they go.
        self.assertAlmostEqual(500 - build(cut(.09, {'mode': 'depth', 'depth': 5})).Volume(), 2 * 2 * 5 * math.sin(math.radians(.09)), places=9)
        with self.assertRaisesRegex(EditError, 'tool.geometry.direction must leave the plane of the profile$'):
            cut(0, {'mode': 'depth', 'depth': 5})

    def test_a_radius_below_zero_by_rounding_is_on_the_axis_and_a_profile_across_it_is_refused(self):
        def turned(loop):
            geometry = {'profile': {'loops': [{'closed': True, **loop}]}, 'origin': [3, 4, 5], 'axis': [0, 0, 1]}
            return compile_edit(CONTEXT, empty_revision(), {'kind': 'body', 'operation': 'create', 'tool': {
                'family': 'revolution', 'geometry': geometry, 'angle_degrees': 360}})
        shaft = [[-4e-16, 0], [2, 0], [2, 7], [-1e-15, 7]]
        self.assertAlmostEqual(build(turned({'points': shaft}), step=True).Volume(), 28 * math.pi, places=7)
        lines = [{'kind': 'line', 'start': a, 'end': b} for a, b in zip(shaft, shaft[1:] + shaft[:1])]
        self.assertAlmostEqual(build(turned({'segments': lines})).Volume(), 28 * math.pi, places=7)
        ball = [{'kind': 'arc', 'start': [-3e-16, -2], 'mid': [2, 0], 'end': [-3e-16, 2]},
                {'kind': 'line', 'start': [-3e-16, 2], 'end': [-3e-16, -2]}]
        self.assertAlmostEqual(build(turned({'segments': ball})).Volume(), 32 * math.pi / 3, places=7)
        # A circle about (1, 0) with radius 1.5: this arc's three points lie at
        # positive radii and the arc between them does not.
        a, b, c = [[1 + 1.5 * math.cos(math.radians(t)), 1.5 * math.sin(math.radians(t))] for t in (100, 125, 250)]
        d, e, f = [[1 + 1.5 * math.cos(math.radians(t)), 1.5 * math.sin(math.radians(t))] for t in (-100, 0, 100)]
        for loop in ({'points': [[-1e-3, 0], [2, 0], [2, 7]]},
                     {'segments': [{'kind': 'arc', 'start': a, 'mid': b, 'end': c}, {'kind': 'line', 'start': c, 'end': a}]}):
            with self.assertRaises(EditError) as caught:
                turned(loop)
            self.assertEqual((caught.exception.code, str(caught.exception)),
                             ('INVALID_PROFILE', 'operation 0: create: tool.geometry.profile.loops[0] must not cross the axis: '
                              'the first coordinate of its points or segments is a radius'))
        turned({'segments': [{'kind': 'arc', 'start': d, 'mid': e, 'end': f}, {'kind': 'line', 'start': f, 'end': d}]})

    def test_sphere_and_cone_apex_realizations_are_native_solids(self):
        sphere = compile_edit(CONTEXT, empty_revision(), {'kind': 'body', 'operation': 'create',
                              'tool': {'family': 'sphere', 'geometry': {'center': [1, 2, 3], 'radius': 2}}})
        self.assertAlmostEqual(build(sphere).Volume(), 32 * math.pi / 3, places=7)
        cone = compile_edit(CONTEXT, empty_revision(), {'kind': 'body', 'operation': 'create',
                            'tool': {'family': 'cone', 'geometry': {'origin': [0, 0, 0], 'axis': [0, 0, 1], 'radius': 0, 'slope': 1},
                                     'extent': {'mode': 'bounded', 'interval': [0, 3]}}})
        self.assertAlmostEqual(build(cone, step=True).Volume(), 9 * math.pi, places=7)

    def test_program_replace_keeps_complete_python_and_explicit_body_bindings(self):
        program = '"""Portable design source."""\nfrom __future__ import annotations\nimport cadquery as cq\nfirst = cq.Solid.makeBox(1,2,3)\nsecond = cq.Solid.makeSphere(1, (10,0,0), angleDegrees1=-90, angleDegrees2=90)\nresult = cq.Compound.makeCompound([first, second])\n'
        plan = compile_edit(CONTEXT, empty_revision(),
                            {'kind': 'body', 'operation': 'program_replace', 'program': program,
                             'body_ids': ['part-a', 'part-b'], 'body_bindings': {'part-a': 'first', 'part-b': 'second'}})
        shape = build(plan, step=True)
        self.assertEqual(len(shape.Solids()), 2)
        self.assertAlmostEqual(shape.Volume(), 6 + 4 * math.pi / 3, places=7)
        self.assertIn('second = cq.Solid.makeSphere', plan['script'])
        self.assertNotIn('source.brep', plan['script'])
        with self.assertRaises(EditError):
            compile_edit(CONTEXT, empty_revision(), {'kind': 'body', 'operation': 'program_replace', 'program': program,
                                                     'body_ids': ['part-a', 'part-b']})

    def test_a_program_is_cut_where_python_starts_a_line(self):
        cube, future = 'import cadquery as cq\nresult = cq.Workplane().box(2, 3, len(__doc__))\n', 'from __future__ import annotations\n'
        documented = '"""Two\nlines%s and more\nof them"""\n'
        programs = {f'U+{ord(mark):04X}': documented % mark + f'# a{mark}b\n' + future + f'note = "{mark}"\n{mark if mark in "\f" else ""}' + cube
                    for mark in '\v\f\x1c\x1d\x1e\x85\u2028\u2029'}
        plain = documented % '' + future + cube
        programs.update({
            'CRLF': plain.replace('\n', '\r\n'), 'CR': plain.replace('\n', '\r'), 'mixed ends': '"""a\r\nb\rc\nd"""\r' + future + cube,
            'encoding': '#!/usr/bin/env python\n# -*- coding: latin-1 -*-\n"""d\xe9"""\n' + future + cube,
            'tabs': '"""doc"""\n' + future + 'if True:\n\timport cadquery as cq\n\tresult = cq.Workplane().box(2, 3, len(__doc__))\n',
            'decorator': '"""doc"""\nimport functools\n@functools.cache\ndef size():\n    return len(__doc__)\n' + cube,
            'statement after the docstring': '"""doc"""; sizes = (2,\n  3)\n' + cube, 'statement after an import': '"""doc"""\n' + future.strip() + '; sizes = (2,\n  3)\n' + cube,
            'continued line': '"""doc"""; \\\nimport cadquery\n' + cube, 'no final line end': plain.rstrip()})
        replace = {'kind': 'body', 'operation': 'program_replace'}
        pin = {'kind': 'body', 'operation': 'fuse', 'target_body': 'body-main', 'tool': {'family': 'box', 'geometry': {
            'origin': [0, 0, 0], 'size': [1, 1, {'parameter': 'height', 'value': 40}]}}}
        for name, program in programs.items():
            with self.subTest(name):
                depth = len(ast.get_docstring(ast.parse(program), clean=False))
                plan = compile_edit(CONTEXT, empty_revision(), {**replace, 'program': program})
                self.assertAlmostEqual(build(plan).Volume(), 6 * depth, places=7)
                plan = compile_edit(CONTEXT, next_revision(plan), pin)
                plan = compile_edit(CONTEXT, next_revision(plan), {'kind': 'body', 'operation': 'update_parameters', 'values': {'height': 50}})
                self.assertAlmostEqual(build(plan).Volume(), 6 * depth + 50 - depth / 2, places=7)
                # A build error is told in the lines of the program, which LAD's own do not count for.
                failing = program.rstrip() + '\nresult = None + 1\n'
                last = failing.replace('\r\n', '\n').replace('\r', '\n').count('\n')
                plan = compile_edit(CONTEXT, empty_revision(), {**replace, 'program': failing})
                for script, line in ((failing, lambda number: number), (plan['script'], lambda number: plan['program_lines'][number - 1])):
                    with self.assertRaisesRegex(worker.ModelError, r'at line \d+: TypeError') as caught:
                        build({'script': script})
                    self.assertEqual(line(int(re.search(r'at line (\d+)', str(caught.exception))[1])), last)
        for program, place in (('"""doc"""\nx = 1\nreturn x\n', 'line 3'), ('x = 1\f\ny = (\n', 'line 2'), ('x = 1\0\n', 'the file')):
            with self.assertRaisesRegex(EditError, f'programPath: {place} is not valid Python: '):
                compile_edit(CONTEXT, empty_revision(), {**replace, 'program': program})

    @staticmethod
    def drilled():
        """A box, `width` x 3 x 4, with a hole of the radius `bore` through it."""
        width, bore = {'parameter': 'width', 'value': 2, 'min': 1, 'max': 5}, {'parameter': 'bore', 'value': .25}
        return compile_edit(CONTEXT, empty_revision(), {'operation': 'group', 'edits': [
            box_create(tool={'family': 'box', 'geometry': {'size': [width, 3, 4]}}),
            {'kind': 'body', 'operation': 'cut', 'target_body': 'body-main', 'tool': {
                'family': 'cylinder', 'geometry': {'origin': [.5, 1.5, 0], 'axis': [0, 0, 1], 'radius': bore}, 'extent': {'mode': 'through_all'}}}]})

    def test_a_program_replaced_by_an_edited_copy_of_itself_has_one_header_and_takes_more_edits(self):
        plan = self.drilled()
        program, start, note = plan['script'], '_lad_recon_bodies = {}\n', '# Wider for the new bearing\n'
        header = program[:program.index(start)]
        values = "_lad_recon_parameters = {'width': 2.0, 'bore': 0.25}\n"
        helper = header[header.index('def _lad_recon_shape'):header.index('def _lad_recon_one')]
        wide = program.replace("'width': 2.0", "'width': 3")
        copies = {
            'unedited': (program, 2, ''),
            'other value': (wide, 3, ''),
            'values on several lines': (program.replace(values, "_lad_recon_parameters = {\n    " + note + "    'width': 3,\n    'bore': .25,\n}\n"), 3, note),
            'values left out': (program.replace(values, ''), 2, ''),
            'other line ends': (wide.replace('\n', '\r\n'), 3, ''),
            'below a docstring': ('"""A\x0cplate."""\nfrom __future__ import annotations\n' + wide, 3, '"""A\x0cplate."""\nfrom __future__ import annotations\n'),
            'below own code': ('import json\nSIZES = json.loads("[1, 2]")\n\n' + wide, 3, 'import json\nSIZES = json.loads("[1, 2]")\n'),
            'around own code': (wide.replace(helper, helper + note + 'NOTE = """\n' + header.splitlines()[0] + '\n"""\n\n'), 3, note + 'NOTE = """\n' + header.splitlines()[0] + '\n"""\n'),
            'an import of its own': (wide.replace('import math\n', 'import math\nimport numpy as np\n'), 3, 'import numpy as np\n'),
            'without its first line': (wide.split('\n', 1)[1], 3, ''),
            'without a helper': (wide.replace(header[header.index('def _lad_recon_box'):header.index('def _lad_recon_torus')], '').replace(
                '_lad_recon_box([0.0, 0.0, 0.0], [1.0, 0.0, 0.0], [0.0, 0.0, 1.0], [', "(lambda size: cq.Solid.makeBox(*size))(["), 3, ''),
            'twice': (header + program, 2, ''),
            'a remark in a helper': (wide.replace(helper, helper.replace('\n', '\n    ' + note, 1)), 3, '    ' + note),
            'own code at the end': (wide + 'result = cq.Workplane().add(result.toCompound()).union(cq.Workplane().box(1, 1, 1, centered=False)).val()\n', 3, 'centered=False)).val()\n'),
        }
        replace = {'kind': 'body', 'operation': 'program_replace'}
        volume = lambda width: 12 * width - math.pi / 4
        for name, (copied, width, own) in copies.items():
            with self.subTest(name):
                if name != 'values left out':
                    self.assertAlmostEqual(build({'script': copied}).Volume(), volume(width), places=7)
                replaced = compile_edit(CONTEXT, next_revision(plan), {**replace, 'program': copied})
                self.assertIn(own, replaced['script'])
                self.assertEqual(replaced['state']['parameter_bindings']['width'], {**plan['state']['parameter_bindings']['width'], 'value': width})
                # In the same task, and in another one that knows only the saved program.
                saved = compile_edit(CONTEXT, empty_revision(), {**replace, 'program': json.loads(json.dumps(replaced['script']))})
                for made in (replaced, saved):
                    self.assertAlmostEqual(build(made).Volume(), volume(width), places=7)
                    self.assertEqual(replaced_names(made['authored_program']), [])
                    self.one_header(made['script'])
                    pin = {'family': 'box', 'geometry': {'origin': [0, 0, 4], 'size': [1, 1, {'parameter': 'width'}]}}
                    made = compile_edit(CONTEXT, next_revision(made), {'kind': 'body', 'operation': 'fuse', 'target_body': 'body-main', 'tool': pin})
                    made = compile_edit(CONTEXT, next_revision(made), {'kind': 'body', 'operation': 'update_parameters', 'values': {'width': 4}})
                    again = compile_edit(CONTEXT, next_revision(made), {**replace, 'program': made['script']})
                    self.assertAlmostEqual(build(again).Volume(), volume(4) + 4, places=7)
                    self.one_header(again['script'])
                    # An unedited copy of such a program is the same program.
                    self.assertEqual(compile_edit(CONTEXT, next_revision(again), {**replace, 'program': again['script']})['script'], again['script'])

    def one_header(self, script):
        self.assertEqual(len(re.findall('^# LAD complete reconstruction program', re.sub('NOTE = """.*?"""', '', script, flags=re.S), re.M)), 1)
        self.assertEqual(len(re.findall('^_lad_recon_parameters =', script, re.M)), 1)

    def test_a_copied_header_that_cannot_be_followed_is_refused_or_found(self):
        plan, replace = self.drilled(), {'kind': 'body', 'operation': 'program_replace'}
        program, values = plan['script'], "{'width': 2.0, 'bore': 0.25}"
        header = program[:program.index('_lad_recon_bodies = {}\n')]
        fixed = next_revision(plan)
        fixed['state']['parameter_bindings']['bore']['fixed'] = True
        for revision, copied, expected in [
                (plan, program.replace("'width': 2.0", "'width': 6"), "line 4: _lad_recon_parameters['width']: the value 6 of the parameter 'width' must be at least its min 1 and at most its max 5"),
                (plan, program.replace("'width': 2.0", "'width': '2'"), "line 4: _lad_recon_parameters['width'] must be a number"),
                (plan, program.replace("'width': 2.0", "'width': 25.4/2"), 'line 4: _lad_recon_parameters must be a dictionary with the name and number of each parameter, and alone on its lines'),
                (plan, program.replace(values, values + '; size = 5'), 'line 4: _lad_recon_parameters must be a dictionary'),
                (plan, header.replace('2.0', '3.0') + program, f"line {header.count(chr(10)) + 4}: _lad_recon_parameters['width'] differs from its value further up; keep one of them"),
                (fixed, program.replace("'bore': 0.25", "'bore': 0.5"), "line 4: _lad_recon_parameters['bore'] cannot change, because the parameter is fixed")]:
            with self.subTest(expected=expected):
                with self.assertRaises(EditError) as caught:
                    compile_edit(CONTEXT, next_revision(revision) if revision is plan else revision, {**replace, 'program': copied})
                self.assertIn(f'programPath: {expected}', str(caught.exception))
        self.assertAlmostEqual(build(compile_edit(CONTEXT, fixed, {**replace, 'program': program})).Volume(), 24 - math.pi / 4, places=7)
        # A helper that the copy changes is used, and the audit of its program finds it.
        changed = compile_edit(CONTEXT, next_revision(plan), {**replace, 'program': program.replace('makeBox(*size)', 'makeBox(size[0], 1, 4)')})
        self.assertAlmostEqual(build(changed).Volume(), 8, places=7)
        self.assertEqual(replaced_names(changed['authored_program']), ['_lad_recon_box'])

    def test_a_replacing_program_has_only_the_parameters_that_it_reads(self):
        plan, replace = self.drilled(), {'kind': 'body', 'operation': 'program_replace'}
        def left(program, revision=plan):
            made = compile_edit(CONTEXT, next_revision(revision), {**replace, 'program': program})
            build(made)
            return made, set(made['state']['parameter_bindings'])
        made, names = left('import cadquery as cq\nresult = cq.Workplane().box(1, 2, 3)\n')
        self.assertEqual(names, set())
        with self.assertRaisesRegex(EditError, 'values.width is not a parameter of the program, which has: none'):
            compile_edit(CONTEXT, next_revision(made), {'kind': 'body', 'operation': 'update_parameters', 'values': {'width': 3}})
        self.assertEqual(left("import cadquery as cq\nresult = cq.Workplane().box(1, 2, _lad_recon_parameters['width'])\n")[1], {'width'})
        self.assertEqual(left(plan['script'].replace("_lad_recon_parameters['bore']", '.3').replace(", 'bore': 0.25", ''))[1], {'width'})
        datum = compile_edit(CONTEXT, next_revision(plan), {'kind': 'construction', 'operation': 'add', 'construction_id': 'rim', 'tool': {
            'family': 'circle', 'geometry': {'center': [0, 0, 0], 'normal': [0, 0, 1], 'radius': {'parameter': 'bore'}}}})
        self.assertEqual(left('import cadquery as cq\nresult = cq.Workplane().box(1, 2, 3)\n', datum)[1], {'bore'})
        # The copy lost the hole, but nobody took its radius out of the header.
        cut = plan['script'].index('\n# operation 1: cut')
        made, names = left(plan['script'][:cut] + '\nresult = _lad_recon_result(_lad_recon_bodies)\n')
        self.assertEqual(names, {'width'})
        with self.assertRaisesRegex(EditError, 'values.bore is not a parameter of the program, which has: width'):
            compile_edit(CONTEXT, next_revision(made), {'kind': 'body', 'operation': 'update_parameters', 'values': {'bore': .5}})
        made = compile_edit(CONTEXT, next_revision(made), {'kind': 'body', 'operation': 'update_parameters', 'values': {'width': 3}})
        self.assertAlmostEqual(build(made).Volume(), 3 * 3 * 4, places=7)
        # Which ones this reads does not show, so all stay.
        made, names = left(plan['script'] + 'width, bore = _lad_recon_parameters.values()\nresult = cq.Workplane().box(width, 1, bore)\n')
        self.assertEqual(names, {'width', 'bore'})
        self.assertAlmostEqual(build(made).Volume(), .5, places=7)

    def test_a_replacing_program_has_only_the_features_that_it_builds(self):
        replace, plain = {'kind': 'body', 'operation': 'program_replace'}, 'import cadquery as cq\nresult = cq.Workplane().box(1, 2, 3)\n'
        hole = {'family': 'cylinder', 'geometry': {'origin': [.5, 1.5, 0], 'axis': [0, 0, 1], 'radius': {'parameter': 'bore', 'value': .25}}, 'extent': {'mode': 'through_all'}}
        plan = compile_edit(CONTEXT, empty_revision(), box_create(feature_id='base', tool={'family': 'box', 'geometry': {'size': [2, 3, 4]}}))
        plan = compile_edit(CONTEXT, next_revision(plan), {'kind': 'body', 'operation': 'cut', 'target_body': 'body-main', 'feature_id': 'hole', 'tool': hole})
        script, features = plan['script'], plan['state']['features']
        cut = script[script.index('\n# operation 0: cut'):script.rindex('result = ')]
        def left(program, revision=plan, **edit):
            made = compile_edit(CONTEXT, next_revision(revision), {**replace, 'program': program, **edit})
            return made, made['state']['features']
        self.assertEqual(left(plain)[1], {})
        self.assertEqual(left(script)[1], features)
        self.assertEqual(left(script.replace("'bore': 0.25", "'bore': 0.5"))[1], features, 'It refers to the parameter, whatever its value')
        self.assertEqual(left(script.replace(cut, cut.replace('\n', '  # Checked\n')))[1], features)
        self.assertEqual(left(script.replace(cut, ''))[1], {'base': features['base']})
        self.assertEqual(left(script.replace(cut, cut.replace('\n', '\n# ')))[1], {'base': features['base']})
        # The hole is elsewhere now, so its record no longer describes it.
        made, moved = left(script.replace('[0.5, 1.5, 0.0]', '[1.0, 1.5, 0.0]'))
        self.assertEqual(moved, {'base': features['base'], 'hole': {**features['hole'], 'realization': None}})
        self.assertEqual(left(made['script'], made)[1], moved)
        self.assertEqual(left(script, body_ids=['lid'], body_bindings={'lid': 'result'})[1], {})
        # A name that is gone can be given again, and one that is not cannot.
        slot = {'kind': 'body', 'operation': 'fuse', 'target_body': 'body-main', 'tool': {'family': 'box', 'geometry': {'origin': [0, 0, 4], 'size': [1, 1, 1]}}}
        again = compile_edit(CONTEXT, next_revision(left(script.replace(cut, ''))[0]), {**slot, 'feature_id': 'hole'})
        self.assertEqual(again['state']['features']['hole']['operation'], 'fuse')
        self.assertAlmostEqual(build(again).Volume(), 25, places=7)
        for name in ('base', 'hole'):
            with self.assertRaisesRegex(EditError, f"feature_id '{name}' exists already"):
                compile_edit(CONTEXT, next_revision(made), {**slot, 'feature_id': name})

    def test_a_copy_of_a_program_with_several_bodies_keeps_them(self):
        pin = {'kind': 'body', 'operation': 'create', 'target_body': 'pin', 'tool': {
            'family': 'cylinder', 'geometry': {'origin': [40, 0, 0], 'axis': [0, 0, 1], 'radius': 1}, 'extent': {'mode': 'depth', 'depth': 7}}}
        plan = compile_edit(CONTEXT, empty_revision(), {'operation': 'group', 'edits': [box_create(body_id='plate'), pin]})
        replace = {'kind': 'body', 'operation': 'program_replace', 'body_ids': ['plate', 'pin']}
        for _ in range(2):
            plan = compile_edit(CONTEXT, next_revision(plan), {**replace, 'program': plan['script'].replace('10.0, 10.0, 5.0', '10.0, 10.0, 6.0')})
            self.assertEqual([round(solid.Volume(), 7) for solid in build(plan).Solids()], [600, round(7 * math.pi, 7)])
        lid = {'kind': 'body', 'operation': 'fuse', 'target_body': 'pin', 'tool': {'family': 'sphere', 'geometry': {'center': [40, 0, 0], 'radius': 1}}}
        plan = compile_edit(CONTEXT, next_revision(plan), lid)
        self.assertEqual([round(solid.Volume(), 7) for solid in build(plan).Solids()], [600, round((7 + 2 / 3) * math.pi, 7)])
        with self.assertRaisesRegex(EditError, 'body_bindings is missing'):
            compile_edit(CONTEXT, next_revision(plan), {**replace, 'program': 'import cadquery as cq\nresult = cq.Workplane().box(1, 2, 3)\n'})

    def test_compile_does_not_execute_and_parameter_ids_are_quoted_data(self):
        key = "radius']; raise RuntimeError('injected') #"
        edit = {'kind': 'body', 'operation': 'create',
                'tool': {'family': 'sphere', 'geometry': {'center': [0, 0, 0], 'radius': {'parameter': key, 'value': 2}}}}
        with mock.patch('builtins.exec', side_effect=AssertionError('compiler executed candidate code')):
            plan = compile_edit(CONTEXT, empty_revision(), edit)
        self.assertAlmostEqual(build(plan).Volume(), 32 * math.pi / 3, places=7)
        plan = compile_edit(CONTEXT, empty_revision(), {'kind': 'body', 'operation': 'program_replace',
                                                       'program': "raise RuntimeError('only worker may run this')\nresult = None"})
        with self.assertRaisesRegex(worker.ModelError, 'only worker may run this'):
            build(plan)

    def test_control_characters_cannot_escape_generated_operation_comments(self):
        for identity in ('body\nraise RuntimeError("injected")\n#', 'body\rreturn', 'body\tmain',
                         'body\x00main', 'body\u2028main', 'body\u200bmain'):
            with self.subTest(identity=repr(identity)):
                with self.assertRaises(EditError) as caught:
                    compile_edit(CONTEXT, empty_revision(), box_create(body_id=identity))
                self.assertEqual(caught.exception.code, 'INVALID_EDIT')
        edit = {'kind': 'body', 'operation': 'create', 'tool': {'family': 'sphere',
                'geometry': {'center': [0, 0, 0], 'radius': {'parameter': 'radius\n#', 'value': 2}}}}
        with self.assertRaises(EditError):
            compile_edit(CONTEXT, empty_revision(), edit)

    def test_ordinary_edit_omission_cannot_disable_existing_active_invariants(self):
        invariant = {'id': 'preserve-axis', 'kind': 'cylinder', 'axis': [0, 0, 1], 'radius': 2}
        base = empty_revision(active_invariants=[invariant], constraints=[{'id': 'fixed-width', 'kind': 'fixed', 'value': 10}])
        plan = compile_edit(CONTEXT, base, box_create())
        self.assertEqual(plan['active_invariants'], [invariant])
        self.assertEqual(plan['constraints'], base['state']['constraints'])
        edit = box_create(active_invariants=[dict(invariant, radius=1)])
        with self.assertRaises(EditError) as caught:
            compile_edit(CONTEXT, base, edit)
        self.assertEqual(caught.exception.code, 'CONSTRAINT_CONFLICT')

    def test_missing_targets_extents_unsupported_operations_and_source_budget_are_localized(self):
        for edit, code in [({'kind': 'body', 'operation': 'cut', 'target_body': 'missing', 'tool': {}}, 'UNKNOWN_ENTITY'),
                           ({'kind': 'body', 'operation': 'create', 'tool': {'family': 'cylinder', 'geometry': {'origin': [0,0,0], 'axis': [0,0,1], 'radius': 1}}}, 'INSUFFICIENT_EVIDENCE'),
                           ({'kind': 'body', 'operation': 'create', 'tool': {'family': 'mesh', 'geometry': {}}}, 'UNSUPPORTED_OPERATION'),
                           ({'kind': 'body', 'operation': 'program_replace', 'program': 'result = None\n' + '#' * 200001}, 'RESOURCE_LIMIT')]:
            with self.subTest(code=code):
                with self.assertRaises(EditError) as caught:
                    compile_edit(CONTEXT, empty_revision(), edit)
                self.assertEqual(caught.exception.code, code)
                self.assertTrue(str(caught.exception).startswith('operation 0: '), caught.exception)
        with self.assertRaises(EditError) as caught:
            compile_edit({'units': 'inch'}, empty_revision(), box_create())
        self.assertEqual(caught.exception.code, 'UNSUPPORTED_UNITS')

    def test_unrequested_body_split_is_not_named_by_native_enumeration(self):
        first = compile_edit(CONTEXT, empty_revision(), box_create())
        cutter = {'kind': 'body', 'operation': 'cut', 'target_body': 'body-main',
                  'tool': {'family': 'box', 'geometry': {'origin': [4, -1, -1], 'size': [2, 12, 7]}}}
        plan = compile_edit(CONTEXT, next_revision(first), cutter)
        with self.assertRaisesRegex(worker.ModelError, 'automatic split rebinding is unavailable'):
            build(plan)


if __name__ == '__main__':
    unittest.main()
