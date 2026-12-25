"""Compile reversible reconstruction edits into complete ordinary CAD programs.

This module never executes a candidate or imports CadQuery.  The caller runs
``script`` in LAD's normal isolated worker, applies native/STEP validity gates,
then stores the resulting immutable preview.  A complete Python source snapshot
is the construction record.  There is no feature-node graph interpreter or
serialized geometry cache.  Fitted geometry is realized only by explicit typed
append operations; completion and final distance acceptance are separate.
"""
from __future__ import annotations

import ast
import copy
import inspect
import io
import math
import re
import sys

from assembly_motion import MAX_NAME_CHARACTERS, TEXT_FORMATS
from mesh_compare import REQUIREMENT_KEYS, check_requirement, requirement_definitions


VERSION = 'program-edits-1'
_PARAMETER_NAME = '_lad_recon_parameters'
_MARKER = '# LAD complete reconstruction program: program-edits-1'
_AUTHORED = '# Complete caller-authored CAD program'
_MAX_SCRIPT_BYTES = 200_000  # Same complete-source limit as worker.validate_spec.
_POINT, _DIRECTION = 'three numbers [x, y, z]', 'a direction [x, y, z] other than zero'

# The keys that each place in an edit takes, all of them in mesh-api.md. Any other is refused by _only.
_REQUIREMENTS = ('constraints', 'active_invariants', 'completion_obligations')
_GROUP = ('operation', 'edits', *_REQUIREMENTS)
_CONSTRUCTION = ('kind', 'operation', 'construction_id', 'tool', *_REQUIREMENTS)
_OPERATIONS = {name: ('kind', 'operation', *keys, *_REQUIREMENTS) for name, keys in {
    **dict.fromkeys(('create', 'fuse', 'cut', 'intersect'), ('target_body', 'feature_id', 'tool')),
    'fillet': ('target_body', 'feature_id', 'radius', 'edges'),
    'update_parameters': ('values',),
    'program_replace': ('body_ids', 'body_bindings')}.items()}
_EDGE = ('point', 'max_distance', 'adjacent_surfaces')
_PARAMETER = ('parameter', 'value', 'min', 'max', 'fixed')
_REQUIREMENT = ('id', 'kind', 'mandatory', 'name', 'description', 'note')
_EXTENTS = {'bounded': ('interval',), 'depth': ('depth', 'start'), 'observed': (), 'through_all': ('margin',), 'full': ()}
_SEGMENTS = {'line': ('start', 'end'), 'arc': ('start', 'mid', 'end'), 'circle': ('center', 'radius')}
_PROFILE = ('origin', 'normal', 'x_direction', 'loops')
_ROUND = {'cylinder': ('origin', 'axis', 'radius'), 'cone': ('origin', 'axis', 'radius', 'slope'), 'sphere': ('center', 'radius')}
# The geometry of each family, and what a tool says besides it.
_DATUMS = {'plane': ('origin', 'normal', 'x_direction'), 'line': ('origin', 'direction'), 'axis': ('origin', 'direction'),
           'circle': ('center', 'normal', 'radius'), 'profile': _PROFILE, **_ROUND}
_SOLIDS = {'box': ('origin', 'x_direction', 'z_direction', 'size'), **_ROUND,
           'torus': ('center', 'axis', 'major_radius', 'minor_radius'),
           'concentric_spherical_shell': ('center', 'outer_radius', 'inner_radius'),
           'helical_sweep': ('origin', 'axis', 'x_direction', 'pitch', 'handedness', 'phase_degrees', 'profile'),
           'extrusion': ('direction', 'profile'), 'profile': ('direction', *_PROFILE), 'rounded_rectangle_extrusion': ('direction', 'profile'),
           'revolution': ('origin', 'axis', 'x_direction', 'profile')}
_DECISIONS = {**dict.fromkeys(('cylinder', 'cone', 'torus'), ('extent',)), 'concentric_spherical_shell': ('material',),
              **dict.fromkeys(('helical_sweep', 'extrusion', 'profile', 'rounded_rectangle_extrusion'), ('extent', 'loop_roles')),
              'revolution': ('angle_degrees', 'loop_roles')}
# What fits write into a geometry besides, so that a copy of it is taken. An observed extent reads the interval.
_COPIED = {'cone': ('half_angle', 'observed_interval'), 'circle': ('x_direction',),
           **dict.fromkeys(('cylinder', 'helical_sweep', 'extrusion', 'profile'), ('observed_interval',)),
           'rounded_rectangle_extrusion': ('observed_interval', 'dimensions'), 'revolution': ('observed_angle_intervals',)}
_COPIED_LOOP = ('observed', 'inferred_closing_segment', 'inferred_axis_closure')


class EditError(ValueError):
    """What is wrong with an edit. Only the code and the message reach the agent, so the message says it all."""

    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def _fail(code, message):
    raise EditError(code, message)


def _need(name, expected, value=None, code='INVALID_EDIT'):
    """Refuse the value of a key, given by its path in the edit, and say what belongs there."""
    _fail(code, f'{name} is missing; it must be {expected}' if value is None else f'{name} must be {expected}')


def _only(value, prefix, owner, keys, also=()):
    """Refuse a key that does nothing at this place: it was meant to do something, and nothing else would tell.

    `also` are other names of a key and what LAD writes itself. They are taken but not offered.
    """
    for key in value:
        if key not in keys and key not in also:
            key = 'programPath' if key == 'program' else key  # The app replaces the path by the program.
            _fail('INVALID_EDIT', f'{prefix}{key}: {owner} has no "{key}"; it takes ' + ', '.join(keys))


def _identity(value, name, maximum=200):
    if (not isinstance(value, str) or not 1 <= len(value) <= maximum or
            any(not character.isprintable() and character not in TEXT_FORMATS for character in value)):
        _need(name, f'a name of 1 to {maximum} printable characters', value)
    return value


def _plain_number(value, name, expected='a number'):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not abs(value) <= sys.float_info.max:
        _need(name, expected, value)
    return float(value)


def _resolved(value, state):
    if isinstance(value, dict) and set(value) == {'parameter'}:
        return state['parameter_bindings'][value['parameter']]['value']
    return value


def _number(value, name, state, *, positive=False, nonnegative=False):
    expected = 'a positive number' if positive else 'a number of at least 0' if nonnegative else 'a number'
    if isinstance(value, dict):
        _only(value, f'{name}.', 'a parameter', _PARAMETER)
        key = _identity(value.get('parameter'), f'{name}.parameter')
        bindings = state['parameter_bindings']
        if key not in bindings:
            if 'value' not in value:
                _need(f'{name}.value', f'the first value of the new parameter {key!r}', code='UNKNOWN_PARAMETER')
            entry = {'value': _plain_number(value['value'], f'{name}.value', expected), 'requirements': [], 'fixed': value.get('fixed', False)}
            if not isinstance(entry['fixed'], bool):
                _need(f'{name}.fixed', 'true or false', entry['fixed'])
            for bound in ('min', 'max'):
                if bound in value:
                    entry[bound] = _plain_number(value[bound], f'{name}.{bound}')
            bindings[key] = entry
        entry = bindings[key]
        for field in ('value', 'min', 'max', 'fixed'):
            if field in value and value[field] != entry.get(field):
                _fail('STALE_PARAMETER', f'{name}.{field} differs from that of the existing parameter {key!r}; give only its '
                                         'name here, and change its value with update_parameters')
        requirement = 'positive' if positive else 'nonnegative' if nonnegative else 'finite'
        if requirement not in entry['requirements']:
            entry['requirements'].append(requirement)
        _check_parameter(key, entry, name)
        return {'parameter': key}
    result = _plain_number(value, name, expected)
    if positive and result <= 0 or nonnegative and result < 0:
        _need(name, expected, value)
    return result


def _check_parameter(key, entry, name):
    value = _plain_number(entry['value'], name)
    if ('positive' in entry['requirements'] and value <= 0 or
            'nonnegative' in entry['requirements'] and value < 0 or
            'min' in entry and value < entry['min'] or
            'max' in entry and value > entry['max'] or
            'min' in entry and 'max' in entry and entry['min'] > entry['max']):
        limits = [text for text in ('positive', 'nonnegative') if text in entry['requirements']]
        limits += [f'{words} its {bound} {entry[bound]:g}' for bound, words in (('min', 'at least'), ('max', 'at most')) if bound in entry]
        _fail('CONSTRAINT_CONFLICT', f'{name}: the value {value:g} of the parameter {key!r} must be ' + ' and '.join(limits))


def _vector(value, name, state, *, count=3, direction=False):
    expected = _DIRECTION if direction else _POINT if count == 3 else 'two numbers [x, y]'
    if not isinstance(value, (list, tuple)) or len(value) != count:
        _need(name, expected, value)
    result = [_number(v, f'{name}[{index}]', state) for index, v in enumerate(value)]
    if direction and sum(_resolved(v, state)**2 for v in result) <= 1e-24:
        _need(name, expected, value)
    return result


def _frame_check(x, z, state, name, other, default=', by default [1, 0, 0],'):
    x, z = [[_resolved(v, state) for v in vector] for vector in (x, z)]
    cross = [x[1]*z[2]-x[2]*z[1], x[2]*z[0]-x[0]*z[2], x[0]*z[1]-x[1]*z[0]]
    if sum(v*v for v in cross) <= 1e-20 * sum(v*v for v in x) * sum(v*v for v in z):
        _fail('INVALID_EDIT', f'{name}{default} must not be parallel to {other}')


