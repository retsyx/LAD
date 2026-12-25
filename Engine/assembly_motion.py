"""Validated rigid assembly definitions and exact native pose transforms.

The construction program owns the definition. Pose solving and playback belong
to the native app; this module never reconstructs or approximates CAD geometry.
"""
import bisect
from decimal import Decimal
import math
import numbers
import unicodedata


MAX_CONNECTORS = 1024
MAX_JOINTS = 256
MAX_COUPLINGS = 256
MAX_COUPLING_SAMPLES = 4096
MAX_TOTAL_COUPLING_SAMPLES = 65536
# Of the parts of a design, moving or not, as the app counts them.
MAX_PARTS = 8192
MAX_PART_DEPTH = 32
MAX_NAME_CHARACTERS = 160
MAX_ID_BYTES = 1024
# Names and IDs hold no control or format characters, which could hide in a
# name, reorder it or break its line. Ordinary text needs these few: the
# joiners of Persian and Indic words and of emoji, direction marks, and the
# tags of some flags.
TEXT_FORMATS = frozenset("\u200c\u200d\u200e\u200f\u061c") | frozenset(map(chr, range(0xE0020, 0xE0080)))
MAX_GROUNDED = 4096
AXIS_TOLERANCE = 1e-6
# How far past a limit rounding can place a joint that is at it, in degrees or
# millimeters. The app uses the same tolerance.
LIMIT_TOLERANCE = 1e-6


class AssemblyMotionError(ValueError):
    pass


def _fail(message):
    raise AssemblyMotionError(message)


def _kind(value):
    """What a value is, for a message about it."""
    shape = getattr(value, "shape", None)
    return f"an array of shape {shape}" if isinstance(shape, tuple) and shape else type(value).__name__


def quoted(text):
    """The beginning of a text, for a message about it."""
    return repr(text if len(text) <= 48 else text[:47] + "…")


def _text(value, label, owner):
    """The rule for the characters of names and IDs, which the app shares
    (PartNaming.swift). Both sides are tested against tests/part-name-cases.json.

    Swift takes canonically equivalent strings for equal, so the text gets the
    one form (NFC) in which Python does too.
    """
    if not isinstance(value, str):
        _fail(f"The assembly {label}{owner} must be text, not {_kind(value)}.")
    text = unicodedata.normalize("NFC", value)
    refused = next((char for char in text if char not in TEXT_FORMATS
                    and unicodedata.category(char) in ("Cc", "Cf", "Cs", "Zl", "Zp")), None)
    if refused is not None:
        name = unicodedata.name(refused, "")
        _fail(f"The assembly {label} {quoted(text)}{owner} must be one line of visible text, without the character "
              f"U+{ord(refused):04X}{name and f' ({name})'}.")
    if all(char.isspace() or char in TEXT_FORMATS for char in text):
        _fail(f"The assembly {label} {quoted(text)}{owner} must have visible characters.")
    return text


def assembly_name(value, label):
    text = _text(value, label, "")
    if len(text) > MAX_NAME_CHARACTERS:
        _fail(f"The assembly {label} {quoted(text)} has {len(text):,} characters; the limit is {MAX_NAME_CHARACTERS}.")
    return text


def assembly_id(value, label, owner=""):
    text = _text(value, label, owner)
    size = len(text.encode("utf-8"))
    if size > MAX_ID_BYTES:
        _fail(f"The assembly {label} {quoted(text)}{owner} takes {size:,} bytes; the limit is {MAX_ID_BYTES:,}.")
    return text


def assembly_number(value, label):
    """A number of any kind that a program computes, as a float.

    NumPy's numbers, Decimal and Fraction are as good as Python's own, and so
    is an array that is one number (np.array(5)), but not a list or array of one.
    """
    if getattr(value, "shape", None) == ():
        value = value.item()
    if isinstance(value, bool) or not isinstance(value, (numbers.Real, Decimal)):
        _fail(f"The assembly {label} must be a number, not {_kind(value)}.")
    try:
        result = float(value)
    except OverflowError:
        result = math.inf
    except ValueError:  # Decimal's signaling NaN
        result = math.nan
    if math.isnan(result):
        _fail(f"The assembly {label} must be a number, not NaN.")
    if math.isinf(result):
        _fail(f"The assembly {label} is infinite or too large.")
    return result


def _list(value, label, expected="a list"):
    """The items of a list, tuple or NumPy array."""
    shape = getattr(value, "shape", None)
    items = value.tolist() if isinstance(shape, tuple) and shape else value
    if not isinstance(items, (list, tuple)):
        _fail(f"The assembly {label} must be {expected}, not {_kind(value)}.")
    return items


def assembly_numbers(value, count, label):
    expected = f"a list of {count} numbers"
    items = _list(value, label, expected)
    if len(items) != count:
        _fail(f"The assembly {label} must be {expected}, not {len(items)}.")
    return [assembly_number(item, f"{label}[{index}]") for index, item in enumerate(items)]


def _unit(value, label):
    vector = assembly_numbers(value, 3, label)
    length = math.hypot(*vector)
    if not math.isfinite(length) or abs(length - 1) > AXIS_TOLERANCE:
        _fail(f"The assembly {label} must be a unit vector.")
    return [component / length for component in vector]


def _settled(position, limits):
    """The position, or the limit that it is just past."""
    if limits is None:
        return position
    limit = min(max(position, limits[0]), limits[1])
    return limit if abs(position - limit) <= LIMIT_TOLERANCE else position


def _dot(a, b):
    return sum(x * y for x, y in zip(a, b))


def _cross(a, b):
    return [a[1] * b[2] - a[2] * b[1],
            a[2] * b[0] - a[0] * b[2],
            a[0] * b[1] - a[1] * b[0]]