def _keep_revolved_frame(given, profile, origin, axis, x_direction, state, base):
    """Refuse a frame of a revolution's profile that is not the one of the revolution.

    A copied fit repeats that one. Where they differ, either can be what was meant.
    """
    along, x, start = [[_resolved(v, state) for v in vector] for vector in (axis, x_direction, origin)]
    along = [v/math.hypot(*along) for v in along]
    lean = sum(a*b for a, b in zip(along, x))
    x = [a-lean*b for a, b in zip(x, along)]
    x = [v/math.hypot(*x) for v in x]
    normal = [x[1]*along[2]-x[2]*along[1], x[2]*along[0]-x[0]*along[2], x[0]*along[1]-x[1]*along[0]]
    for key, own, repeated in (('origin', start, origin), ('normal', normal, None), ('x_direction', x, x_direction)):
        if key not in given:
            continue
        value = [_resolved(v, state) for v in profile[key]]
        if key != 'origin':
            value = [v/math.hypot(*value) for v in value]
        same = math.dist(value, own) <= (1e-6 if key == 'origin' else 1e-3)  # An agent may round a direction.
        # The value of a parameter can change later.
        if not same or profile[key] != repeated and any(isinstance(v, dict) for v in profile[key]):
            _fail('INVALID_PROFILE', f'{base}.profile.{key} must be left out: the loops of a revolution give the radius towards '
                                     f'{base}.x_direction and the height along {base}.axis, both from {base}.origin; change these instead')


def _py(value):
    """Generate expressions from normalized data, never from caller text."""
    if isinstance(value, dict) and set(value) == {'parameter'}:
        return f'{_PARAMETER_NAME}[{value["parameter"]!r}]'
    if isinstance(value, dict):
        return '{' + ', '.join(f'{k!r}: {_py(v)}' for k, v in value.items()) + '}'
    if isinstance(value, (list, tuple)):
        return '[' + ', '.join(_py(v) for v in value) + ']'
    return repr(value)


def _lad_recon_shape(value, body_id):
    from OCP.TopoDS import TopoDS_Shape
    if isinstance(value, TopoDS_Shape):
        return cq.Shape.cast(value)
    if isinstance(value, cq.Assembly):
        return value.toCompound()
    if isinstance(value, cq.Workplane):
        values = value.vals()
        if not values or any(not isinstance(item, cq.Shape) for item in values):
            raise ValueError(f'[INVALID_BODY] {body_id}: Workplane must contain CAD shapes')
        return values[0] if len(values) == 1 else cq.Compound.makeCompound(values)
    if not isinstance(value, cq.Shape):
        raise ValueError(f'[INVALID_BODY] {body_id}: expected a CadQuery/OCP shape')
    return value


def _lad_recon_one(value, body_id):
    from OCP.TopAbs import TopAbs_COMPOUND, TopAbs_COMPSOLID, TopAbs_SOLID
    from OCP.TopoDS import TopoDS_Iterator
    shape = _lad_recon_shape(value, body_id)
    def only_solids(native):
        if native.ShapeType() == TopAbs_SOLID:
            return True
        if native.ShapeType() not in (TopAbs_COMPOUND, TopAbs_COMPSOLID):
            return False
        children = TopoDS_Iterator(native)
        found = False
        while children.More():
            found = True
            if not only_solids(children.Value()):
                return False
            children.Next()
        return found
    if shape.isNull() or not only_solids(shape.wrapped) or len(shape.Solids()) != 1:
        raise ValueError(f'[INVALID_BODY] {body_id}: operation must produce one closed physical solid; automatic split rebinding is unavailable')
    return shape.Solids()[0]


def _lad_recon_axis(axis):
    vector = cq.Vector(*axis)
    if not all(math.isfinite(v) for v in axis) or vector.Length <= 1e-12:
        raise ValueError('[INVALID_EDIT] Invalid direction after parameter regeneration')
    return vector.normalized()


def _lad_recon_interval(origin, axis, extent, target=None, normal=None):
    mode = extent['mode']
    if mode == 'bounded':
        low, high = extent['interval']
    elif mode == 'depth':
        low = extent.get('start', 0)
        high = low + extent['depth']
    elif mode == 'through_all':
        if target is None:
            raise ValueError('[INVALID_EDIT] through_all requires a target body')
        from OCP.Bnd import Bnd_Box
        from OCP.BRepBndLib import BRepBndLib
        box = Bnd_Box()
        BRepBndLib.AddOptimal_s(target.wrapped, box, False, True)
        x0, y0, z0, x1, y1, z1 = box.Get()
        # Every point of a profile starts in its plane, so its way through the box is measured from there.
        o, a = cq.Vector(*origin), _lad_recon_axis(axis)
        n = a if normal is None else normal
        slope = a.dot(n)
        if abs(slope) < math.sin(math.radians(.1)):
            raise ValueError('[INVALID_PROFILE] For through_all, the direction must leave the profile plane by at least 0.1 degrees')
        heights = [(cq.Vector(x, y, z)-o).dot(n) for x in (x0, x1) for y in (y0, y1) for z in (z0, z1)]
        diagonal = math.sqrt((x1-x0)**2+(y1-y0)**2+(z1-z0)**2)
        margin = extent.get('margin', max(1e-5, diagonal * 1e-5))
        if not math.isfinite(margin) or margin <= 0:
            raise ValueError('[INVALID_EDIT] through_all margin must be positive')
        low, high = sorted((height/slope for height in (min(heights)-margin, max(heights)+margin)))
    else:
        raise ValueError('[UNSUPPORTED_OPERATION] Unsupported finite extent')
    if not all(math.isfinite(v) for v in (low, high)) or high <= low:
        raise ValueError('[INVALID_EDIT] Finite extent is empty or reversed')
    return low, high


def _lad_recon_cylinder(origin, axis, radius, extent, target=None):
    low, high = _lad_recon_interval(origin, axis, extent, target)
    direction = _lad_recon_axis(axis)
    return cq.Solid.makeCylinder(radius, high-low, cq.Vector(*origin)+direction*low, direction)


def _lad_recon_cone(origin, axis, radius, slope, extent, target=None):
    low, high = _lad_recon_interval(origin, axis, extent, target)
    # At the apex the sum is a rounding error, which the kernel refuses.
    r0, r1 = (0. if abs(r) <= 1e-7 else r for r in (radius+slope*low, radius+slope*high))
    if min(r0, r1) < 0 or max(r0, r1) <= 0:
        raise ValueError('[INVALID_EDIT] Cone extent crosses an unsupported nappe/apex')
    direction = _lad_recon_axis(axis)
    return cq.Solid.makeCone(r0, r1, high-low, cq.Vector(*origin)+direction*low, direction)


def _lad_recon_box(origin, x_direction, z_direction, size):
    if min(size) <= 0:
        raise ValueError('[INVALID_EDIT] Box dimensions must remain positive')
    plane = cq.Plane(origin=tuple(origin), xDir=tuple(x_direction), normal=tuple(z_direction))
    return cq.Solid.makeBox(*size).located(plane.location)


def _lad_recon_torus(center, axis, major_radius, minor_radius):
    if (not all(math.isfinite(v) for v in (major_radius, minor_radius)) or
            not 0 < minor_radius < major_radius):
        raise ValueError('[INVALID_EDIT] Ring torus requires 0 < minor radius < major radius')
    return cq.Solid.makeTorus(major_radius, minor_radius, cq.Vector(*center), _lad_recon_axis(axis))


def _lad_recon_spherical_shell(center, outer_radius, inner_radius):
    if (not all(math.isfinite(v) for v in (outer_radius, inner_radius)) or
            not 0 < inner_radius < outer_radius):
        raise ValueError('[INVALID_EDIT] Spherical shell requires 0 < inner radius < outer radius')
    origin = cq.Vector(*center)
    outer = cq.Solid.makeSphere(outer_radius, origin, angleDegrees1=-90, angleDegrees2=90)
    inner = cq.Solid.makeSphere(inner_radius, origin, angleDegrees1=-90, angleDegrees2=90)
    return outer.cut(inner)


def _lad_recon_wire(loop, plane):
    def point(values):
        return plane.toWorldCoords(tuple(values))
    if 'points' in loop:
        return cq.Wire.makePolygon([point(p) for p in loop['points']], close=True)
    edges = []
    for segment in loop['segments']:
        if segment['kind'] == 'circle':
            edges.append(cq.Edge.makeCircle(segment['radius'], point(segment['center']), plane.zDir))
            continue
        a, b = point(segment['start']), point(segment['end'])
        if segment['kind'] == 'line':
            edges.append(cq.Edge.makeLine(a, b))
        else:
            edges.append(cq.Edge.makeThreePointArc(a, point(segment['mid']), b))
    return cq.Wire.assembleEdges(edges)


def _lad_recon_extrude(profile, direction, extent, target=None):
    plane = cq.Plane(origin=tuple(profile['origin']), xDir=tuple(profile['x_direction']), normal=tuple(profile['normal']))
    axis = _lad_recon_axis(direction)
    if abs(axis.dot(plane.zDir)) <= 1e-12:
        raise ValueError('[INVALID_PROFILE] Extrusion direction lies in the profile plane')
    low, high = _lad_recon_interval(profile['origin'], direction, extent, target, plane.zDir)
    wires = [_lad_recon_wire(loop, plane).translate(axis*low) for loop in profile['loops']]
    return cq.Solid.extrudeLinear(wires[0], wires[1:], axis*(high-low))


def _lad_recon_revolve(profile, origin, axis, x_direction, angle):
    if not math.isfinite(angle) or not 0 < angle <= 360:
        raise ValueError('[INVALID_EDIT] Revolution angle must lie in (0,360]')
    direction = _lad_recon_axis(axis)
    # The profile's second axis is the revolution axis only when its first one is perpendicular to it.
    x = _lad_recon_axis(x_direction)
    x = x-direction*x.dot(direction)
    if x.Length <= 1e-10:
        raise ValueError('[INVALID_EDIT] Revolution x_direction must not be parallel to its axis')
    plane = cq.Plane(origin=tuple(origin), xDir=x.toTuple(), normal=x.cross(direction).toTuple())
    wires = [_lad_recon_wire(loop, plane) for loop in profile['loops']]
    start = cq.Vector(*origin)
    return cq.Solid.revolve(wires[0], wires[1:], angle, start, start+direction)


def _lad_recon_helical_sweep(origin, axis, x_direction, pitch, handedness, phase_degrees, profile, extent):
    if extent.get('mode') not in ('bounded', 'depth'):
        raise ValueError('[INVALID_EDIT] Helical sweep requires an explicit finite extent')
    if not math.isfinite(pitch) or pitch <= 0 or not math.isfinite(phase_degrees):
        raise ValueError('[INVALID_EDIT] Helical pitch must remain positive and phase finite')
    if handedness not in ('left', 'right'):
        raise ValueError('[INVALID_EDIT] Helical handedness must be left or right')
    if (profile['origin'] != [0, 0, 0] or profile['normal'] != [0, 0, 1] or
            profile['x_direction'] != [1, 0, 0] or len(profile['loops']) != 1 or
            'points' not in profile['loops'][0] or not profile['loops'][0]['closed']):
        raise ValueError('[INVALID_PROFILE] Helical profile must be one closed polygon in radius/axial-phase coordinates')
    points = profile['loops'][0]['points']
    radial = [p[0] for p in points]
    axial = [p[1] for p in points]
    if (not all(math.isfinite(v) for p in points for v in p) or min(radial) <= 0 or
            max(axial)-min(axial) >= pitch):
        raise ValueError('[INVALID_PROFILE] Helical profile requires positive radii and axial span below one pitch')
    low, high = _lad_recon_interval(origin, axis, extent)
    # Keep the screw phase anchored at the original datum. Translating a
    # zero-based sweep to a nonintegral low coordinate rotates the flank.
    first_turn = (low-max(axial)-pitch)/pitch
    last_turn = (high-min(axial)+pitch)/pitch
    if (not all(math.isfinite(v) for v in (first_turn, last_turn)) or
            math.ceil(last_turn)-math.floor(first_turn) > 128):
        raise ValueError('[RESOURCE_LIMIT] Helical sweep exceeds 128 generated turns including clipping overrun')
    start, stop = math.floor(first_turn)*pitch, math.ceil(last_turn)*pitch
    if not all(math.isfinite(v) for v in (start, stop)) or stop <= start:
        raise ValueError('[INVALID_EDIT] Helical sweep interval is unresolved at the working precision')
    radius = (min(radial)+max(radial))/2
    path = cq.Wire.makeHelix(pitch, stop-start, radius, center=(0, 0, start), lefthand=handedness == 'left')
    plane = cq.Plane(origin=(0, 0, start), xDir=(1, 0, 0), normal=(0, -1, 0))
    wire = cq.Wire.makePolygon([plane.toWorldCoords(tuple(p)) for p in points], close=True)
    swept = cq.Solid.sweep(wire, [], path, makeSolid=True, isFrenet=True)
    bound = max(radial)+pitch+high-low
    slab = cq.Solid.makeBox(2*bound, 2*bound, high-low, (-bound, -bound, low))
    result = swept.intersect(slab)
    if phase_degrees:
        result = result.rotate((0, 0, 0), (0, 0, 1), phase_degrees)
    frame = cq.Plane(origin=tuple(origin), xDir=tuple(x_direction), normal=_lad_recon_axis(axis).toTuple())
    result = result.located(frame.location)
    # Rebuild coherent curve/pcurve parameterizations after the native pipe
    # and trim operations. No edge tolerance is manually enlarged.
    from OCP.BRepLib import BRepLib
    BRepLib.SameParameter_s(result.wrapped, 1e-7, True)
    return result


def _lad_recon_fillet(shape, radius, anchors, body_id):
    solid = _lad_recon_one(shape, body_id)
    edges, chosen = solid.Edges(), []
    for anchor in anchors:
        point = cq.Vertex.makeVertex(*anchor['point'])
        candidates = []
        for edge in edges:
            if edge.distance(point) > anchor['max_distance']:
                continue
            required = anchor.get('adjacent_surfaces')
            if required:
                actual = sorted(face.geomType().lower() for face in solid.Faces()
                                if any(edge.isSame(fe) for fe in face.Edges()))
                if actual != sorted(required):
                    continue
            candidates.append(edge)
        if len(candidates) != 1:
            raise ValueError('[AMBIGUOUS_REBIND] Fillet anchor must resolve exactly one edge; refine location/adjacency')
        if not any(candidates[0].isSame(edge) for edge in chosen):
            chosen.append(candidates[0])
    return solid.fillet(radius, chosen)


def _lad_recon_result(bodies):
    assembly = cq.Assembly(name='Reconstruction')
    for body_id, shape in bodies.items():
        assembly.add(_lad_recon_one(shape, body_id), name=body_id, metadata={'lad_id': body_id})
    return assembly


_HELPERS = (_lad_recon_shape, _lad_recon_one, _lad_recon_axis, _lad_recon_interval,
            _lad_recon_cylinder, _lad_recon_cone, _lad_recon_box, _lad_recon_torus,
            _lad_recon_spherical_shell, _lad_recon_wire, _lad_recon_extrude,
            _lad_recon_revolve, _lad_recon_helical_sweep, _lad_recon_fillet, _lad_recon_result)


def _header(state):
    values = {key: entry['value'] for key, entry in state['parameter_bindings'].items()}
    return (_MARKER + '\nimport cadquery as cq\nimport math\n' +
            f'{_PARAMETER_NAME} = {values!r}\n\n' +
            '\n\n'.join(inspect.getsource(fn) for fn in _HELPERS) +
            '\n\n_lad_recon_bodies = {}\n')


def _lines(program):
    """The lines as Python numbers them. str.splitlines ends one at a form feed, NEL or U+2028 too."""
    return io.StringIO(program, newline=None).readlines()


def _seed(program, state):
    values = {key: entry['value'] for key, entry in state['parameter_bindings'].items()}
    try:
        tree = ast.parse(program)
    except SyntaxError as error:
        _fail('INVALID_PROGRAM', f"Line {error.lineno} of the revision's program is not valid Python")
    nodes = [node for node in tree.body if isinstance(node, ast.Assign) and
             any(isinstance(target, ast.Name) and target.id == _PARAMETER_NAME for target in node.targets)]
    if len(nodes) != 1:
        _fail('STALE_DEPENDENCY', 'Explicit generated parameter seed is missing or ambiguous')
    node = nodes[0]
    lines = _lines(program)
    lines[node.lineno-1:node.end_lineno] = [f'{_PARAMETER_NAME} = {values!r}\n']
    return ''.join(lines)


def _state(revision):
    raw = revision.get('state', revision)
    ids = raw.get('body_ids')
    if ids is None:
        bodies = raw.get('bodies', [])
        ids = list(bodies) if isinstance(bodies, dict) else [b.get('id') if isinstance(b, dict) else b for b in bodies]
    ids = [_identity(v, 'body ID') for v in ids]
    if len(ids) != len(set(ids)):
        _fail('AMBIGUOUS_ENTITY', 'Base body IDs are duplicated')
    return {'body_ids': ids, 'constructions': copy.deepcopy(raw.get('constructions', {})),
            'parameter_bindings': copy.deepcopy(raw.get('parameter_bindings', {})),
            'constraints': copy.deepcopy(raw.get('constraints', [])),
            'active_invariants': copy.deepcopy(raw.get('active_invariants', [])),
            'completion_obligations': copy.deepcopy(raw.get('completion_obligations', [])),
            'features': copy.deepcopy(raw.get('features', {})),
            'generated_program': bool(raw.get('generated_program', False)),
            'authored_program': raw.get('authored_program')}


def _keep_radii_positive(points, segments, state, name):
    """Refuse a revolution profile that crosses its axis; a radius below zero by rounding alone is zero."""
    circles = [[_resolved(v, state) for v in (*segment['center'], segment['radius'])]
               for segment in segments if segment['kind'] == 'circle']
    rounding = 1e-9 * max([abs(_resolved(v, state)) for p in points for v in p] + [abs(v) for circle in circles for v in circle])
    least = min([_resolved(p[0], state) for p in points] + [x-radius for x, _, radius in circles])
    for segment in segments:
        if segment['kind'] == 'arc':
            (ax, ay), (mx, my), (bx, by) = [[_resolved(v, state) for v in segment[key]] for key in ('start', 'mid', 'end')]
            mx, my, bx, by = mx-ax, my-ay, bx-ax, by-ay
            side = bx*my-by*mx
            if side:
                # The arc's circle, and whether the arc contains its point nearest the axis.
                x = ((bx*bx+by*by)*my-(mx*mx+my*my)*by) / (2*side)
                y = ((mx*mx+my*my)*bx-(bx*bx+by*by)*mx) / (2*side)
                near = x-math.hypot(x, y)
                if (bx*y-by*near) * side > 0:
                    least = min(least, ax+near)
    if least < -rounding:
        _fail('INVALID_PROFILE', f'{name} must not cross the axis: the first coordinate of its points or segments is a radius')
    for point in points:
        if not isinstance(point[0], dict) and point[0] < 0:
            point[0] = 0.0