def validate_motion(definition, parts):
    """Return a detached, normalized definition over physical leaf part IDs.

    Connector frames are expressed in the final built geometry's world space,
    including every CadQuery Assembly location. Closed joint loops are allowed;
    each participating component needs a grounded part. Optional couplings make
    a follower joint's coordinate a function of its driver joint, so its
    normalized position is derived. The app solves poses.
    """
    if (not isinstance(definition, dict) or not {"grounded", "connectors", "joints"} <= set(definition)
            or set(definition) - {"grounded", "connectors", "joints", "couplings"}):
        _fail("Assembly motion requires grounded parts, connectors and joints, with optional couplings.")
    physical, pending, count = set(), list(parts), 0
    while pending:
        part = pending.pop()
        count += 1
        if count > MAX_PARTS:
            _fail("The moving assembly contains too many parts.")
        if part.get("children") is None and len(part.get("solidIndices", [])) == 1:
            physical.add(unicodedata.normalize("NFC", part["id"]))
        pending.extend(part.get("children") or [])
    grounded = definition["grounded"]
    if not isinstance(grounded, (list, tuple)) or len(grounded) > MAX_GROUNDED:
        _fail("The moving assembly grounded-part list is invalid or too large.")
    grounded, anchors = [assembly_id(part, "grounded part") for part in grounded], set()
    for part in grounded:
        if part in anchors:
            _fail(f"The assembly grounds the part {quoted(part)} twice.")
        if part not in physical:
            _fail(f"The assembly grounds {quoted(part)}, which is not the ID of a physical part.")
        anchors.add(part)

    connectors = definition["connectors"]
    if not isinstance(connectors, (list, tuple)) or len(connectors) > MAX_CONNECTORS:
        _fail("The assembly connector list is invalid or too large.")
    frames, normalized_connectors = {}, []
    for connector in connectors:
        if (not isinstance(connector, dict)
                or not {"id", "part", "origin"} <= set(connector)
                or set(connector) - {"id", "part", "origin", "xAxis", "zAxis"}):
            _fail("Each assembly connector requires an ID, a physical part and a coordinate frame.")
        identity = assembly_id(connector["id"], "connector ID")
        part = assembly_id(connector["part"], "connector part")
        if identity in frames:
            _fail(f"Two assembly connectors have the ID {quoted(identity)}.")
        if part not in physical:
            _fail(f"The assembly connector {quoted(identity)} is on {quoted(part)}, which is not the ID of a physical part.")
        origin = assembly_numbers(connector["origin"], 3, "connector origin")
        if any(abs(value) > 1e9 for value in origin):
            _fail("Assembly connector origins exceed the supported coordinate range.")
        x = _unit(connector.get("xAxis", [1, 0, 0]), "connector X axis")
        z = _unit(connector.get("zAxis", [0, 0, 1]), "connector Z axis")
        if abs(_dot(x, z)) > AXIS_TOLERANCE:
            _fail("Assembly connector X and Z axes must be perpendicular.")
        # Remove accepted floating-point drift while retaining a right-handed
        # X/Y/Z frame. This is coordinate metadata, never a geometric repair.
        y = _cross(z, x)
        length = math.hypot(*y)
        y = [component / length for component in y]
        x = _cross(y, z)
        normalized = {"id": identity, "part": part, "origin": origin, "xAxis": x, "zAxis": z}
        frames[identity] = normalized
        normalized_connectors.append(normalized)

    joints = definition["joints"]
    if not isinstance(joints, (list, tuple)) or len(joints) > MAX_JOINTS:
        _fail("The assembly joint list is invalid or exceeds 256 joints.")
    joint_ids, adjacency, normalized_joints = set(), {}, []
    for joint in joints:
        if (not isinstance(joint, dict) or not {"id", "type", "parent", "child"} <= set(joint)
                or set(joint) - {"id", "name", "type", "parent", "child", "position", "limits"}):
            _fail("Each assembly joint requires an ID, type and two connectors.")
        identity = assembly_id(joint["id"], "joint ID")
        if identity in joint_ids:
            _fail("Assembly joint IDs must be unique.")
        joint_ids.add(identity)
        name = assembly_name(joint.get("name", identity), "joint name")
        kind = joint["type"]
        if kind not in ("fixed", "revolute", "slider"):
            _fail("Assembly joints support fixed, revolute and slider motion.")
        parent = assembly_id(joint["parent"], "parent connector")
        child = assembly_id(joint["child"], "child connector")
        if parent not in frames or child not in frames:
            _fail("Assembly joints must reference existing connectors.")
        a, b = frames[parent]["part"], frames[child]["part"]
        if a == b:
            _fail("An assembly joint must connect two different physical parts.")
        adjacency.setdefault(a, set()).add(b)
        adjacency.setdefault(b, set()).add(a)
        position = assembly_number(joint.get("position", 0), "joint position")
        if abs(position) > 1e9:
            _fail("The assembly joint position exceeds the supported range.")
        normalized = {"id": identity, "name": name, "type": kind,
                      "parent": parent, "child": child, "position": position}
        if "limits" in joint:
            lower, upper = assembly_numbers(joint["limits"], 2, "joint limits")
            if max(abs(lower), abs(upper)) > 1e9 or lower > upper:
                _fail("Assembly joint limits must be a lower and an upper value within ±1e9.")
            normalized["limits"] = [lower, upper]
            normalized["position"] = _settled(position, normalized["limits"])
        if kind == "fixed" and (position != 0 or "limits" in joint):
            _fail("Fixed assembly joints cannot have a position or limits.")
        normalized_joints.append(normalized)

    normalized_couplings = _validate_couplings(definition.get("couplings", []), joints, normalized_joints)
    for joint in normalized_joints:
        limits = joint.get("limits")
        joint["position"] = _settled(joint["position"], limits)
        if limits is not None and not limits[0] <= joint["position"] <= limits[1]:
            _fail(f"Assembly joint limits must contain the initial position of {joint['name']}.")

    visited = set()
    for part in adjacency:
        if part in visited:
            continue
        component, pending = set(), [part]
        while pending:
            current = pending.pop()
            if current not in component:
                component.add(current)
                pending.extend(adjacency[current] - component)
        if not component.intersection(anchors):
            _fail("Every moving assembly component requires a grounded physical part.")
        visited.update(component)
    return {"grounded": grounded, "connectors": normalized_connectors, "joints": normalized_joints,
            "couplings": normalized_couplings}