def _profile(value, state, name, *, radial=False, allow_open=False):
    if not isinstance(value, dict):
        _need(name, 'an object with loops and optionally origin, normal and x_direction', value, 'INVALID_PROFILE')
    result = {'origin': _vector(value.get('origin', [0, 0, 0]), f'{name}.origin', state),
              'normal': _vector(value.get('normal', [0, 0, 1]), f'{name}.normal', state, direction=True),
              'x_direction': _vector(value.get('x_direction', [1, 0, 0]), f'{name}.x_direction', state, direction=True)}
    _frame_check(result['x_direction'], result['normal'], state, f'{name}.x_direction', f'{name}.normal')
    loops = value.get('loops')
    if not isinstance(loops, list) or not 1 <= len(loops) <= 64:
        _need(f'{name}.loops', 'a list with the outline and up to 63 holes', loops, 'INVALID_PROFILE')
    names = [f'{name}.loops[{index}]' for index in range(len(loops))]
    for loop, where in zip(loops, names):
        if not isinstance(loop, dict):
            _need(where, 'an object with closed and points or segments', loop, 'INVALID_PROFILE')
    if not allow_open and len(loops) > 1 and any('role' in loop for loop in loops):
        for loop, where in zip(loops, names):
            if loop.get('role') not in ('outer', 'hole'):
                _need(f'{where}.role', 'outer or hole; tool.loop_roles gives the roles of all loops of a fitted profile in order',
                      loop.get('role'), 'AMBIGUOUS_REBIND')
        if sum(loop['role'] == 'outer' for loop in loops) != 1:
            _fail('AMBIGUOUS_REBIND', f'{name}.loops must have the role outer exactly once')
        loops, names = zip(*sorted(zip(loops, names), key=lambda item: item[0]['role'] != 'outer'))
    result['loops'] = []
    for loop, where in zip(loops, names):
        closed = loop.get('closed')
        if not isinstance(closed, bool) or not allow_open and closed is not True:
            _need(f'{where}.closed', 'true or false' if allow_open else 'true, because an open outline bounds no solid', closed, 'INVALID_PROFILE')
        if 'points' in loop:
            least = 3 if closed else 2
            if not isinstance(loop['points'], list) or not least <= len(loop['points']) <= 1024:
                _need(f'{where}.points', f'a list of {least} to 1024 points [x, y]', loop['points'], 'INVALID_PROFILE')
            points = [_vector(p, f'{where}.points[{index}]', state, count=2) for index, p in enumerate(loop['points'])]
            item = {'closed': closed, 'points': points}
        else:
            segments = loop.get('segments')
            if not isinstance(segments, list) or not 1 <= len(segments) <= 1024:
                _need(f'{where}.segments', 'a list of 1 to 1024 lines and arcs or one circle, unless points gives a polygon', segments, 'INVALID_PROFILE')
            normalized = []
            for index, segment in enumerate(segments):
                part = f'{where}.segments[{index}]'
                if not isinstance(segment, dict):
                    _need(part, 'an object with kind line or arc, start, end and, for an arc, mid, or with kind circle, center and radius', segment, 'INVALID_PROFILE')
                if segment.get('kind') not in ('line', 'arc', 'circle'):
                    _need(f'{part}.kind', 'line, arc or circle', segment.get('kind'), 'UNSUPPORTED_OPERATION')
                kind = segment['kind']
                if kind == 'circle':
                    if len(segments) != 1 or not closed:
                        _fail('INVALID_PROFILE', f'{part} must be alone in a closed loop, because it is a circle')
                    normalized.append({'kind': kind, 'center': _vector(segment.get('center'), f'{part}.center', state, count=2),
                                       'radius': _number(segment.get('radius'), f'{part}.radius', state, positive=True)})
                    continue
                item = {'kind': kind}
                for key in ('start', 'end', *(['mid'] if kind == 'arc' else [])):
                    item[key] = _vector(segment.get(key), f'{part}.{key}', state, count=2)
                normalized.append(item)
            chain = [segment for segment in normalized if segment['kind'] != 'circle']
            following = chain[1:] + (chain[:1] if closed else [])
            for index, (a, b) in enumerate(zip(chain, following)):
                if [_resolved(v, state) for v in a['end']] != [_resolved(v, state) for v in b['start']]:
                    _fail('INVALID_PROFILE', f'{where}.segments[{index}].end must equal the start of segments[{(index+1) % len(chain)}]')
            points = [p for segment in chain for p in (segment['start'], segment['end'], *([segment['mid']] if segment['kind'] == 'arc' else []))]
            item = {'closed': closed, 'segments': normalized}
        if radial:
            _keep_radii_positive(points, item.get('segments', []), state, where)
        if 'role' in loop:
            item['role'] = loop['role']
        result['loops'].append(item)
    return result


def _fit_tool(tool, resolve_fit, families):
    if not isinstance(tool, dict):
        _need('tool', 'an object with family and geometry, or with the fit_candidate to build', tool)
    if 'fit_candidate' not in tool:
        geometry = tool.get('geometry')
        family = tool.get('family', tool.get('realization'))
        if not isinstance(family, str):
            _need('tool.family', 'one of ' + ', '.join(families) + ', unless tool.fit_candidate names a fit', family)
        return family, copy.deepcopy(geometry), None, []
    identity = _identity(tool['fit_candidate'], 'tool.fit_candidate')
    member_id = tool.get('member_id')
    if member_id is not None:
        _identity(member_id, 'tool.member_id')
    if resolve_fit is None:
        _fail('STALE_DEPENDENCY', 'Fit candidate resolver is unavailable')
    candidate = resolve_fit(identity, member_id)
    if not isinstance(candidate, dict):
        _need('tool.fit_candidate', 'the id of a candidate that lad_mesh_fit returned for this reference', identity, 'STALE_DEPENDENCY')
    if 'members' in candidate:
        if candidate.get('id') != identity:
            _fail('STALE_DEPENDENCY', 'Fit resolver returned a different candidate identity')
        members = candidate['members']
        matches = [m for m in members if member_id is None or m.get('id') == member_id]
        if len(matches) != 1:
            _need('tool.member_id', f'the id of one member of {identity}: ' + ', '.join(f'{m.get("id")} ({m.get("family")})' for m in members),
                  member_id, 'AMBIGUOUS_REBIND')
        member = matches[0]
    else:
        member = candidate
        if member_id is not None and member.get('id') != member_id:
            _fail('STALE_DEPENDENCY', 'Fit resolver returned a different member identity')
    family = member.get('family', candidate.get('family'))
    geometry = member.get('geometry')
    if not isinstance(geometry, dict) or not isinstance(family, str):
        _fail('INVALID_EDIT', 'Fitted member has no supported geometry')
    provenance = {'fit_candidate': identity, 'member_id': member.get('id'),
                  'evidence_ids': copy.deepcopy(candidate.get('evidence_ids', [])),
                  'dependency_fingerprint': candidate.get('dependency_fingerprint')}
    return family, copy.deepcopy(geometry), provenance, copy.deepcopy(member.get('observed_extent', candidate.get('observed_extent')) or [])


def _objects(value, name):
    """The objects of a list with their names. What else a list may hold is refused where it is read."""
    return [(item, f'{name}[{index}]') for index, item in enumerate(value) if isinstance(item, dict)] if isinstance(value, list) else []


def _check_tool(tool, family, geometry, fitted, families):
    """Refuse what a tool of this family does not take, before its values are read. The geometry of a fit is LAD's own."""
    solid = families is _SOLIDS
    source = ('fit_candidate', 'member_id') if fitted else ('family', 'geometry')
    keys = (*source, *_DECISIONS.get(family, ()), 'realization') if solid else source
    owner = 'a construction' if not solid else f'a fitted {family}' if fitted else family
    _only(tool, 'tool.', owner, keys, () if fitted or 'family' in tool else ('realization',))
    extent = tool.get('extent')
    mode = extent.get('mode') if isinstance(extent, dict) else None
    if isinstance(mode, str) and mode in _EXTENTS:
        _only(extent, 'tool.extent.', mode, ('mode', *_EXTENTS[mode]))
    if fitted:
        return
    base = 'tool.geometry'
    if not isinstance(geometry, dict):
        _need(base, f'an object with the dimensions of the {family}, unless tool.fit_candidate names a fit', geometry)
    form = family
    if solid and family in ('extrusion', 'profile', 'rounded_rectangle_extrusion'):  # Each takes a profile in either way.
        form = 'extrusion' if 'profile' in geometry else 'profile' if 'loops' in geometry else family
    also = ['kind', *_COPIED.get(family, ())]
    if solid and tool.get('family', family) != family:  # A copy of one family's geometry, built as another.
        also += [*_SOLIDS.get(tool['family'], _DATUMS.get(tool['family'], ())), *_COPIED.get(tool['family'], ())]
    if solid and tool.get('extent') is None and family in ('cylinder', 'cone', 'extrusion', 'profile'):
        also.append('height')
    if family == 'revolution' and 'angle_degrees' not in tool:
        also.append('angle_degrees')
    if family in ('line', 'axis') and 'direction' not in geometry:
        also.append('axis')
    _only(geometry, f'{base}.', family, families[form], also)
    profile = geometry
    if 'profile' in families[form] and isinstance(geometry.get('profile'), dict):
        base, profile = f'{base}.profile', geometry['profile']
        # A revolution and a helix have their own frame. Their fits write one into the profile too.
        _only(profile, f'{base}.', 'the profile', ('loops',) if 'axis' in families[form] else _PROFILE, ('kind', *_PROFILE))
    for loop, where in _objects(profile.get('loops'), f'{base}.loops'):
        polygon = 'points' in loop
        _only(loop, f'{where}.', 'a loop with points' if polygon else 'a loop',
              ('closed', 'points', 'role') if polygon else ('closed', 'points', 'segments', 'role'), _COPIED_LOOP)
        for segment, part in _objects(loop.get('segments'), f'{where}.segments'):
            kind = segment.get('kind')
            if isinstance(kind, str) and kind in _SEGMENTS:
                _only(segment, f'{part}.', kind, ('kind', *_SEGMENTS[kind]))


def _extent(tool, geometry, observed, state, *, through_allowed, height=None):
    extent = copy.deepcopy(tool.get('extent'))
    modes = 'bounded, depth, observed or through_all' if through_allowed else 'bounded, depth or observed'
    if extent is None and height is not None:
        extent = {'mode': 'depth', 'depth': height}
    if not isinstance(extent, dict):
        _need('tool.extent', f'an object with the mode {modes}', extent, 'INSUFFICIENT_EVIDENCE')
    mode = extent.get('mode')
    if mode == 'observed':
        interval = observed.get('axial_interval', observed.get('interval')) if isinstance(observed, dict) else observed
        if not isinstance(interval, (list, tuple)) or len(interval) != 2:
            interval = geometry.get('observed_interval')
        if not isinstance(interval, (list, tuple)) or len(interval) != 2:
            _fail('INSUFFICIENT_EVIDENCE', 'tool.extent.mode must be bounded or depth, because no observed interval of this tool is known')
        extent = {'mode': 'bounded', 'interval': interval}
        mode = 'bounded'
    if mode == 'bounded':
        name, expected = 'tool.extent.interval', 'two increasing coordinates along the axis'
        interval = extent.get('interval')
        if not isinstance(interval, (list, tuple)) or len(interval) != 2:
            _need(name, expected, interval)
        values = [_number(v, f'{name}[{index}]', state) for index, v in enumerate(interval)]
        if _resolved(values[1], state) <= _resolved(values[0], state):
            _need(name, expected, interval)
        return {'mode': 'bounded', 'interval': values}
    if mode == 'depth':
        return {'mode': 'depth', 'start': _number(extent.get('start', 0), 'tool.extent.start', state),
                'depth': _number(extent.get('depth'), 'tool.extent.depth', state, positive=True)}
    if mode == 'through_all' and through_allowed:
        result = {'mode': 'through_all'}
        if 'margin' in extent:
            result['margin'] = _number(extent['margin'], 'tool.extent.margin', state, positive=True)
        return result
    _need('tool.extent.mode', modes + ('; through_all needs a body to cut or intersect and is not for a helical_sweep' if mode == 'through_all' else ''),
          mode, 'INVALID_EDIT' if mode == 'through_all' else 'UNSUPPORTED_OPERATION')


def _operand(tool, state, resolve_fit, target, operation):
    family, geometry, provenance, observed = _fit_tool(tool, resolve_fit, _SOLIDS)
    if not isinstance(tool.get('realization', family), str):
        _need('tool.realization', 'one of ' + ', '.join(_SOLIDS), tool['realization'])
    family = tool.get('realization', family).lower()
    if family not in _SOLIDS:
        name = 'tool.realization' if 'realization' in tool else 'tool.family' if provenance is None else 'The family of the fitted member'
        _need(name, 'one of ' + ', '.join(_SOLIDS) + f', not {family}', family, 'UNSUPPORTED_OPERATION')
    _check_tool(tool, family, geometry, provenance is not None, _SOLIDS)
    base = 'tool.geometry' if provenance is None else f'{provenance["fit_candidate"]} geometry'
    if 'loop_roles' in tool:
        profile_geometry = geometry.get('profile', geometry)
        loops = profile_geometry.get('loops') if isinstance(profile_geometry, dict) else None
        roles = tool['loop_roles']
        if (not isinstance(loops, list) or not isinstance(roles, list) or len(roles) != len(loops) or
                any(role not in ('outer', 'hole') for role in roles) or roles.count('outer') != 1):
            _need('tool.loop_roles', 'a list with outer once and hole for every other loop, in the order of the loops of the profile',
                  roles, 'INVALID_PROFILE')
        for loop, role in zip(loops, roles):
            if isinstance(loop, dict):
                loop['role'] = role
    target_expr = f'_lad_recon_bodies[{target!r}]' if target else 'None'
    through = operation in ('cut', 'intersect') and target is not None
    vec = lambda key, default=None, direction=False: _vector(geometry.get(key, default), f'{base}.{key}', state, direction=direction)
    num = lambda key, **limits: _number(geometry.get(key), f'{base}.{key}', state, **limits)
    frame = lambda x, z, key: _frame_check(x, z, state, f'{base}.x_direction', f'{base}.{key}')
    extent = None
    if family == 'box':
        args = [vec('origin', [0, 0, 0]), vec('x_direction', [1, 0, 0], True), vec('z_direction', [0, 0, 1], True), vec('size')]
        if any(_resolved(v, state) <= 0 for v in args[-1]):
            _need(f'{base}.size', 'three positive numbers [x, y, z]', args[-1])
        frame(args[1], args[2], 'z_direction')
        expression = '_lad_recon_box(' + ', '.join(_py(v) for v in args) + ')'
    elif family in ('cylinder', 'cone'):
        origin, axis = vec('origin'), vec('axis', direction=True)
        radius = num('radius', positive=family == 'cylinder', nonnegative=family == 'cone')
        extent = _extent(tool, geometry, observed, state, through_allowed=through, height=geometry.get('height'))
        args = [origin, axis, radius]
        if family == 'cone':
            args.append(num('slope'))
        args.append(extent)
        expression = f'_lad_recon_{family}(' + ', '.join(_py(v) for v in args) + ', ' + target_expr + ')'
    elif family == 'sphere':
        expression = f'cq.Solid.makeSphere({_py(num("radius", positive=True))}, cq.Vector(*{_py(vec("center"))}), angleDegrees1=-90, angleDegrees2=90)'
    elif family == 'torus':
        if tool.get('extent') != {'mode': 'full'}:
            _need('tool.extent', '{"mode":"full"}, which builds the whole ring', tool.get('extent'), 'INSUFFICIENT_EVIDENCE')
        center, axis = vec('center'), vec('axis', direction=True)
        major, minor = num('major_radius', positive=True), num('minor_radius', positive=True)
        if _resolved(minor, state) >= _resolved(major, state):
            _fail('INVALID_EDIT', f'{base}.minor_radius must be below major_radius')
        extent = {'mode': 'full'}
        expression = f'_lad_recon_torus({_py(center)}, {_py(axis)}, {_py(major)}, {_py(minor)})'
    elif family == 'concentric_spherical_shell':
        if tool.get('material') != 'between_surfaces':
            _need('tool.material', 'between_surfaces, which fills the space between the two spheres', tool.get('material'), 'INSUFFICIENT_EVIDENCE')
        center = vec('center')
        outer, inner = num('outer_radius', positive=True), num('inner_radius', positive=True)
        if _resolved(inner, state) >= _resolved(outer, state):
            _fail('INVALID_EDIT', f'{base}.inner_radius must be below outer_radius')
        expression = f'_lad_recon_spherical_shell({_py(center)}, {_py(outer)}, {_py(inner)})'
    elif family == 'helical_sweep':
        extent = _extent(tool, geometry, observed, state, through_allowed=False)
        origin, axis = vec('origin'), vec('axis', direction=True)
        x_direction = vec('x_direction', [1, 0, 0], True)
        frame(x_direction, axis, 'axis')
        pitch = num('pitch', positive=True)
        handedness = geometry.get('handedness')
        if handedness not in ('left', 'right'):
            _need(f'{base}.handedness', 'left or right', handedness)
        phase = _number(geometry.get('phase_degrees', 0), f'{base}.phase_degrees', state)
        profile = _profile(geometry.get('profile'), state, f'{base}.profile', radial=True)
        if ([_resolved(v, state) for v in profile['origin']] != [0, 0, 0] or
                [_resolved(v, state) for v in profile['normal']] != [0, 0, 1] or
                [_resolved(v, state) for v in profile['x_direction']] != [1, 0, 0] or
                len(profile['loops']) != 1 or 'points' not in profile['loops'][0]):
            _fail('INVALID_PROFILE', f'{base}.profile must have one loop with points [radius, axial position] and no origin, normal, x_direction or segments')
        points = [[_resolved(v, state) for v in p] for p in profile['loops'][0]['points']]
        radial, axial = [p[0] for p in points], [p[1] for p in points]
        resolved_pitch = _resolved(pitch, state)
        if min(radial) <= 0 or max(axial)-min(axial) >= resolved_pitch:
            _fail('INVALID_PROFILE', f'{base}.profile.loops[0].points must have positive radii and extend along the axis by less than the pitch')
        if extent['mode'] == 'bounded':
            low, high = [_resolved(v, state) for v in extent['interval']]
        else:
            low = _resolved(extent['start'], state)
            high = low+_resolved(extent['depth'], state)
        first, last = (low-max(axial)-resolved_pitch)/resolved_pitch, (high-min(axial)+resolved_pitch)/resolved_pitch
        if (not all(math.isfinite(v) for v in (first, last)) or math.ceil(last)-math.floor(first) > 128):
            _fail('RESOURCE_LIMIT', 'Helical sweep exceeds 128 generated turns including clipping overrun')
        expression = ('_lad_recon_helical_sweep(' + ', '.join(_py(v) for v in
                      (origin, axis, x_direction, pitch, handedness, phase, profile, extent)) + ')')
    elif family in ('profile', 'extrusion', 'rounded_rectangle_extrusion'):
        whole = 'loops' in geometry and 'profile' not in geometry
        profile = _profile(geometry if whole else geometry.get('profile'), state, base if whole else f'{base}.profile')
        direction = vec('direction', profile['normal'], True)
        extent = _extent(tool, geometry, observed, state, through_allowed=through,
                         height=None if family == 'rounded_rectangle_extrusion' else geometry.get('height'))
        along, normal = [[_resolved(v, state) for v in vector] for vector in (direction, profile['normal'])]
        slope = abs(sum(a*b for a, b in zip(along, normal))) / (math.hypot(*along) * math.hypot(*normal))
        if slope <= 1e-12 or extent['mode'] == 'through_all' and slope < math.sin(math.radians(.1)):
            _fail('INVALID_PROFILE', f'{base}.direction must leave the plane of the profile' +
                  (' by at least 0.1 degrees for through_all' if extent['mode'] == 'through_all' else ''))
        expression = f'_lad_recon_extrude({_py(profile)}, {_py(direction)}, {_py(extent)}, {target_expr})'
    else:  # revolution
        profile = _profile(geometry.get('profile'), state, f'{base}.profile', radial=True)
        angle = tool.get('angle_degrees', geometry.get('angle_degrees'))
        expected = 'the angle to turn, above 0 and at most 360'
        if angle is None:
            _need('tool.angle_degrees', expected, code='INSUFFICIENT_EVIDENCE')
        turned = _number(angle, 'tool.angle_degrees', state, positive=True)
        if _resolved(turned, state) > 360:
            _need('tool.angle_degrees', expected, angle)
        angle = turned
        origin, axis = vec('origin'), vec('axis', direction=True)
        near_x = abs(_resolved(axis[0], state)) > .9*math.hypot(*(_resolved(v, state) for v in axis))
        x_direction = vec('x_direction', [0, 1, 0] if near_x else [1, 0, 0], True)
        _frame_check(x_direction, axis, state, f'{base}.x_direction', f'{base}.axis', default='')
        if provenance is None and tool.get('family', family) == family:  # The profile of a helix has no frame.
            _keep_revolved_frame(geometry['profile'], profile, origin, axis, x_direction, state, base)
        expression = f'_lad_recon_revolve({_py({"loops": profile["loops"]})}, {_py(origin)}, {_py(axis)}, {_py(x_direction)}, {_py(angle)})'
    def bindings_only(value):
        if isinstance(value, dict):
            if 'parameter' in value:
                return {'parameter': value['parameter']}
            return {key: bindings_only(item) for key, item in value.items()}
        if isinstance(value, list):
            return [bindings_only(item) for item in value]
        return value
    realization = {'family': family, 'geometry': bindings_only(geometry), 'extent': extent,
                   'fit': provenance, 'observed_extent': observed,
                   'construction_extent_is_evidence': False}
    if family == 'concentric_spherical_shell':
        realization['material'] = 'between_surfaces'
    return expression, realization