def coupled_position(coupling, driver):
    """Evaluate a normalized coupling exactly as the native solver does.

    Linear couplings apply ratio and offset in joint units. Tables interpolate
    linearly between samples; a periodic table repeats every period and adds
    its advance per period, which models indexing mechanisms over many turns.
    Both implementations are tested against tests/assembly-coupling-cases.json.
    """
    if coupling["type"] == "linear":
        return coupling["ratio"] * driver + coupling["offset"]
    xs = [sample[0] for sample in coupling["samples"]]
    ys = [sample[1] for sample in coupling["samples"]]
    shift = 0.0
    if "period" in coupling:
        period, advance = coupling["period"], coupling["advance"]
        turns = math.floor((driver - xs[0]) / period)
        driver -= turns * period
        shift = turns * advance
        if xs[-1] < xs[0] + period:
            xs.append(xs[0] + period)
            ys.append(ys[0] + advance)
    driver = min(max(driver, xs[0]), xs[-1])
    index = min(max(bisect.bisect_right(xs, driver) - 1, 0), len(xs) - 2)
    span = xs[index + 1] - xs[index]
    fraction = min(max((driver - xs[index]) / span, 0.0), 1.0) if span > 0 else 0.0
    return ys[index] + fraction * (ys[index + 1] - ys[index]) + shift


def _validate_couplings(couplings, authored_joints, joints):
    """Normalize couplings and derive follower positions in dependency order."""
    if not isinstance(couplings, (list, tuple)) or len(couplings) > MAX_COUPLINGS:
        _fail("The assembly coupling list is invalid or exceeds 256 couplings.")
    by_id = {joint["id"]: joint for joint in joints}
    identities, driver_of, normalized_couplings, total_samples = set(), {}, [], 0
    for coupling in couplings:
        if not isinstance(coupling, dict) or not {"id", "type", "driver", "follower"} <= set(coupling):
            _fail("Each assembly coupling requires an ID, type, driver joint and follower joint.")
        kind = coupling["type"]
        fields = {"linear": {"ratio", "offset"}, "table": {"samples", "period", "advance"}}.get(kind)
        if fields is None:
            _fail("Assembly couplings support linear and table relations.")
        if set(coupling) - {"id", "type", "driver", "follower"} - fields:
            _fail("The assembly coupling contains unsupported fields.")
        identity = assembly_id(coupling["id"], "coupling ID")
        if identity in identities:
            _fail("Assembly coupling IDs must be unique.")
        identities.add(identity)
        driver = assembly_id(coupling["driver"], "coupling driver")
        follower = assembly_id(coupling["follower"], "coupling follower")
        if driver not in by_id or follower not in by_id or driver == follower:
            _fail("Assembly couplings must relate two different existing joints.")
        if by_id[driver]["type"] == "fixed" or by_id[follower]["type"] == "fixed":
            _fail("Assembly couplings must relate movable joints.")
        if follower in driver_of:
            _fail("Each assembly joint can follow at most one coupling.")
        driver_of[follower] = driver
        normalized = {"id": identity, "type": kind, "driver": driver, "follower": follower}
        if kind == "linear":
            if "ratio" not in coupling:
                _fail("A linear assembly coupling requires a nonzero ratio.")
            ratio = assembly_number(coupling["ratio"], "coupling ratio")
            offset = assembly_number(coupling.get("offset", 0), "coupling offset")
            if ratio == 0 or abs(ratio) > 1e9 or abs(offset) > 1e9:
                _fail("A linear assembly coupling requires a nonzero ratio and offset within range.")
            normalized.update(ratio=ratio, offset=offset)
        else:
            samples = _list(coupling.get("samples", ()), "coupling samples")
            if not 2 <= len(samples) <= MAX_COUPLING_SAMPLES:
                _fail("A table assembly coupling requires between 2 and 4,096 samples.")
            total_samples += len(samples)
            if total_samples > MAX_TOTAL_COUPLING_SAMPLES:
                _fail("The assembly couplings exceed 65,536 samples in total.")
            points = []
            for index, sample in enumerate(samples):
                point = assembly_numbers(sample, 2, f"coupling samples[{index}]")
                if any(abs(value) > 1e9 for value in point):
                    _fail("A coupling sample exceeds the supported range.")
                points.append(point)
            if any(b[0] <= a[0] for a, b in zip(points, points[1:])):
                _fail("Coupling sample driver positions must increase strictly.")
            normalized["samples"] = points
            span = points[-1][0] - points[0][0]
            if "period" in coupling:
                period = assembly_number(coupling["period"], "coupling period")
                advance = assembly_number(coupling.get("advance", 0), "coupling advance")
                tolerance = 1e-9 * max(1.0, period)
                if not 0 < period <= 1e9 or abs(advance) > 1e9 or span > period + tolerance:
                    _fail("A periodic coupling's samples must lie within one positive period.")
                closing = points[0][1] + advance
                if span >= period - tolerance and abs(points[-1][1] - closing) > 1e-6 * max(1.0, abs(closing)):
                    _fail("A periodic coupling's last sample must equal its first sample plus the advance.")
                normalized.update(period=period, advance=advance)
            elif "advance" in coupling:
                _fail("A coupling advance requires a period.")
            else:
                limits = by_id[driver].get("limits")
                if (limits is None or limits[0] < points[0][0] - LIMIT_TOLERANCE
                        or limits[1] > points[-1][0] + LIMIT_TOLERANCE):
                    _fail("A nonperiodic coupling's driver needs motion limits within its sample range.")
        normalized_couplings.append(normalized)

    for follower in driver_of:
        seen, current = {follower}, driver_of[follower]
        while current in driver_of:
            if current in seen:
                _fail("Assembly couplings cannot form a cycle.")
            seen.add(current)
            current = driver_of[current]

    authored = {joint["id"]: source for joint, source in zip(joints, authored_joints)}
    by_follower = {coupling["follower"]: coupling for coupling in normalized_couplings}
    resolved = {}

    def position(identity):
        if identity not in by_follower:
            return by_id[identity]["position"]
        if identity not in resolved:
            coupling = by_follower[identity]
            value = coupled_position(coupling, position(coupling["driver"]))
            if not math.isfinite(value) or abs(value) > 1e9:
                _fail(f"The coupling {coupling['id']} places a joint outside the supported range.")
            resolved[identity] = value
        return resolved[identity]

    for follower, coupling in by_follower.items():
        value = position(follower)
        joint = by_id[follower]
        if "position" in authored[follower] and abs(joint["position"] - value) > 1e-6 * max(1.0, abs(value)):
            _fail(f"The position of {joint['name']} must match its coupling {coupling['id']} ({value:.9g}); "
                  "omit follower positions.")
        joint["position"] = value
    return normalized_couplings