def check_requirement_record(record, name, definitions=()):
    """Refuse an entry of a requirement list that checks less than it says, or that could never be checked."""
    if not isinstance(record, dict):
        if not isinstance(record, str) or record not in definitions:
            _need(name, "an object with id and kind, or the ID of one of the policy's requirement_definitions, which has "
                  + (', '.join(list(definitions)[:32]) or 'no records'), record)
        return
    kind = record.get('kind')
    if isinstance(kind, str) and kind in REQUIREMENT_KEYS:
        also = ('value',) if kind == 'body_count' and 'count' not in record else ('through',) if 'axis' in REQUIREMENT_KEYS[kind] else ()
        _only(record, f'{name}.', kind, (*_REQUIREMENT, *REQUIREMENT_KEYS[kind]), also)
    try:
        check_requirement(record)
    except ValueError as error:
        _fail('INVALID_EDIT', f'{name}.{error}')


def _merge_requirements(state, edit, definitions, prefix=''):
    # Omission never disables an established obligation or invariant.  The
    # initial vocabulary only adds/replaces records by an explicit stable ID.
    for name in _REQUIREMENTS:
        if name not in edit:
            continue
        incoming = edit[name]
        if not isinstance(incoming, list):
            _need(prefix + name, 'a list of requirements', incoming)
        old = state[name]
        for index, record in enumerate(incoming):
            where = f'{prefix}{name}[{index}]'
            if isinstance(record, str):
                identity = _identity(record, where)
                existing = [v for v in old if (v if isinstance(v, str) else v.get('id')) == identity]
                if not existing:
                    check_requirement_record(record, where, definitions)
                    old.append(record)
                continue
            check_requirement_record(record, where, definitions)
            identity = _identity(record.get('id'), f'{where}.id')
            matches = [i for i, value in enumerate(old) if (value if isinstance(value, str) else value.get('id')) == identity]
            if matches and old[matches[0]] != record:
                _fail('CONSTRAINT_CONFLICT', f'{where} differs from the existing requirement {identity!r}, which an edit cannot change')
            if not matches:
                old.append(copy.deepcopy(record))


def _parameters_in(value):
    """The names of the parameters that normalized data refers to."""
    if isinstance(value, dict) and set(value) == {'parameter'}:
        return {value['parameter']}
    inner = value.values() if isinstance(value, dict) else value if isinstance(value, (list, tuple)) else ()
    return {name for item in inner for name in _parameters_in(item)}


def _given_parameters(node, alone, bindings):
    """The values in a program's own dictionary of parameters, which are those that its author wants."""
    where = f'programPath: line {node.lineno}: {_PARAMETER_NAME}'
    try:
        values = ast.literal_eval(node.value) if alone and len(node.targets) == 1 else None
    except (ValueError, TypeError):
        values = None
    if not isinstance(values, dict):
        _need(where, 'a dictionary with the name and number of each parameter, and alone on its lines', node, 'INVALID_PROGRAM')
    for key, value in values.items():
        place = f'{where}[{key!r}]'
        _identity(key, place)
        value = values[key] = _plain_number(value, place)
        binding = bindings.setdefault(key, {'value': value, 'requirements': [], 'fixed': False})
        if binding.get('fixed') and binding['value'] != value:
            _fail('CONSTRAINT_CONFLICT', f'{place} cannot change, because the parameter is fixed')
        binding['value'] = value
        _check_parameter(key, binding, place)
    return values


def _take_header(tree, lines, prefix_end, state):
    """The numbers of a program's lines without those of LAD's header. The parameters of the program become those of the state.

    An edited copy of a revision's program brings a header, or parts of one or of several. Only lines that are exactly
    LAD's are left out, wherever they are. A helper that the author changed stays, for replaced_names to find.
    """
    helpers = {fn.__name__: inspect.getsource(fn).rstrip().split('\n') for fn in _HELPERS}
    spans = [(min(part.lineno for part in (node, *getattr(node, 'decorator_list', ()))), node.end_lineno) for node in tree.body]
    code = {number for first, last in spans for number in range(first, last+1)}
    left_out = {number for number, line in enumerate(lines, 1) if number not in code and line.rstrip() in (_MARKER, _AUTHORED)}
    given, untouched = None, True
    for index, (node, (first, last)) in enumerate(zip(tree.body, spans)):
        text = [line.rstrip() for line in lines[first-1:last]]
        if isinstance(node, ast.Assign) and any(isinstance(target, ast.Name) and target.id == _PARAMETER_NAME for target in node.targets):
            alone = all(other[1] < first or last < other[0] for other in (*spans[:index], *spans[index+1:]))
            values = _given_parameters(node, alone, state['parameter_bindings'])
            for key in values.keys() & (given or {}).keys():
                if values[key] != given[key]:
                    _fail('INVALID_PROGRAM', f'programPath: line {first}: {_PARAMETER_NAME}[{key!r}] differs from its value further up; keep one of them')
            given = {**(given or {}), **values}
            left_out.update(number for number in range(first, last+1) if not lines[number-1].lstrip().startswith('#'))
        elif (isinstance(node, ast.FunctionDef) and text == helpers.get(node.name) or
              # Further down, these would undo what the author's code did.
              untouched and (text == ['_lad_recon_bodies = {}'] or
                             text in (['import cadquery as cq'], ['import math']) and first-1 in left_out)):
            left_out.update(range(first, last+1))
        else:
            untouched = untouched and last <= prefix_end
    for number in sorted(left_out):  # LAD's blank lines
        while number < len(lines) and number+1 not in code and not lines[number].strip():
            number += 1
            left_out.add(number)
    nodes = [*ast.walk(tree)]
    reads = sum(isinstance(node, ast.Name) and node.id == _PARAMETER_NAME and isinstance(node.ctx, ast.Load) for node in nodes)
    named = [node.slice.value for node in nodes if isinstance(node, ast.Subscript) and isinstance(node.slice, ast.Constant) and
             isinstance(node.value, ast.Name) and node.value.id == _PARAMETER_NAME]
    if len(named) == reads:
        given = {*named} if given is None else given.keys() & {*named}
    elif given is None:  # The program reads those of the revision, in a way that does not tell which.
        given = {node.value for node in nodes if isinstance(node, ast.Constant) and isinstance(node.value, str)}
    # Any other parameter would take new values without effect.
    kept = {*given, *_parameters_in(state['constructions'])}
    state['parameter_bindings'] = {key: binding for key, binding in state['parameter_bindings'].items() if key in kept}
    return [number for number in range(1, len(lines)+1) if number not in left_out]