def transformed_solids(solids, records, cq):
    """Apply validated world-space rigid deltas, preserving native topology order.

    Matrices are row-major 4x4, acting on column position vectors. Missing solid
    indices retain their built poses. Validate the complete request before
    touching native geometry; no scaling, reflections or affine shear is allowed.
    """
    if not isinstance(records, list) or len(records) > len(solids):
        _fail("Assembly poses require a list of uniquely indexed rigid transforms.")
    poses = {}
    for record in records:
        if not isinstance(record, dict) or set(record) != {"solid", "matrix"}:
            _fail("Each assembly pose requires a solid index and a rigid matrix.")
        index = record["solid"]
        if (isinstance(index, bool) or not isinstance(index, int)
                or not 0 <= index < len(solids) or index in poses):
            _fail("Assembly poses contain invalid or duplicate solid indices.")
        matrix = record["matrix"]
        if not isinstance(matrix, list) or len(matrix) != 16:
            _fail("Assembly pose matrices require 16 row-major values.")
        matrix = [assembly_number(value, "pose matrix") for value in matrix]
        if any(abs(value) > 1e9 for value in matrix):
            _fail("The assembly pose exceeds the supported coordinate range.")
        if any(abs(a - b) > 1e-9 for a, b in zip(matrix[12:], [0, 0, 0, 1])):
            _fail("Assembly pose matrices must be affine rigid transforms.")
        rows = [matrix[offset:offset + 3] for offset in (0, 4, 8)]
        if (any(abs(_dot(row, row) - 1) > AXIS_TOLERANCE for row in rows)
                or any(abs(_dot(rows[a], rows[b])) > AXIS_TOLERANCE for a, b in ((0, 1), (0, 2), (1, 2)))
                or abs(_dot(rows[0], _cross(rows[1], rows[2])) - 1) > AXIS_TOLERANCE):
            _fail("Assembly pose matrices must contain a proper rotation without scale, shear or reflection.")
        poses[index] = matrix
    if not poses:
        return list(solids)
    from OCP.gp import gp_Trsf
    result = list(solids)
    identity = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    for index, matrix in poses.items():
        if matrix == identity:
            continue
        transform = gp_Trsf()
        transform.SetValues(*matrix[:12])
        result[index] = solids[index].moved(cq.Location(transform))
    return result