def _label(action, target, feature):
    return f'{action} {target}' + (f' ({feature})' if feature is not None else '')


def _steps(program):
    """The statement that each typed edit left in a program, by its label without the number of the edit."""
    steps = {}
    for node in ast.parse(program).body:
        if isinstance(node, ast.Try):
            for part in ast.walk(node):
                label = isinstance(part, ast.Constant) and isinstance(part.value, str) and re.match(r'operation \d+: ', part.value)
                if label:
                    steps[part.value[label.end():]] = ast.dump(node)
    return steps


def _keep_features(state, before, after):
    """Forget the features that a replacing program does not build. Of one that it builds in another way only the name is known."""
    earlier, later, features = _steps(before), _steps(after), {}
    for identity, feature in state['features'].items():
        label = _label(feature['operation'], feature['body_id'], identity)
        if feature['body_id'] in state['body_ids'] and label in later:
            features[identity] = feature if later[label] == earlier.get(label) else {**feature, 'realization': None}
    state['features'] = features


def replaced_names(program):
    """The names of LAD's own that an authored program uses in other ways than LAD's programs do.

    Those call the helpers, read parameters and hold bodies. After anything else, a later edit could build something else.
    """
    tree = ast.parse(program)
    helpers = {fn.__name__: ast.dump(ast.parse(inspect.getsource(fn)).body[0]) for fn in _HELPERS}
    for node in ast.walk(tree):
        if isinstance(node, ast.FunctionDef) and node.name in helpers and ast.dump(node) == helpers[node.name]:
            node.name, node.body = '', []
        elif isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id in helpers:
            node.func.id = ''
        elif isinstance(node, ast.Subscript) and isinstance(node.ctx, ast.Load) and isinstance(node.value, ast.Name) and node.value.id == _PARAMETER_NAME:
            node.value.id = ''
        elif isinstance(node, ast.Name) and node.id in ('_lad_recon_bodies', '_lad_recon_error'):
            node.id = ''
        elif isinstance(node, ast.ExceptHandler) and node.name == '_lad_recon_error':
            node.name = ''
        elif isinstance(node, ast.Expr) and isinstance(node.value, ast.Constant):
            node.value.value = ''  # A docstring
    return sorted(set(re.findall(r'_lad_recon\w*', ast.dump(tree))))


def _custom_program(program, body_ids, bindings, state):
    """The complete source around an authored program, and for each of its lines the number that the author gave it."""
    if not isinstance(program, str) or not program.strip():
        _need('programPath', 'the path of a file with the complete Python program', code='INVALID_PROGRAM')
    if len(program.encode('utf-8')) > _MAX_SCRIPT_BYTES:
        _fail('RESOURCE_LIMIT', 'Complete source exceeds the worker budget; source was not truncated')
    try:
        compile(program, '<program>', 'exec', dont_inherit=True)  # Finds more than parsing, such as a misplaced return.
        tree = ast.parse(program)
    except SyntaxError as error:
        _fail('INVALID_PROGRAM', f'programPath: {f"line {error.lineno}" if error.lineno else "the file"} is not valid Python: {error.msg}')
    if bindings is None and len(body_ids) == 1:
        bindings = {body_ids[0]: 'result'}
    copied = bindings is None and any(isinstance(node, ast.Name) and node.id == '_lad_recon_bodies' for node in ast.walk(tree))
    if copied:  # A copy of a revision's program holds its bodies by their IDs.
        bindings = {identity: f'_lad_recon_bodies[{identity!r}]' for identity in body_ids}
    if not isinstance(bindings, dict) or set(bindings) != set(body_ids):
        _need('body_bindings', 'an object that gives the Python variable of each body in body_ids: ' + ', '.join(body_ids), bindings,
              'AMBIGUOUS_REBIND' if bindings is None else 'INVALID_EDIT')
    for identity, symbol in bindings.items():
        if not copied and (not isinstance(symbol, str) or not symbol.isidentifier()):
            _need(f'body_bindings.{identity}', 'the name of a Python variable', symbol)
    # Python requires future imports ahead of ordinary imports. Retain their
    # complete original prefix instead of making a valid saved program fail
    # merely because this snapshot adds modeling helpers.
    prefix_end = 0
    for node in tree.body:
        if isinstance(node, ast.Expr) and isinstance(node.value, ast.Constant) and isinstance(node.value.value, str) and prefix_end == 0:
            prefix_end = node.end_lineno
        elif isinstance(node, ast.ImportFrom) and node.module == '__future__' or node.lineno <= prefix_end:
            prefix_end = node.end_lineno
        else:
            break
    lines = _lines(program)
    own = _take_header(tree, lines, prefix_end, state)
    before, after = [number for number in own if number <= prefix_end], [number for number in own if number > prefix_end]
    source = ''.join(lines[number-1] for number in before)
    if source and not source.endswith('\n'):
        source += '\n'
    added = _header(state) + f'\n{_AUTHORED}\n'
    numbers = [*before, *[None]*added.count('\n'), *after]
    body = ''.join(lines[number-1] for number in after).rstrip() + '\n'
    tail = ('\n_lad_recon_bodies = {' + ', '.join(f'{identity!r}: _lad_recon_one({symbol}, {identity!r})' for identity, symbol in bindings.items()) + '}\n'
            'result = _lad_recon_result(_lad_recon_bodies)\n')
    source += added + body + ('' if body.endswith(tail) else tail)
    # Everything else in the complete source is generated here, so the
    # representation audit judges this text alone.
    state['authored_program'] = program if len(own) == len(lines) else ''.join(lines[number-1] for number in own)
    return source, numbers


def compile_edit(context, revision, edit, resolve_fit=None):
    """Normalize one edit/atomic group without mutating or executing the base.

    The returned state and complete source are a *plan*, not a successful
    preview.  The orchestrator must execute the source in its worker sandbox,
    enforce mandatory validity/constraint/invariant gates, and only then mark a
    preview commit eligible.  Final tolerance/completion checks are separate.
    """
    if not isinstance(context, dict) or not isinstance(revision, dict) or not isinstance(edit, dict):
        _fail('INVALID_EDIT', 'Context, revision and edit must be objects')
    if context.get('units', 'mm') != 'mm':
        _fail('UNSUPPORTED_UNITS', 'Normalize source, fits and edit coordinates to millimeters before CAD construction')
    state = _state(revision)
    program = revision.get('script') or ''
    if not isinstance(program, str):
        _fail('INVALID_PROGRAM', 'Base revision must retain its complete source snapshot')
    if len(program.encode('utf-8')) > _MAX_SCRIPT_BYTES:
        _fail('RESOURCE_LIMIT', 'Base complete source exceeds the worker budget; source was not truncated')
    dependencies, evolution, normalized, changes, numbers = [], [], [], {'body': False, 'construction': False}, None
    grouped = edit.get('operation') == 'group'
    if grouped:
        _only(edit, 'group: ', 'group', _GROUP)
        _merge_requirements(state, edit, requirement_definitions(context), 'group: ')
    edits = edit.get('edits') if grouped else [edit]
    if not isinstance(edits, list) or not 1 <= len(edits) <= 64:
        _need('group: edits', 'a list of 1 to 64 edits', edits, 'RESOURCE_LIMIT' if isinstance(edits, list) and edits else 'INVALID_EDIT')
    for index, operation in enumerate(edits):
        if not isinstance(operation, dict):
            _need(f'group: edits[{index}]', 'an object with kind and operation', operation)
        kind, action = operation.get('kind'), operation.get('operation')
        try:
            _merge_requirements(state, operation, requirement_definitions(context))
            if kind not in ('body', 'construction'):
                if 'edits' in operation and not grouped:
                    _need('operation', 'group for an edit with edits', action)
                _need('kind', 'body or construction', kind)
            if kind == 'construction':
                if action not in ('add', 'create'):
                    _need('operation', 'add for the kind construction', action, 'UNSUPPORTED_OPERATION')
                _only(operation, '', kind, _CONSTRUCTION)
                identity = _identity(operation.get('construction_id'), 'construction_id')
                if identity in state['constructions']:
                    _fail('AMBIGUOUS_ENTITY', f'construction_id {identity!r} exists already; give another')
                family, geometry, provenance, observed = _fit_tool(operation.get('tool'), resolve_fit, _DATUMS)
                if family not in _DATUMS:
                    _need('tool.family' if provenance is None else 'The family of the fitted member',
                          'one of ' + ', '.join(_DATUMS) + f' for a construction, not {family}', family, 'UNSUPPORTED_OPERATION')
                _check_tool(operation['tool'], family, geometry, provenance is not None, _DATUMS)
                base = 'tool.geometry' if provenance is None else f'{provenance["fit_candidate"]} geometry'
                vec = lambda key, default=None, direction=False: _vector(geometry.get(key, default), f'{base}.{key}', state, direction=direction)
                num = lambda key, **limits: _number(geometry.get(key), f'{base}.{key}', state, **limits)
                # Validate datums/curves without inventing a finite body.
                if family == 'plane':
                    normalized_geometry = {'origin': vec('origin'), 'normal': vec('normal', direction=True),
                                           'x_direction': vec('x_direction', [1, 0, 0], True)}
                    _frame_check(normalized_geometry['x_direction'], normalized_geometry['normal'], state, f'{base}.x_direction', f'{base}.normal')
                elif family in ('axis', 'line'):
                    normalized_geometry = {'origin': vec('origin'), 'direction': vec('direction', geometry.get('axis'), True)}
                elif family == 'circle':
                    normalized_geometry = {'center': vec('center'), 'normal': vec('normal', direction=True), 'radius': num('radius', positive=True)}
                elif family == 'profile':
                    normalized_geometry = _profile(geometry, state, base, allow_open=True)
                elif family in ('cylinder', 'cone'):
                    normalized_geometry = {'origin': vec('origin'), 'axis': vec('axis', direction=True),
                                           'radius': num('radius', positive=family == 'cylinder', nonnegative=family == 'cone')}
                    if family == 'cone':
                        normalized_geometry['slope'] = num('slope')
                else:  # sphere
                    normalized_geometry = {'center': vec('center'), 'radius': num('radius', positive=True)}
                geometry = normalized_geometry
                state['constructions'][identity] = {'id': identity, 'family': family, 'geometry': geometry,
                                                     'observed_extent': observed, 'fit': provenance}
                if provenance:
                    dependencies.append(provenance)
                changes['construction'] = True
                normalized.append({'kind': kind, 'operation': action, 'construction_id': identity})
                evolution.append({'entity': identity, 'relationship': 'generated', 'category': 'construction'})
                continue
            if not isinstance(action, str) or action not in _OPERATIONS:
                _need('operation', 'one of ' + ', '.join(_OPERATIONS) + ' for the kind body', action, 'UNSUPPORTED_OPERATION')
            also = [other for other, name in (('body_id', 'target_body'), ('edge_anchors', 'edges'))
                    if name in _OPERATIONS[action] and name not in operation]
            _only(operation, '', action, _OPERATIONS[action], also + ['program', 'programPath'] * (action == 'program_replace'))
            if action == 'program_replace':
                if grouped and 'program' not in operation:
                    _fail('UNSUPPORTED_OPERATION', 'program_replace takes the file at programPath only outside a group')
                ids = operation.get('body_ids', ['body-main'])
                if not isinstance(ids, list) or not ids or len(ids) > 256:
                    _need('body_ids', 'a list of 1 to 256 body IDs', ids)
                # A body's ID is also the name of its part.
                ids = [_identity(value, f'body_ids[{position}]', MAX_NAME_CHARACTERS) for position, value in enumerate(ids)]
                if len(set(ids)) != len(ids):
                    _fail('AMBIGUOUS_ENTITY', 'body_ids must not name a body twice')
                earlier = program
                program, numbers = _custom_program(operation.get('program'), ids, operation.get('body_bindings'), state)
                state['body_ids'], state['generated_program'] = ids, True
                _keep_features(state, earlier, program)
                changes['body'] = True
                evolution.extend({'entity': identity, 'relationship': 'modified' if identity in _state(revision)['body_ids'] else 'generated', 'category': 'body'} for identity in ids)
                normalized.append({'kind': kind, 'operation': action, 'body_ids': ids})
                continue
            if action == 'update_parameters':
                values = operation.get('values')
                if not isinstance(values, dict) or not values:
                    _need('values', 'an object with the new number of each parameter to change', values)
                if not state['generated_program'] or not program:
                    _fail('UNSUPPORTED_OPERATION', 'values cannot change, because no body of this revision was built with parameters')
                for key, value in values.items():
                    if key not in state['parameter_bindings']:
                        known = ', '.join(state['parameter_bindings']) or 'none'
                        _fail('UNKNOWN_PARAMETER', f'values.{key} is not a parameter of the program, which has: {known}')
                    binding = state['parameter_bindings'][key]
                    if binding.get('fixed'):
                        _fail('CONSTRAINT_CONFLICT', f'values.{key} cannot change, because the parameter is fixed')
                    binding['value'] = _plain_number(value, f'values.{key}')
                    _check_parameter(key, binding, f'values.{key}')
                program = _seed(program, state)
                changes['body'] = bool(state['body_ids'])
                evolution.extend({'entity': identity, 'relationship': 'modified', 'category': 'body', 'reason': 'complete program regeneration'} for identity in state['body_ids'])
                normalized.append({'kind': kind, 'operation': action, 'values': copy.deepcopy(values)})
                continue
            target = operation.get('target_body', operation.get('body_id', 'body-main' if action == 'create' else None))
            target = _identity(target, 'target_body', MAX_NAME_CHARACTERS)
            if action == 'create':
                if target in state['body_ids']:
                    _fail('AMBIGUOUS_ENTITY', f'target_body {target!r} exists already; give another')
            elif target not in state['body_ids']:
                _fail('UNKNOWN_ENTITY', f'target_body {target!r} does not exist; the bodies are: ' + (', '.join(state['body_ids']) or 'none'))
            if not program:
                program = _header(state)
                state['generated_program'] = True
            elif not state['generated_program'] and state['body_ids']:
                program, numbers = _custom_program(program, state['body_ids'], None, state)
                state['generated_program'] = True
            if not state['generated_program']:
                _fail('STALE_DEPENDENCY', 'Base body program has no semantic body bindings')
            feature = operation.get('feature_id')
            if feature is not None:
                feature = _identity(feature, 'feature_id')
            label = f'operation {index}: {_label(action, target, feature)}'
            prefix = f'\n# {label}\n'
            if action == 'fillet':
                radius = _number(operation.get('radius'), 'radius', state, positive=True)
                anchors = operation.get('edges', operation.get('edge_anchors'))
                if not isinstance(anchors, list) or not 1 <= len(anchors) <= 256:
                    _need('edges', 'a list of 1 to 256 objects with point and max_distance', anchors)
                selected = []
                for position, anchor in enumerate(anchors):
                    where = f'edges[{position}]'
                    if not isinstance(anchor, dict):
                        _need(where, 'an object with point, max_distance and optionally adjacent_surfaces', anchor)
                    _only(anchor, f'{where}.', 'an edge', _EDGE)
                    item = {'point': _vector(anchor.get('point'), f'{where}.point', state),
                            'max_distance': _number(anchor.get('max_distance'), f'{where}.max_distance', state, positive=True)}
                    if 'adjacent_surfaces' in anchor:
                        families = anchor['adjacent_surfaces']
                        if not isinstance(families, list) or not 1 <= len(families) <= 2 or any(not isinstance(v, str) for v in families):
                            _need(f'{where}.adjacent_surfaces', 'a list with the surface types of the faces at the edge, such as ["plane", "cylinder"]', families)
                        item['adjacent_surfaces'] = [v.lower() for v in families]
                    selected.append(item)
                expression = f'_lad_recon_fillet(_lad_recon_bodies[{target!r}], {_py(radius)}, {_py(selected)}, {target!r})'
                realized = {'family': 'fillet', 'radius': radius, 'edge_anchors': selected}
            else:
                expression, realized = _operand(operation.get('tool'), state, resolve_fit,
                                                None if action == 'create' else target, action)
                if action != 'create':
                    method = {'fuse': 'fuse', 'cut': 'cut', 'intersect': 'intersect'}[action]
                    expression = f'_lad_recon_bodies[{target!r}].{method}({expression})'
                if realized.get('fit'):
                    dependencies.append(realized['fit'])
            prefix += 'try:\n'
            prefix += f'    _lad_recon_bodies[{target!r}] = _lad_recon_one({expression}, {target!r})\n'
            prefix += f'except Exception as _lad_recon_error:\n    raise ValueError({label!r} + ": " + str(_lad_recon_error)) from _lad_recon_error\n'
            prefix += 'result = _lad_recon_result(_lad_recon_bodies)\n'
            program += prefix
            program = _seed(program, state)
            if action == 'create':
                state['body_ids'].append(target)
            if feature is not None:
                if feature in state['features']:
                    _fail('AMBIGUOUS_ENTITY', f'feature_id {feature!r} exists already; give another')
                state['features'][feature] = {'id': feature, 'body_id': target, 'operation': action,
                                               'realization': realized,
                                               'construction_intent_only': True}
            normalized.append({'kind': kind, 'operation': action, 'target_body': target,
                               'feature_id': feature, 'realization': realized})
            evolution.append({'entity': target, 'relationship': 'generated' if action == 'create' else 'modified',
                              'category': 'body', 'generated_feature': feature,
                              'native_feature_rebinding': 'not_assumed'})
            changes['body'] = True
        except EditError as error:
            named = f': {action}' if isinstance(action, str) and action in (*_OPERATIONS, 'add') else ''
            error.args = (f'operation {index}{named}: {error}',)
            raise
    if program and len(program.encode('utf-8')) > _MAX_SCRIPT_BYTES:
        _fail('RESOURCE_LIMIT', 'Complete replay program exceeds the worker source budget; source was not truncated')
    if numbers is None:  # What the revision's program has stays in its lines.
        numbers = range(1, 1+len(_lines(revision.get('script') or '')))
    # A construction-only edit preserves the existing complete program verbatim.
    if not changes['body']:
        program = revision.get('script') or None
    result = {'script': program, **copy.deepcopy(state), 'state': copy.deepcopy(state),
              'normalized_edit': normalized[0] if len(normalized) == 1 else {'operation': 'group', 'edits': normalized},
              'dependencies': dependencies, 'entity_evolution': evolution,
              'body_changed': changes['body'], 'construction_changed': changes['construction'],
              'requires_body_validation': bool(state['body_ids']) and changes['body'],
              'invalidated_comparisons': 'all' if changes['body'] else 'none',
              'diagnostics': [], 'algorithm_version': VERSION, 'program_lines': numbers,
              'final_acceptance': 'not_evaluated', 'completion_gate_applied': False}
    return result
