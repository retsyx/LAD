#!/usr/bin/env python3
"""LAD's exact CAD worker for full CadQuery/OCP Python programs.

Every invocation is isolated in its own process, keeping OpenCascade failures,
imports, modeling and meshing away from the native application's main thread.
The macOS app additionally sandboxes CAD programs before launch.
"""
from __future__ import annotations

import argparse
from bisect import bisect_left, bisect_right
from collections import deque
from contextvars import ContextVar
from contextlib import contextmanager
from functools import cache, cached_property
import hashlib
from itertools import accumulate, chain, filterfalse, product, repeat
import json
import math
from operator import length_hint
import os
from pathlib import Path
import re
import struct
import sys
import time
import types

from assembly_motion import (MAX_ID_BYTES, MAX_PART_DEPTH, MAX_PARTS, AssemblyMotionError, assembly_id, assembly_name,
                             assembly_numbers, quoted, transformed_solids, validate_motion)

MAX_TRIANGLES = 1_000_000
MAX_VERTICES = 1_000_000
MAX_EDGE_SEGMENTS = 250_000
# A display mesh beyond these limits is made again at these multiples of the
# usual deflection and angles. The deflection first grows alone, to no more
# than its usual share of the design's size, which only designs over 250 mm
# have left: large smooth surfaces follow it, and small details stay round.
PREVIEW_COARSER_SETTINGS = ((4, 1), (16, 2), (64, 4))
MAX_SCRIPT_BYTES = 200_000
MAX_GEOMETRY_BYTES = 512_000_000
MAX_VALIDATION_FAILURES = 24
MAX_STEP_FACE_CHECKS = 1_000
MAX_PREVIEW_EXACT_ORIENTATION_CELLS = 4_096
MAX_PREVIEW_REFINEMENT_NODES = 20_000
MAX_PREVIEW_REFINEMENT_PASSES = 16
MAX_PREVIEW_REFINEMENT_PROJECTIONS = 16_384
MAX_PREVIEW_REFINEMENT_CELLS = 100_000
MAX_PREVIEW_SHADING_SAMPLES = 64_000
MAX_PREVIEW_SHADING_PROJECTIONS = 512
MAX_PREVIEW_SHADING_NODES = 8_192
MAX_PREVIEW_SHADING_PASSES = 4
MAX_PREVIEW_SHADING_TURNS = 64
MAX_PREVIEW_GRID_NODES = 200_000
MAX_PREVIEW_GRID_SAMPLES = 250_000
MAX_PREVIEW_PLANE_PASSES = 10_000
MAX_PREVIEW_PLANE_DIVISIONS = 8
MAX_PREVIEW_CROSSING_PAIRS = 500_000
# Structured meshes (_preview_grid_meshes) aim at these fractions of the
# native deflection and interior angle, and keep interpolated normals within
# this angle of the surface's.
PREVIEW_GRID_DEFLECTION = 0.2
# BRepMesh's grids on helically sheared charts are denser still.
PREVIEW_GRID_STRIP_DEFLECTION = 0.12
PREVIEW_GRID_ANGLE = 2 / 3
PREVIEW_GRID_SHADING = math.radians(1.0)
# Smaller faces mesh as fast with Watson, in parallel.
PREVIEW_GRID_MIN_BOUNDARY_NODES = 60
PREVIEW_GRID_MIN_NODES = 1_000
# Watson's time grows with the square of a plane's trim nodes; planes with at
# least this many are triangulated in NumPy (_preview_plane_meshes).
PREVIEW_PLANE_MIN_NODES = 4_000
# From this many, Watson may not finish if they cross, and Delabella on any.
PREVIEW_RISKY_PLANE_MIN_NODES = 1_000
PREVIEW_SHADING_NORMAL_DOT = math.cos(math.radians(1.0))
# A closed surface that meets itself at more than this angle has a crease
# there (_preview_creased). The preview's shading is only this accurate, and
# OpenCascade's sweeps and fillings are only tangent within 0.01 radians.
PREVIEW_SMOOTH_SEAM_ANGLE = math.radians(1.0)
PREVIEW_SMOOTH_SEAM_TYPES = frozenset(("CYLINDER", "CONE", "SPHERE", "TORUS"))
# Shading refines faces with more cells one at a time, and the rest together.
PREVIEW_SHADING_BATCH_CELLS = 2_048
# Dense basis rows (_PreviewSplineSampler.dense_samples) span at most this
# many poles.
PREVIEW_SPLINE_DENSE_POLES = 100
# Acceptance evaluates the normals of spline faces' triangulations with at
# least this many nodes in NumPy; ComputeNormals is faster for fewer.
PREVIEW_SPLINE_NORMAL_NODES = 1_024
# Quadrature rules on [-1, 1] with an embedded Gauss rule that estimates their
# error: the positive half of the nodes, the weights, and the Gauss weights of
# every second node. Kronrod's 7 points extend a 3-point rule, and 15 a 7-point.
KRONROD_RULES = {
    7: ((0.960491268708020283, 0.774596669241483377, 0.434243749346802558, 0.0),
        (0.104656226026467265, 0.268488089868333441, 0.401397414775962223, 0.450916538658474142),
        (0.555555555555555556, 0.888888888888888889)),
    15: ((0.991455371120812639, 0.949107912342758525, 0.864864423359769073, 0.741531185599394440,
          0.586087235467691130, 0.405845151377397167, 0.207784955007898468, 0.0),
         (0.022935322010529225, 0.063092092629978553, 0.104790010322250184, 0.140653259715525919,
          0.169004726639267903, 0.190350578064785410, 0.204432940075298892, 0.209482141084727828),
         (0.129484966168869693, 0.279705391489276668, 0.381830050505118945, 0.417959183673469388)),
}
# The estimated error `_face_integrals` accepts, relative to a face's area, and
# for its volume integrals also to its reach; the actual one is far smaller. It
# grows with the square of the work beyond so many samples of a rough surface.
# Integration starts from about so many spans across a surface or along a trim,
# halves them at most so many times, and samples in blocks of at most so many.
FACE_INTEGRAL_TOLERANCE = 1e-7
FACE_INTEGRAL_EFFORT = 300_000
MAX_FACE_INTEGRAL_SPANS = 32
MAX_FACE_INTEGRAL_PASSES = 12
MAX_FACE_INTEGRAL_SAMPLES = 200_000
GEOMETRY_TOLERANCE_MM = 1e-4
# Splitting a polygon takes time that grows with the square of its corners.
MAX_SPLIT_CORNERS = 5_000
# How far an edge may miss a face it bounds, or a vertex its edge's end: this
# fraction of the solid's diagonal, within these limits. Booleans with an
# explicit tolerance and fillets of curved seams leave gaps of some hundredths
# of a millimetre; a failed shell, clean or fillet leaves some of its own size.
BOUNDARY_GAP_RATIO = 1e-3
MIN_BOUNDARY_GAP_MM = 0.1
MAX_BOUNDARY_GAP_MM = 0.25
CONTACT_REMEDY = ("If a hole reaches the side of its part or another hole there, leave a wall between them "
                  "or let the hole cut clearly through it.")
# The name CadQuery gives a part without one.
GENERATED_PART_NAME = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
INVALID_PART_ID = "A part's ID is not valid."
# Exact bounds ignore surface that would extend them by less than this.
BOUNDS_TOLERANCE_MM = 1e-8
# DXF drawings approximate the curves DXF has no exact form for this closely.
# ezdxf writes splines up to this degree.
DXF_CURVE_TOLERANCE_MM = 1e-5
MAX_DXF_SPLINE_DEGREE = 10
# A curve's length is integrated until halving its intervals changes it by less.
LENGTH_TOLERANCE_MM = 1e-8
LIMIT = 100_000.0
_validated_replay = ContextVar("validated_replay", default=False)
_validation_scope = ContextVar("validation_scope", default="native_candidate")
_validation_input = ContextVar("validation_input", default=None)
# A serving worker keeps recently read native solids, keyed by the identity
# the app assigns each build's model.brep. One-shot processes never cache.
_serving = False
_native_shapes = {}
NATIVE_CACHE_SIZE = 2
NATIVE_OPERATIONS = {"runtime", "export", "dxf", "measure", "clearance", "print_orient", "verify", "remesh"}
# Fields every native operation accepts beside its own (see read_brep).
NATIVE_SOURCE_FIELDS = {"brepAsset", "nativeIdentity", "validatedNative"}

ROOT_KEYS = {"units", "script"}


class ModelError(ValueError):
    """An actionable, user-visible modeling error. `shown` is what the user
    reads when the message names metadata only the program's author knows."""

    def __init__(self, message, *, diagnostic=None, shown=None):
        super().__init__(message)
        self.diagnostic = diagnostic
        self.shown = shown


class HostError(RuntimeError):
    """The app's request or the CAD runtime is at fault, not the design."""


class _PreviewSizeError(ModelError):
    """A display mesh beyond MAX_TRIANGLES, MAX_VERTICES or MAX_EDGE_SEGMENTS."""


def failure_kind(error):
    """Report "design" when changing the program could fix the failure.

    Program exceptions arrive wrapped in ModelError, so an OSError or
    ImportError reaching here comes from the runtime or its file access.
    """
    if isinstance(error, (HostError, ImportError, OSError)):
        return "runtime"
    return "design"


def validate_assembly_motion(definition, parts):
    try:
        return validate_motion(definition, parts)
    except AssemblyMotionError as error:
        raise ModelError(str(error)) from error


def posed_solids(solids, records, cq):
    try:
        return transformed_solids(solids, records, cq)
    except AssemblyMotionError as error:
        raise ModelError(str(error)) from error


@contextmanager
def validation_scope(scope, input_asset=None):
    scope_token = _validation_scope.set(scope)
    input_token = _validation_input.set(input_asset)
    try:
        yield
    finally:
        _validation_input.reset(input_token)
        _validation_scope.reset(scope_token)


def apply_geometry_tolerance(shape, minimum=GEOMETRY_TOLERANCE_MM):
    """Allow sub-micron boundary discrepancies without moving any geometry.

    WIRE applies to edges and vertices. A zero upper limit means minimum-only:
    never reduce a larger existing tolerance or change face surfaces, topology,
    orientation or locations. Exact BRep validation still runs afterwards.
    """
    from OCP.ShapeFix import ShapeFix_ShapeTolerance
    from OCP.TopAbs import TopAbs_WIRE
    ShapeFix_ShapeTolerance().LimitTolerance(shape.wrapped, minimum, 0.0, TopAbs_WIRE)
    return shape


@contextmanager
def step_precision(direction):
    """Scope OCCT precision to this operation without understating accuracy.

    Read mode 1 uses our requested precision. Write mode 1 uses the greatest
    native tolerance, which is at least our boundary floor and may be larger
    for existing geometry. Both settings are restored before returning.
    """
    from OCP.Interface import Interface_Static
    from OCP.STEPControl import STEPControl_Controller
    STEPControl_Controller.Init_s()
    mode, value = f"{direction}.precision.mode", f"{direction}.precision.val"
    previous = Interface_Static.IVal_s(mode), Interface_Static.RVal_s(value)
    try:
        if (not Interface_Static.SetIVal_s(mode, 1)
                or not Interface_Static.SetRVal_s(value, GEOMETRY_TOLERANCE_MM)):
            raise ModelError(f"Could not configure STEP {direction} precision.",
                             diagnostic={"stage": "step_precision"})
        yield
    finally:
        Interface_Static.SetIVal_s(mode, previous[0])
        Interface_Static.SetRVal_s(value, previous[1])


def validate_spec(spec):
    """Validate the complete request before importing or calling the CAD kernel."""
    if (not isinstance(spec, dict) or not ROOT_KEYS <= set(spec)
            or set(spec) - ROOT_KEYS - {"title", "summary", "sourceAsset", "sourceValidatedBREP", "inputAssets", "print",
                                        "validateInputs", "checking"}):
        raise ModelError("Design must contain units and a complete Python script.")
    if "print" in spec and spec["print"] is not True:
        raise ModelError("The 3D printing build option must be true when present.")
    if "validateInputs" in spec and spec["validateInputs"] is not True:
        raise ModelError("The input validation build option must be true when present.")
    if "checking" in spec and spec["checking"] is not True:
        raise ModelError("The design checking build option must be true when present.")
    if spec["units"] != "mm":
        raise ModelError("Only millimeters (units: mm) are supported.")
    script = spec["script"]
    if not isinstance(script, str) or not script.strip() or len(script.encode("utf-8")) > MAX_SCRIPT_BYTES:
        raise ModelError(f"Python script must be nonempty text of at most {MAX_SCRIPT_BYTES:,} UTF-8 bytes.")
    if "sourceAsset" in spec and spec["sourceAsset"] != "source.step":
        raise ModelError("Imported geometry requires the private source.step asset.")
    if "sourceValidatedBREP" in spec and ("sourceAsset" not in spec
                                          or spec["sourceValidatedBREP"] != "source" + VALIDATED_COPY_SUFFIX):
        raise ModelError("A validated copy of the imported STEP requires the private source.validated.brep asset.")
    assets = spec.get("inputAssets", [])
    if not isinstance(assets, list) or len(assets) > 256:
        raise ModelError("Imported geometry contains too many input assets.")
    seen = set()
    for index, asset in enumerate(assets):
        if (not isinstance(asset, dict) or not {"id", "name", "format", "path"} <= set(asset)
                or set(asset) - {"id", "name", "format", "path", "validatedBREP"}
                or not isinstance(asset["id"], str) or not 1 <= len(asset["id"]) <= 1024
                or any(ord(char) < 32 for char in asset["id"]) or asset["id"] in seen
                or not isinstance(asset["name"], str)
                or not isinstance(asset["format"], str) or asset["format"] not in {"step", "stp", "brep", "stl", "obj"}
                or asset["path"] != f"input-{index:03d}.{asset['format']}"
                or asset.get("validatedBREP", f"input-{index:03d}{VALIDATED_COPY_SUFFIX}")
                != f"input-{index:03d}{VALIDATED_COPY_SUFFIX}"):
            raise ModelError("Imported geometry requires uniquely identified private input assets.")
        seen.add(asset["id"])
    return spec


def configure_threads(threads):
    from OCP.OSD import OSD_Parallel, OSD_ThreadPool
    # OpenCascade uses this shared C++ pool for parallel boolean operations and
    # BRepMesh. Unlike Python threads this uses all configured CPU cores.
    OSD_ThreadPool.DefaultPool_s().Init(threads)
    OSD_Parallel.SetUseOcctThreads_s(True)


def _shape_entities(shape, kind):
    """Match CadQuery's subshape order without iterating an OCP map.

    The bound map's Python sequence iterator terminates by raising a native
    out-of-range exception. That is costly for every small per-face traversal.
    Indexed access avoids the exception while retaining CadQuery's exact
    TopExp.MapShapes ordering, native locations and degenerate-edge filtering.
    Keep this local to worker extraction; user programs and the shared runtime
    continue to use the installed CadQuery API unchanged.
    """
    from cadquery.occ_impl import shapes as cq_shapes
    from OCP.BRep import BRep_Tool
    from OCP.TopAbs import (TopAbs_VERTEX, TopAbs_EDGE, TopAbs_WIRE, TopAbs_FACE,
                           TopAbs_SHELL, TopAbs_SOLID, TopAbs_COMPSOLID, TopAbs_COMPOUND)
    from OCP.TopExp import TopExp
    from OCP.TopoDS import TopoDS
    from OCP.TopTools import TopTools_IndexedMapOfShape
    native_kind, wrapper = {
        "Vertex": (TopAbs_VERTEX, cq_shapes.Vertex), "Edge": (TopAbs_EDGE, cq_shapes.Edge),
        "Wire": (TopAbs_WIRE, cq_shapes.Wire), "Face": (TopAbs_FACE, cq_shapes.Face),
        "Shell": (TopAbs_SHELL, cq_shapes.Shell), "Solid": (TopAbs_SOLID, cq_shapes.Solid),
        "CompSolid": (TopAbs_COMPSOLID, cq_shapes.CompSolid), "Compound": (TopAbs_COMPOUND, cq_shapes.Compound),
    }[kind]
    entities = TopTools_IndexedMapOfShape()
    TopExp.MapShapes_s(shape.wrapped, native_kind, entities)
    result = []
    for index in range(1, entities.Extent() + 1):
        native = entities.FindKey(index)
        if kind == "Edge" and BRep_Tool.Degenerated_s(TopoDS.Edge(native)):
            continue
        result.append(wrapper(native))
    return result


def geometry_validation_error(shape, analyzer):
    """Keep OCCT's actual statuses and pointers scoped to this exact shape.

    These are zero-based native topology indices, not STEP entity numbers or
    selections in a previous preview. In particular STEP readback can reorder
    and split topology. Never silently remap its indices to the live design.
    """
    import cadquery as cq
    from OCP.BRepCheck import BRepCheck_NoError
    from OCP.TopAbs import (TopAbs_VERTEX, TopAbs_EDGE, TopAbs_WIRE, TopAbs_FACE,
                           TopAbs_SHELL, TopAbs_SOLID, TopAbs_COMPSOLID, TopAbs_COMPOUND)
    from OCP.TopExp import TopExp
    from OCP.TopTools import TopTools_IndexedMapOfShape
    scope = _validation_scope.get()
    failures, seen = [], set()
    omitted = 0
    stage = {"step_readback": "step_readback_validation", "input_asset": "input_validation",
             "source_step": "input_validation", "saved_step": "input_validation"}.get(scope, "native_validation")
    diagnostic = {"stage": stage,
                  "geometryScope": scope, "failures": failures, "omittedFailures": 0}
    input_asset = _validation_input.get()
    if input_asset:
        diagnostic["inputAsset"] = input_asset
    try:
        maps, owners = {}, {}
        kinds = [("Vertex", TopAbs_VERTEX), ("Edge", TopAbs_EDGE), ("Wire", TopAbs_WIRE),
                 ("Face", TopAbs_FACE), ("Shell", TopAbs_SHELL), ("Solid", TopAbs_SOLID),
                 ("CompSolid", TopAbs_COMPSOLID), ("Compound", TopAbs_COMPOUND)]
        for kind, native_kind in kinds:
            native_map = TopTools_IndexedMapOfShape()
            TopExp.MapShapes_s(shape.wrapped, native_kind, native_map)
            maps[kind] = native_map
        # Match the existing feature order, including its degenerate-edge
        # filtering, while also retaining pointers to other invalid subshapes.
        for solid_index, solid in enumerate(_shape_entities(shape, "Solid")):
            for kind, _ in kinds:
                for local_index, entity in enumerate(_shape_entities(solid, kind)):
                    index = maps[kind].FindIndex(entity.wrapped)
                    owners.setdefault((kind, index), []).append(
                        {"solidIndex": solid_index, "localIndex": local_index})

        def reference(native):
            wrapped = cq.Shape.cast(native)
            kind = wrapped.ShapeType()
            index = maps[kind].FindIndex(native) if kind in maps else 0
            result = {"kind": kind.lower(), "index": index - 1}
            references = owners.get((kind, index), [])
            if references:
                result["owners"] = references[:4]
                if len(references) > 4:
                    result["omittedOwners"] = len(references) - 4
            return result

        measurements = {}

        def measures(native, context, entity, parent):
            key = (entity["kind"], entity["index"],
                   parent["kind"] if parent else None, parent["index"] if parent else None)
            if key in measurements:
                return measurements[key]
            values = {}
            try:
                bounds = exact_bounds(cq.Shape.cast(native))
                if all(math.isfinite(value) for value in bounds):
                    values["bounds"] = bounds
            except Exception:
                pass
            if entity["kind"] == "edge":
                from OCP.BRep import BRep_Tool
                from OCP.TopoDS import TopoDS
                edge = TopoDS.Edge(native)
                tolerance = BRep_Tool.Tolerance_s(edge)
                if math.isfinite(tolerance) and tolerance >= 0:
                    values["tolerance"] = tolerance
                if parent and parent["kind"] == "face" and not BRep_Tool.Degenerated_s(edge):
                    try:
                        from OCP.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Curve2d, BRepAdaptor_Surface
                        from OCP.Adaptor3d import Adaptor3d_CurveOnSurface
                        from OCP.GeomLib import GeomLib_CheckCurveOnSurface
                        face = TopoDS.Face(context)
                        curve = BRepAdaptor_Curve(edge)
                        surface_curve = Adaptor3d_CurveOnSurface(
                            BRepAdaptor_Curve2d(edge, face), BRepAdaptor_Surface(face))
                        check = GeomLib_CheckCurveOnSurface(curve)
                        check.Perform(surface_curve)
                        if check.IsDone():
                            distance, parameter = check.MaxDistance(), check.MaxParameter()
                            point = list(curve.Value(parameter).Coord())
                            if (math.isfinite(distance) and distance >= 0 and math.isfinite(parameter)
                                    and all(math.isfinite(value) for value in point)):
                                values.update(maxDeviation=distance, maxDeviationPoint=point)
                    except Exception:
                        # Missing or malformed representations may prevent an
                        # independent distance calculation. Preserve OCCT's
                        # actual status without guessing a discrepancy.
                        pass
            measurements[key] = values
            return values

        def add(statuses, native, context=None):
            nonlocal omitted
            entity = reference(native)
            parent = reference(context) if context is not None else None
            for status in statuses:
                if status == BRepCheck_NoError:
                    continue
                name = getattr(status, "name", str(status).rsplit(".", 1)[-1])
                key = (entity["kind"], entity["index"], name,
                       parent["kind"] if parent else None, parent["index"] if parent else None)
                if key in seen:
                    continue
                seen.add(key)
                if len(failures) >= MAX_VALIDATION_FAILURES:
                    omitted += 1
                    continue
                item = {"status": name, "entity": entity}
                if parent is not None:
                    item["context"] = parent
                item.update(measures(native, context, entity, parent))
                failures.append(item)

        for kind, _ in kinds:
            native_map = maps[kind]
            for index in range(1, native_map.Extent() + 1):
                native = native_map.FindKey(index)
                result = analyzer.Result(native)
                if result is None:
                    continue
                add(result.Status(), native)
                result.InitContextIterator()
                while result.MoreShapeInContext():
                    add(result.StatusOnShape(), native, result.ContextualShape())
                    result.NextShapeInContext()
    except Exception as error:
        diagnostic["collectionError"] = f"Could not collect all OpenCascade statuses: {type(error).__name__}: {error}"[:1000]
    diagnostic["omittedFailures"] = omitted

    def label(entity):
        text = f"{entity['kind']}[{entity['index']}]"
        if entity.get("owners"):
            text += " (" + ", ".join(f"solid[{owner['solidIndex']}]/{entity['kind']}[{owner['localIndex']}]"
                                     for owner in entity["owners"]) + ")"
        return text

    lines = ["OpenCascade geometry validation failed.",
             f"Geometry scope: {scope}; all topology indices are zero-based and refer only to this geometry."]
    if input_asset:
        lines.append("Input geometry: " + json.dumps(input_asset, ensure_ascii=False, sort_keys=True))
    if scope == "step_readback":
        lines.append("STEP readback indices must not be used as selections in the original design.")
    elif scope == "native_candidate":
        lines.append("Merging faces and edges after a Boolean can cause this; if one made this geometry, try it with clean=False.")
    if any(failure["status"] in {"BRepCheck_IntersectingWires", "BRepCheck_InvalidImbricationOfWires"} for failure in failures):
        lines.append("Outlines of a face touch or cross. " + CONTACT_REMEDY)
    for failure in failures:
        line = f"{failure['status']}: {label(failure['entity'])}"
        if failure.get("context"):
            line += f" in {label(failure['context'])}"
        if failure.get("bounds"):
            line += "; bounds (mm): [" + ", ".join(f"{value:.9g}" for value in failure["bounds"]) + "]"
        if "tolerance" in failure:
            line += f"; edge tolerance: {failure['tolerance']:.9g} mm"
        if "maxDeviation" in failure:
            line += f"; max curve-on-surface discrepancy: {failure['maxDeviation']:.9g} mm"
            line += " at [" + ", ".join(f"{value:.9g}" for value in failure["maxDeviationPoint"]) + "] mm"
        lines.append(line)
    if omitted:
        lines.append(f"{omitted} additional failure statuses omitted.")
    if not failures:
        lines.append("OpenCascade returned an invalid result without an available per-entity failure status.")
    if diagnostic.get("collectionError"):
        lines.append(diagnostic["collectionError"])
    return ModelError("\n".join(lines), diagnostic=diagnostic)


def write_error_report(error, output):
    """Publish bounded failure details independently of diagnostic log tails."""
    import tempfile
    report = {"formatVersion": 1, "stage": "worker", **(getattr(error, "diagnostic", None) or {}),
              "failureKind": failure_kind(error),
              "message": str(error).encode("utf-8")[:32_000].decode("utf-8", errors="ignore")}
    if shown := getattr(error, "shown", None):
        report["userMessage"] = shown[:2_000]
    data = json.dumps(report, separators=(",", ":"), allow_nan=False, ensure_ascii=False).encode("utf-8")
    if len(data) > 65_536:
        report.pop("failures", None)
        report["detailsOmitted"] = True
        data = json.dumps(report, separators=(",", ":"), allow_nan=False, ensure_ascii=False).encode("utf-8")
    while len(data) > 65_536 and report["message"]:
        # Control characters need escaping even without ASCII-only encoding.
        # Bound the serialized bytes, not just the source string's length.
        report["message"] = report["message"][:len(report["message"]) // 2]
        report["messageTruncated"] = True
        data = json.dumps(report, separators=(",", ":"), allow_nan=False, ensure_ascii=False).encode("utf-8")
    output.mkdir(parents=True, exist_ok=True)
    path = None
    try:
        with tempfile.NamedTemporaryFile(prefix=".error-", dir=output, delete=False) as stream:
            path = Path(stream.name)
            stream.write(data)
        path.replace(output / "error.json")
    finally:
        if path is not None:
            path.unlink(missing_ok=True)


def validate_shape(shape, preview_stats=None, exact=True):
    """Validate exact, closed geometry before meshing or accepting a build.

    `exact` False leaves the exact topology and shell checks to a separate
    verification of the same native solid; the remaining checks still run.
    """
    from OCP.BRepCheck import BRepCheck_Analyzer, BRepCheck_Shell, BRepCheck_NoError
    from OCP.TopAbs import TopAbs_FACE
    from OCP.TopExp import TopExp_Explorer
    if preview_stats is not None:
        preview_stats.clear()
    if shape.isNull():
        raise ModelError("operation produced invalid geometry")
    if not _only_solids(shape):
        raise ModelError("Design must contain only closed solids; remove construction wires, faces and tools from result.")
    solids = _shape_entities(shape, "Solid")
    if not solids:
        raise ModelError("The geometry contains no solid.")
    if len(solids) > 4_096:
        raise ModelError("geometry exceeds the 4,096 solid limit; simplify the design")
    empty = next((index for index, solid in enumerate(solids)
                  if not TopExp_Explorer(solid.wrapped, TopAbs_FACE).More()), None)
    if empty is not None:
        raise ModelError(f"solid[{empty}] has no faces: the operation that made it failed. Check the operation's inputs.")
    apply_geometry_tolerance(shape)
    face_count = len(_shape_entities(shape, "Face"))
    if exact and not _validated_replay.get():
        # CadQuery's isValid() uses finitely sampled curve/surface checks. Exact
        # checking catches parameterization defects that those samples can miss.
        analyzer = BRepCheck_Analyzer(shape.wrapped, True, False, True)
        if not analyzer.IsValid():
            raise geometry_validation_error(shape, analyzer)
        for shell in _shape_entities(shape, "Shell"):
            check = BRepCheck_Shell(shell.wrapped)
            if check.Closed() != BRepCheck_NoError or check.Orientation() != BRepCheck_NoError:
                raise ModelError("Design contains an open or inconsistently oriented solid shell.")
    solid_bounds, coordinates = _preview_bounds(solids)
    surfaces = [_solid_surfaces(solid) for solid in solids]
    properties = [part_metadata(solid, index, bounds=solid_bounds[index], area=surfaces[index][0], spanned=surfaces[index][3])
                  for index, solid in enumerate(solids)]
    if any(not math.isfinite(part["volume"]) or part["volume"] <= 1e-10 for part in properties):
        raise ModelError("Every design part must have a positive finite volume.")
    volume = _shape_volume(shape, solids, surfaces, properties)
    if not math.isfinite(volume) or volume <= 1e-10:
        raise ModelError("operation produced no solid; check dimensions and overlapping inputs")
    area = _shape_area(shape, surfaces)
    if not math.isfinite(area) or area <= 0:
        raise ModelError("operation produced an invalid surface area")
    if any(not math.isfinite(v) or abs(v) > LIMIT * 10 for v in coordinates):
        raise ModelError("geometry exceeds the design size limit")
    if preview_stats is not None:
        # A single-use handoff from final validation straight to extraction.
        # Do not attach these values to shapes: user programs can mutate native
        # geometry in place, invalidating any automatically retained statistics.
        preview_stats.update(shape=shape, solids=solids, solidBounds=solid_bounds,
                             solidProperties=properties, bounds=coordinates,
                             volume=volume, area=area, faces=face_count,
                             faceSurfaces=[faces for _, faces, _, _ in surfaces])
    return shape


def _greatest_tolerance(shape):
    from OCP.ShapeAnalysis import ShapeAnalysis_ShapeTolerance
    return ShapeAnalysis_ShapeTolerance().Tolerance(shape.wrapped, 1)


def _diagonal(shape):
    from OCP.Bnd import Bnd_Box
    from OCP.BRepBndLib import BRepBndLib
    box = Bnd_Box()
    BRepBndLib.Add_s(shape.wrapped, box, False)
    return 0.0 if box.IsVoid() else math.sqrt(box.SquareExtent())


def _boundary_gap(solid, allowed=0.0):
    """The widest gap in a solid's boundary beyond what it may have, or None.

    BRepCheck tests each edge and vertex only against its own tolerance, and
    OpenCascade hides a failed operation by raising that to the size of the
    failure. A great tolerance alone is no fault: touching text outlines and
    some sound shells have one. So measure where such an edge's curve and ends
    really are, on every face it bounds. Gaps up to `allowed` are accepted too.
    """
    greatest = _greatest_tolerance(solid)
    if greatest <= MIN_BOUNDARY_GAP_MM:
        return None
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Curve2d, BRepAdaptor_Surface
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_FACE
    from OCP.TopExp import TopExp
    from OCP.TopoDS import TopoDS
    from OCP.TopTools import TopTools_IndexedDataMapOfShapeListOfShape
    limit = max(allowed, min(MAX_BOUNDARY_GAP_MM, max(MIN_BOUNDARY_GAP_MM, _diagonal(solid) * BOUNDARY_GAP_RATIO)))
    if greatest <= limit:
        return None
    edges, widest = TopTools_IndexedDataMapOfShapeListOfShape(), None
    TopExp.MapShapesAndAncestors_s(solid.wrapped, TopAbs_EDGE, TopAbs_FACE, edges)
    for index in range(1, edges.Extent() + 1):
        edge = TopoDS.Edge(edges.FindKey(index))
        ends = [(BRep_Tool.Pnt_s(vertex), BRep_Tool.Parameter_s(vertex, edge))
                for vertex in (TopExp.FirstVertex_s(edge), TopExp.LastVertex_s(edge))
                if not vertex.IsNull() and BRep_Tool.Tolerance_s(vertex) > limit]
        loose = BRep_Tool.Tolerance_s(edge) > limit
        if not ends and not loose:
            continue
        curve = None if BRep_Tool.Degenerated_s(edge) else BRepAdaptor_Curve(edge)
        # Pairs of points that a sound boundary has in one place.
        pairs = [] if curve is None else [(point, curve.Value(parameter)) for point, parameter in ends]
        for face in map(TopoDS.Face, edges.FindFromIndex(index)):
            surface = BRepAdaptor_Surface(face, False)
            # A seam has one trim on each side of its face.
            for side in (edge, TopoDS.Edge(edge.Reversed())) if BRep_Tool.IsClosed_s(edge, face) else (edge,):
                trim = BRepAdaptor_Curve2d(side, face)

                def on_face(parameter):
                    position = trim.Value(parameter)
                    return surface.Value(position.X(), position.Y())
                pairs += [(point, on_face(parameter)) for point, parameter in ends]
                if curve is not None and loose:
                    first, last = curve.FirstParameter(), curve.LastParameter()
                    parameters = [first + (last - first) * step / 32 for step in range(33)]
                    pairs += [(curve.Value(parameter), on_face(parameter)) for parameter in parameters]
        for point, other in pairs:
            distance = point.Distance(other)
            if distance > limit and (widest is None or distance > widest[0]):
                widest = distance, list(point.Coord()), edge, greatest
    return widest


@contextmanager
def sound_clean_steps(cq):
    """Leave a solid as it is where CadQuery's clean step would break it.

    Booleans and extrusions merge the faces they split by default. Merging
    sphere faces whose seam crosses the cap that remains leaves edges some
    millimetres off (see _boundary_gap). The faces stay split there; every
    other clean step gives the same result as before.
    """
    import cadquery.func as functions
    from cadquery.occ_impl import shapes
    from OCP.ShapeFix import ShapeFix_ShapeTolerance

    def guarded(clean):
        def sound(shape):
            tolerance = _greatest_tolerance(shape)
            cleaned = clean(shape)
            if _greatest_tolerance(cleaned) <= tolerance or _boundary_gap(cleaned, tolerance) is None:
                return cleaned
            # Cleaning raised the tolerances of the edges both solids share.
            ShapeFix_ShapeTolerance().LimitTolerance(shape.wrapped, 0.0, tolerance)
            return cq.Shape.cast(shape.wrapped)
        return sound

    method, function = cq.Shape.clean, shapes.clean
    cq.Shape.clean, shapes.clean = guarded(method), guarded(function)
    functions.clean = shapes.clean
    try:
        yield
    finally:
        cq.Shape.clean, shapes.clean, functions.clean = method, function, function


@contextmanager
def safe_tapers():
    """Make the tapered extrusions of outlines with splines in LAD (see tapers.py).

    OpenCascade's operation crashes or hangs on some of them, which nothing can
    tell before it runs, and fails on most others. It still makes all others.
    """
    from cadquery.occ_impl import shapes
    from OCP.BRepAdaptor import BRepAdaptor_Curve
    from OCP.GeomAbs import GeomAbs_Circle, GeomAbs_Ellipse, GeomAbs_Line
    from OCP.TopAbs import TopAbs_EDGE
    from OCP.TopExp import TopExp_Explorer
    from OCP.TopoDS import TopoDS

    prism, feature = shapes.LocOpe_DPrism, shapes.BRepFeat_MakeDPrism

    def has_splines(face):
        edges = TopExp_Explorer(face, TopAbs_EDGE)
        while edges.More():
            if BRepAdaptor_Curve(TopoDS.Edge(edges.Current())).GetType() not in (GeomAbs_Line, GeomAbs_Circle, GeomAbs_Ellipse):
                return True
            edges.Next()
        return False

    def make_prism(face, *sizes):
        if not has_splines(face):
            return prism(face, *sizes)
        from tapers import SplineTaper
        return SplineTaper(face, *sizes)

    class Feature(feature):  # CadQuery asks whether an operation is one of these.
        def __new__(cls, base, face, *options):
            if not has_splines(face):
                return super().__new__(cls)
            from tapers import spline_feature
            return spline_feature(base, face, *options)

    shapes.LocOpe_DPrism, shapes.BRepFeat_MakeDPrism = make_prism, Feature
    try:
        yield
    finally:
        shapes.LocOpe_DPrism, shapes.BRepFeat_MakeDPrism = prism, feature


@contextmanager
def safe_text():
    """Refuse text in a font that OpenCascade could not open.

    It goes on without the font then, and crashes on reading its measurements.
    It opens only fonts with outlines, so no color emoji or bitmap fonts, and
    only for a size above its tolerance; for any other size it makes no font.
    """
    from OCP.StdPrs import StdPrs_BRepFont, StdPrs_BRepTextBuilder

    # Read from the class itself, these are methods and can be put back as such.
    initialize, perform = vars(StdPrs_BRepFont)["__init__"], vars(StdPrs_BRepTextBuilder)["Perform"]

    def check(font, name):
        opened = font.FTFont()
        if opened is None:
            raise ValueError("The font size of text must be more than 0.00001 mm.")
        if not opened.IsValid():
            raise ValueError(f"OpenCascade cannot make text in {name}. Text needs a font with outlines; color emoji and bitmap "
                             "fonts have only images. Use another font, such as Arial, and draw an emoji or symbol with curves.")

    def checked_initialize(font, *args, **options):
        initialize(font, *args, **options)
        if args or options:  # A font made without arguments is opened later.
            name = args[0] if args else options.get("theFontName", options.get("theFontPath"))
            check(font, f'the font "{name.ToCString()}"')

    def checked_perform(builder, theFont, *args, **options):
        check(theFont, "this font")
        return perform(builder, theFont, *args, **options)

    StdPrs_BRepFont.__init__, StdPrs_BRepTextBuilder.Perform = checked_initialize, checked_perform
    try:
        yield
    finally:
        StdPrs_BRepFont.__init__, StdPrs_BRepTextBuilder.Perform = initialize, perform


def validate_boundary(shape, inputs=()):
    """Reject solids whose edges really miss their faces (see _boundary_gap).

    Only builds that check a design while it is made call this: a saved design
    was accepted before, and must still display. So were its imported parts,
    given as `inputs`, (greatest tolerance, diagonal) of each. What a program
    makes of them may be as loose as they are, also after scaling them.
    """
    from OCP.TopAbs import TopAbs_EDGE
    from OCP.TopExp import TopExp
    from OCP.TopTools import TopTools_IndexedMapOfShape
    if _greatest_tolerance(shape) <= MIN_BOUNDARY_GAP_MM:
        return
    size = _diagonal(shape)
    allowed = max((tolerance * max(1, size / diagonal) for tolerance, diagonal in inputs), default=0.0)
    for index, solid in enumerate(_shape_entities(shape, "Solid")):
        gap = _boundary_gap(solid, allowed)
        if gap is None:
            continue
        distance, point, edge, tolerance = gap
        edges = TopTools_IndexedMapOfShape()
        TopExp.MapShapes_s(shape.wrapped, TopAbs_EDGE, edges)
        raise ModelError(
            f"The boundary of solid[{index}] is broken: an edge misses a face or vertex it should meet by {distance:.4g} mm "
            f"near [" + ", ".join(f"{value:.6g}" for value in point) + "] mm. "
            "The operation that made this edge failed, although OpenCascade reports the solid as valid. "
            "For a shell, try another thickness, hollowing in the other direction, or cutting an offset body instead; "
            "for a fillet, another radius; for a Boolean, parts that overlap clearly rather than nearly touch.",
            diagnostic={"stage": "native_validation", "geometryScope": _validation_scope.get(), "omittedFailures": 0,
                        "failures": [{"status": "BoundaryGap",
                                      "entity": {"kind": "edge", "index": edges.FindIndex(edge) - 1,
                                                 "owners": [{"solidIndex": index}]},
                                      "tolerance": tolerance, "maxDeviation": distance, "maxDeviationPoint": point}]})


def validate_faces(shape):
    """Refuse solids with a face that bounds nothing, such as one left inside.

    OpenCascade marks it INTERNAL or EXTERNAL and finds the solid valid. STEP
    cannot hold it, so verification would only find another area. A face too
    small for that does no harm, nor do edges and vertices that lie loose in a
    solid or a face. Called for the same builds as `validate_boundary`.
    """
    import cadquery as cq
    from OCP.TopAbs import TopAbs_EXTERNAL, TopAbs_FACE, TopAbs_INTERNAL
    from OCP.TopExp import TopExp
    from OCP.TopTools import TopTools_IndexedMapOfShape

    def indices(owner):
        faces = TopTools_IndexedMapOfShape()
        TopExp.MapShapes_s(owner.wrapped, TopAbs_FACE, faces)
        return faces

    for solid_index, solid in enumerate(_shape_entities(shape, "Solid")):
        loose = [face for face in _faces(solid) if face.Orientation() in (TopAbs_INTERNAL, TopAbs_EXTERNAL)]
        if not loose:
            continue
        area = _shape_measurements(solid)[0]
        # What validate_step_roundtrip allows a part's area to change by.
        if (sum(_shape_measurements(cq.Face(face))[0] for face in loose)
                <= max(1e-6 * area, 4 * GEOMETRY_TOLERANCE_MM * math.sqrt(area / 6))):
            continue
        everywhere, own = indices(shape), indices(solid)
        failures = [{"status": "LooseFace", "bounds": exact_bounds(cq.Face(face)),
                     "entity": {"kind": "face", "index": everywhere.FindIndex(face) - 1,
                                "owners": [{"solidIndex": solid_index, "localIndex": own.FindIndex(face) - 1}]}}
                    for face in loose[:MAX_VALIDATION_FAILURES]]
        raise ModelError(
            f"solid[{solid_index}] has " + ("a face inside that bounds" if len(loose) == 1 else f"{len(loose)} faces inside that bound") +
            " nothing: " + "; ".join(
                f"face[{failure['entity']['owners'][0]['localIndex']}], bounds (mm): "
                "[" + ", ".join(f"{round(value, 4) + 0:g}" for value in failure["bounds"]) + "]" for failure in failures[:4]) + ". "
            "Splitting a solid with a face that ends inside it leaves one; so can cutting it with a tool that crosses "
            "itself. Split with faces that pass right through the solid, and cut with separate tools that do not cross "
            "themselves. If the solid has no cavities, cq.Solid.makeSolid(solid.outerShell()) also removes such faces.",
            diagnostic={"stage": "native_validation", "geometryScope": _validation_scope.get(), "failures": failures,
                        "omittedFailures": len(loose) - len(failures)})


def _only_solids(shape):
    """Whether a shape holds nothing but solids. It can have empty groups, or no solid at all."""
    if shape.ShapeType() == "Compound":
        return all(map(_only_solids, shape))
    return shape.ShapeType() in {"Solid", "CompSolid"}


def _returned_solids(value, name, kinds, cq):
    """The shape of a value a program returned, called `name` in messages, if it holds solids only.

    `kinds` names what the value can be, for a message about any other.
    """
    if isinstance(value, cq.Workplane):
        shapes = [item for item in value.vals() if isinstance(item, cq.Shape)]
        if not shapes:
            others = sorted({type(item).__name__ for item in value.vals()})
            raise ModelError(f"{name} is a Workplane that holds {', '.join(others) or 'nothing'} instead of solids. "
                             "Use the Workplane of the operation that makes the solid.")
        value = shapes[0] if len(shapes) == 1 else cq.Compound.makeCompound(shapes)
    if not isinstance(value, cq.Shape):
        kind = "None" if value is None else type(value).__name__
        raise ModelError(f"{name} must be a CadQuery {kinds}, not {kind}."
                         + (" Put several parts in an Assembly." if isinstance(value, (list, tuple, dict, set)) else ""))
    if not _only_solids(value):
        raise ModelError(f"{name} must contain only closed solids; remove construction wires, faces and tools from it.")
    if not _shape_entities(value, "Solid"):
        raise ModelError(f"{name} contains no solid: the operation that made it produced none. A cut may have removed "
                         "everything, or the shapes of an intersection may not overlap. Check their dimensions and positions.")
    return value


def program_result(result, cq):
    """The solids that a program assigned to `result` as one shape, and their Assembly if it is one.

    A group without parts beside others is fine, but a part without a solid
    would go missing unnoticed.
    """
    from OCP.TopoDS import TopoDS_Shape
    name = "Python design result"
    if isinstance(result, TopoDS_Shape):
        if result.IsNull():
            raise ModelError(f"{name} is a null shape: the operation that made it failed. Check the operation's inputs.")
        result = cq.Shape.cast(result)
    if not isinstance(result, cq.Assembly):
        return _returned_solids(result, name, "Shape, Workplane or Assembly", cq), None
    refuse_deep_nesting(result)
    parts = [node for _, node in result.traverse() if node.obj is not None]
    if not parts:
        raise ModelError(f"{name} is an Assembly without parts. Add at least one solid to it.")
    for part in parts:
        unnamed = re.fullmatch(GENERATED_PART_NAME, part.name.strip())
        _returned_solids(part.obj, "An Assembly part without a name" if unnamed else f"Assembly part {part.name!r}",
                         "Shape or Workplane", cq)
    return result.toCompound(), result


def _flat_outline(face, solid):
    """A point in an outline of a solid's `face`, other than its only one, that
    has no width, and whether no other face has the outline's edges. Those lie
    loose on the face, which is sound. Otherwise the face touches another one
    along a line there."""
    from OCP.BRepAdaptor import BRepAdaptor_Curve2d, BRepAdaptor_Surface
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_FACE, TopAbs_FORWARD, TopAbs_REVERSED
    from OCP.TopExp import TopExp, TopExp_Explorer
    from OCP.TopoDS import TopoDS, TopoDS_Iterator
    from OCP.TopTools import TopTools_IndexedDataMapOfShapeListOfShape
    from OCP.gp import gp_Pnt, gp_Vec
    if face.NbChildren() < 2:
        return None
    surface, outlines = BRepAdaptor_Surface(TopoDS.Face(face), False), TopoDS_Iterator(face)
    while outlines.More():
        wire, area, length, edges = outlines.Value(), 0.0, 0.0, []
        outlines.Next()
        point, across, along = None, gp_Vec(), gp_Vec()
        explorer = TopExp_Explorer(wire, TopAbs_EDGE)
        while explorer.More():
            edge = TopoDS.Edge(explorer.Current())
            explorer.Next()
            edges.append(edge)
            curve = BRepAdaptor_Curve2d(edge, TopoDS.Face(face))
            first, last = curve.FirstParameter(), curve.LastParameter()
            path = [curve.Value(first + (last - first) * step / 16).Coord() for step in range(17)]
            if point is None:
                origin, point = path[0], gp_Pnt()
                surface.D1(*path[8], point, across, along)
                scale = across.Magnitude(), along.Magnitude()
            path = [[(value - start) * size for value, start, size in zip(place, origin, scale)] for place in path]
            length += sum(map(math.dist, path, path[1:]))
            swept = sum(a[0] * b[1] - a[1] * b[0] for a, b in zip(path, path[1:])) / 2
            area += {TopAbs_FORWARD: swept, TopAbs_REVERSED: -swept}.get(edge.Orientation(), 0)  # Others lie inside.
        if point is not None and abs(area) <= length * GEOMETRY_TOLERANCE_MM / 2:
            owners = TopTools_IndexedDataMapOfShapeListOfShape()
            TopExp.MapShapesAndAncestors_s(solid.wrapped, TopAbs_EDGE, TopAbs_FACE, owners)
            return point.Coord(), all(owner.IsSame(face) for edge in edges for owner in owners.FindFromKey(edge))
    return None


def _line_contact(solid):
    """A point where a solid touches itself along a line, on an edge that more
    than two faces meet in or in an outline without width. Failing that, one on
    a loose edge, as from `_flat_outline`, or None."""
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Curve
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_FACE
    from OCP.TopExp import TopExp
    from OCP.TopTools import TopTools_IndexedDataMapOfShapeListOfShape
    from OCP.TopoDS import TopoDS
    owners = TopTools_IndexedDataMapOfShapeListOfShape()
    TopExp.MapShapesAndAncestors_s(solid.wrapped, TopAbs_EDGE, TopAbs_FACE, owners)
    for index in range(1, owners.Extent() + 1):
        edge = TopoDS.Edge(owners.FindKey(index))
        # A seam bounds its one face twice.
        if owners.FindFromIndex(index).Extent() > 2 and not BRep_Tool.Degenerated_s(edge):
            curve = BRepAdaptor_Curve(edge)
            return curve.Value((curve.FirstParameter() + curve.LastParameter()) / 2).Coord(), False
    found = [contact for face in _shape_entities(solid, "Face") if (contact := _flat_outline(face.wrapped, solid))]
    return min(found, key=lambda contact: contact[1], default=None)


def _line_contact_message(contact):
    point, loose = contact
    place = "near [" + ", ".join(f"{round(value, 3) + 0:g}" for value in point) + "] mm"
    if loose:
        return (f"An edge lies on a face {place} without dividing it, which LAD cannot display. Close it to an outline "
                "or extend it across the whole face, so that it divides the face, or cut a groove instead.")
    return f"The solid touches itself along a line {place}, so it has no wall there. " + CONTACT_REMEDY


def validate_step_roundtrip(shape, cq, step_path, preview_stats=None):
    """Reject lossy STEP conversion before publishing a candidate's preview.

    Compare unordered physical parts, never native feature indices: STEP can
    reorder bodies or split faces. Keep the original native shape for picking,
    measurements and final commit, and share measurements only within this
    build's explicit single-use preview handoff.
    """
    expected = preview_stats
    if expected is None:
        expected = {}
        validate_shape(shape, preview_stats=expected)
    if expected.get("shape") is not shape:
        raise ModelError("STEP verification measurements belong to a different build.")
    actual = {}
    try:
        if not 0 < Path(step_path).stat().st_size <= MAX_GEOMETRY_BYTES:
            raise ModelError("The STEP design is empty or exceeds 512 MB.")
        with validation_scope("step_readback"):
            # STEP keeps no tolerance per edge. Reading estimates one from a
            # few samples, often just below the edge's actual gap, and makes
            # trims anew to our read precision. The design's own greatest
            # tolerance, which the file declares, and that precision are fine.
            imported = import_step(step_path, cq, validate=False)
            apply_geometry_tolerance(imported, _greatest_tolerance(shape) + GEOMETRY_TOLERANCE_MM)
            validate_shape(imported, preview_stats=actual)
    except Exception as error:
        raise ModelError(f"Design failed STEP verification before acceptance: {error}",
                         diagnostic=getattr(error, "diagnostic", None) or {
                             "stage": "step_readback", "geometryScope": "step_readback"}) from error
    before, after = expected["solidProperties"], actual["solidProperties"]
    if len(before) != len(after):
        contact = next((found for found in map(_line_contact, _shape_entities(shape, "Solid")) if found and not found[1]), None)
        raise ModelError(f"Design failed STEP verification: expected {len(before)} closed solids, received {len(after)}."
                         + (f" {_line_contact_message(contact)}" if contact else ""),
                         diagnostic={"stage": "step_geometry_comparison", "geometryScope": "step_readback",
                                     "expectedSolids": len(before), "receivedSolids": len(after)})
    # Bounds and centroids use a linear tolerance relative to each part's own
    # size, independent of world-space translation. STEP moves trims within
    # their edges' tolerance, so measures may differ by a small fraction, or on
    # small or thin parts by what the linear tolerance is worth: the change of
    # a cube of the part's area when one side moves by it.
    def tolerance(part):
        bounds = part["bounds"]
        return max(GEOMETRY_TOLERANCE_MM,
                   1e-6 + math.hypot(*(bounds[i + 3] - bounds[i] for i in range(3))) * 1e-7)

    ordered = sorted(before, key=lambda part: part["bounds"][0])
    starts = [part["bounds"][0] for part in ordered]
    maximum_tolerance = max(map(tolerance, before))
    def candidates(part):
        return range(bisect_left(starts, part["bounds"][0] - maximum_tolerance),
                     bisect_right(starts, part["bounds"][0] + maximum_tolerance))

    def equivalent(original, part):
        linear, side = tolerance(original), math.sqrt(original["area"] / 6)
        return (all(abs(a - b) <= linear for key in ("bounds", "centroid")
                    for a, b in zip(original[key], part[key]))
                and all(math.isclose(original[key], part[key], rel_tol=1e-6, abs_tol=allowance)
                        for key, allowance in (("volume", linear * side * side), ("area", 4 * linear * side))))

    owners, assigned = {}, {}
    for source_index, part in enumerate(after):
        # Prefer a free equivalent part. Near-coincident parts can have
        # overlapping tolerance ranges, so a greedy match alone is not enough:
        # an augmenting path must be able to reassign earlier matches.
        available = next((index for index in candidates(part)
                          if index not in owners and equivalent(ordered[index], part)), None)
        if available is not None:
            owners[available], assigned[source_index] = source_index, available
            continue
        from collections import deque
        pending, parents, visited = deque([source_index]), {}, {source_index}
        while pending and available is None:
            current = pending.popleft()
            for index in candidates(after[current]):
                if index in parents or not equivalent(ordered[index], after[current]):
                    continue
                parents[index] = current
                if index not in owners:
                    available = index
                    break
                previous = owners[index]
                if previous not in visited:
                    visited.add(previous)
                    pending.append(previous)
        if available is None:
            part = after[source_index]
            raise ModelError("Design failed STEP verification: conversion changed a part's volume, surface area, dimensions or position. "
                             f"No original part matches STEP readback solid[{source_index}]: "
                             f"volume={part['volume']:.12g} mm³, area={part['area']:.12g} mm², "
                             f"bounds={part['bounds']}, centroid={part['centroid']}.",
                             diagnostic={"stage": "step_geometry_comparison", "geometryScope": "step_readback",
                                         "unmatchedReadbackSolid": source_index, "readbackProperties": part})
        while available is not None:
            current = parents[available]
            previous = assigned.get(current)
            owners[available], assigned[current] = current, available
            available = previous


def validate_part_color(color):
    """Validate the sRGB color and optional alpha opacity shared by previews and saved parts."""
    if (not isinstance(color, dict) or not {"red", "green", "blue"} <= set(color) <= {"red", "green", "blue", "alpha"}
            or any(isinstance(value, bool) or not isinstance(value, (int, float))
                   or not 0 <= value <= 1 or not math.isfinite(value) for value in color.values())):
        raise ModelError("Part colors must contain finite sRGB red, green and blue values, "
                         "with an optional alpha, between 0 and 1.")
    return color


def assembly_part_color(color):
    if color is None:
        return None
    import cadquery as cq
    if not isinstance(color, cq.Color):
        raise ModelError("Assembly colors must be CadQuery Color values.")
    # CadQuery returns Quantity_TOC_sRGB from toTuple, not OCCT's linear RGB.
    red, green, blue, alpha = color.toTuple()
    # Opaque colors keep their three-component metadata.
    values = {"red": red, "green": green, "blue": blue}
    if alpha != 1:
        values["alpha"] = alpha
    return validate_part_color(values)


def print_down_direction(value):
    """Validate a pinned 3D printing direction: the world-space outward
    direction that faces the build plate."""
    shown = "A part's 3D printing direction is not valid."
    try:
        direction = assembly_numbers(value, 3, "metadata lad_print_down")
    except AssemblyMotionError as error:
        raise ModelError(str(error), shown=shown) from error
    length = math.hypot(*direction)
    if length < 1e-9:
        raise ModelError("Assembly metadata lad_print_down must be a nonzero direction.", shown=shown)
    if math.isinf(length):
        raise ModelError("Assembly metadata lad_print_down is too large.", shown=shown)
    return [item / length for item in direction]


def refuse_deep_nesting(assembly):
    """Refuse an assembly with a part inside more subassemblies than the app
    shows, before CadQuery, which reads each level inside the last, runs out
    of stack. validate_parts checks the exact depth of the parts made of it."""
    pending = [(assembly, 0)]
    while pending:
        node, depth = pending.pop()
        # The unnamed root of an assembly is no part's folder.
        if node.shapes and depth - 1 > MAX_PART_DEPTH:
            raise nested_too_deeply(node.name)
        if depth < sys.getrecursionlimit():
            pending.extend((child, depth + 1) for child in node.children)


def nested_too_deeply(name):
    return ModelError(f"The assembly part {quoted(name)} is nested too deeply; a part can be inside at most "
                      f"{MAX_PART_DEPTH} subassemblies.")


def assembly_parts(assembly, shape, print_down=None):
    """Keep named assembly structure mapped to the exported solid ordering.

    Locations are composed in the same parent-before-child order as CadQuery's
    Assembly iterator. Shape identity includes the native location, so repeated
    instances of one shape map to their own bodies without comparing geometry
    or changing the model's coordinates. Pinned printing directions are
    inherited like colors and recorded per solid in `print_down`.
    """
    import cadquery as cq
    import unicodedata
    solids = _shape_entities(shape, "Solid")
    by_hash = {}
    for index, solid in enumerate(solids):
        by_hash.setdefault(solid.hashCode(), []).append(index)
    claimed = set()
    name_counts, explicit_ids = {}, set()

    def supplied_name(node):
        name = unicodedata.normalize("NFC", node.name.strip())
        # CadQuery generates UUID names when none was supplied. Those change
        # on every execution and must not become labels or persistent IDs.
        return "" if re.fullmatch(GENERATED_PART_NAME, name) else name

    for _, node in assembly.traverse():
        name = supplied_name(node)
        if node is not assembly and name:
            name_counts[name] = name_counts.get(name, 0) + 1
        identity = node.metadata.get("lad_id")
        if identity is not None:
            if not isinstance(identity, str) or not identity.strip():
                raise ModelError("Assembly metadata lad_id must be a nonempty string.", shown=INVALID_PART_ID)
            identity = unicodedata.normalize("NFC", identity)
            if identity in explicit_ids:
                raise ModelError(f"Assembly metadata lad_id must be unique: {identity!r}.",
                                 shown=f"Two parts have the same ID: {quoted(identity)}.")
            explicit_ids.add(identity)
    generated_ids = set(explicit_ids)

    def generated_id(candidate):
        # Explicit IDs stay as they are so user-created folder IDs can be
        # reused in new model programs. Keep generated fallback namespaces
        # from colliding with any such user-supplied identity.
        while (identity := fitted_id(candidate)) in generated_ids:
            candidate = f"generated:{candidate}"
        generated_ids.add(identity)
        return identity

    def fitted_id(candidate):
        # The names of many levels can make an ID longer than an ID can be.
        data = candidate.encode("utf-8", "surrogatepass")
        if len(data) <= MAX_ID_BYTES:
            return candidate
        return f"{candidate.partition(':')[0]}:{hashlib.sha256(data).hexdigest()}"

    def visit(node, parent_location, path, parent_color=None, parent_down=None):
        location = parent_location * node.loc
        color = assembly_part_color(node.color) if node.color is not None else parent_color
        down = (print_down_direction(node.metadata["lad_print_down"])
                if node.metadata.get("lad_print_down") is not None else parent_down)
        name = supplied_name(node)
        if node.metadata.get("lad_id") is not None:
            identity = unicodedata.normalize("NFC", node.metadata["lad_id"])
        elif node is assembly:
            identity = generated_id("root")
        elif name and name_counts[name] == 1:
            identity = generated_id(f"name:{name}")
        else:
            identity = generated_id("path:" + json.dumps(path, ensure_ascii=False, separators=(",", ":")))
        indices = []
        for own_shape in node.shapes:
            for solid in _shape_entities(own_shape.moved(location), "Solid"):
                matches = by_hash.get(solid.hashCode(), [])
                index = next((i for i in matches if solid.isSame(solids[i])), None)
                if index is None:
                    raise ModelError("Could not match an assembly part to the final design.")
                # OCCT's solid map collapses coincident references to the same
                # native solid. Give such a body one owner, matching its mesh.
                if index not in claimed:
                    claimed.add(index)
                    indices.append(index)
                    if down is not None and print_down is not None:
                        print_down[index] = down
        children = []
        is_folder = identity.startswith(("user-folder:", "folder:"))
        if len(indices) > 1 or (indices and (node.children or is_folder)):
            # Imported compounds often represent a PCB or another assembly
            # without body names. Keep that logical folder while exposing
            # every contained solid for independent selection and visibility.
            for number, index in enumerate(indices):
                body = {"id": generated_id("body:" + json.dumps([identity, number], ensure_ascii=False, separators=(",", ":"))),
                        "name": (name or "Body") if len(indices) == 1 else f"Part {number + 1}",
                        "solidIndices": [index], "children": None}
                if color is not None:
                    body["color"] = color
                children.append(body)
            indices = []
        for index, child in enumerate(node.children):
            part = visit(child, location, path + [supplied_name(child) or f"@{index}"], color, down)
            if part is not None:
                children.append(part)
        if not indices and not children:
            return None
        if not name:
            name = "Parts" if children else f"Part {indices[0] + 1}"
        part = {"id": identity, "name": name, "solidIndices": indices,
                "children": children if children or is_folder else None}
        if indices and color is not None:
            part["color"] = color
        return part

    root = visit(assembly, cq.Location(), [])
    if claimed != set(range(len(solids))):
        raise ModelError("Assembly parts do not cover every solid in the final design.")
    # A default empty Assembly is just a container for its named children.
    if root and not supplied_name(assembly) and not assembly.shapes and not assembly.metadata.get("lad_id"):
        return validate_parts(root["children"], len(solids))
    return validate_parts([root] if root else [], len(solids))


def compound_assembly_from_aliases(shape, namespace, cq):
    """Infer preview labels from exact shape aliases in compound programs.

    This auxiliary Assembly is never exported or used to replace the result.
    Native identity, including location, is the only matching criterion; no
    guessed geometry or geometric proximity is used to associate a variable.
    """
    if shape.ShapeType() != "Compound":
        return None
    ignored = {"result", "imported_model", "tmp", "temp", "shape", "solid", "s", "value", "tool", "cutter"}
    preferred = {"base": 0, "lid": 1, "pcb": 2, "board": 3}
    aliases = {}
    for name, value in namespace.items():
        if name.startswith("_") or name.lower() in ignored or name.lower().startswith(("tmp_", "temp_", "tool_")):
            continue
        if isinstance(value, cq.Workplane):
            values = value.vals()
            value = values[0] if len(values) == 1 else None
        if isinstance(value, cq.Shape) and not value.isNull():
            aliases.setdefault(value.hashCode(), []).append((name, value))

    def alias_for(child):
        matches = [(name, value) for name, value in aliases.get(child.hashCode(), []) if child.isSame(value)]
        return min(matches, key=lambda pair: (preferred.get(pair[0].lower(), 4), pair[0]))[0] if matches else None

    solids = _shape_entities(shape, "Solid")
    solid_indices = {}
    for index, solid in enumerate(solids):
        solid_indices.setdefault(solid.hashCode(), []).append((index, solid))
    used_ids = set()
    found_alias = False

    def identity(candidate, path):
        if candidate in used_ids:
            candidate = "legacy-instance:" + json.dumps(path, separators=(",", ":"))
        used_ids.add(candidate)
        return candidate

    def filled(group):
        return [child for child in group if _shape_entities(child, "Solid")]

    def make_node(child, path, label=None, identifier=None, keep_compound=False):
        nonlocal found_alias
        alias = alias_for(child)
        found_alias = found_alias or alias is not None
        child_solids = _shape_entities(child, "Solid")
        first = next(index for index, solid in solid_indices[child_solids[0].hashCode()]
                     if child_solids[0].isSame(solid))
        alias_label = alias.replace("_", " ") if alias else ""
        name = label or (alias_label[:1].upper() + alias_label[1:] if alias else f"Part {first + 1}")
        part_id = identity(identifier or (f"legacy:{alias}" if alias else
                           f"solid/{first}" if len(child_solids) == 1 else
                           "legacy-group:" + json.dumps(path, separators=(",", ":"))), path)
        if child.ShapeType() == "Compound" and not keep_compound:
            node = cq.Assembly(name=name, metadata={"lad_id": part_id})
            for index, nested in enumerate(filled(child)):
                node.add(make_node(nested, path + [index]))
            return node
        return cq.Assembly(child, name=name, metadata={"lad_id": part_id})

    children = filled(shape)
    child_names = [alias_for(child) for child in children]
    recognized = {name.lower(): index for index, name in enumerate(child_names) if name and name.lower() in preferred}
    case_indices = set()
    root = cq.Assembly()
    if {"base", "lid"} <= recognized.keys() and ("pcb" in recognized or "board" in recognized):
        case = cq.Assembly(name="Case", metadata={"lad_id": "case"})
        used_ids.add("case")
        for name in ("base", "lid"):
            index = recognized[name]
            case_indices.add(index)
            case.add(make_node(children[index], [index], name.capitalize(), f"case-{name}", keep_compound=True))
        root.add(case)
    for index, child in enumerate(children):
        if index in case_indices:
            continue
        if case_indices and child_names[index] and child_names[index].lower() in {"pcb", "board"}:
            root.add(make_node(child, [index], "PCB", "pcb", keep_compound=True))
        else:
            root.add(make_node(child, [index]))
    return root if found_alias else None


class LADBuildMode:
    """The program's `lad` value. `lad.print` is true only while building the
    design's 3D printing version. A program that never reads it has no
    distinct printing version, so its ordinary geometry serves both.

    `lad.checking` is true only in builds checking a design while it is made,
    the agent's builds and the validation of the design it delivers, and
    false when a saved design is displayed. A program guards its design
    intent with it, raising when a check fails; its geometry never depends on
    it, so both builds earn one validation receipt.
    """
    __slots__ = ("_printing", "printing_read", "checking")

    def __init__(self, printing, checking=False):
        self._printing = bool(printing)
        self.printing_read = False
        self.checking = bool(checking)

    @property
    def print(self):
        self.printing_read = True
        return self._printing

    def __repr__(self):
        return "lad"


PROGRAM_MODULE = "__lad_model__"


@contextmanager
def program_module():
    """Forget the program's module when its build ends, for the next program's."""
    try:
        yield
    finally:
        sys.modules.pop(PROGRAM_MODULE, None)


def mark_program_start():
    """Leave a FIFO in the app's build folder just before the program runs.

    The program can write whatever this worker can, so the app then no longer
    takes a failure for one of LAD's own installation. The sandbox lets no
    process inside it remove a FIFO.
    """
    folder = os.environ.get("LAD_MODEL_OUTPUT")
    if folder:
        os.mkfifo(Path(folder) / ".program", 0o600)


@program_module()
def build_script(script, cq, source_asset=None, input_assets=None, preview_stats=None, printing=False,
                 validated_inputs=None, exact=True, validate_inputs=False, checking=False):
    """Run ordinary Python with the installed CadQuery/OpenCascade APIs.

    This is intentionally not a Python-language security boundary. The native
    app applies a macOS process sandbox restricting files, subprocesses and
    networking. CLI callers must apply equivalent isolation for untrusted code.
    `validated_inputs` reads and keeps native copies of imported inputs;
    `exact` False defers the result's exact checks (see validate_shape).
    `validate_inputs` validates the inputs, as the build importing them into a
    design does; otherwise they are a design's trusted inputs (trusted_input).
    `checking` sets `lad.checking` (see LADBuildMode).
    """
    import resource
    # Bound individual files (including stderr) before generated Python runs.
    # The hard limit cannot be raised again by the model's process.
    _, hard = resource.getrlimit(resource.RLIMIT_FSIZE)
    ceiling = MAX_GEOMETRY_BYTES
    if hard != resource.RLIM_INFINITY:
        ceiling = min(ceiling, hard)
    resource.setrlimit(resource.RLIMIT_FSIZE, (ceiling, ceiling))
    import numpy as np
    build_mode = LADBuildMode(printing, checking)
    # Dataclasses, pickling and typing look a program's classes up in its module.
    program = sys.modules[PROGRAM_MODULE] = types.ModuleType(PROGRAM_MODULE)
    namespace = vars(program)
    namespace.update(cq=cq, math=math, np=np, lad=build_mode, imported_assets={})
    validated_inputs = validated_inputs or ValidatedInputs()
    for asset, path in input_assets or []:
        with validation_scope("input_asset", {"id": asset["id"], "name": asset["name"], "format": asset["format"]}):
            namespace["imported_assets"][asset["id"]] = validated_inputs.load(
                path.stem, cq, lambda path=path, asset=asset: import_input_asset(path, asset["format"], cq,
                                                                                  validate=validate_inputs))
    if source_asset is not None:
        import stat
        try:
            info = source_asset.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 0 < info.st_size <= MAX_GEOMETRY_BYTES:
                raise ModelError("The imported STEP asset must be a regular private file of at most 512 MB.")
            with validation_scope("source_step", {"name": source_asset.name, "format": "step"}):
                imported = validated_inputs.load("source", cq, lambda: import_step(source_asset, cq,
                                                                                  validate=validate_inputs))
            namespace["imported_model"] = imported
        except ModelError:
            raise
        except Exception as error:
            raise ModelError(f"Could not read the imported STEP geometry: {error}") from error
    validated_inputs.hand_over()
    # The program can change its inputs in place, so measure them before it runs.
    imported = [*namespace["imported_assets"].values()] + ([namespace["imported_model"]] if source_asset is not None else [])
    inputs = [(_greatest_tolerance(shape), _diagonal(shape)) for shape in imported] if checking else []
    mark_program_start()
    try:
        # Without this file's own `from __future__` imports.
        compiled = compile(script, "<LAD model>", "exec", dont_inherit=True)
        with sound_clean_steps(cq), safe_tapers(), safe_text():
            exec(compiled, namespace, namespace)
    except BaseException as error:
        # Keep SyntaxError/traceback line numbers useful to the Codex repair
        # loop, including SystemExit, which should never terminate the worker.
        line = getattr(error, "lineno", None)
        trace = error.__traceback__
        while trace is not None:
            if trace.tb_frame.f_code.co_filename == "<LAD model>":
                line = trace.tb_lineno
            trace = trace.tb_next
        location = f" at line {line}" if line else ""
        raise ModelError(f"Python design{location}: {type(error).__name__}: {error}") from error
    if "result" not in namespace:
        raise ModelError("Python design must assign its final Shape, Workplane or Assembly to result.")
    result, assembly = program_result(namespace["result"], cq)
    if checking:
        validate_faces(result)
    validate_shape(result, preview_stats=preview_stats, exact=exact)
    if checking:
        validate_boundary(result, inputs)
    result._lad_print_version = build_mode.printing_read
    if assembly is not None:
        print_down = {}
        result._lad_parts = assembly_parts(assembly, result, print_down)
        result._lad_print_down = print_down
        if "lad_motion" in assembly.metadata:
            result._lad_assembly_motion = validate_assembly_motion(assembly.metadata["lad_motion"], result._lad_parts)
    else:
        # Explicit Assemblies have a strict naming contract. For compound
        # programs, exact shape aliases provide optional preview labels while
        # ambiguous variables leave the generic per-solid labels intact.
        try:
            inferred = compound_assembly_from_aliases(result, namespace, cq)
            if inferred is not None:
                result._lad_parts = assembly_parts(inferred, result)
        except Exception:
            pass
    return result


def build_shape(spec, threads=1, asset_directory=None, preview_stats=None, validated_copies=None, exact=True):
    """`validated_copies` is the directory receiving copies of newly imported inputs."""
    validate_spec(spec)
    import cadquery as cq
    configure_threads(threads)
    source_asset = None
    if spec.get("sourceAsset"):
        if asset_directory is None:
            raise ModelError("The imported STEP asset directory is unavailable.")
        source_asset = Path(asset_directory) / "source.step"
    inputs = spec.get("inputAssets", [])
    if inputs and asset_directory is None:
        raise ModelError("The imported geometry asset directory is unavailable.")
    staged = [(asset, Path(asset_directory) / asset["path"]) for asset in inputs]
    validate_inputs = spec.get("validateInputs", False)
    # A build importing inputs into a design validates them itself.
    copies = {} if validate_inputs else {
        Path(name).name.removesuffix(VALIDATED_COPY_SUFFIX): Path(asset_directory) / name
        for name in [spec.get("sourceValidatedBREP")] + [asset.get("validatedBREP") for asset in inputs] if name}
    return build_script(spec["script"], cq, source_asset, staged, preview_stats=preview_stats,
                        printing=spec.get("print", False),
                        validated_inputs=ValidatedInputs(copies, None if validated_copies is None else Path(validated_copies)),
                        exact=exact, validate_inputs=validate_inputs, checking=spec.get("checking", False))


VALIDATED_COPY_SUFFIX = ".validated.brep"


class ValidatedInputs:
    """Session copies of a design's validated inputs, as this worker imported them.

    Translating an unchanged STEP or mesh input again in every build of a task
    repeats the same work. The app stages a native copy of each input that an
    earlier build of this worker and runtime imported, beside its unchanged
    original bytes, and takes each new copy written here.
    Copies are written and taken before the program runs, so they hold the
    shapes a program receives rather than anything it makes of them. A copy
    that cannot be read falls back to importing the original.
    """

    def __init__(self, staged=None, directory=None):
        self.staged, self.directory = staged or {}, directory

    def load(self, name, cq, read):
        copy = self.staged.get(name)
        if copy is not None:
            try:
                return read_validated_copy(copy, cq)
            except Exception:
                pass
        shape = read()
        if copy is None and self.directory is not None:
            path = self.directory / f"{name}{VALIDATED_COPY_SUFFIX}"
            try:
                write_brep(shape, path)
            except Exception:
                # A copy only saves later work; never fail this build for it.
                path.unlink(missing_ok=True)
        return shape

    def hand_over(self):
        """Wait until the app has taken the new copies, where it awaits any.

        The app stages the FIFO `inputs` when it does. Opening it tells the
        app that every copy is written; the app moves them out of the
        program's reach, then removes the FIFO.
        """
        fifo = None if self.directory is None else self.directory / "inputs"
        if fifo is None or not fifo.is_fifo():
            return
        reader = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
        try:
            while fifo.exists():
                time.sleep(0.001)
        finally:
            os.close(reader)


def read_validated_copy(path, cq):
    """Read an app-staged copy of an input this worker version already validated."""
    import stat
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 0 < info.st_size <= MAX_GEOMETRY_BYTES:
        raise ModelError("A validated input copy must be a regular private file of at most 512 MB.")
    shape = _read_brep_file(path, cq, "validated input copy")
    if shape.isNull() or not _only_solids(shape) or not 0 < len(_shape_entities(shape, "Solid")) <= 4_096:
        raise ModelError("The validated input copy does not contain closed solids.")
    return shape


def feature_id(kind, solid_index, local_index):
    return {"kind": kind, "solidIndex": solid_index, "localIndex": local_index}


class FeatureFinder:
    """Names the native vertex, edge or face a subshape of indexed solids is.

    Local indices follow `_shape_entities`, the order topology metadata and
    picking use. Each solid's map is built once, when first needed.
    """

    def __init__(self, solids):
        self.solids = solids
        self.maps = {}

    def find(self, shape, owners):
        from OCP.TopAbs import TopAbs_VERTEX, TopAbs_EDGE, TopAbs_FACE
        from OCP.TopTools import TopTools_IndexedMapOfShape
        kind = {TopAbs_VERTEX: "vertex", TopAbs_EDGE: "edge", TopAbs_FACE: "face"}.get(shape.ShapeType())
        if kind is None:
            return None
        for owner in owners:
            key = owner, kind
            if key not in self.maps:
                index = TopTools_IndexedMapOfShape()
                for entity in _shape_entities(self.solids[owner], kind.capitalize()):
                    index.Add(entity.wrapped)
                self.maps[key] = index
            found = self.maps[key].FindIndex(shape)
            if found:
                return feature_id(kind, owner, found - 1)
        return None


def closest_features(extrema, finder, first_owners, second_owners):
    """The features owning an extrema solution's closest points, or None where
    OpenCascade reports no supporting subshape."""
    result = []
    for support, owners in ((extrema.SupportOnShape1(1), first_owners), (extrema.SupportOnShape2(1), second_owners)):
        try:
            result.append(None if support.IsNull() else finder.find(support, owners))
        except Exception:
            result.append(None)
    return result


def exact_bounds(shape):
    """Use analytic geometry, never the display tessellation, for dimensions.

    A trimmed face reaches its farthest point in a direction on an edge or at
    a peak of its surface inside them, and a surface with a straight line
    through each of its points has no such peak. So all edges are measured
    first, then the faces whose surface reaches beyond them, farthest first.
    BRepBndLib.AddOptimal would instead estimate those faces from the
    parameter rectangle around their trims, which can include surface that
    was cut away or miss the real extreme. BndLib measures lines and conics
    exactly, but samples other edges evenly in their parameter, so
    `_raise_to_edge_peaks` completes those reaching farthest.
    """
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Curve
    from OCP.BRepBndLib import BRepBndLib
    from OCP.Bnd import Bnd_Box
    from OCP.BndLib import BndLib_Add3dCurve
    from OCP.Geom import (Geom_ConicalSurface, Geom_CylindricalSurface, Geom_Plane,
                          Geom_SurfaceOfLinearExtrusion)
    from OCP.GeomAbs import (GeomAbs_Circle, GeomAbs_Ellipse, GeomAbs_Hyperbola, GeomAbs_Line,
                             GeomAbs_Parabola)
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_FACE, TopAbs_VERTEX
    from OCP.TopExp import TopExp, TopExp_Explorer
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopoDS import TopoDS
    from OCP.TopTools import TopTools_IndexedMapOfShape
    exact = {GeomAbs_Line, GeomAbs_Circle, GeomAbs_Ellipse, GeomAbs_Hyperbola, GeomAbs_Parabola}
    ruled = Geom_Plane, Geom_CylindricalSurface, Geom_ConicalSurface, Geom_SurfaceOfLinearExtrusion

    def outward(box):
        """A box's farthest values along -x, -y, -z, x, y and z."""
        if box.IsVoid():
            return [-math.inf] * 6
        values = box.Get()
        return [-value for value in values[:3]] + list(values[3:])

    def beyond(reach):
        return max(value - level if level > -math.inf else math.inf for value, level in zip(reach, levels))

    box, curves, edges = Bnd_Box(), [], TopTools_IndexedMapOfShape()
    TopExp.MapShapes_s(shape.wrapped, TopAbs_EDGE, edges)
    for index in range(1, edges.Extent() + 1):
        edge = TopoDS.Edge_s(edges.FindKey(index))
        # A degenerate edge is a point where the edges beside it end.
        if BRep_Tool.Degenerated_s(edge) or not BRep_Tool.IsGeometric_s(edge):
            continue
        curve = BRepAdaptor_Curve(edge)
        if curve.GetType() in exact:
            BndLib_Add3dCurve.AddOptimal_s(curve, 0.0, box)
        else:
            around = Bnd_Box()
            BndLib_Add3dCurve.Add_s(curve, 0.0, around)
            curves.append((curve, outward(around)))
    explorer = TopExp_Explorer(shape.wrapped, TopAbs_VERTEX, TopAbs_EDGE)
    while explorer.More():
        box.Add(BRep_Tool.Pnt_s(TopoDS.Vertex_s(explorer.Current())))
        explorer.Next()
    faces, explorer = [], TopExp_Explorer(shape.wrapped, TopAbs_FACE)
    while explorer.More():
        face, location = TopoDS.Face_s(explorer.Current()), TopLoc_Location()
        surface = BRep_Tool.Surface_s(face, location)
        reach = None if surface is None or isinstance(surface, ruled) else _face_reach(surface, location)
        if reach is not None:
            faces.append((face, reach))
        explorer.Next()
    levels = outward(box)
    for curve, reach in sorted(curves, key=lambda item: beyond(item[1]), reverse=True):
        if beyond(reach) > BOUNDS_TOLERANCE_MM:
            around = Bnd_Box()
            BndLib_Add3dCurve.AddOptimal_s(curve, 0.0, around)
            levels = list(map(max, levels, outward(around)))
            _raise_to_edge_peaks(curve, levels, reach)
    for face, reach in sorted(faces, key=lambda item: beyond(item[1]), reverse=True):
        if beyond(reach) > BOUNDS_TOLERANCE_MM:
            _raise_to_face_peaks(face, levels, reach)
    if -math.inf in levels:  # Unbounded surface, or nothing at all.
        BRepBndLib.AddOptimal_s(shape.wrapped, box, False, False)
        return list(box.Get())
    return [-level for level in levels[:3]] + levels[3:]


def _face_reach(surface, location):
    """How far any face of this surface can reach along -x, -y, -z, x, y and
    z, or None if its edges alone bound it.

    A surface with a straight line through each of its points has no peak
    inside a face: along the line, the face extends to an edge at least as
    far out. A spline lies within its poles' box, and an offset surface
    within its distance of its basis.
    """
    from OCP.Bnd import Bnd_Box
    from OCP.BndLib import BndLib_AddSurface
    from OCP.Geom import (Geom_BezierSurface, Geom_BSplineSurface, Geom_ConicalSurface, Geom_CylindricalSurface,
                          Geom_Line, Geom_OffsetSurface, Geom_Plane, Geom_RectangularTrimmedSurface,
                          Geom_SphericalSurface, Geom_SurfaceOfLinearExtrusion, Geom_SurfaceOfRevolution,
                          Geom_ToroidalSurface, Geom_TrimmedCurve)
    from OCP.GeomAdaptor import GeomAdaptor_Surface
    distance = 0.0
    while isinstance(surface, (Geom_RectangularTrimmedSurface, Geom_OffsetSurface)):
        if isinstance(surface, Geom_OffsetSurface):
            distance += abs(surface.Offset())
        surface = surface.BasisSurface()
    if isinstance(surface, (Geom_Plane, Geom_CylindricalSurface, Geom_ConicalSurface, Geom_SurfaceOfLinearExtrusion)):
        # These surfaces' offsets hold the same lines.
        return None
    if isinstance(surface, Geom_ToroidalSurface):
        torus = surface.Torus().Transformed(location.Transformation())
        major, minor = abs(torus.MajorRadius()), abs(torus.MinorRadius())
        center = torus.Location().Coord()
        # A circle of radius R about a unit axis a reaches R·sqrt(1 - a_k²) along axis k.
        reach = [major * math.sqrt(max(0.0, 1.0 - axis * axis)) + minor for axis in torus.Axis().Direction().Coord()]
        values = [r - c for c, r in zip(center, reach)] + [c + r for c, r in zip(center, reach)]
    elif isinstance(surface, Geom_SphericalSurface):
        sphere = surface.Sphere().Transformed(location.Transformation())
        center, radius = sphere.Location().Coord(), abs(sphere.Radius())
        values = [radius - c for c in center] + [c + radius for c in center]
    elif isinstance(surface, (Geom_BSplineSurface, Geom_BezierSurface)):
        if not distance:
            if isinstance(surface, Geom_BSplineSurface):
                linear = ((surface.UDegree() == 1 and surface.NbUKnots() == 2)
                          or (surface.VDegree() == 1 and surface.NbVKnots() == 2))
            else:
                linear = surface.UDegree() == 1 or surface.VDegree() == 1
            if linear:
                return None
        # Over the surface's own bounds, BndLib bounds a spline by all its poles.
        poles = Bnd_Box()
        BndLib_AddSurface.Add_s(GeomAdaptor_Surface(surface), 0.0, poles)
        box = poles.Transformed(location.Transformation()).Get()
        values = [-value for value in box[:3]] + list(box[3:])
    else:
        if isinstance(surface, Geom_SurfaceOfRevolution) and not distance:
            curve = surface.BasisCurve()
            while isinstance(curve, Geom_TrimmedCurve):
                curve = curve.BasisCurve()
            if isinstance(curve, Geom_Line):
                return None
        return [math.inf] * 6
    # Scaled locations scale offset distances too.
    distance *= abs(location.Transformation().ScaleFactor())
    return [value + distance for value in values]


def _peak_starts(heights, level):
    """The samples of a grid of heights from which to look for peaks above a
    level: for each, its row, its column and the height its surroundings can
    reach, highest sample first.

    A peak lies within about one step of a sample whose slope is small enough
    beside its change, and rises above it by less than that change.
    """
    import numpy as np

    def widen(values):
        """Values with their outer rows and columns repeated."""
        rows, columns = (np.arange(-1, count + 1).clip(0, count - 1) for count in values.shape)
        return values[rows][:, columns]

    with np.errstate(invalid="ignore"):
        around = widen(heights)
        twist = np.abs(around[2:, 2:] - around[2:, :-2] - around[:-2, 2:] + around[:-2, :-2]) / 4
        near, limits = True, heights
        for before, after in ((np.s_[:-2, 1:-1], np.s_[2:, 1:-1]), (np.s_[1:-1, :-2], np.s_[1:-1, 2:])):
            bend = np.abs(around[after] - 2 * heights + around[before])
            wide = widen(bend)
            bend = np.maximum(np.maximum(wide[before], bend), wide[after]) + twist
            near = near & (np.abs(around[after] - around[before]) <= 2 * bend)
            limits = limits + bend
        rows, columns = np.nonzero(near & (limits > level + BOUNDS_TOLERANCE_MM))
    order = np.argsort(-heights[rows, columns], kind="stable")
    rows, columns = rows[order], columns[order]
    return list(zip(rows.tolist(), columns.tolist(), limits[rows, columns].tolist()))


def _peak_samples(count, read, degree):
    """The parameters to sample for peaks along one direction of a curve or
    surface of this degree, or None for an angle, and the ranges of its
    pieces without creases between them. `count` and `read` give its
    intervals of a continuity."""
    from OCP.GeomAbs import GeomAbs_C1, GeomAbs_CN
    from OCP.TColStd import TColStd_Array1OfReal
    lines = []
    for continuity in (GeomAbs_CN, GeomAbs_C1):
        values = TColStd_Array1OfReal(1, count(continuity) + 1)
        read(values, continuity)
        lines.append([values.Value(index) for index in range(1, values.Length() + 1)])
    samples = []
    for start, end in zip(lines[0], lines[0][1:]):
        steps = max(4, degree + 1 if degree is not None else math.ceil((end - start) / (math.pi / 8) - 1e-9))
        samples += [start + (end - start) * step / steps for step in range(steps)]
    return samples + lines[0][-1:], list(zip(lines[1], lines[1][1:]))


def _raise_to_edge_peaks(curve, levels, reach):
    """Raise `levels`, the farthest values so far along -x, -y, -z, x, y and z,
    to an edge's own peaks. Each of its smooth pieces is sampled several times."""
    import numpy as np
    from OCP.GeomAbs import GeomAbs_BezierCurve, GeomAbs_BSplineCurve
    from OCP.gp import gp_Pnt
    degree = curve.Degree() if curve.GetType() in (GeomAbs_BSplineCurve, GeomAbs_BezierCurve) else 7
    samples, _ = _peak_samples(curve.NbIntervals, curve.Intervals, degree)
    point, positions = gp_Pnt(), []
    for parameter in samples:
        curve.D0(parameter, point)
        positions.append(point.Coord())
    positions = np.array(positions)
    for direction, farthest in enumerate(reach):
        axis, sign = direction % 3, -1.0 if direction < 3 else 1.0
        if farthest <= levels[direction] + BOUNDS_TOLERANCE_MM:
            continue

        def height(parameter):
            curve.D0(parameter, point)
            return sign * point.Coord(axis + 1)
        for index, _, limit in _peak_starts(sign * positions[:, axis:axis + 1], levels[direction]):
            if limit <= levels[direction] + BOUNDS_TOLERANCE_MM:
                continue
            # A golden section search between the neighbouring samples.
            low, high = samples[max(index - 1, 0)], samples[min(index + 1, len(samples) - 1)]
            ratio = (math.sqrt(5) - 1) / 2
            left, right = high - ratio * (high - low), low + ratio * (high - low)
            left_height, right_height = height(left), height(right)
            for _ in range(40):
                if left_height < right_height:
                    low, left, left_height = left, right, right_height
                    right = low + ratio * (high - low)
                    right_height = height(right)
                else:
                    high, right, right_height = right, left, left_height
                    left = high - ratio * (high - low)
                    left_height = height(left)
            highest = max(left_height, right_height, sign * float(positions[index, axis]))
            if highest > levels[direction] + BOUNDS_TOLERANCE_MM:
                levels[direction] = highest


def _raise_to_face_peaks(face, levels, reach):
    """Raise `levels`, the farthest values so far along -x, -y, -z, x, y and z,
    at least the face's edges', to its surface's peaks inside those edges.

    Where the surface lies beyond a level it crosses no edge, so either all
    or none of a peak's surroundings beyond the level belong to the face, and
    the peak's own point decides. The surface is sampled several times along
    each of its smooth pieces, and climbed from there.
    """
    import numpy as np
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.BRepTopAdaptor import BRepTopAdaptor_FClass2d
    from OCP.GeomAbs import (GeomAbs_BezierCurve, GeomAbs_BezierSurface, GeomAbs_BSplineCurve, GeomAbs_BSplineSurface,
                             GeomAbs_Circle, GeomAbs_Ellipse, GeomAbs_OffsetSurface, GeomAbs_Sphere,
                             GeomAbs_SurfaceOfRevolution, GeomAbs_Torus)
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_IN, TopAbs_ON
    from OCP.TopExp import TopExp_Explorer
    from OCP.gp import gp_Pnt, gp_Pnt2d
    surface = basis = BRepAdaptor_Surface(face)
    while basis.GetType() == GeomAbs_OffsetSurface:
        basis = basis.BasisSurface()
    kind, degrees = basis.GetType(), (7, 7)
    if kind in (GeomAbs_BSplineSurface, GeomAbs_BezierSurface):
        degrees = basis.UDegree(), basis.VDegree()
    elif kind in (GeomAbs_Sphere, GeomAbs_Torus):
        degrees = None, None
    elif kind == GeomAbs_SurfaceOfRevolution:
        curve = basis.BasisCurve()
        degrees = None, (curve.Degree() if curve.GetType() in (GeomAbs_BSplineCurve, GeomAbs_BezierCurve)
                         else None if curve.GetType() in (GeomAbs_Circle, GeomAbs_Ellipse) else 7)
    us, upieces = _peak_samples(surface.NbUIntervals, surface.UIntervals, degrees[0])
    vs, vpieces = _peak_samples(surface.NbVIntervals, surface.VIntervals, degrees[1])
    if kind == GeomAbs_BSplineSurface and len(us) * len(vs) > 1_000:
        # A mirroring location also reverses the basis surface's normals.
        offset = (surface.OffsetValue() * surface.Trsf().ScaleFactor() if surface.GetType() == GeomAbs_OffsetSurface
                  else 0.0)
        sampled = _spline_heights(basis.BSpline(), us, vs, offset)
    else:
        point, positions = gp_Pnt(), []
        for u in us:
            for v in vs:
                try:
                    surface.D0(u, v, point)
                    positions.append(point.Coord())
                except Exception:  # An offset surface is undefined where its basis has no normal.
                    positions.append((math.nan,) * 3)
        positions = np.array(positions).reshape(len(us), len(vs), 3)

        def sampled(axis, sign, level):
            return 0, 0, sign * positions[..., axis]
    trimmed, classifier = TopExp_Explorer(face, TopAbs_EDGE).More(), None
    for direction, farthest in enumerate(reach):
        axis, sign = direction % 3, -1.0 if direction < 3 else 1.0
        if farthest <= levels[direction] + BOUNDS_TOLERANCE_MM:
            continue
        row, column, heights = sampled(axis, sign, levels[direction])
        if not heights.size:
            continue
        for i, j, limit in _peak_starts(heights, levels[direction]):
            i, j = i + row, j + column
            steps = [(samples[min(k + 1, len(samples) - 1)] - samples[max(k - 1, 0)]) / 2
                     for samples, k in ((us, i), (vs, j))]
            for upiece in upieces:
                for vpiece in vpieces:
                    if (limit <= levels[direction] + BOUNDS_TOLERANCE_MM
                            or not (upiece[0] <= us[i] <= upiece[1] and vpiece[0] <= vs[j] <= vpiece[1])):
                        continue
                    height, u, v = _climb(surface, axis + 1, sign, (us[i], vs[j]), steps, (upiece, vpiece))
                    if height <= levels[direction] + BOUNDS_TOLERANCE_MM:
                        continue
                    if trimmed:
                        # The sampled rectangle's sides touch the edges and hold no peak inside them.
                        if not (us[0] < u < us[-1] and vs[0] < v < vs[-1]):
                            continue
                        if classifier is None:
                            classifier = BRepTopAdaptor_FClass2d(face, 1e-7)
                        if classifier.Perform(gp_Pnt2d(u, v)) not in (TopAbs_IN, TopAbs_ON):
                            continue
                    # A peak at the surface's own reach takes its exact value.
                    levels[direction] = farthest if abs(farthest - height) <= BOUNDS_TOLERANCE_MM else height


def _spline_heights(spline, us, vs, offset=0.0):
    """Samples a B-spline surface, or one offset from it, with NumPy.

    The returned function gives a coordinate times a sign on the part of the
    parameter grid where the poles allow it past a level, and that part's
    first row and column.
    """
    import numpy as np
    (poles, *knots, udegree, vdegree), = _preview_spline_arrays([spline])
    bases = []
    for values, sequence, degree, periodic in ((np.array(us), knots[0], udegree, spline.IsUPeriodic()),
                                               (np.array(vs), knots[1], vdegree, spline.IsVPeriodic())):
        first, last = sequence[degree], sequence[-degree - 1]
        if periodic:  # A face can lie any number of periods away.
            outside = (values < first) | (values > last)
            values[outside] = first + (values[outside] - first) % (last - first)
        bases.append(_preview_spline_basis(sequence, degree, values.clip(first, last), 1 if offset else 0))

    def sampled(axis, sign, level):
        beyond = sign * poles[..., axis] > (level - abs(offset)) * poles[..., 3]
        parts = []
        for basis, crossed in ((bases[0], beyond.any(axis=1)), (bases[1], beyond.any(axis=0))):
            used = np.flatnonzero((basis[0][:, crossed] != 0).any(axis=1))
            parts.append(slice(used[0], used[-1] + 1) if len(used) else slice(0, 0))

        def evaluate(component, along_u=0, along_v=0):
            return bases[0][along_u, parts[0]] @ poles[..., component] @ bases[1][along_v, parts[1]].T
        weights = evaluate(3)
        heights = sign * evaluate(axis) / weights
        if offset:
            positions = [evaluate(component) / weights for component in range(3)]
            normals = np.cross(*(np.stack([evaluate(component, *order) - evaluate(3, *order) * positions[component]
                                           for component in range(3)], axis=-1) for order in ((1, 0), (0, 1))))
            with np.errstate(invalid="ignore", divide="ignore"):
                heights += sign * offset * normals[..., axis] / np.linalg.norm(normals, axis=-1)
        return parts[0].start, parts[1].start, heights
    return sampled


def _climb(surface, coordinate, sign, start, steps, pieces):
    """Climb from a surface point to a nearby peak of one coordinate times
    `sign` within a smooth piece; the peak's height and parameters.

    Each move goes to the peak of the surface's second-order shape at the
    point, or uphill where it has none, by up to two grid steps, and halves
    in length until it gains height.
    """
    from OCP.gp import gp_Pnt, gp_Vec
    point, vectors = gp_Pnt(), [gp_Vec() for _ in range(5)]
    along_u, along_v = (sign * step for step in steps)
    # Just inside a crease, derivatives are those of the piece itself.
    limits = [(low + (high - low) * 1e-7, high - (high - low) * 1e-7) for low, high in pieces]

    def clamp(values):
        return [min(max(value, low), high) for value, (low, high) in zip(values, limits)]

    def shape(parameters):
        """The height, and its first and second derivatives per grid step."""
        try:
            surface.D2(*parameters, point, *vectors)
        except Exception:  # An offset surface is undefined where its basis has no normal.
            return None
        u, v, uu, vv, uv = vectors
        return (sign * point.Coord(coordinate), (u.Coord(coordinate) * along_u, v.Coord(coordinate) * along_v),
                uu.Coord(coordinate) * along_u * steps[0], vv.Coord(coordinate) * along_v * steps[1],
                uv.Coord(coordinate) * along_u * steps[1])

    here = clamp(start)
    current, radius = shape(here), 1.0
    for _ in range(100 if current is not None else 0):
        height, slopes, uu, vv, uv = current
        slopes = list(slopes)
        for index, bend in ((0, uu), (1, vv)):
            low, high = limits[index]
            if here[index] <= low and slopes[index] <= 0 or here[index] >= high and slopes[index] >= 0:
                slopes[index], uv = 0.0, 0.0  # The piece ends here.
                uu, vv = (-1.0, vv) if index == 0 else (uu, -1.0)
        # The principal directions of the second-order shape.
        middle, half = (uu + vv) / 2, (uu - vv) / 2
        spread, angle = math.hypot(half, uv), math.atan2(uv, half) / 2
        move, gain = [0.0, 0.0], 0.0
        for bend, x, y in ((middle + spread, math.cos(angle), math.sin(angle)),
                           (middle - spread, -math.sin(angle), math.cos(angle))):
            slope = slopes[0] * x + slopes[1] * y
            if slope == 0 and bend <= 0:
                continue
            length = math.copysign(min(radius, abs(slope / bend)) if bend < 0 else radius, slope)
            move = [move[0] + length * x, move[1] + length * y]
            gain += length * (slope + bend * length / 2)
        there = clamp([here[0] + move[0] * steps[0], here[1] + move[1] * steps[1]])
        following = shape(there)
        if following is not None and following[0] > height:
            here, current, radius = there, following, min(2.0, 2 * radius)
        else:
            radius = min(radius, math.hypot(*move)) / 4
        # The last move leaves far less to gain than it gained.
        if gain <= BOUNDS_TOLERANCE_MM / 100 or radius < 1e-9:
            break
    # Return from just inside a crease or the surface's end to it.
    ends = [low if value <= inner else high if value >= outer else value
            for value, (low, high), (inner, outer) in zip(here, pieces, limits)]
    result = [(current[0], *here)] if current is not None else []
    for parameters in (ends, start):
        try:
            surface.D0(*parameters, point)
            result.append((sign * point.Coord(coordinate), *parameters))
        except Exception:
            pass
    return max(result, default=(-math.inf, *start))


def _preview_bounds(solids):
    """Measure each solid once and reuse the union for whole-design bounds."""
    solid_bounds = [exact_bounds(solid) for solid in solids]
    bounds = [min(item[axis] for item in solid_bounds) for axis in range(3)] + [
        max(item[axis] for item in solid_bounds) for axis in range(3, 6)]
    return solid_bounds, bounds


def _topology_describers():
    """The functions behind face_metadata and edge_metadata.

    A preview describes every face and edge of a design. Binding their native
    names once per traversal spares an import of each name on every call.
    """
    from cadquery.occ_impl.shape_protocols import geom_LUT_EDGE, geom_LUT_FACE
    from cadquery.occ_impl.shapes import Face
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Surface
    from OCP.GCPnts import GCPnts_AbscissaPoint
    from OCP.GeomAbs import GeomAbs_CurveType, GeomAbs_SurfaceType
    from OCP.GeomAdaptor import GeomAdaptor_Surface
    from OCP.ShapeAnalysis import ShapeAnalysis
    from OCP.ShapeExtend import ShapeExtend_WireData
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_Orientation, TopAbs_WIRE
    from OCP.TopExp import TopExp
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopoDS import TopoDS, TopoDS_Vertex
    from OCP.TopTools import TopTools_IndexedMapOfShape
    from OCP.gp import gp_Pnt, gp_Vec

    # Curve and surface types by their enum values, which hash and compare
    # faster than the bound enums.
    edge_types = {kind.value: name for kind, name in geom_LUT_EDGE.items()}
    face_types = {kind.value: name for kind, name in geom_LUT_FACE.items()}
    other_surface = GeomAbs_SurfaceType.GeomAbs_OtherSurface.value
    reversed_face = TopAbs_Orientation.TopAbs_REVERSED
    # FindBounds nullifies its vertices before assigning them, and D1 assigns
    # its point and derivatives.
    start, end = TopoDS_Vertex(), TopoDS_Vertex()
    point, d1u, d1v = gp_Pnt(), gp_Vec(), gp_Vec()
    # The integrator measures a curve of these types, but no other, on the
    # placed curve, so its length depends on the placement's translation.
    placed_curves = {kind.value for kind in (GeomAbs_CurveType.GeomAbs_BezierCurve, GeomAbs_CurveType.GeomAbs_BSplineCurve)}
    placed_lengths = {edge_types[kind] for kind in placed_curves}

    def endpoint(vertex, vertices):
        """A new list of the position of `vertex`, an edge's bound.

        `vertices` is None or a solid's vertex map's FindIndex with a list of
        positions by map index, read where None. Equal map keys have equal
        native vertices and locations, so equal positions.
        """
        if vertices is None:
            return list(BRep_Tool.Pnt_s(vertex).Coord())
        find, positions = vertices
        index = find(vertex)
        position = positions[index] if index else None
        if position is None:
            position = list(BRep_Tool.Pnt_s(vertex).Coord())
            if index:
                positions[index] = position
        return list(position)

    def curve_length(curve):
        """An adapted curve's length to LENGTH_TOLERANCE_MM.

        Without a tolerance, as in CadQuery's Length(), OpenCascade applies one
        Gauss rule to a whole ellipse and one to each span of a spline, which
        can miss a flat or sharply bent one by several percent.
        """
        return GCPnts_AbscissaPoint.Length_s(curve, LENGTH_TOLERANCE_MM)

    def middle(curve):
        """A point inside an adapted curve, in either direction the same. It
        tells the two halves of a split circle apart, which share every
        other value."""
        return list(curve.Value((curve.FirstParameter() + curve.LastParameter()) / 2).Coord())

    def describe_edge(edge, solid_index, local_index, polyline, closed=None, vertices=None, measured=None):
        """Describe a native edge with the values of CadQuery's Edge methods,
        but its `curve_length`.

        One adaptor serves the type, length and analytic fields. `closed`
        is the edge's BRep_Tool.IsClosed where already known; it compares the
        edge's vertices, whatever the edge's orientation. Bounds are read as
        `endpoint` reads them with `vertices`. `measured` is what
        `face_edges` measured of the edge, or None.
        """
        curve = BRepAdaptor_Curve(edge)
        ShapeAnalysis.FindBounds_s(edge, start, end)
        item = {"id": {"kind": "edge", "solidIndex": solid_index, "localIndex": local_index},
                "type": edge_types[curve.GetType().value], "length": curve_length(curve) if measured is None else measured[0],
                "polyline": polyline, "startPoint": endpoint(start, vertices), "endPoint": endpoint(end, vertices),
                "closed": BRep_Tool.IsClosed_s(edge) if closed is None else closed}
        kind = item["type"]
        if kind == "LINE":
            item["direction"] = list(curve.Line().Direction().Coord())
        elif kind == "CIRCLE":
            circle = curve.Circle()
            radius = circle.Radius()
            item.update(radius=radius, diameter=2 * radius,
                        center=list(circle.Location().Coord()), axis=list(circle.Axis().Direction().Coord()),
                        sweepDegrees=abs(curve.LastParameter() - curve.FirstParameter()) * 180 / math.pi)
        elif kind == "ELLIPSE":
            ellipse = curve.Ellipse()
            item.update(majorRadius=ellipse.MajorRadius(), minorRadius=ellipse.MinorRadius(),
                        center=list(ellipse.Location().Coord()), axis=list(ellipse.Axis().Direction().Coord()))
        if kind != "LINE":
            item["middle"] = middle(curve)
        return item

    def describe_instance_edge(described, edge, solid_index, local_index, polyline, vertices=None, measured=None):
        """describe_edge's item for `edge`, given an edge of another solid of
        its `_preview_instance_classes` class at the same map index described
        as `described`.

        Positions are read again, and so is the length of a spline: the
        integrator scales the parameter range of a two-pole spline by its
        derivative on the placed curve. Every other value depends only on the
        native edge and the linear part of its placement.
        """
        item = dict(described)
        ShapeAnalysis.FindBounds_s(edge, start, end)
        item.update(id={"kind": "edge", "solidIndex": solid_index, "localIndex": local_index}, polyline=polyline,
                    startPoint=endpoint(start, vertices), endPoint=endpoint(end, vertices))
        kind = item["type"]
        if kind == "LINE":
            item["direction"] = list(item["direction"])
            return item
        curve = BRepAdaptor_Curve(edge)
        item["middle"] = middle(curve)
        if kind in placed_lengths:
            item["length"] = curve_length(curve) if measured is None else measured[0]
        elif kind == "CIRCLE":
            item.update(center=list(curve.Circle().Location().Coord()), axis=list(item["axis"]))
        elif kind == "ELLIPSE":
            item.update(center=list(curve.Ellipse().Location().Coord()), axis=list(item["axis"]))
        return item

    def face_edges(face, kind, edges=None):
        """The length and curve type value of each edge that bounds a face of
        type `kind`, as often as its wires run along it.

        Edges inside the face, degenerate edges and a seam that is a
        `_smooth_seam` bound nothing. A wire runs along a seam on both sides,
        so a crease there counts twice. A face that ends at its closed
        surface's seam has it as an ordinary edge, on one side.

        `edges` is None or a solid's edge map's FindIndex with lists of these
        values and of whether an edge is a smooth seam, by map index, read
        where None. A solid's faces share their edges, so each is measured
        once. A degenerate edge has the type None.
        """
        if edges is None:
            listed = TopTools_IndexedMapOfShape()
            TopExp.MapShapes_s(face, TopAbs_EDGE, listed)
            edges = listed.FindIndex, *([None] * (listed.Extent() + 1) for _ in range(2))
        find, measures, seams = edges
        wires, indices, seen, hidden = TopTools_IndexedMapOfShape(), [], set(), set()
        TopExp.MapShapes_s(face, TopAbs_WIRE, wires)
        for position in range(1, wires.Extent() + 1):
            data = ShapeExtend_WireData(TopoDS.Wire_s(wires.FindKey(position)))
            for edge in map(data.Edge, range(1, data.NbEdges() + 1)):
                index = find(edge)
                if measures[index] is None:
                    curve = None if BRep_Tool.Degenerated_s(edge) else BRepAdaptor_Curve(edge)
                    measures[index] = (0.0, None) if curve is None else (curve_length(curve), curve.GetType().value)
                if measures[index][1] is None:
                    continue
                if index in seen:
                    if seams[index] is None:
                        seams[index] = BRep_Tool.IsClosed_s(edge, face) and _smooth_seam(face, edge, kind)
                    if seams[index]:
                        hidden.add(index)
                seen.add(index)
                indices.append(index)
        return [measures[index] for index in indices if index not in hidden]

    def describe_face(face, solid_index, local_index, measured=None, edges=None, edge_kinds=None):
        """Describe a native face with the values of CadQuery's Face methods.

        Area and center are `_shape_measurements`, or `measured`, the
        (area, center) validation already integrated.
        Face.geomType() reads its type from a BRepAdaptor_Surface, which takes
        it from the face's untransformed surface; an unrestricted adaptor skips
        measuring the face's UV bounds. Its analytic surfaces do not depend on
        them either. The perimeter adds up the lengths of `face_edges`, since
        OpenCascade's composite curve of a wire can leave some out where the
        wire meets itself; a face without any, such as a whole sphere, has no
        perimeter. Where `edge_kinds` is a list, their curve type values are
        appended to it.
        """
        if measured is None:
            measured = _shape_measurements(Face(face))
        surface = BRepAdaptor_Surface(face, False)
        kind = surface.GetType().value
        if kind == other_surface:
            # An adaptor of a face without a surface reports this type too;
            # adapting the missing surface raises.
            kind = GeomAdaptor_Surface(BRep_Tool.Surface_s(face, TopLoc_Location())).GetType().value
        lengths = face_edges(face, face_types[kind], edges)
        item = {"id": feature_id("face", solid_index, local_index), "type": face_types[kind],
                "area": measured[0], "center": list(measured[1])}
        if lengths:
            item["perimeter"] = sum(length for length, _ in lengths)
        if edge_kinds is not None:
            edge_kinds += (kind for _, kind in lengths)
        if item["type"] == "PLANE":
            # Face.normalAt() evaluates the exact normal at the middle of the UV
            # bounds. A plane's parametric derivatives are its constant axes, so
            # the parameter origin gives the identical cross product.
            # BRepGProp_Face::Normal crosses the placed derivatives of the
            # face's surface, which bounds do not change, and reverses the
            # product for a reversed face.
            surface.D1(0.0, 0.0, point, d1u, d1v)
            normal = d1u.Crossed(d1v)
            if face.Orientation() == reversed_face:
                normal.Reverse()
            item["normal"] = list(normal.Normalized().Coord())
        elif item["type"] == "CYLINDER":
            cylinder = surface.Cylinder()
            item.update(radius=cylinder.Radius(), diameter=2 * cylinder.Radius(), axis=list(cylinder.Axis().Direction().Coord()))
        elif item["type"] == "SPHERE":
            sphere = surface.Sphere()
            item.update(radius=sphere.Radius(), diameter=2 * sphere.Radius())
        elif item["type"] == "TORUS":
            torus = surface.Torus()
            item.update(majorRadius=torus.MajorRadius(), minorRadius=torus.MinorRadius(),
                        axis=list(torus.Axis().Direction().Coord()))
        elif item["type"] == "CONE":
            cone = surface.Cone()
            item.update(axis=list(cone.Axis().Direction().Coord()), semiAngleDegrees=abs(cone.SemiAngle()) * 180 / math.pi)
        return item

    def describe_instance_face(described, solid_index, local_index, measured):
        """describe_face's item for a face that validation measured as
        `measured`, given the face of another solid of its
        `_preview_instance_classes` class at the same index described as
        `described`. Its type, perimeter and analytic values depend only on
        the native face, its orientation and the linear part of its placement.
        """
        item = dict(described)
        item.update(id=feature_id("face", solid_index, local_index), area=measured[0], center=list(measured[1]))
        if item["type"] == "PLANE":
            item["normal"] = list(item["normal"])
        elif "axis" in item:
            item["axis"] = list(item["axis"])
        return item

    return describe_face, describe_edge, describe_instance_face, describe_instance_edge, placed_curves


def edge_metadata(edge, solid_index, local_index, polyline):
    """Describe one native edge; see `_topology_describers`."""
    return _topology_describers()[1](edge, solid_index, local_index, polyline)


@cache
def _kronrod_rule(count):
    """One of KRONROD_RULES on [0, 1]: nodes, weights, and the weights of its error."""
    import numpy as np
    nodes, weights, gauss = KRONROD_RULES[count]
    nodes = np.array([-node for node in nodes] + list(nodes[-2::-1]))
    weights, embedded = np.array(weights + weights[-2::-1]), np.zeros(count)
    embedded[1::2] = gauss + gauss[-2::-1]
    return (nodes + 1) / 2, weights / 2, (weights - embedded) / 2


@cache
def _gauss_rule(count):
    """A Gauss rule on [0, 1], in `_kronrod_rule`'s form, for integrands it is
    exact for: the eigenvalues of its polynomials' recurrence."""
    import numpy as np
    index = np.arange(1, count)
    values, vectors = np.linalg.eigh(np.diag(index / np.sqrt(4.0 * index * index - 1), -1))
    return (values + 1) / 2, vectors[0] ** 2, None


@cache
def _span_finder():
    """The function behind `_has_spans`, binding its native names once."""
    from OCP.BRep import BRep_Tool
    from OCP.Geom import (Geom_BezierCurve, Geom_BezierSurface, Geom_BSplineCurve, Geom_BSplineSurface, Geom_Circle,
                          Geom_Conic, Geom_ElementarySurface, Geom_Line, Geom_OffsetSurface, Geom_Plane,
                          Geom_RectangularTrimmedSurface, Geom_SweptSurface, Geom_TrimmedCurve)
    from OCP.Geom2d import (Geom2d_BezierCurve, Geom2d_BSplineCurve, Geom2d_Conic, Geom2d_Line,
                            Geom2d_TrimmedCurve)
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_FORWARD, TopAbs_REVERSED
    from OCP.TopExp import TopExp_Explorer
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopoDS import TopoDS
    simple = (Geom_Line, Geom_Conic, Geom_BezierCurve, Geom2d_Line, Geom2d_Conic, Geom2d_BezierCurve)
    splines = (Geom_BSplineCurve, Geom2d_BSplineCurve)
    trimmed = (Geom_TrimmedCurve, Geom2d_TrimmedCurve)

    def untrimmed(curve):
        while isinstance(curve, trimmed):
            curve = curve.BasisCurve()
        return curve

    def several(curve):
        if isinstance(curve, simple):
            return False
        curve = untrimmed(curve)
        return not (isinstance(curve, simple) or isinstance(curve, splines) and curve.NbKnots() == 2)

    def has_spans(face):
        location, placement = TopLoc_Location(), TopLoc_Location()
        surface = basis = BRep_Tool.Surface_s(face, location)
        while isinstance(basis, Geom_RectangularTrimmedSurface):
            basis = basis.BasisSurface()
        if isinstance(basis, (Geom_ElementarySurface, Geom_BezierSurface)):
            spans = False
        elif isinstance(basis, Geom_SweptSurface):
            curve = untrimmed(basis.BasisCurve())
            # One rule around a whole extruded ellipse also misses.
            spans = several(curve) or isinstance(curve, Geom_Conic) and not isinstance(curve, Geom_Circle)
        elif isinstance(basis, Geom_BSplineSurface):
            spans = basis.NbUKnots() > 2 or basis.NbVKnots() > 2
        elif isinstance(basis, Geom_OffsetSurface):
            spans = True
        else:
            return False
        planar, bounded = isinstance(basis, Geom_Plane), False
        explorer = TopExp_Explorer(face, TopAbs_EDGE)
        while explorer.More():
            edge = TopoDS.Edge_s(explorer.Current())
            explorer.Next()
            bounded = bounded or edge.Orientation() in (TopAbs_FORWARD, TopAbs_REVERSED)
            # A plane's trims are its edges' curves, whose projection is slow.
            curve = BRep_Tool.Curve_s(edge, placement, 0.0, 0.0) if planar else None
            if curve is None:
                curve = BRep_Tool.CurveOnSurface_s(edge, surface, location, 0.0, 0.0)
                if curve is None:
                    return False
            spans = spans or several(curve)
        return spans and bounded

    return has_spans


def _has_spans(face):
    """Whether BRepGProp's integrals of a native face can be far off.

    BRepGProp applies one Gauss rule across a face's whole surface and one
    along each edge, of 18 points for most kinds and at most 61. That is exact
    to rounding or nearly so for an analytic surface, a single polynomial or
    rational patch and trims of the same kinds. A spline of several spans is a
    different polynomial in each, which one rule across them all can miss by
    several percent; an offset surface has its basis surface's spans. Such a
    face needs `_face_integrals`. A face without trims, or with one missing,
    stays with BRepGProp.
    """
    return _span_finder()(face)


def _face_sampler(surface, lower, upper):
    """How `_face_integrals` samples a surface between two parameter pairs.

    Returns the axis of the parameter to integrate along first, its
    breakpoints, a quadrature rule for each interval between them, the other
    parameter's breakpoints, and a function that samples the surface at values
    of the other parameter and, for all of them or for each, a row of values
    along the first axis. It returns positions and natural normals, the cross
    products of the derivatives, as (outer, inner, 3) arrays.

    Translating a curve makes both linear in the translation, and revolving
    one makes them trigonometric in the angle. A fixed rule from the lower
    bound is then exact, and only the curve is sampled natively.
    """
    import numpy as np
    from OCP.Geom import (Geom_BezierSurface, Geom_ElementarySurface, Geom_OffsetSurface, Geom_Plane,
                          Geom_RectangularTrimmedSurface, Geom_SurfaceOfLinearExtrusion, Geom_SurfaceOfRevolution)
    from OCP.GeomAdaptor import GeomAdaptor_Surface
    from OCP.GeomConvert import GeomConvert
    from OCP.gp import gp_Pnt, gp_Vec
    adaptor = GeomAdaptor_Surface(surface, lower[0], upper[0], lower[1], upper[1])
    breaks = (_span_breaks(adaptor.NbUIntervals, adaptor.UIntervals),
              _span_breaks(adaptor.NbVIntervals, adaptor.VIntervals))
    basis, distance = surface, 0.0
    while isinstance(basis, (Geom_RectangularTrimmedSurface, Geom_OffsetSurface)):
        distance += basis.Offset() if isinstance(basis, Geom_OffsetSurface) else 0.0
        basis = basis.BasisSurface()

    def evaluate(parameters):
        point, along_u, along_v = gp_Pnt(), gp_Vec(), gp_Vec()
        rows = []
        for u, v in parameters:
            surface.D1(u, v, point, along_u, along_v)
            rows.append(point.Coord() + along_u.Coord() + along_v.Coord())
        rows = np.array(rows)
        return rows[:, :3], rows[:, 3:6], rows[:, 6:]

    if isinstance(basis, (Geom_Plane, Geom_SurfaceOfLinearExtrusion)):
        def translated(outer, inner):
            if isinstance(basis, Geom_Plane):
                points, along_u, along_v = evaluate([(0.0, lower[1])])
                points = points + outer[:, None] * along_u
            else:
                points, along_u, along_v = evaluate(zip(outer.tolist(), repeat(lower[1])))
            return (points[:, None] + (inner - lower[1])[..., None] * along_v[:, None],
                    np.broadcast_to(np.cross(along_u, along_v)[:, None], inner.shape + (3,)))
        return 1, [lower[1]], _gauss_rule(1), breaks[0], translated

    if isinstance(basis, (Geom_ElementarySurface, Geom_SurfaceOfRevolution)):
        if isinstance(basis, Geom_SurfaceOfRevolution):
            center, axis = basis.Location(), basis.Direction()
        else:
            # A mirrored frame turns about the opposite of its main axis.
            frame = basis.Position()
            center, axis = frame.Location(), frame.XDirection().Crossed(frame.YDirection())
        center, axis = np.array(center.Coord()), np.array(axis.Coord())

        def revolved(outer, inner):
            points, along_u, along_v = evaluate(zip(repeat(0.0), outer.tolist()))
            cosine, sine = np.cos(inner)[..., None], np.sin(inner)[..., None]

            def turned(vectors):
                along = (vectors @ axis)[:, None] * axis
                across = vectors - along
                return along[:, None] + cosine * across[:, None] + sine * np.cross(axis, across)[:, None]
            return center + turned(points - center), turned(np.cross(along_u, along_v))
        angle = upper[0] - lower[0]
        return 0, [lower[0]], _gauss_rule(5 if angle < 1 else 8 if angle < math.pi else 12 if angle < 7 else 24), breaks[1], revolved

    if isinstance(basis, Geom_BezierSurface):
        basis = GeomConvert.SurfaceToBSplineSurface_s(basis)
    spline, order = _PreviewSpline(basis), 2 if distance else 1
    # Integrate first across the fewer spans: samples along a trim cross them all.
    axis = 0 if len(breaks[0]) <= len(breaks[1]) else 1

    def within(values, knots, degree, periodic):
        first, last = knots.item(degree), knots.item(-degree - 1)
        return np.where((values < first) | (values > last), first + (values - first) % (last - first),
                        values) if periodic else values

    def splined(outer, inner):
        common = inner.ndim == 1
        pair = (outer, inner) if common else (np.repeat(outer, inner.shape[1]), inner.ravel())
        u, v = pair if axis else pair[::-1]
        u = within(u, spline.uknots, spline.udegree, basis.IsUPeriodic())
        v = within(v, spline.vknots, spline.vdegree, basis.IsVPeriodic())
        if common:
            sampled = spline.grid(spline.ubasis(u, order), spline.vbasis(v, order))
            sampled = sampled if axis else {key: values.swapaxes(0, 1) for key, values in sampled.items()}
        else:
            sampled = {key: values.reshape(inner.shape + (3,)) for key, values in spline.scattered(u, v, order).items()}
        points, along_u, along_v = sampled[0, 0], sampled[1, 0], sampled[0, 1]
        normals = np.cross(along_u, along_v)
        if distance:
            # The offset scales the normal by 1 - 2Hd + Kd², H and K being the
            # surface's mean and Gaussian curvatures.
            unit = _preview_unit(normals)
            e, f, g = (np.einsum("...i,...i", a, b) for a, b in ((along_u, along_u), (along_u, along_v), (along_v, along_v)))
            l, m, n = (np.einsum("...i,...i", unit, sampled[key]) for key in ((2, 0), (1, 1), (0, 2)))
            scale = 1 + distance * (distance * (l * n - m * m) - (l * g - 2 * m * f + n * e)) / (e * g - f * f)
            points, normals = points + distance * unit, normals * scale[..., None]
        return points, normals
    return axis, breaks[axis], _kronrod_rule(15 if len(breaks[axis]) <= 8 else 7), breaks[1 - axis], splined


def _span_breaks(count, read):
    """A native adaptor's parameters between spans. Of many smooth joins only
    some are kept: `_face_integrals` finds where that is too few."""
    from OCP.GeomAbs import GeomAbs_C1, GeomAbs_CN
    from OCP.TColStd import TColStd_Array1OfReal

    def breaks(continuity):
        values = TColStd_Array1OfReal(1, count(continuity) + 1)
        read(values, continuity)
        return [values.Value(index) for index in range(1, values.Length() + 1)]
    spans = breaks(GeomAbs_CN)
    step = math.ceil((len(spans) - 1) / MAX_FACE_INTEGRAL_SPANS)
    return spans if step < 2 else sorted({*spans[::step], *breaks(GeomAbs_C1)})


def _face_integrals(face, origin):
    """A native face's area and volume integrals about a point, span by span.

    Returns the area, the area integral of the offset from `origin` (three
    values), the outward flux of that offset, and the integral of the offset
    weighted by its flux (three values). A solid's volume is a third of its
    faces' summed fluxes, and its first moment a quarter of their weighted ones.

    Green's theorem turns the integral over the trimmed parameter domain into
    one along its oriented trims of an integral across the surface, as
    BRepGProp's does. Both are divided at the spans' ends, where splines lose
    smoothness, and halved wherever the embedded rule disagrees with the full
    one by more than FACE_INTEGRAL_TOLERANCE.
    """
    import numpy as np
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Curve2d
    from OCP.GeomAbs import GeomAbs_Line
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_FORWARD, TopAbs_REVERSED
    from OCP.TopExp import TopExp_Explorer
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopoDS import TopoDS
    from OCP.gp import gp_Pnt, gp_Pnt2d, gp_Vec2d
    location = TopLoc_Location()
    surface = BRep_Tool.Surface_s(face, location)
    placement = location.Transformation()
    origin = np.array(gp_Pnt(*origin).Transformed(placement.Inverted()).Coord())

    def trace(curve, parameters):
        """A trim's positions and derivatives at parameters, as rows of four."""
        if curve.GetType() == GeomAbs_Line:
            line = curve.Line()
            start, direction = np.array(line.Location().Coord()), np.array(line.Direction().Coord())
            return np.hstack((start + parameters[:, None] * direction, np.broadcast_to(direction, (len(parameters), 2))))
        point, tangent = gp_Pnt2d(), gp_Vec2d()
        rows = []
        for parameter in parameters.tolist():
            curve.D1(parameter, point, tangent)
            rows.append(point.Coord() + tangent.Coord())
        return np.array(rows)

    trims, forward = [], TopoDS.Face_s(face.Oriented(TopAbs_FORWARD))
    explorer = TopExp_Explorer(forward, TopAbs_EDGE)
    while explorer.More():
        edge = TopoDS.Edge_s(explorer.Current())
        explorer.Next()
        if edge.Orientation() in (TopAbs_FORWARD, TopAbs_REVERSED):
            curve = BRepAdaptor_Curve2d(edge, forward)
            breaks = np.array(_span_breaks(curve.NbIntervals, curve.Intervals))
            if curve.GetType() != GeomAbs_Line:
                # The positions between must show the trim's extent.
                breaks = np.interp(np.arange(4 * len(breaks) - 3) / 4, np.arange(len(breaks)), breaks)
            trims.append((curve, 1.0 if edge.Orientation() == TopAbs_FORWARD else -1.0, breaks, trace(curve, breaks)[:, :2]))
    corners = np.concatenate([positions for _, _, _, positions in trims])
    lower, upper = corners.min(axis=0), corners.max(axis=0)
    axis, cells, (nodes, weights, checks), crossings, sample = _face_sampler(surface, lower.tolist(), upper.tolist())
    cells, small = np.array(cells), 1e-12 * (upper - lower)
    owners, starts, ends = [], [], []
    for index, (curve, _, breaks, positions) in enumerate(trims):
        along = positions[:, 1 - axis].tolist()
        added = [first + (last - first) * (crossing - a) / (b - a)
                 for first, last, a, b in zip(breaks, breaks[1:], along, along[1:]) if a != b
                 for crossing in crossings[bisect_right(crossings, min(a, b)):bisect_left(crossings, max(a, b))]]
        breaks = np.unique(np.concatenate((breaks if curve.GetType() == GeomAbs_Line else breaks[::4], added)))
        owners += [index] * (len(breaks) - 1)
        starts.append(breaks[:-1])
        ends.append(breaks[1:])
    owners, starts, ends = np.array(owners), np.concatenate(starts), np.concatenate(ends)
    # Integrating along u needs dv along the trims, and along v, -du.
    signs = np.array([sign for _, sign, _, _ in trims]) * (1 - 2 * axis)
    steps, outer_weights, outer_checks = _kronrod_rule(15 if len(starts) <= 16 else 7)
    reach = max(np.linalg.norm(np.array(surface.Value(*corner).Coord()) - origin)
                for corner in corners[::math.ceil(len(corners) / 16)].tolist())

    def moments(points, normals):
        offsets = points - origin
        areas = np.sqrt(np.einsum("...i,...i", normals, normals))[..., None]
        fluxes = np.einsum("...i,...i", offsets, normals)[..., None]
        return np.concatenate((areas, areas * offsets, fluxes, fluxes * offsets), axis=-1)

    work = 0

    def across(outer, ends, cells):
        """The integrals from the first cell's start to each end, and the
        error in them of each cell's rule."""
        nonlocal work
        last = np.clip(np.searchsorted(cells, ends + small[axis], side="right") - 1, 0, None)
        values, errors = np.zeros((len(outer), 8)), np.zeros((len(outer), len(cells), 8))
        lengths = ends - cells[last]
        part = np.flatnonzero(np.abs(lengths) > small[axis])
        if len(part):
            sampled = moments(*sample(outer[part], cells[last[part]][:, None] + lengths[part, None] * nodes))
            values[part] = weights @ sampled * lengths[part, None]
            if checks is not None:
                errors[part, np.minimum(last[part], len(cells) - 2)] = checks @ sampled * lengths[part, None]
        whole = int(last.max())
        work += len(outer) * (whole + 1) * len(nodes)
        if whole:
            widths = np.diff(cells[:whole + 1])
            sampled = moments(*sample(outer, (cells[:whole, None] + widths[:, None] * nodes).ravel()))
            sampled = sampled.reshape(len(outer), whole, len(nodes), 8)
            used = (np.arange(whole) < last[:, None]) * widths
            values += np.einsum("tjc,tj->tc", weights @ sampled, used)
            errors[:, :whole] += checks @ sampled * used[..., None]
        return values, np.abs(errors)

    def along(cells):
        """The integrals along the trims, or None and finer cells where their
        rules' errors add up to too much."""
        total, limits = np.zeros(8), None
        owner, start, end = owners, starts, ends
        for remaining in reversed(range(MAX_FACE_INTEGRAL_PASSES)):
            count, sizes = len(owner), end - start
            parameters = start[:, None] + sizes[:, None] * steps
            traced = np.empty((count, len(steps), 4))
            for index in np.unique(owner):
                chosen = owner == index
                traced[chosen] = trace(trims[index][0], parameters[chosen].ravel()).reshape(-1, len(steps), 4)
            outer, stops = traced[..., 1 - axis].ravel(), traced[..., axis].ravel()
            speeds = (traced[..., 3 - axis] * (sizes * signs[owner])[:, None]).ravel()
            # Most trims run along an axis, and those contribute nothing but along the far one.
            active = np.flatnonzero((np.abs(speeds) > small[1 - axis]) & (np.abs(stops - cells[0]) > small[axis]))
            values, cell_errors = np.zeros((len(outer), 8)), np.zeros((len(cells), 8))
            step = max(1, MAX_FACE_INTEGRAL_SAMPLES // (len(nodes) * len(cells)))
            for part in (active[first:first + step] for first in range(0, len(active), step)):
                integrals, errors = across(outer[part], stops[part], cells)
                values[part] = integrals * speeds[part, None]
                cell_errors += np.einsum("tjc,t->jc", errors, np.abs(speeds[part]) * outer_weights[part % len(steps)])
            values = values.reshape(count, len(steps), 8)
            integrals = outer_weights @ values
            errors = np.abs(outer_checks @ values)
            if limits is None:
                area = abs(integrals[:, 0].sum())
                size = max(reach, math.sqrt(area))
                # Opposite trims' integrals cancel, which leaves their rounding.
                limits = np.maximum(FACE_INTEGRAL_TOLERANCE * area * np.array([1.0] + [size] * 4 + [size * size] * 3),
                                    1e-12 * (outer_weights @ np.abs(values)).sum(axis=0))
            allowed = limits * max(1.0, work / FACE_INTEGRAL_EFFORT) ** 2
            if (cell_errors.sum(axis=0) > allowed).any() and len(cells) <= 8 * MAX_FACE_INTEGRAL_SPANS:
                halved = np.flatnonzero((cell_errors[:-1] > allowed / len(cells)).any(axis=1))
                return None, np.sort(np.concatenate((cells, (cells[halved] + cells[halved + 1]) / 2)))
            split = (errors > allowed / count).any(axis=1)
            if not remaining or (errors.sum(axis=0) <= allowed).all():
                return total + integrals.sum(axis=0), cells
            total += integrals[~split].sum(axis=0)
            middle = (start[split] + end[split]) / 2
            owner = np.concatenate((owner[split], owner[split]))
            start, end = np.concatenate((start[split], middle)), np.concatenate((middle, end[split]))

    total = None
    while total is None:
        total, cells = along(cells)
    linear = np.array([[placement.Value(row, column) for column in (1, 2, 3)] for row in (1, 2, 3)])
    outward = -1.0 if face.Orientation() == TopAbs_REVERSED else 1.0
    return [total.item(0), *(linear @ total[1:4]).tolist(),
            outward * total.item(4), *(outward * (linear @ total[5:])).tolist()]


def _faces(shape):
    """A shape's native faces, one for each occurrence, in explorer order."""
    from OCP.TopAbs import TopAbs_FACE
    from OCP.TopExp import TopExp_Explorer
    from OCP.TopoDS import TopoDS
    faces, explorer = [], TopExp_Explorer(shape.wrapped, TopAbs_FACE)
    while explorer.More():
        faces.append(TopoDS.Face_s(explorer.Current()))
        explorer.Next()
    return faces


def _spanned_faces(shape, faces=None):
    """`_face_integrals` of each of a shape's `_faces` that `_has_spans`, by
    its index, and the point they are about. A face they are not finite for,
    over a singular surface, stays with BRepGProp.

    Edges' tolerances leave small gaps between faces, through which volume
    integrals depend a little on that point. The middle of the shape's
    vertices keeps that small, and alike for a copy that lists them in
    another order.
    """
    from OCP.Bnd import Bnd_Box
    from OCP.BRepBndLib import BRepBndLib
    integrals = {}
    bounds = Bnd_Box()
    BRepBndLib.AddClose_s(shape.wrapped, bounds)
    origin = (0.0, 0.0, 0.0)
    if not bounds.IsVoid():
        low, high = bounds.CornerMin().Coord(), bounds.CornerMax().Coord()
        origin = tuple((a + b) / 2 for a, b in zip(low, high))
    for index, face in enumerate(_faces(shape) if faces is None else faces):
        if _has_spans(face):
            values = _face_integrals(face, origin)
            if all(map(math.isfinite, values)):
                integrals[index] = values
    return integrals, origin


def _shape_measurements(shape, volume=False, spanned=None):
    """Compute an exact measure and its centroid from native geometry.

    A shape without `_spanned_faces` takes one native integral. These are the
    same default OpenCascade calls used separately by CadQuery's Area/Volume
    and Center methods. Keep their default flags so exact surfaces, shared
    boundaries and orientations retain their existing semantics; display
    triangulation is never a measurement approximation. Otherwise the same
    integrals are summed face by face about one point, with BRepGProp's for
    the other faces.
    """
    from OCP.BRepGProp import BRepGProp, BRepGProp_Domain, BRepGProp_Face, BRepGProp_Vinert
    from OCP.GProp import GProp_GProps
    from OCP.TopAbs import TopAbs_FORWARD, TopAbs_REVERSED
    from OCP.gp import gp_Pnt
    integrals, origin = _spanned_faces(shape) if spanned is None else spanned
    if not integrals:
        properties = GProp_GProps()
        calculate = BRepGProp.VolumeProperties_s if volume else BRepGProp.SurfaceProperties_s
        calculate(shape.wrapped, properties)
        return properties.Mass(), list(properties.CentreOfMass().Coord())
    total, moment, surface = 0.0, [0.0, 0.0, 0.0], BRepGProp_Face()
    for index, face in enumerate(_faces(shape)):
        if volume and face.Orientation() not in (TopAbs_FORWARD, TopAbs_REVERSED):
            continue
        if index in integrals:
            values = integrals[index]
            mass, offsets = ((values[4] / 3, [value / 4 for value in values[5:]]) if volume
                             else (values[0], values[1:4]))
        else:
            if volume:
                surface.Load(face)
                properties = BRepGProp_Vinert()
                properties.SetLocation(gp_Pnt(*origin))
                if face.NbChildren():
                    properties.Perform(surface, BRepGProp_Domain(face))
                else:
                    properties.Perform(surface)
            else:
                properties = GProp_GProps()
                BRepGProp.SurfaceProperties_s(face, properties)
            mass = properties.Mass()
            offsets = [mass * (value - start) for value, start in zip(properties.CentreOfMass().Coord(), origin)]
        total += mass
        moment = [value + offset for value, offset in zip(moment, offsets)]
    return total, [start + value / total if total else start for start, value in zip(origin, moment)]


def part_metadata(solid, solid_index, bounds=None, area=None, spanned=None):
    if spanned is None:
        spanned = _spanned_faces(solid)
    volume, centroid = _shape_measurements(solid, volume=True, spanned=spanned)
    return {"solidIndex": solid_index, "area": _shape_measurements(solid, spanned=spanned)[0] if area is None else area,
            "volume": volume, "bounds": exact_bounds(solid) if bounds is None else bounds, "centroid": centroid}


def _solid_surfaces(solid):
    """A solid's area, from one exact surface integral per face.

    BRepGProp measures a shape's area face by face in explorer order, and a
    face's area does not depend on the origin of its integrals, so the running
    sum of each face's own measurement is Shape.Area() bit for bit where no
    face `_has_spans`. Returns the area, each face's (area, centroid) in
    `_shape_entities` order, as measured at its first occurrence, which a
    preview describes its faces with instead of integrating them again, every
    occurrence's area, and the solid's `_spanned_faces`, whose integrals its
    volume shares.
    """
    from OCP.BRepGProp import BRepGProp
    from OCP.GProp import GProp_GProps
    from OCP.TopTools import TopTools_IndexedMapOfShape
    listed, faces, areas, area = TopTools_IndexedMapOfShape(), [], [], 0.0
    occurrences = _faces(solid)
    integrals, origin = _spanned_faces(solid, occurrences)
    for index, face in enumerate(occurrences):
        if index in integrals:
            mass, *moment = integrals[index][:4]
            centroid = [start + value / mass if mass else start for start, value in zip(origin, moment)]
        else:
            properties = GProp_GProps()
            BRepGProp.SurfaceProperties_s(face, properties)
            mass, centroid = properties.Mass(), list(properties.CentreOfMass().Coord())
        area += mass
        areas.append(mass)
        # TopExp.MapShapes lists faces as this map does.
        if listed.Add(face) > len(faces):
            faces.append((mass, centroid))
    return area, faces, areas, (integrals, origin)


def _face_occurrences(shape):
    """The number of face occurrences BRepGProp integrates for a shape."""
    return len(_faces(shape))


def _shape_area(shape, surfaces):
    """The area of a shape from its solids' `_solid_surfaces`.

    A shape whose face occurrences are exactly its solids' in turn, as for a
    solid or a compound of distinct solids, sums the same areas in the same
    order. Any other shape is integrated again.
    """
    if _face_occurrences(shape) != sum(len(areas) for _, _, areas, _ in surfaces):
        return _shape_measurements(shape)[0]
    area = 0.0
    for _, _, areas, _ in surfaces:
        for face_area in areas:
            area += face_area
    return area


def _shape_volume(shape, solids, surfaces, properties):
    """A design's volume, reusing the volume integral of its one solid.

    BRepGProp integrates every face occurrence about the mean of the shape's
    vertex occurrences, and its volume is the running sum of those face
    integrals, so the design's volume is a part's only when both explore the
    same occurrences: a solid, or a group whose only face occurrences are one
    occurrence of one solid, which its explorer descends into as the solid's
    own does. Integrals about another mean differ in rounding, so a design of
    several parts is integrated again, as Shape.Volume() does; that has no
    integral for a CompSolid. Where any face `_has_spans`, the volume is the
    sum of the parts' instead.
    """
    occurrences = _face_occurrences(shape)
    if any(integrals for _, _, _, (integrals, _) in surfaces):
        if occurrences != sum(len(areas) for _, _, areas, _ in surfaces):
            return _shape_measurements(shape, volume=True)[0]
        return sum(part["volume"] for part in properties)
    if len(solids) == 1 and occurrences == len(surfaces[0][2]):
        return properties[0]["volume"]
    return _shape_measurements(shape, volume=True, spanned=({}, None))[0]


def face_metadata(face, solid_index, local_index):
    """Describe one native face; see `_topology_describers`."""
    return _topology_describers()[0](face, solid_index, local_index)


def _preview_edge_polyline(edge, tolerance):
    """Sample a native edge analytically, for an edge without a polygon on
    its faces' meshes."""
    from cadquery.occ_impl.shapes import Edge
    edge = Edge(edge)
    count = 2 if edge.geomType() == "LINE" else min(256, max(16, math.ceil(edge.Length() / max(tolerance * 8, 0.1))))
    sampled, _ = edge.sample(count)
    polyline = [list(point.toTuple()) for point in sampled]
    # CadQuery omits the duplicate final point for closed curves. Both the
    # display segments and topology polyline need the last-to-first segment.
    if edge.IsClosed() and len(polyline) > 1 and polyline[-1] != polyline[0]:
        polyline.append(polyline[0].copy())
    return polyline


def _preview_creased(face, edge):
    """Whether a closed face bends sharply at `edge`, where its surface's two
    sides meet.

    A surface drawn from one closed spline, such as an airfoil, meets itself at
    whatever angle the spline's ends do. Compare its normals just inside both
    sides, several times in each span of the edge: a loft can be sharp at one
    section only, and a spline's own ends can have no direction.
    """
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Surface
    from OCP.TopoDS import TopoDS
    from OCP.gp import gp_Pnt, gp_Vec
    first, last = BRep_Tool.Range_s(edge)
    sides = [BRep_Tool.CurveOnSurface_s(side, face, first, last) for side in (edge, TopoDS.Edge_s(edge.Reversed()))]
    surface, curve = BRepAdaptor_Surface(face, False), BRepAdaptor_Curve(edge)
    point, along_u, along_v = gp_Pnt(), gp_Vec(), gp_Vec()
    breaks = _span_breaks(curve.NbIntervals, curve.Intervals)
    count = max(4, math.ceil(16 / (len(breaks) - 1)))
    for start, end in zip(breaks, breaks[1:]):
        for step in range(count):
            parameter, normals = start + (end - start) * (step + 0.5) / count, []
            ends = [side.Value(parameter).Coord() for side in sides]
            for (u, v), (other_u, other_v) in (ends, ends[::-1]):
                surface.D1(u + 1e-7 * (other_u - u), v + 1e-7 * (other_v - v), point, along_u, along_v)
                normals.append(along_u.Crossed(along_v))
            if min(map(gp_Vec.Magnitude, normals)) > 1e-300 and normals[0].Angle(normals[1]) > PREVIEW_SMOOTH_SEAM_ANGLE:
                return True
    return False


def _smooth_seam(face, edge, kind):
    """Whether a face of type `kind` that is closed at `edge` is smooth there,
    so that a preview hides the edge and the face's perimeter leaves it out."""
    return kind in PREVIEW_SMOOTH_SEAM_TYPES or not _preview_creased(face, edge)


def _preview_seam_vertices(solid, vertices, edges, seams):
    """Return local indices of a solid's vertices that bound only its seams.

    A sphere's poles or a cone's apex mark nothing visible once their seams
    are hidden. Degenerate pole edges do not count; any other edge keeps its
    endpoints selectable. `vertices` and `edges` are the solid's native maps
    and `seams` the edge map indices of its hidden seams. Look up only the
    seams' endpoints in native maps.
    """
    from OCP.BRep import BRep_Tool
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_VERTEX
    from OCP.TopExp import TopExp
    from OCP.TopoDS import TopoDS
    from OCP.TopTools import TopTools_IndexedDataMapOfShapeListOfShape
    ancestors = TopTools_IndexedDataMapOfShapeListOfShape()
    TopExp.MapShapesAndAncestors_s(solid.wrapped, TopAbs_VERTEX, TopAbs_EDGE, ancestors)
    hidden, checked = set(), set()
    for seam_index in seams:
        seam = TopoDS.Edge_s(edges.FindKey(seam_index))
        for vertex in (TopExp.FirstVertex_s(seam), TopExp.LastVertex_s(seam)):
            index = vertices.FindIndex(vertex)
            if not index or index in checked or not ancestors.Contains(vertex):
                continue
            checked.add(index)
            # The native list's iterator ends by raising a costly native
            # exception; stop at its size instead.
            incident = ancestors.FindFromKey(vertex)
            if not any(edges.FindIndex(edge) not in seams and not BRep_Tool.Degenerated_s(TopoDS.Edge_s(edge))
                       for _, edge in zip(range(incident.Extent()), incident)):
                hidden.add(index - 1)
    return hidden


def _preview_face_points(poly, location):
    """A face's triangulation nodes in design coordinates.

    gp_Pnt.Transformed leaves coordinates unchanged for an identity placement
    and adds the offset for a translation, so those skip a native call per
    node with identical results. Other placements transform each node
    natively.
    """
    import numpy as np
    from OCP.gp import gp_Pnt, gp_TrsfForm
    transform = location.Transformation()
    form = transform.Form()
    nodes = map(poly.Node, range(1, poly.NbNodes() + 1))
    if form not in (gp_TrsfForm.gp_Identity, gp_TrsfForm.gp_Translation):
        nodes = map(gp_Pnt.Transformed, nodes, repeat(transform))
    xyz = np.fromiter(chain.from_iterable(map(gp_Pnt.Coord, nodes)), dtype=float,
                      count=3 * poly.NbNodes()).reshape(-1, 3)
    if form == gp_TrsfForm.gp_Translation:
        xyz += transform.TranslationPart().Coord()
    return xyz


def _preview_face_normals(face, poly, location, triangulation=None, placement=None, reverse=None):
    """Return outward lighting normals from the exact face, not mesh facets.

    OpenCascade computes these in C++ from the triangulation's UV nodes and
    underlying surface, including limiting normals at surface singularities.
    Its result is unoriented and local to the triangulation. Keep the native
    face boundaries so a sharp edge never averages its two surface normals.
    A `_PreviewTriangulation` holding the normals computed for this native
    face or a located instance of it spares computing them again; `placement`
    is the location's `_PreviewPlacement` and `reverse` whether the face is
    reversed.
    """
    if triangulation is not None:
        normals = triangulation.unit_normals(placement, reverse)
        if normals is not None:
            return normals
    import numpy as np
    from OCP.BRepLib import BRepLib_ToolTriangulatedShape
    from OCP.TopAbs import TopAbs_Orientation
    from OCP.gp import gp_Dir, gp_TrsfForm
    reverse = face.Orientation() == TopAbs_Orientation.TopAbs_REVERSED
    transform = location.Transformation()
    # gp_Dir.Transformed leaves directions unchanged for these placements.
    plain = transform.Form() in (gp_TrsfForm.gp_Identity, gp_TrsfForm.gp_Translation)
    # Imported/caller-supplied triangulations can already contain averaged
    # normals. ComputeNormals otherwise retains them without consulting UVs.
    poly.RemoveNormals()
    if poly.HasUVNodes():
        try:
            BRepLib_ToolTriangulatedShape.ComputeNormals_s(face, poly)
        except Exception:
            # Recover only affected nodes below; do not replace an entire
            # curved face with polygon-derived normals after one failure.
            pass
    count = poly.NbNodes()
    normals = np.full((count, 3), math.nan)
    if poly.HasNormals():
        directions = map(poly.Normal, range(1, count + 1))
        if not plain:
            directions = map(gp_Dir.Transformed, directions, repeat(transform))
        try:
            normals = np.fromiter(chain.from_iterable(map(gp_Dir.Coord, directions)), dtype=float,
                                  count=3 * count).reshape(-1, 3)
        except Exception:
            # A node whose stored normal cannot form a direction fails alone.
            for index in range(count):
                try:
                    normals[index] = poly.Normal(index + 1).Transformed(transform).Coord()
                except Exception:
                    pass
        if reverse:
            normals = -normals
        # A node is missing a normal unless all its coordinates are finite.
        normals[~np.isfinite(normals).all(axis=1)] = math.nan
    missing = np.flatnonzero(np.isnan(normals[:, 0])).tolist()
    if not missing:
        return normals

    # A valid imported triangulation can lack UV nodes. Project its nodes to
    # the exact surface rather than smoothing the whole curved face. This is
    # deliberately a rare fallback; ordinary previews use the native C++ path.
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.BRepLProp import BRepLProp_SLProps
    from OCP.GeomAPI import GeomAPI_ProjectPointOnSurf
    adaptor = BRepAdaptor_Surface(face)
    properties = BRepLProp_SLProps(adaptor, 1, 1e-12)
    surface = BRep_Tool.Surface_s(face) if not poly.HasUVNodes() else None
    for index in missing:
        try:
            if poly.HasUVNodes():
                uv = poly.UVNode(index + 1)
                u, v = uv.X(), uv.Y()
            else:
                point = poly.Node(index + 1).Transformed(transform)
                projection = GeomAPI_ProjectPointOnSurf(point, surface)
                if not projection.NbPoints():
                    continue
                u, v = projection.LowerDistanceParameters()
            properties.SetParameters(u, v)
            if properties.IsNormalDefined():
                coordinates = list(properties.Normal().Coord())
                if all(math.isfinite(value) for value in coordinates):
                    # BRepAdaptor_Surface already includes the face location.
                    normals[index] = [-value for value in coordinates] if reverse else coordinates
        except Exception:
            pass
    missing = [index for index in missing if math.isnan(normals[index, 0])]
    if not missing:
        return normals

    # A cusp can genuinely have no unique surface normal. Bound the fallback
    # to its own incident facets, leaving every regular surface node exact.
    points = [poly.Node(index).Transformed(transform).Coord() for index in range(1, poly.NbNodes() + 1)]
    sums = [[0.0, 0.0, 0.0] for _ in points]
    for index in range(1, poly.NbTriangles() + 1):
        a, b, c = [node - 1 for node in poly.Triangle(index).Get()]
        ab = [points[b][axis] - points[a][axis] for axis in range(3)]
        ac = [points[c][axis] - points[a][axis] for axis in range(3)]
        cross = [ab[1] * ac[2] - ab[2] * ac[1], ab[2] * ac[0] - ab[0] * ac[2], ab[0] * ac[1] - ab[1] * ac[0]]
        for node in (a, b, c):
            for axis in range(3):
                sums[node][axis] += -cross[axis] if reverse else cross[axis]
    for index in missing:
        length = math.hypot(*sums[index])
        if math.isfinite(length) and length > 1e-24:
            normals[index] = [value / length for value in sums[index]]
    for index in missing:
        if math.isnan(normals[index, 0]):
            # An unused degenerate mesh node has no incident facets. Reuse
            # the closest defined normal on this face instead of a fixed axis.
            defined = np.flatnonzero(~np.isnan(normals[:, 0])).tolist()
            if not defined:
                raise ModelError("OpenCascade could not compute surface normals for the design preview.")
            nearest = min(defined, key=lambda other: math.dist(points[index], points[other]))
            normals[index] = normals[nearest]
    return normals


class _PreviewMeshError(ValueError):
    def __init__(self, message, *, refine_surface=False, folded=False):
        super().__init__(message)
        self.refine_surface = refine_surface
        self.folded = folded  # Surface refinement might repair the face.


def _preview_patch_triangles(loop, points, normals, face, tolerance):
    """Close a small trim gap in physical space using its existing nodes.

    Straight chords of a curved boundary can cross in a distorted surface UV
    chart, even though their 3D polygon is simple. Never triangulate that gap
    in UV space, move its boundary, or flip an inward facet to hide it.
    """
    import numpy as np
    xyz = np.asarray([points[index] for index in loop], dtype=float)
    exact = np.asarray([normals[index] for index in loop], dtype=float)
    normal = exact.sum(axis=0)
    length = np.linalg.norm(normal)
    if not math.isfinite(length) or length <= 1e-12:
        raise _PreviewMeshError("a missing surface patch has ambiguous surface normals")
    normal /= length
    if not np.all(exact @ normal > 0.95):
        raise _PreviewMeshError("a missing surface patch is too curved for local triangulation")
    direction = xyz[1] - xyz[0]
    direction -= normal * np.dot(direction, normal)
    length = np.linalg.norm(direction)
    if not length > 1e-12:
        raise _PreviewMeshError("a missing surface patch has a degenerate boundary")
    direction /= length
    xy = np.stack([(xyz - xyz[0]) @ direction, (xyz - xyz[0]) @ np.cross(normal, direction)], axis=1)

    def cross(a, b, c):
        ab, ac = xy[b] - xy[a], xy[c] - xy[a]
        return float(ab[0] * ac[1] - ab[1] * ac[0])

    # The loop follows missing native boundary segments and closes opposite an
    # existing mesh edge. It must bound an outward patch, not overlapping ink.
    area = sum(xy[index, 0] * xy[(index + 1) % len(loop), 1] -
               xy[index, 1] * xy[(index + 1) % len(loop), 0] for index in range(len(loop)))
    if not area > 1e-16:
        raise _PreviewMeshError("a missing surface patch has inconsistent boundary orientation")
    # Reject self intersections before ear clipping. This is a local graph over
    # the exact mean normal; unrelated trim loops must never be bridged.
    for a in range(len(loop)):
        b = (a + 1) % len(loop)
        for c in range(a + 1, len(loop)):
            d = (c + 1) % len(loop)
            if len({a, b, c, d}) == 4 and cross(a, b, c) * cross(a, b, d) < 0 and cross(c, d, a) * cross(c, d, b) < 0:
                raise _PreviewMeshError("a missing surface patch has a crossing boundary")
    polygon, result = list(range(len(loop))), []
    while len(polygon) > 3:
        for position, b in enumerate(polygon):
            a, c = polygon[position - 1], polygon[(position + 1) % len(polygon)]
            if cross(a, b, c) <= 1e-16:
                continue
            if any(min(cross(a, b, q), cross(b, c, q), cross(c, a, q)) >= -1e-16
                   for q in polygon if q not in (a, b, c)):
                continue
            result.append([loop[a], loop[b], loop[c]])
            polygon.pop(position)
            break
        else:
            raise _PreviewMeshError("a missing surface patch could not be triangulated")
    result.append([loop[index] for index in polygon])
    for a, b, c in result:
        plane = np.cross(np.asarray(points[b]) - points[a], np.asarray(points[c]) - points[a])
        if np.dot(plane, np.asarray([normals[a], normals[b], normals[c]]).sum(axis=0)) <= 0:
            raise _PreviewMeshError("a repaired surface patch contains an inward triangle")
    projector = _SurfaceProjector(face)
    for triangle in result:
        corners = np.asarray([points[index] for index in triangle])
        samples = [corners.mean(axis=0)] + [(corners[index] + corners[(index + 1) % 3]) / 2 for index in range(3)]
        for sample in samples:
            distance = projector.lower_distance(sample)
            if distance is None or not distance <= tolerance:
                raise _PreviewMeshError("a repaired surface patch exceeds the display surface deflection")
    return result


class _SurfaceProjector:
    """One face's exact surface with a projector initialised on first use.

    Constructing GeomAPI_ProjectPointOnSurf for each point rebuilds its
    extrema sampling of the whole surface, which costs tens of milliseconds
    per point on a large B-spline. Init with the surface's natural bounds and
    default tolerance is the constructor's own configuration, so each
    projection finds the same global minimum, up to rounding. A point is
    projected once: a face audited again after a remesh often samples the
    same point beside an unchanged trim.
    """
    __slots__ = ("surface", "_projector", "_projected")

    def __init__(self, face):
        from OCP.BRep import BRep_Tool
        self.surface, self._projector, self._projected = BRep_Tool.Surface_s(face), None, {}

    def lower_distance(self, point):
        """The global minimum distance to the surface, or None without a projection."""
        from OCP.GeomAPI import GeomAPI_ProjectPointOnSurf
        from OCP.gp import gp_Pnt
        coordinates = tuple(float(value) for value in point)
        if coordinates in self._projected:
            return self._projected[coordinates]
        if self._projector is None:
            projector = GeomAPI_ProjectPointOnSurf()
            projector.Init(self.surface, *self.surface.Bounds())
            self._projector = projector
        self._projector.Perform(gp_Pnt(*coordinates))
        distance = self._projector.LowerDistance() if self._projector.NbPoints() else None
        self._projected[coordinates] = distance
        return distance

    def near_distance(self, point, parameters, steps=4, limit=None):
        """The distance to the nearest surface point that a few Gauss-Newton
        steps from `parameters` reach, within the surface's natural bounds.

        Every step evaluates a point on the surface, so the result bounds the
        global minimum distance from above, in microseconds rather than the
        milliseconds of a global projection on a large B-spline. Where those
        steps stay farther than `limit`, damped steps try to reach it.
        """
        from OCP.gp import gp_Pnt, gp_Vec
        u_min, u_max, v_min, v_max = self.surface.Bounds()
        u, v = parameters
        position, along_u, along_v = gp_Pnt(), gp_Vec(), gp_Vec()
        nearest = math.inf
        for step in range(steps + 1):
            self.surface.D1(u, v, position, along_u, along_v)
            surface_point = position.Coord()
            nearest = min(nearest, math.dist(point, surface_point))
            if step == steps:
                break
            residual = [a - b for a, b in zip(surface_point, point)]
            su, sv = along_u.Coord(), along_v.Coord()
            uu, uv, vv = (sum(a * b for a, b in zip(su, su)), sum(a * b for a, b in zip(su, sv)),
                          sum(a * b for a, b in zip(sv, sv)))
            gu, gv = sum(a * b for a, b in zip(su, residual)), sum(a * b for a, b in zip(sv, residual))
            determinant = uu * vv - uv * uv
            if not (math.isfinite(determinant) and determinant > 0):
                break
            u = min(max(u + (uv * gv - vv * gu) / determinant, u_min), u_max)
            v = min(max(v + (uv * gu - uu * gv) / determinant, v_min), v_max)
        if limit is not None and nearest > limit:
            nearest = min(nearest, self.damped_distance(point, parameters, limit))
        return nearest

    def damped_distance(self, point, parameters, limit, evaluations=24):
        """The distance to the nearest surface point that damped
        (Levenberg-Marquardt) steps from `parameters` reach, within the
        surface's natural bounds, stopping once within `limit`.

        Near a collapsed chart boundary, such as a spline's pole, one
        parameter barely moves the surface point, and undamped steps stall
        or leave the surface's neighbourhood. Damping blends each step
        towards steepest descent and is relaxed after every step that comes
        nearer, so the steps still reach a foot point the sample's own
        parameters miss. Each evaluation is a point on the surface, which
        bounds the global minimum distance from above as before. A step that
        would leave the natural bounds counts as failed and is shortened, so
        the steps stay where the global projection seeks extrema too.
        """
        from OCP.gp import gp_Pnt, gp_Vec
        u_min, u_max, v_min, v_max = self.surface.Bounds()
        u, v = parameters
        position, along_u, along_v = gp_Pnt(), gp_Vec(), gp_Vec()
        self.surface.D1(u, v, position, along_u, along_v)
        nearest, damping = math.dist(point, position.Coord()), 1e-3
        for _ in range(evaluations):
            if not nearest > limit:
                break
            residual = [a - b for a, b in zip(position.Coord(), point)]
            su, sv = along_u.Coord(), along_v.Coord()
            uu, uv, vv = (sum(a * b for a, b in zip(su, su)), sum(a * b for a, b in zip(su, sv)),
                          sum(a * b for a, b in zip(sv, sv)))
            gu, gv = sum(a * b for a, b in zip(su, residual)), sum(a * b for a, b in zip(sv, residual))
            shift = damping * max(uu, vv)
            determinant = (uu + shift) * (vv + shift) - uv * uv
            if not (math.isfinite(determinant) and determinant > 0):
                break
            trial_u = u + (uv * gv - (vv + shift) * gu) / determinant
            trial_v = v + (uv * gu - (uu + shift) * gv) / determinant
            distance = math.inf
            if u_min <= trial_u <= u_max and v_min <= trial_v <= v_max:
                trial, trial_along_u, trial_along_v = gp_Pnt(), gp_Vec(), gp_Vec()
                self.surface.D1(trial_u, trial_v, trial, trial_along_u, trial_along_v)
                distance = math.dist(point, trial.Coord())
            if distance < nearest:
                nearest, u, v = distance, trial_u, trial_v
                position, along_u, along_v = trial, trial_along_u, trial_along_v
                damping = max(damping / 10, 1e-12)
            else:
                damping *= 10
                if damping > 1e12:
                    break
        return nearest


def _preview_triangle_matches_surface(face, corners, uv, tolerance, distance_limit, projector=None):
    """Check suspect cells against their own surface and parameter chart.

    Callers checking several cells of one face share its `projector`.
    """
    try:
        projector = projector or _SurfaceProjector(face)
        surface = projector.surface
        # Sample both the boundary and interior. The parameter check also
        # guards against a projection onto an unrelated nearby surface branch.
        for first in range(5):
            for second in range(5 - first):
                weights = [first / 4, second / 4, (4 - first - second) / 4]
                point = [sum(weights[index] * corners[index][axis] for index in range(3)) for axis in range(3)]
                u, v = [sum(weights[index] * uv[index][axis] for index in range(3)) for axis in range(2)]
                expected = surface.Value(u, v).Coord()
                if not all(math.isfinite(value) for value in [*point, *expected]):
                    return False
                distance = math.dist(point, expected)
                if distance > tolerance:
                    return False
                if (distance <= distance_limit
                        or projector.near_distance(point, (u, v), limit=distance_limit) <= distance_limit):
                    # A surface point at or near the sample's own parameters
                    # already proves this bound, sparing a global projection
                    # of milliseconds.
                    continue
                distance = projector.lower_distance(point)
                if distance is None or not distance <= distance_limit:
                    return False
    except Exception:
        return False
    return True


def _preview_metric_triangles(points, normals, uv, triangles, boundary, sign, rebuild=8):
    """Repair interior diagonals in batches without changing any node.

    A pass that flips more than one cell in `rebuild` is followed by a pass
    that proposes flips across every edge again; any other updates only the
    proposals its flips touched, with the same result.
    """
    import numpy as np
    xyz, exact, uv = np.asarray(points), np.asarray(normals), np.asarray(uv)
    indices = np.array(triangles, dtype=np.int64, copy=True)
    threshold = -1e-8 / 3

    def raw_audit(cells):
        corners = xyz[cells]
        planes = _preview_cross(corners[..., 1, :] - corners[..., 0, :], corners[..., 2, :] - corners[..., 0, :])
        lengths = np.linalg.norm(planes, axis=-1)
        dots = np.divide((planes * exact[cells].mean(axis=-2)).sum(axis=-1), lengths,
                         out=np.zeros_like(lengths), where=lengths > 1e-20)
        return dots, lengths

    def signed(cells):
        corners = uv[cells]
        ab, ac = corners[..., 1, :] - corners[..., 0, :], corners[..., 2, :] - corners[..., 0, :]
        return sign * (ab[..., 0] * ac[..., 1] - ab[..., 1] * ac[..., 0])

    dots, lengths = raw_audit(indices)
    if np.any((lengths > 1e-12) & (signed(indices) <= 0)):
        raise _PreviewMeshError("the triangulation contains inward surface triangles with reversed UV winding")
    # An encoded pair is exact for native node IDs; no coincident seam/pole
    # positions are merged. The preview node limit keeps these within int64.
    base = len(xyz)
    native_boundary = np.asarray(list(boundary), dtype=np.int64).reshape(-1, 2)
    boundary_keys = np.sort(native_boundary.min(axis=1) * base + native_boundary.max(axis=1))
    edge_count = 3 * len(indices)
    # Cell side `slot` (3 * cell + corner) runs from its corner to the next.
    sides = indices.reshape(-1)

    def corner(slots, step):
        """The node `step` corners on from each slot's own, in its cell."""
        return sides[slots - slots % 3 + (slots + step) % 3]

    def side_keys(slots):
        tails, heads = sides[slots], corner(slots, 1)
        return np.minimum(tails, heads) * base + np.maximum(tails, heads)

    def proposals(first_edge, second_edge):
        """The flips of the interior edges between slot pairs that every test
        but the new diagonal's absence admits: each edge's key, its cells,
        their replacements and the new diagonal's key, with the edge's
        squared length. A pair's tests read only its own two cells.
        """
        keep = ((first_edge // 3 != second_edge // 3)
                & ~_preview_sorted_isin(side_keys(first_edge), boundary_keys))
        first_edge, second_edge = first_edge[keep], second_edge[keep]
        first, second = first_edge // 3, second_edge // 3
        a, b = sides[first_edge], corner(first_edge, 1)
        if np.any(a != corner(second_edge, 1)) or np.any(b != sides[second_edge]):
            raise _PreviewMeshError("the triangulation has inconsistent shared-edge directions")
        c, d = corner(first_edge, 2), corner(second_edge, 2)
        old_squared = ((xyz[a] - xyz[b]) ** 2).sum(axis=1)
        new_squared = ((xyz[c] - xyz[d]) ** 2).sum(axis=1)
        keep = (c != d) & (np.sqrt(new_squared) < np.sqrt(old_squared) - 1e-10)
        a, b, c, d = a[keep], b[keep], c[keep], d[keep]
        first, second, old_squared = first[keep], second[keep], old_squared[keep]
        proposed = np.stack((np.stack((c, a, d), axis=1), np.stack((c, d, b), axis=1)), axis=1)
        keep = np.all(signed(proposed) > 1e-16, axis=1)
        a, b, c, d, first, second = a[keep], b[keep], c[keep], d[keep], first[keep], second[keep]
        proposed, old_squared = proposed[keep], old_squared[keep]
        new_dots, new_lengths = raw_audit(proposed)
        old_bad = (dots[first] < threshold).astype(np.int8) + (dots[second] < threshold)
        keep = (np.all(new_lengths > 1e-12, axis=1)
                & (np.count_nonzero(new_dots < threshold, axis=1) <= old_bad)
                & (new_dots.min(axis=1) > np.minimum(dots[first], dots[second]) + 1e-6))
        return [(np.minimum(a, b) * base + np.maximum(a, b))[keep], first[keep], second[keep], proposed[keep],
                (np.minimum(c, d) * base + np.maximum(c, d))[keep], old_squared[keep]]

    codes = None
    for iteration in range(20):
        if not np.any((lengths > 1e-12) & (dots < threshold)):
            break
        # Build all ownership and proposal data in native array operations.
        # Calling a two-cell NumPy/native audit for every edge made large
        # sheared surfaces spend minutes in otherwise bounded repair passes.
        # Side keys made unique by slot sort, as values, into the stable
        # order of keys; the limits keep these within int64.
        if codes is None or rebuild * len(changed) > len(indices):
            slots = np.arange(edge_count)
            codes = np.sort(side_keys(slots) * edge_count + slots)
            ordered, order = np.divmod(codes, edge_count)
            starts = np.r_[0, np.flatnonzero(ordered[1:] != ordered[:-1]) + 1]
            counts = np.diff(np.r_[starts, len(ordered)])
            if np.any(counts > 2):
                raise _PreviewMeshError("the triangulation contains nonmanifold surface edges")
            paired = starts[counts == 2]
            flips = proposals(order[paired], order[paired + 1])
        else:
            # After few flips, merge the flipped cells' side codes and propose
            # again only across edges they bounded or bound: every other edge
            # keeps its two cells and so its tests.
            slots = (3 * changed[:, None] + np.arange(3)).reshape(-1)
            new_keys = side_keys(slots)
            codes = np.delete(codes, np.searchsorted(codes, np.sort(old_keys * edge_count + slots)))
            added = np.sort(new_keys * edge_count + slots)
            codes = np.insert(codes, np.searchsorted(codes, added), added)
            affected = np.unique(np.concatenate((old_keys, new_keys)))
            low = np.searchsorted(codes, affected * edge_count)
            counts = np.searchsorted(codes, (affected + 1) * edge_count) - low
            if np.any(counts > 2):
                raise _PreviewMeshError("the triangulation contains nonmanifold surface edges")
            low = low[counts == 2]
            kept = ~_preview_sorted_isin(flips[0], affected)
            flips = [np.concatenate((part[kept], new)) for part, new in
                     zip(flips, proposals(codes[low] % edge_count, codes[low + 1] % edge_count))]
        keys, first, second, proposed, proposed_keys, old_squared = flips
        # A new diagonal must not join nodes a side already joins.
        found = np.minimum(np.searchsorted(codes, proposed_keys * edge_count), len(codes) - 1)
        eligible = np.flatnonzero(codes[found] // edge_count != proposed_keys)
        # Longest edges first, equal lengths in key order.
        eligible = eligible[np.lexsort((keys[eligible], -old_squared[eligible]))]
        # Match the sequential pass's non-overlapping owners, and prohibit two
        # independent flips from introducing the same new diagonal together.
        touched = bytearray(len(indices))
        diagonals, chosen = set(), []
        for index, left, right, diagonal in zip(eligible.tolist(), first[eligible].tolist(),
                                                second[eligible].tolist(), proposed_keys[eligible].tolist()):
            if touched[left] or touched[right] or diagonal in diagonals:
                continue
            touched[left] = touched[right] = True
            diagonals.add(diagonal)
            chosen.append(index)
        if not chosen:
            break
        chosen = np.asarray(chosen, dtype=np.int64)
        changed = np.concatenate((first[chosen], second[chosen]))
        old_keys = side_keys((3 * changed[:, None] + np.arange(3)).reshape(-1))
        indices[first[chosen]], indices[second[chosen]] = proposed[chosen, 0], proposed[chosen, 1]
        # Each cell's audit is its own row arithmetic, so only flipped
        # cells need it again.
        dots[changed], lengths[changed] = raw_audit(indices[changed])
    return indices


def _preview_cell_corners(values, cells):
    """Each cell's first, second and third corner's rows of `values`.

    np.take gathers whole rows faster than fancy indexing, more so by
    contiguous index columns.
    """
    import numpy as np
    return [values.take(column, axis=0) for column in np.ascontiguousarray(np.asarray(cells).T)]


def _preview_cell_edges(xyz, cells):
    """Each cell's edge vectors from its first corner to its second, from its
    second to its third and from its first to its third."""
    first, second, third = _preview_cell_corners(xyz, cells)
    return second - first, third - second, third - first


def _preview_cell_orientation(xyz, exact, cells, edges=None):
    """Each cell's facet normal against its mean exact normal, and its doubled area.

    `edges` holds the cells' `_preview_cell_edges` where already computed.
    """
    import numpy as np
    first, _, third = _preview_cell_edges(xyz, cells) if edges is None else edges
    planes = _preview_cross(first, third)
    lengths = np.linalg.norm(planes, axis=-1)
    # The corners' mean as np.mean computes it: summed from zero, which
    # leaves no negative zero, and divided by their count.
    mean, second, third = _preview_cell_corners(exact, cells)
    mean += 0.0
    mean += second
    mean += third
    mean /= 3
    dots = np.divide((planes * mean).sum(axis=-1), lengths, out=np.zeros_like(lengths), where=lengths > 1e-20)
    return dots, lengths


def _preview_deflection(size):
    """The display deflection, in millimetres, of geometry `size` across."""
    return max(0.005, min(0.25, size / 1000))


def _preview_fold_width(xyz, cells):
    """The widest of the folds that inward `cells` form, each a set joined by
    its edges: its extent across its own principal direction.

    No disc inside a fold is wider, so neither many slivers side by side nor
    a patch of small cells passes for a narrow fold.
    """
    import numpy as np
    parents, owners, folds, widest = list(range(len(cells))), {}, {}, 0.0

    def root(index):
        while parents[index] != index:
            index = parents[index]
        return index
    for index, cell in enumerate(cells):
        for a, b in zip(cell, cell[1:] + cell[:1]):
            parents[root(index)] = root(owners.setdefault((min(a, b), max(a, b)), index))
    for index, cell in enumerate(cells):
        folds.setdefault(root(index), set()).update(cell)
    for nodes in folds.values():
        offsets = xyz[list(nodes)]
        offsets = offsets - offsets.mean(axis=0)
        across = np.linalg.eigh(offsets.T @ offsets)[1][:, :2]
        widest = max(widest, math.hypot(*np.ptp(offsets @ across, axis=0)))
    return widest


def _preview_retriangulate_face(face, poly, points, normals, triangles, boundary, tolerance, uv_nodes=None,
                                native_uv=None, projector=None, fold_limit=0):
    """Improve folded native cells without moving or adding mesh nodes.

    A sheared surface chart can give Delaunay-in-UV a physically long diagonal.
    Re-triangulate only convex UV quads across shared interior edges. Every
    change preserves their oriented UV coverage and native trim polygons,
    shortens the physical diagonal, and improves the worst surface orientation.
    `native_uv` holds the triangulation's own UV nodes where already read;
    `projector` may be the face's `_SurfaceProjector` from earlier audits.
    Folds up to `fold_limit` wide are accepted; the caller has checked that
    their cells wind forward in UV and lie on the surface.
    """
    import numpy as np
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.GeomAbs import GeomAbs_SurfaceType
    from OCP.TopAbs import TopAbs_Orientation
    xyz, exact = np.asarray(points), np.asarray(normals)
    indices = np.array(triangles, dtype=np.int64, copy=True)
    threshold = -1e-8 / 3
    sign = -1 if face.Orientation() == TopAbs_Orientation.TopAbs_REVERSED else 1
    uv = None if uv_nodes is None else np.asarray(uv_nodes)
    if uv is not None and (uv.shape != (len(points), 2) or not np.all(np.isfinite(uv))):
        raise _PreviewMeshError("surface orientation requires finite native UV coordinates")

    def read_uv():
        if native_uv is not None:
            return native_uv
        return np.asarray([poly.UVNode(index).Coord() for index in range(1, poly.NbNodes() + 1)])
    surface = None
    orientation_cache = {}

    def raw_audit(cells):
        return _preview_cell_orientation(xyz, exact, cells)

    def audit(cells):
        nonlocal uv, surface, projector
        dots, lengths = raw_audit(cells)
        suspects = np.flatnonzero((lengths > 1e-12) & (dots < threshold))
        if len(suspects) > MAX_PREVIEW_EXACT_ORIENTATION_CELLS:
            raise _PreviewMeshError("inward surface triangles exceed the bounded orientation repair budget",
                                    refine_surface=True, folded=True)
        if len(suspects) and (poly.HasUVNodes() or uv is not None):
            from OCP.BRepGProp import BRepGProp_Face
            from OCP.gp import gp_Pnt, gp_Vec
            if uv is None:
                uv = read_uv()
            if surface is None:
                surface, projector = BRepGProp_Face(face), projector or _SurfaceProjector(face)
            # Per-cell arithmetic for every suspect at once; the native
            # surface queries below keep their order.
            suspect_cells = cells[suspects]
            corners, cell_uvs = xyz[suspect_cells], uv[suspect_cells]
            planes = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
            suspect_lengths = lengths[suspects][:, None]
            unit = np.divide(planes, suspect_lengths, out=np.zeros_like(planes), where=suspect_lengths > 1e-20)
            ab, ac = cell_uvs[:, 1] - cell_uvs[:, 0], cell_uvs[:, 2] - cell_uvs[:, 0]
            windings = (sign * (ab[:, 0] * ac[:, 1] - ab[:, 1] * ac[:, 0])).tolist()
            # Summed in corner order, as each cell's own UV mean.
            centers = ((cell_uvs[:, 0] + cell_uvs[:, 1] + cell_uvs[:, 2]) / 3).tolist()
            cache_keys = np.sort(suspect_cells, axis=1).tolist()
            for position, index in enumerate(suspects.tolist()):
                if windings[position] <= 0:
                    continue  # Never excuse reversed native parameter winding.
                cache_key = tuple(cache_keys[position])
                if cache_key in orientation_cache:
                    dots[index] = orientation_cache[cache_key]
                    continue
                # Corner normals can cancel or reverse around a surface cusp.
                # Judge the facet against the exact normal inside its UV cell;
                # keep the original exact lighting normals at every vertex.
                u, v = centers[position]
                point, normal = gp_Pnt(), gp_Vec()
                try:
                    surface.Normal(u, v, point, normal)
                except Exception:
                    continue
                if normal.SquareMagnitude() > 1e-24:
                    center_dot = float(np.dot(unit[position], normal.Normalized().Coord()))
                    if math.isfinite(center_dot):
                        if (center_dot < threshold
                                or _preview_triangle_matches_surface(face, corners[position], cell_uvs[position],
                                                                     tolerance, tolerance, projector)):
                            dots[index] = center_dot
                if dots[index] >= threshold:
                    if len(orientation_cache) < len(triangles) * 4:
                        orientation_cache[cache_key] = dots[index]
                    continue
                longest = max(np.linalg.norm(corners[position][right] - corners[position][left])
                              for left, right in ((0, 1), (1, 2), (2, 0)))
                # Native trims can contain wrinkles below the kernel's own
                # positional precision. Retain their coverage and node identity
                # only when the physical width and surface error are both
                # unresolved at that precision. Meaningful folds still fail.
                if (lengths[index] / longest <= GEOMETRY_TOLERANCE_MM
                        and _preview_triangle_matches_surface(face, corners[position], cell_uvs[position], tolerance,
                                                              GEOMETRY_TOLERANCE_MM, projector)):
                    dots[index] = 0
                if len(orientation_cache) < len(triangles) * 4:
                    orientation_cache[cache_key] = dots[index]
        return dots, lengths

    def remain(cells, dots, lengths):
        inward = (lengths > 1e-12) & (dots < threshold)
        return np.any(inward) and not (fold_limit and _preview_fold_width(xyz, cells[inward].tolist()) <= fold_limit)

    dots, lengths = raw_audit(indices)
    suspects = (lengths > 1e-12) & (dots < threshold)
    if not np.any(suspects):
        return triangles
    # Rare corner-normal ambiguities are cheap to resolve before changing a
    # healthy mesh. A grossly folded candidate must not trigger thousands of
    # per-cell native surface projections before its bounded metric repair.
    if np.count_nonzero(suspects) <= MAX_PREVIEW_EXACT_ORIENTATION_CELLS:
        if not remain(indices, *audit(indices)):
            return triangles
    if BRepAdaptor_Surface(face, False).GetType() not in (GeomAbs_SurfaceType.GeomAbs_BSplineSurface,
                                                          GeomAbs_SurfaceType.GeomAbs_BezierSurface):
        raise _PreviewMeshError("the triangulation contains inward surface triangles", folded=True)
    if not poly.HasUVNodes() and uv is None:
        raise _PreviewMeshError("inward surface triangles have no native UV coordinates")
    if uv is None:
        uv = read_uv()

    def signed(cells):
        corners = uv[cells]
        ab, ac = corners[..., 1, :] - corners[..., 0, :], corners[..., 2, :] - corners[..., 0, :]
        return sign * (ab[..., 0] * ac[..., 1] - ab[..., 1] * ac[..., 0])

    if np.any((lengths > 1e-12) & (signed(indices) <= 0)):
        raise _PreviewMeshError("the triangulation contains inward surface triangles with reversed UV winding")
    indices = _preview_metric_triangles(xyz, exact, uv, indices, boundary(), sign)
    if remain(indices, *audit(indices)):
        raise _PreviewMeshError("inward surface triangles remain after bounded metric triangulation", folded=True)
    return indices.tolist()


def _preview_split_triangle(cell, midpoints):
    """Split an oriented triangle along any marked edges, preserving its winding."""
    middle = [midpoints.get(tuple(sorted((cell[index], cell[(index + 1) % 3])))) for index in range(3)]
    count = sum(node is not None for node in middle)
    if count == 0:
        return [cell]
    if count == 1:
        offset = next(index for index, node in enumerate(middle) if node is not None)
        a, b, c = [cell[(offset + index) % 3] for index in range(3)]
        m = middle[offset]
        return [(a, m, c), (m, b, c)]
    if count == 2:
        offset = (middle.index(None) + 1) % 3
        a, b, c = [cell[(offset + index) % 3] for index in range(3)]
        m, n = middle[offset], middle[(offset + 1) % 3]
        return [(b, n, m), (a, m, c), (m, n, c)]
    a, b, c = cell
    m, n, p = middle
    return [(a, m, p), (m, b, n), (p, n, c), (m, n, p)]


def _preview_boundary_edges(edges, poly, location):
    from OCP.BRep import BRep_Tool
    from OCP.TopoDS import TopoDS
    result = set()
    for edge in edges:
        for wrapped in (edge, TopoDS.Edge(edge.Reversed())):
            polygon = BRep_Tool.PolygonOnTriangulation_s(wrapped, poly, location)
            if polygon is not None:
                nodes = polygon.Nodes()
                sequence = [nodes.Value(index) - 1 for index in range(nodes.Lower(), nodes.Upper() + 1)]
                result.update(tuple(sorted(pair)) for pair in zip(sequence, sequence[1:]))
    return result


def _preview_refine_face(face, poly, location, points, normals, triangles, boundary, tolerance, repair=False):
    """Refine a coarse native mesh on its exact surface, preserving trim nodes.

    Surface-control meshing can oversample a severely sheared parameter chart.
    A coarse candidate is usable only after every nondegenerate cell passes an
    independent surface check. Split shared interior edges conformingly; never
    move an existing node or change a native boundary segment. All work stays
    private until both orientation and surface fidelity have been established.
    To `repair` a mesh that the native mesher already fitted to the surface,
    only its inward cells and those with new nodes need that check. On
    steep, wavy surfaces some slivers fold however often they are split. The
    cells around such a fold cover it, so where every cell lies on the
    surface, a fold too narrow to see is harmless.
    """
    import numpy as np
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.BRepGProp import BRepGProp_Face
    from OCP.GeomAbs import GeomAbs_SurfaceType
    from OCP.GeomAPI import GeomAPI_ProjectPointOnSurf
    from OCP.Poly import Poly_Triangle
    from OCP.TopAbs import TopAbs_Orientation
    from OCP.gp import gp_Pnt, gp_Pnt2d, gp_Vec

    original_count = len(points)
    if (not isinstance(points, list) or not isinstance(normals, list)
            or not poly.HasUVNodes() or poly.NbNodes() != original_count
            or len(normals) != original_count or not math.isfinite(tolerance) or tolerance <= 0):
        raise _PreviewMeshError("surface refinement requires complete native UV nodes and normals")
    candidate_points = [list(point) for point in points]
    candidate_normals = [list(normal) for normal in normals]
    candidate_uv = [list(poly.UVNode(index).Coord()) for index in range(1, original_count + 1)]
    xyz, exact, uv = np.asarray(candidate_points), np.asarray(candidate_normals), np.asarray(candidate_uv)
    indices = np.array(triangles, dtype=np.int64, copy=True)
    if original_count > MAX_VERTICES or len(indices) > MAX_TRIANGLES:
        raise _PreviewMeshError("surface refinement exceeds the mesh size budget")
    if (xyz.shape != (original_count, 3) or exact.shape != xyz.shape
            or uv.shape != (original_count, 2) or indices.ndim != 2 or indices.shape[1] != 3
            or not len(indices) or np.any(indices < 0) or np.any(indices >= original_count)
            or not np.all(np.isfinite(xyz)) or not np.all(np.isfinite(exact))
            or not np.all(np.isfinite(uv)) or np.any(np.abs((exact * exact).sum(axis=1) - 1) > 1e-6)):
        raise _PreviewMeshError("surface refinement received invalid native mesh data")
    native_boundary = {tuple(sorted((int(a), int(b)))) for a, b in boundary}
    if any(a < 0 or b >= original_count for a, b in native_boundary):
        raise _PreviewMeshError("surface refinement received invalid native boundary indices")
    reverse = face.Orientation() == TopAbs_Orientation.TopAbs_REVERSED
    sign = -1 if reverse else 1
    threshold = -1e-8 / 3
    surface = BRep_Tool.Surface_s(face)
    oriented_surface = BRepGProp_Face(face)
    surface_bounds = surface.Bounds()
    quality_cache = {}
    projection_count = 0
    # Leave room for curvature between the finite lattice samples. The denser
    # independent regression checks use the full requested display deflection.
    fidelity_limit = tolerance * 0.9
    # A fold may be no wider than the deflection that would display its face alone.
    fold_limit = min(tolerance, _preview_deflection(np.linalg.norm(np.ptp(xyz, axis=0)))) if repair else 0
    weights = np.asarray([[first / 4, second / 4, (4 - first - second) / 4]
                          for first in range(5) for second in range(5 - first)])
    if BRepAdaptor_Surface(face, False).GetType() == GeomAbs_SurfaceType.GeomAbs_Plane:
        # Both the plane and its UV map are affine. The corner error bounds
        # every barycentric point without repeating identical native queries.
        weights = np.eye(3)

    # Existing nodes cannot be moved by refinement. Reject an inaccurate
    # native corner before spending work around it, including collapsed XYZ
    # cells whose UV coordinates still cover a real surface patch.
    for index in np.unique(indices):
        u, v = uv[index]
        try:
            expected = surface.Value(float(u), float(v)).Coord()
        except Exception as error:
            raise _PreviewMeshError("the exact surface could not be sampled during refinement") from error
        if (not all(math.isfinite(value) for value in expected)
                or math.dist(xyz[index], expected) > fidelity_limit):
            raise _PreviewMeshError("a native refinement node exceeds the display surface deflection")

    def raw_audit(cells):
        corners = xyz[cells]
        planes = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
        lengths = np.linalg.norm(planes, axis=1)
        dots = (planes * exact[cells].mean(axis=1)).sum(axis=1)
        bad = (lengths > 1e-12) & (dots < lengths * threshold)
        return bad, lengths

    def signed(cells):
        corners = uv[cells]
        ab, ac = corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0]
        return sign * (ab[:, 0] * ac[:, 1] - ab[:, 1] * ac[:, 0])

    def check_coverage():
        directed = np.stack((indices, np.roll(indices, -1, axis=1)), axis=-1).reshape(-1, 2)
        edges = np.sort(directed, axis=1)
        unique, inverse, counts = np.unique(edges, axis=0, return_inverse=True, return_counts=True)
        meaningful = np.linalg.norm(xyz[unique[:, 0]] - xyz[unique[:, 1]], axis=1) > 1e-12
        balance = np.bincount(inverse, weights=np.where(directed[:, 0] < directed[:, 1], 1, -1),
                              minlength=len(unique))
        if np.any(meaningful & ((counts > 2) | ((counts == 2) & (balance != 0)))):
            raise _PreviewMeshError("surface refinement contains overlapping or nonmanifold edges")
        present = {tuple(pair) for pair in unique[meaningful]}
        single = {tuple(pair) for pair in unique[meaningful & (counts == 1)]}
        required = {pair for pair in native_boundary if math.dist(candidate_points[pair[0]],
                                                                 candidate_points[pair[1]]) > 1e-12}
        if single - required or required - present:
            raise _PreviewMeshError("surface refinement does not preserve complete native trim coverage")

    def matches_surface(cell, length):
        nonlocal projection_count
        if length <= 1e-12:
            parameters = uv[cell]
            scale = np.max(np.abs(parameters), axis=0)
            parameters = parameters / np.where(scale > 0, scale, 1)
            ab, ac = parameters[1] - parameters[0], parameters[2] - parameters[0]
            epsilon = np.finfo(float).eps
            uncertainty = epsilon * (np.abs(parameters[1:]) + np.abs(parameters[0])
                                      + np.abs(np.asarray([ab, ac])))
            area = ab[0] * ac[1] - ab[1] * ac[0]
            roundoff = 8 * (uncertainty[0, 0] * abs(ac[1]) + uncertainty[0, 1] * abs(ac[0])
                           + uncertainty[1, 0] * abs(ab[1]) + uncertainty[1, 1] * abs(ab[0])
                           + epsilon * (abs(ab[0] * ac[1]) + abs(ab[1] * ac[0])))
            if abs(area) <= roundoff:
                return True  # A native stitch has no resolved UV surface area.
        key = tuple(sorted(int(node) for node in cell))
        if key in quality_cache:
            return quality_cache[key]
        if len(quality_cache) >= MAX_PREVIEW_REFINEMENT_CELLS:
            raise _PreviewMeshError("surface refinement exceeds the bounded cell validation budget")
        corners, parameters = xyz[cell], uv[cell]
        samples, sample_uv = weights @ corners, weights @ parameters
        low, high = parameters.min(axis=0), parameters.max(axis=0)
        padding = np.maximum(1e-12, (high - low) * 1e-9)
        low, high = low - padding, high + padding
        for axis, (minimum, maximum) in enumerate(((surface_bounds[0], surface_bounds[1]),
                                                   (surface_bounds[2], surface_bounds[3]))):
            if math.isfinite(minimum):
                low[axis] = max(low[axis], minimum)
            if math.isfinite(maximum):
                high[axis] = min(high[axis], maximum)
        valid = True
        try:
            for point, (u, v) in zip(samples, sample_uv):
                expected = surface.Value(float(u), float(v)).Coord()
                if not all(math.isfinite(value) for value in expected):
                    valid = False
                    break
                if math.dist(point, expected) <= fidelity_limit:
                    continue
                if projection_count >= MAX_PREVIEW_REFINEMENT_PROJECTIONS:
                    raise _PreviewMeshError("surface refinement exceeds the bounded projection budget")
                projection_count += 1
                # Stay on this cell's surface patch rather than projecting to
                # an unrelated nearby portion of a long, folded surface chart.
                projection = GeomAPI_ProjectPointOnSurf(
                    gp_Pnt(*point), surface, float(low[0]), float(high[0]),
                    float(low[1]), float(high[1]), 1e-7)
                if not projection.NbPoints() or not projection.LowerDistance() <= fidelity_limit:
                    valid = False
                    break
        except _PreviewMeshError:
            raise
        except Exception as error:
            raise _PreviewMeshError("the exact surface could not be sampled during refinement") from error
        quality_cache[key] = valid
        return valid

    def misfits(bad, lengths):
        """Which cells miss the surface, of all or those a repair must check."""
        result = np.zeros(len(indices), dtype=bool)
        checked = bad | (indices >= original_count).any(axis=1) if repair else ~result
        for index in np.flatnonzero(checked).tolist():
            result[index] = not matches_surface(indices[index], lengths[index])
        return result

    def midpoint(a, b):
        center = (uv[a] + uv[b]) / 2
        point, normal = gp_Pnt(), gp_Vec()
        try:
            oriented_surface.Normal(float(center[0]), float(center[1]), point, normal)
            if not normal.SquareMagnitude() > 1e-24:
                raise _PreviewMeshError("the exact surface normal is undefined during refinement")
            coordinates = list(point.Coord())
            direction = list(normal.Normalized().Coord())
        except _PreviewMeshError:
            raise
        except Exception as error:
            raise _PreviewMeshError("the exact surface could not be evaluated during refinement") from error
        if (not all(math.isfinite(value) and abs(value) <= LIMIT * 10 for value in coordinates)
                or not all(math.isfinite(value) for value in direction)
                or abs(sum(value * value for value in direction) - 1) > 1e-6):
            raise _PreviewMeshError("surface refinement produced an invalid point or normal")
        error = float(np.linalg.norm(np.asarray(coordinates) - (xyz[a] + xyz[b]) / 2))
        return error, center, coordinates, direction

    check_coverage()
    complete = False
    for iteration in range(MAX_PREVIEW_REFINEMENT_PASSES + 1):
        indices = _preview_metric_triangles(xyz, exact, uv, indices, native_boundary, sign)
        bad, lengths = raw_audit(indices)
        orientation = signed(indices)
        if np.any((lengths > 1e-12) & (orientation <= 0)):
            raise _PreviewMeshError("surface refinement contains reversed native UV winding")
        quality_bad = misfits(bad, lengths)
        targets = np.flatnonzero(bad | quality_bad)
        if not len(targets):
            complete = True
            break
        if not np.any(quality_bad) and np.count_nonzero(bad) <= MAX_PREVIEW_EXACT_ORIENTATION_CELLS:
            # Reuse the ordinary centroid-normal/kernel-precision policy for
            # microscopic native ambiguities; do not refine those forever.
            # The extra UV nodes are still private and have not reached poly.
            try:
                checked = _preview_retriangulate_face(
                    face, poly, candidate_points, candidate_normals, indices.tolist(),
                    lambda: native_boundary, tolerance, uv_nodes=uv, fold_limit=fold_limit)
            except _PreviewMeshError:
                pass
            else:
                indices = np.asarray(checked, dtype=np.int64)
                quality_bad = misfits(*raw_audit(indices))
                if not np.any(quality_bad):
                    complete = True
                    break
                # The shared policy accepted orientation, but any newly
                # changed diagonal must still meet this fallback's fidelity.
                targets = np.flatnonzero(quality_bad)
                orientation = signed(indices)
        if iteration == MAX_PREVIEW_REFINEMENT_PASSES:
            break
        owners = {}
        for index, cell in enumerate(indices.tolist()):
            for a, b in zip(cell, cell[1:] + cell[:1]):
                owners.setdefault(tuple(sorted((a, b))), []).append(index)
        selected, midpoint_cache = {}, {}
        for index in targets:
            cell = indices[index].tolist()
            candidates = []
            for a, b in zip(cell, cell[1:] + cell[:1]):
                key = tuple(sorted((a, b)))
                adjacent = owners[key]
                if key in native_boundary or len(adjacent) != 2:
                    continue
                # A native zero-UV stitch must not acquire new physical area.
                # Refining an edge beside such an owner can duplicate its
                # existing opposite UV node and create a nonmanifold junction.
                if any(orientation[owner] <= 1e-16 for owner in adjacent):
                    continue
                if key not in midpoint_cache:
                    midpoint_cache[key] = midpoint(a, b)
                candidates.append((key, midpoint_cache[key]))
            if candidates:
                key, sample = max(candidates, key=lambda item: item[1][0])
                selected[key] = sample
        if not selected:
            break
        added = len(candidate_points) - original_count
        if (added + len(selected) > MAX_PREVIEW_REFINEMENT_NODES
                or len(candidate_points) + len(selected) > MAX_VERTICES
                or len(indices) + 2 * len(selected) > MAX_TRIANGLES):
            raise _PreviewMeshError("surface refinement exceeds the bounded mesh growth budget")
        midpoints = {}
        for key, (_, center, coordinates, direction) in selected.items():
            midpoints[key] = len(candidate_points)
            candidate_points.append(coordinates)
            candidate_normals.append(direction)
            candidate_uv.append(center.tolist())
        refined = [child for cell in indices.tolist() for child in _preview_split_triangle(cell, midpoints)]
        xyz = np.asarray(candidate_points)
        exact = np.asarray(candidate_normals)
        uv = np.asarray(candidate_uv)
        indices = np.asarray(refined, dtype=np.int64)
    if not complete:
        raise _PreviewMeshError("the surface could not be refined within its bounded fidelity budget")
    check_coverage()

    # Publish derived display data only after the whole candidate has passed.
    # Existing nodes, UVs, and Python lighting normals retain their exact bits.
    result = indices.tolist()
    if len(candidate_points) != original_count or not np.array_equal(indices, np.asarray(triangles)):
        inverse = location.Transformation().Inverted()
        additions = [(gp_Pnt(*point).Transformed(inverse), gp_Pnt2d(*parameters))
                     for point, parameters in zip(candidate_points[original_count:], candidate_uv[original_count:])]
        native_triangles = [Poly_Triangle(a + 1, c + 1, b + 1) if reverse else Poly_Triangle(a + 1, b + 1, c + 1)
                            for a, b, c in result]
        poly.RemoveNormals()
        if additions:
            poly.ResizeNodes(len(candidate_points), True)
            for index, (point, parameters) in enumerate(additions, original_count + 1):
                poly.SetNode(index, point)
                poly.SetUVNode(index, parameters)
        poly.ResizeTriangles(len(result), True)
        for index, triangle in enumerate(native_triangles, 1):
            poly.SetTriangle(index, triangle)
        points.extend(candidate_points[original_count:])
        normals.extend(candidate_normals[original_count:])
    return result


def _preview_face_triangles(face, poly, location, points, normals, edges, tolerance, refine_surface=False,
                            native=None, uv=None, projector=None):
    """Audit native coverage and complete small gaps at curved trim corners.

    Returns the face's points, normals and triangles as arrays; surface
    refinement can add nodes. It refines any mesh, a coarse seed, where
    `refine_surface` is "every face", and one that stays folded where it is
    "folded faces". `native` and `uv` hold the triangulation's own 0-based
    outward triangles and UV nodes where already read, and `projector` the
    face's `_SurfaceProjector` from earlier audits.
    """
    import numpy as np
    from OCP.Poly import Poly_Triangle
    from OCP.TopAbs import TopAbs_Orientation
    if native is None:
        count = poly.NbTriangles()
        native = np.fromiter(chain.from_iterable(map(Poly_Triangle.Get, map(poly.Triangle, range(1, count + 1)))),
                             dtype=np.int64, count=3 * count).reshape(-1, 3) - 1
        if face.Orientation() == TopAbs_Orientation.TopAbs_REVERSED:
            native = native[:, [0, 2, 1]]
    triangles = listed = native.tolist()
    # Boundary edges are immutable; only interior diagonals may change. Build
    # their constraints lazily so healthy faceted imports retain the fast path.
    def boundary():
        return _preview_boundary_edges(edges, poly, location)
    xyz, exact = np.asarray(points, dtype=float), np.asarray(normals, dtype=float)
    refined = refine_surface == "every face"
    if not refined:
        try:
            triangles = _preview_retriangulate_face(face, poly, xyz, exact, triangles, boundary, tolerance,
                                                    native_uv=uv, projector=projector)
        except _PreviewMeshError as error:
            if not (refine_surface and error.folded):
                raise
            refined = True
    if refined:
        # Refinement extends node lists in place once it succeeds.
        points, normals = xyz.tolist(), exact.tolist()
        triangles = _preview_refine_face(face, poly, location, points, normals, triangles, boundary(), tolerance,
                                         refine_surface == "folded faces")
        xyz, exact = np.asarray(points), np.asarray(normals)
    cells = native if triangles is listed else np.asarray(triangles, dtype=np.int64).reshape(-1, 3)
    if len(xyz) == 3 and len(cells) == 1:
        return xyz, exact, cells  # Common faceted imports need no boundary graph.
    trims = _PreviewTrims()
    trims.read(face, edges, poly, location)
    native_pairs, seam_pairs = trims.pairs(np.zeros(1, dtype=np.int64))
    if not _preview_coverage_defects(xyz, cells, np.array([0, len(xyz)]), native_pairs, seam_pairs)[0]:
        return xyz, exact, cells
    triangles = _preview_repair_coverage(face, poly, location, xyz.tolist(), exact.tolist(), triangles, edges,
                                         tolerance)
    return xyz, exact, np.asarray(triangles, dtype=np.int64).reshape(-1, 3)


@cache
def _preview_trim_natives():
    """BRep_Tool.IsClosed_s, BRep_Tool.PolygonOnTriangulation_s and TopoDS.Edge."""
    from OCP.BRep import BRep_Tool
    from OCP.TopoDS import TopoDS
    return BRep_Tool.IsClosed_s, BRep_Tool.PolygonOnTriangulation_s, TopoDS.Edge


class _PreviewTrims:
    """Native trim polygons of faces' triangulations, read into flat lists.

    BRep_Tool returns a seam's second polygon for its reversed edge. Any other
    edge has one polygon for both orientations, so it is read once. `edges`
    numbers each edge's polygon for its own orientation, or holds -1 without
    one.
    """
    __slots__ = ("nodes", "lengths", "seams", "faces", "edges")

    def __init__(self):
        self.nodes, self.lengths, self.seams, self.faces, self.edges = [], [], [], [], []

    def read(self, face, edges, poly, location, owner=0):
        """Append the polygons of `face`'s `edges` on its triangulation `poly`
        at `location`, recording `owner` as their face.

        A polygon's nodes are numbered from 1 to its NbNodes. BRep_Tool finds
        an edge closed on a face where it is closed on the face's surface or
        on the face's own triangulation, so that cheaper test spares most
        edges the triangulation's.
        """
        closed, polygon_on, cast = _preview_trim_natives()
        nodes, lengths, seams, owned = self.nodes, self.lengths, self.seams, self.edges
        first = len(lengths)
        for edge in edges:
            seam = closed(edge, face) and closed(edge, poly, location)
            polygon = polygon_on(edge, poly, location)
            if polygon is None:
                owned.append(-1)
            else:
                owned.append(len(lengths))
                count = polygon.NbNodes()
                nodes.extend(map(polygon.Node, range(1, count + 1)))
                lengths.append(count)
                seams.append(seam)
            if seam:
                polygon = polygon_on(cast(edge.Reversed()), poly, location)
                if polygon is not None:
                    count = polygon.NbNodes()
                    nodes.extend(map(polygon.Node, range(1, count + 1)))
                    lengths.append(count)
                    seams.append(seam)
        self.faces.extend(repeat(owner, len(lengths) - first))

    def mark(self):
        return len(self.nodes), len(self.lengths), len(self.edges)

    def truncate(self, mark):
        """Discard polygons appended after `mark`."""
        nodes, polygons, edges = mark
        del self.nodes[nodes:], self.lengths[polygons:], self.seams[polygons:], self.faces[polygons:]
        del self.edges[edges:]

    def since(self, mark):
        """The polygons appended after `mark`, for `add`."""
        nodes, polygons, edges = mark
        return (self.nodes[nodes:], self.lengths[polygons:], self.seams[polygons:],
                [own - polygons if own >= 0 else -1 for own in self.edges[edges:]])

    def add(self, polygons, owner):
        """Append polygons from `since` again, for face `owner`."""
        nodes, lengths, seams, edges = polygons
        base = len(self.lengths)
        self.edges.extend([own + base if own >= 0 else -1 for own in edges])
        self.nodes.extend(nodes)
        self.lengths.extend(lengths)
        self.seams.extend(seams)
        self.faces.extend([owner] * len(lengths))

    def pairs(self, offsets):
        """Consecutive polygon nodes in combined node numbers, where each
        face's nodes start at `offsets[face]`, and those on seams."""
        import numpy as np
        lengths = np.asarray(self.lengths, dtype=np.int64)
        polygons = np.repeat(np.arange(len(lengths)), lengths)
        nodes = (np.asarray(self.nodes, dtype=np.int64) - 1
                 + np.repeat(np.asarray(offsets, dtype=np.int64)[np.asarray(self.faces, dtype=np.int64)], lengths))
        joined = polygons[:-1] == polygons[1:]
        pairs = np.stack((nodes[:-1], nodes[1:]), axis=1)[joined]
        return pairs, pairs[np.asarray(self.seams, dtype=bool)[polygons[:-1][joined]]]


class _PreviewFace:
    """A face's display mesh: points, unit normals and 0-based triangles as
    arrays in design coordinates, with its native face, edges, triangulation
    and placement.

    `triangles` is None while the face awaits `_preview_face_triangles`.
    Where acceptance read them, `uv` holds the triangulation's UV nodes,
    `polygons` each edge's own polygon on it, as node indices or None, and
    `native` its own outward triangles.
    """
    __slots__ = ("face", "edges", "poly", "location", "points", "normals", "triangles", "uv", "polygons", "native")

    def __init__(self, face, edges, poly, location, points, normals, triangles, uv=None, polygons=None, native=None):
        self.face, self.edges, self.poly, self.location = face, edges, poly, location
        self.points, self.normals, self.triangles, self.uv, self.polygons = points, normals, triangles, uv, polygons
        self.native = native

    def polygon(self, position):
        """Node indices of the polygon edge `position` has on the triangulation, or None."""
        if self.polygons is not None:
            return self.polygons[position]
        import numpy as np
        from OCP.BRep import BRep_Tool
        polygon = BRep_Tool.PolygonOnTriangulation_s(self.edges[position], self.poly, self.location)
        if polygon is None:
            return None
        nodes = polygon.Nodes()
        return np.fromiter(map(nodes.Value, range(nodes.Lower(), nodes.Upper() + 1)), dtype=np.int64,
                           count=polygon.NbNodes()) - 1


def _preview_read_triangulations(triangulations, counts=None):
    """The nodes, UV nodes, triangles and stored normals of triangulations, as arrays.

    Reading them through Python costs native calls per node and triangle.
    OpenCascade's binary shape format writes them all in one native pass:
    nodes and UV nodes as their doubles, triangles as their 1-based node
    numbers and normals as their stored single-precision vectors. A face made
    of only a triangulation carries no other geometry. Returns (nodes, uv,
    triangles, normals) per triangulation, with None for absent UV nodes or
    normals; raises ValueError if the layout is not the expected one.
    `counts` holds each triangulation's node and triangle counts and whether
    it has UV nodes, where already read.
    """
    import io
    import struct
    import numpy as np
    from OCP.BinTools import BinTools_FormatVersion_VERSION_4, BinTools_ShapeSet
    from OCP.BRep import BRep_Builder
    from OCP.TopoDS import TopoDS_Face
    shapes, builder = BinTools_ShapeSet(), BRep_Builder()
    # The first format version with normals.
    shapes.SetFormatNb(BinTools_FormatVersion_VERSION_4)
    shapes.SetWithTriangles(True)
    shapes.SetWithNormals(True)
    for poly in triangulations:
        face = TopoDS_Face()
        builder.MakeFace(face, poly)
        shapes.Add(face)
    stream = io.BytesIO()
    shapes.WriteTriangulation(stream)
    data = stream.getvalue()
    header = f"Triangulations {len(triangulations)}\n".encode()
    if not data.startswith(header):
        raise ValueError("unexpected triangulation header")
    if counts is None:
        counts = [(poly.NbNodes(), poly.NbTriangles(), poly.HasUVNodes()) for poly in triangulations]
    position, result = len(header), []
    for expected in counts:
        # Node and triangle counts, whether UV nodes and normals follow, and
        # the deflection, little-endian.
        node_count, cell_count, has_uv, has_normals = struct.unpack_from("<iiBB", data, position)
        if (node_count, cell_count, has_uv) != expected:
            raise ValueError("unexpected triangulation record")
        position += 18
        nodes = np.frombuffer(data, "<f8", 3 * node_count, position).reshape(-1, 3)
        position += 24 * node_count
        uv = None
        if has_uv:
            uv = np.frombuffer(data, "<f8", 2 * node_count, position).reshape(-1, 2)
            position += 16 * node_count
        cells = np.frombuffer(data, "<i4", 3 * cell_count, position).reshape(-1, 3)
        position += 12 * cell_count
        normals = None
        if has_normals:
            normals = np.frombuffer(data, "<f4", 3 * node_count, position).reshape(-1, 3)
            position += 12 * node_count
        result.append((nodes, uv, cells, normals))
    if position != len(data):
        raise ValueError("unexpected triangulation data")
    return result


def _preview_unit_normals(stored):
    """gp_Dir values of a triangulation's stored single-precision normals.

    Poly_Triangulation.Normal builds each gp_Dir from its stored floats. Their
    squares are exact doubles, so the norm sums and rounds as gp_Dir's
    constructor does, contracted or not, and each division is correctly
    rounded. A zero vector has no direction and gives NaN.
    """
    import numpy as np
    vectors = stored.astype(float)
    x, y, z = vectors.T
    with np.errstate(invalid="ignore", divide="ignore"):
        return vectors / np.sqrt(x * x + y * y + z * z)[:, None]


@cache
def _preview_form_kinds():
    """How gp_Pnt and gp_Dir transform under each gp_TrsfForm value.

    Identity placements change nothing, and translations only move points.
    Rotations, mirrors in an axis or plane and their compounds multiply by
    the matrix and scale factor, then add the offset to points. Scaling and
    point mirrors take other native paths.
    """
    from OCP.gp import gp_TrsfForm
    kinds = {form.value: "native" for form in gp_TrsfForm.__members__.values()}
    kinds[gp_TrsfForm.gp_Identity.value], kinds[gp_TrsfForm.gp_Translation.value] = "identity", "translation"
    for form in (gp_TrsfForm.gp_Rotation, gp_TrsfForm.gp_Ax1Mirror, gp_TrsfForm.gp_Ax2Mirror,
                 gp_TrsfForm.gp_CompoundTrsf, gp_TrsfForm.gp_Other):
        kinds[form.value] = "linear"
    return kinds


class _PreviewPlacement:
    """A face location's transformation, its `_preview_form_kinds` kind, its
    offset as an array and, for a linear placement, its matrix and scale
    factor as bytes, else None.

    Linear placements of one triangulation with equal keys transform its
    nodes and normals alike, apart from the offset.
    """
    __slots__ = ("transform", "kind", "key", "offset")

    def __init__(self, location):
        import numpy as np
        self.transform = transform = location.Transformation()
        self.kind = _preview_form_kinds()[transform.Form().value]
        self.offset, self.key = np.array(transform.TranslationPart().Coord()), None
        if self.kind == "linear":
            matrix = transform.HVectorialPart()
            values = map(matrix.Value, (1, 1, 1, 2, 2, 2, 3, 3, 3), (1, 2, 3, 1, 2, 3, 1, 2, 3))
            self.key = struct.pack("<10d", *values, transform.ScaleFactor())


def _preview_split(values):
    """Dekker's split of float arrays into high and low halves of at most 26
    significant bits each, so that products of halves are exact."""
    scaled = 134217729.0 * values  # 2**27 + 1
    high = scaled - (scaled - values)
    return high, values - high


def _preview_fma(a, b, c, a_parts=None, b_parts=None):
    """a * b + c of float arrays with one rounding, as a fused multiply-add.

    Boldo and Melquiond's emulation: Dekker's product splits a * b exactly
    into its rounding and error, Knuth's two-sum splits c plus the rounded
    product exactly into a rounding and error, and the sum of both errors,
    rounded to odd, is added with one final rounding to nearest. Exact
    barring overflow and underflow. An exactly zero result takes the sign
    of c plus the rounded product, as the fused operation gives it.
    `a_parts` and `b_parts` hold `_preview_split` halves already computed.
    """
    import numpy as np
    a_high, a_low = _preview_split(a) if a_parts is None else a_parts
    b_high, b_low = _preview_split(b) if b_parts is None else b_parts
    product = a * b
    product_error = ((a_high * b_high - product) + a_high * b_low + a_low * b_high) + a_low * b_low
    high = c + product
    shift = high - c
    low = (c - (high - shift)) + (product - shift)
    errors = low + product_error
    shift = errors - low
    residue = (low - (errors - shift)) + (product_error - shift)
    # Rounding to odd truncates an inexact sum and sets its last bit. The
    # sum rounded to nearest truncates to itself, or, where the residue
    # points toward zero, to its neighbor there; a nonzero residue leaves a
    # nonzero sum. Integer views order doubles of either sign by magnitude.
    inexact = residue != 0
    bits = errors.view(np.int64) - (inexact & ((residue > 0) != (errors > 0)))
    result = high + (bits | inexact).view(np.float64)
    return np.where(result == 0, high, result)


@cache
def _preview_native_fuses():
    """Whether this OpenCascade build fuses the multiply-adds of its row sums.

    gp_XYZ.Multiply computes each coordinate as r1 * x + r2 * y + r3 * z.
    The compiler may contract that into fma(r3, z, fma(r1, x, r2 * y)), as
    the arm64 builds do, or round each product and each sum, as the Windows
    x64 builds do. Rotated points whose two roundings differ show which; a
    build that agrees with neither keeps the fused arithmetic.
    """
    import random
    from OCP.gp import gp_Ax1, gp_Dir, gp_Pnt, gp_Trsf
    trsf = gp_Trsf()
    trsf.SetRotation(gp_Ax1(gp_Pnt(0, 0, 0), gp_Dir(0.3, -0.7, 0.64)), 0.7310585786300049)
    rows = [[trsf.Value(row, column) for column in (1, 2, 3)] for row in (1, 2, 3)]
    rng = random.Random(5)
    fused = plain = 0
    for _ in range(64):
        x, y, z = (rng.uniform(-500, 500) for _ in range(3))
        moved = gp_Pnt(x, y, z).Transformed(trsf)
        native = moved.X(), moved.Y(), moved.Z()
        as_fused = tuple(math.fma(r3, z, math.fma(r1, x, r2 * y)) for r1, r2, r3 in rows)
        as_plain = tuple(r1 * x + r2 * y + r3 * z for r1, r2, r3 in rows)
        if as_fused != as_plain:
            fused += native == as_fused
            plain += native == as_plain
    return not (plain and not fused)


def _preview_multiply_add(a, b, c, a_parts=None, b_parts=None):
    """a * b + c of float arrays, rounded as OpenCascade's compiled row sums
    round it: once, as `_preview_fma`, where the build fuses multiply-adds
    (`_preview_native_fuses`), or after the product and after the sum."""
    if _preview_native_fuses():
        return _preview_fma(a, b, c, a_parts, b_parts)
    return a * b + c


def _preview_matrix_product(vectors, rows):
    """gp_XYZ.Multiply of vectors by 3x3 matrices, rounded as compiled.

    Each coordinate is r3 * z + (r1 * x + r2 * y) for its matrix row
    (r1, r2, r3), each multiply-add rounded as `_preview_multiply_add`
    rounds it: fma(r3, z, fma(r1, x, r2 * y)) where the build fuses them.
    `vectors` holds one vector per row and `rows` each vector's matrix
    entries, row-major, as nine contiguous columns.
    """
    import numpy as np
    x, y, z = np.ascontiguousarray(vectors.T)
    x_parts, z_parts = _preview_split(x), _preview_split(z)
    result = np.empty((len(x), 3))
    for row in range(3):
        first, second, third = rows[3 * row:3 * row + 3]
        result[:, row] = _preview_multiply_add(third, z, _preview_multiply_add(first, x, second * y, b_parts=x_parts),
                                               b_parts=z_parts)
    return result


def _preview_place_linear(pairs):
    """Store what linear placements give triangulations' nodes and normals.

    For each (`_PreviewTriangulation`, linear `_PreviewPlacement`) in
    `pairs`, computes in one array pass per kind the nodes' product of
    matrix and scale factor into `products` and, where the triangulation has
    normals, their transformed directions into `turned`, for each distinct
    key once. gp_Pnt.Transform multiplies by the matrix as
    `_preview_matrix_product` rounds it and then by the scale factor,
    leaving nodes unchanged where it is 1. gp_Dir.Transform multiplies by
    the matrix alone, divides by the modulus, whose squares round as the
    matrix rows do, and reverses under a negative scale factor. Normals
    that are not all finite are stored as None, so their faces compute them
    natively.
    """
    import numpy as np
    points, directions, seen = [], [], set()
    for shared, placement in pairs:
        key = placement.key
        if (shared, key) in seen:
            continue
        seen.add((shared, key))
        if key not in shared.products:
            points.append((shared, key))
        if shared.normals is not None and (key, False) not in shared.turned:
            directions.append((shared, key))
    for jobs, normals in ((points, False), (directions, True)):
        if not jobs:
            continue
        vectors = [shared.normals if normals else shared.nodes for shared, _ in jobs]
        counts = np.fromiter(map(len, vectors), dtype=np.int64, count=len(vectors))
        values = np.frombuffer(b"".join(key for _, key in jobs), "<f8").reshape(-1, 10)
        rows = np.repeat(values[:, :9].T, counts, axis=1)
        scales = np.repeat(values[:, 9], counts)
        product = _preview_matrix_product(np.concatenate(vectors), rows)
        ends = np.cumsum(counts).tolist()
        if not normals:
            product *= scales[:, None]
            for (shared, key), start, end in zip(jobs, [0, *ends], ends):
                shared.products[key] = product[start:end]
                shared.products[key].flags.writeable = False
            continue
        x, y, z = product.T
        x_parts = _preview_split(x)
        with np.errstate(invalid="ignore", divide="ignore"):
            product /= np.sqrt(_preview_multiply_add(z, z, _preview_multiply_add(x, x, y * y, x_parts, x_parts)))[:, None]
        product *= np.copysign(1.0, scales)[:, None]
        finite = np.logical_and.reduceat(np.isfinite(product).all(axis=1), [0, *ends[:-1]]).tolist()
        for (shared, key), start, end, whole in zip(jobs, [0, *ends], ends, finite):
            turned = None
            if whole:
                turned = product[start:end]
                turned.flags.writeable = False
            shared.turned[key, False] = turned


class _PreviewTriangulation:
    """A triangulation's arrays, read once for the located instances of `face`.

    `cells` holds its 0-based triangles by whether the face is reversed.
    `normals` holds its finite unit normals as computed for `face`, if
    computed. `products` holds the nodes without offset that linear
    placements give, by key, and `turned` the normals by key, None for
    identity and translated placements, and orientation. Instances share
    these arrays, so none is writable.
    """
    __slots__ = ("face", "nodes", "uv", "cells", "normals", "polygons", "products", "turned")

    def __init__(self, face):
        self.face, self.nodes, self.uv, self.cells = face, None, None, {}
        self.normals, self.polygons = None, {}
        self.products, self.turned = {}, {}

    def points(self, poly, placement):
        """Nodes in design coordinates for a `_PreviewPlacement`.

        As in `_preview_face_points`, identity and translated placements skip
        the native transform per node. A linear placement's product of matrix,
        scale factor and node is computed once per key, as
        `_preview_place_linear` does for many at once; adding each
        placement's offset in NumPy then rounds as the native addition does.
        """
        kind, key = placement.kind, placement.key
        if kind == "identity":
            return self.nodes
        if kind == "translation":
            return self.nodes + placement.offset
        if kind == "linear":
            if key not in self.products:
                _preview_place_linear([(self, placement)])
            return self.products[key] + placement.offset
        import numpy as np
        from OCP.gp import gp_Pnt
        # Each native node is a copy, transformed in place as gp_Pnt.Transformed
        # transforms its own copy.
        nodes = list(map(poly.Node, range(1, len(self.nodes) + 1)))
        deque(map(gp_Pnt.Transform, nodes, repeat(placement.transform)), maxlen=0)
        return np.fromiter(chain.from_iterable(map(gp_Pnt.Coord, nodes)), dtype=float,
                           count=self.nodes.size).reshape(-1, 3)

    def unit_normals(self, placement, reverse):
        """Unit normals for a `_PreviewPlacement`, outward on a reversed face,
        or None where `_preview_face_normals` computes them for the face.

        gp_Dir.Transformed leaves directions unchanged for identity and
        translated placements and transforms them by a linear placement's
        matrix and scale factor alone, so each key's are transformed, and
        each orientation's negated, once.
        """
        kind, key = placement.kind, placement.key
        if self.normals is None or kind == "native":
            return None
        oriented = (key, reverse)
        if oriented not in self.turned:
            if reverse:
                normals = self.unit_normals(placement, False)
                if normals is not None:
                    normals = -normals
                    normals.flags.writeable = False
                self.turned[oriented] = normals
            elif kind == "linear":
                _preview_place_linear([(self, placement)])
            else:
                self.turned[oriented] = self.normals
        return self.turned[oriented]

    def triangles(self, reverse):
        """0-based triangles, outward on a reversed face."""
        if reverse not in self.cells:
            self.cells[reverse] = self.cells[False][:, [0, 2, 1]]
            self.cells[reverse].flags.writeable = False
        return self.cells[reverse]


def _preview_sorted_isin(values, keys):
    """np.isin(values, keys) for sorted `keys`, by binary search rather than
    sorting both arrays again."""
    import numpy as np
    if not len(keys):
        return np.zeros(len(values), dtype=bool)
    return keys[np.minimum(np.searchsorted(keys, values), len(keys) - 1)] == values


def _preview_coverage_defects(xyz, cells, offsets, native_pairs, seam_pairs, edges=None):
    """For each face, whether `_preview_repair_coverage` would change or reject it.

    The same audit in array operations over faces whose nodes occupy
    consecutive `offsets` ranges of `xyz`. `cells` and the native trim
    segments `native_pairs`, and those on seams, index those combined nodes.
    Zero-length edges collapse their endpoints, and every native trim
    segment must bound exactly one oriented facet (two for seams) with no
    other open or overlapping edge. Only collapse classes matter, not their
    representatives. `edges` holds the cells' `_preview_cell_edges` where
    already computed.
    """
    import numpy as np
    total, faces = int(offsets[-1]), len(offsets) - 1
    # A superset of math.dist <= 1e-12; the exact test decides each candidate.
    squared = [np.einsum("ij,ij->i", edge, edge) for edge in (_preview_cell_edges(xyz, cells) if edges is None else edges)]
    native_deltas = xyz.take(native_pairs[:, 0], axis=0) - xyz.take(native_pairs[:, 1], axis=0)
    near_native = np.einsum("ij,ij->i", native_deltas, native_deltas) <= 4e-24
    # Without collapses each node is its own key and every cell a facet.
    corner_keys, natives, seams = cells, native_pairs, seam_pairs
    if (np.minimum(np.minimum(*squared[:2]), squared[2]) <= 4e-24).any() or near_native.any():
        near_cells = np.stack(squared, axis=1).reshape(-1) <= 4e-24
        keys = np.arange(total, dtype=np.int64)
        cell_edges = np.stack((cells[:, [0, 1, 0]], cells[:, [1, 2, 2]]), axis=-1).reshape(-1, 2)
        parents = {}

        def root(index):
            while parents.get(index, index) != index:
                parents[index] = parents.get(parents[index], parents[index])
                index = parents[index]
            return index
        for a, b in cell_edges[near_cells].tolist() + native_pairs[near_native].tolist():
            if math.dist(xyz[a], xyz[b]) <= 1e-12:
                parents[root(b)] = root(a)
        for index in list(parents):
            keys[index] = root(index)
        corner_keys, natives, seams = keys[cells], keys[native_pairs], keys[seam_pairs]
        corner_keys = corner_keys[(corner_keys[:, 0] != corner_keys[:, 1]) & (corner_keys[:, 1] != corner_keys[:, 2])
                                  & (corner_keys[:, 0] != corner_keys[:, 2])]

    natives, seams = (part if distinct.all() else part[distinct]
                      for part, distinct in ((part, part[:, 0] != part[:, 1]) for part in (natives, seams)))
    # Each face's cells and segments index only its own nodes, in face
    # order. Runs of faces with at most 2**15 nodes between them, or a single
    # larger face, code their edges in 32 bits, which sort faster.
    limit, bounds = 1 << 15, [0]
    while bounds[-1] < total:
        face = int(np.searchsorted(offsets, bounds[-1] + limit, side="right")) - 1
        bounds.append(int(offsets[face]) if offsets[face] > bounds[-1] else int(offsets[face + 1]))
    # Each run's first row of cells, native segments and seam segments: rows
    # of earlier faces index nodes below the run's first.
    rows = [[0, *(bisect_left(range(len(part)), True, key=lambda row: part[row, 0] >= bound) for bound in bounds[1:-1]),
             len(part)] for part in (corner_keys, natives, seams)]
    flagged = []
    for run, (base, end) in enumerate(zip(bounds, bounds[1:])):
        size = end - base
        dtype = np.uint32 if size <= limit else np.int64
        corners, run_natives, run_seams = ((part[firsts[run]:firsts[run + 1]] - base).astype(dtype)
                                           for part, firsts in zip((corner_keys, natives, seams), rows))

        def codes(left, right, tag):
            return (np.minimum(left, right) * size + np.maximum(left, right)) * 4 + tag
        # One sort of every facet edge's code, tagged 0 or 1 by its
        # direction, and every native segment's, tagged 2 or, on a seam, 3,
        # groups each distinct edge's tags in ascending order.
        left, right = corners.reshape(-1), corners[:, [1, 2, 0]].reshape(-1)
        coded = np.sort(np.concatenate((codes(left, right, (left < right).astype(dtype)),
                                        codes(run_natives[:, 0], run_natives[:, 1], 2),
                                        codes(run_seams[:, 0], run_seams[:, 1], 3))))
        if not len(coded):
            continue
        keys, tags = coded >> 2, coded & 3
        starts = np.flatnonzero(np.concatenate(([True], keys[1:] != keys[:-1])))
        lasts = np.append(starts[1:], len(coded)) - 1
        first, last = tags[starts], tags[lasts]
        second = np.where(lasts > starts, tags[np.minimum(starts + 1, len(coded) - 1)], 4)
        # An edge is wrong with two facets in one direction, which covers
        # more than two facets and two unbalanced ones; without facets, as
        # a native segment no facet matches; with one facet and no native
        # segment; or with two or more facets on a native segment off seams.
        wrong = (first >= 2) | ((lasts == starts) & (first < 2)) | ((second < 2) & (last == 2))
        doubled = (coded[1:] == coded[:-1]) & (tags[1:] < 2)
        flagged.append(np.concatenate((keys[starts[wrong]], keys[1:][doubled])).astype(np.int64) // size + base)
    defective = np.zeros(faces, dtype=bool)
    if flagged:
        defective[np.searchsorted(offsets, np.concatenate(flagged), side="right") - 1] = True
    return defective


def _preview_spline_unit_normals(deferred):
    """Store the unit normals of spline faces' triangulations, evaluated in
    NumPy at their UV nodes, for each (`_PreviewTriangulation`, adaptor of
    its face at the identity location) in `deferred`.

    BRepLib_ToolTriangulatedShape.ComputeNormals takes the derivatives'
    cross product where both derivatives and their product exceed
    Precision::Confusion and otherwise estimates a limit; a triangulation
    with any such node keeps no normals, nor do all where the surfaces
    cannot be read, so that their faces compute them natively.
    """
    import numpy as np
    samplers = _preview_spline_samplers([adaptor for _, adaptor in deferred])
    if None in samplers:
        return
    sizes = np.fromiter((len(shared.uv) for shared, _ in deferred), dtype=np.int64, count=len(deferred))
    _, vectors = _preview_spline_samples(samplers, np.repeat(np.arange(len(deferred)), sizes),
                                         np.concatenate([shared.uv for shared, _ in deferred]))
    lengths = np.sqrt(np.einsum("ni,ni->n", vectors, vectors))
    with np.errstate(invalid="ignore"):
        regular = lengths >= 1e-7  # Precision::Confusion, False where not finite.
    ends = np.cumsum(sizes).tolist()
    whole = np.logical_and.reduceat(regular & np.isfinite(vectors).all(axis=1), [0, *ends[:-1]]).tolist()
    with np.errstate(invalid="ignore", divide="ignore"):
        unit = vectors / lengths[:, None]
    unit.flags.writeable = False
    for (shared, _), start, end, complete in zip(deferred, [0, *ends], ends, whole):
        if complete:
            shared.normals = unit[start:end]


def _preview_accept_faces(entries, accepted, instances=None):
    """Read faces' native meshes in order and accept the healthy ones together.

    Returns {key: _PreviewFace} for a prefix of `entries` (key, face, edges).
    A face's `triangles` are None where `_preview_face_triangles` would change
    or reject them: an inward cell for retriangulation or a coverage defect.
    That face takes the per-face audit. Reading stops at a face without
    triangles, where native sizes alone exceed the preview limits, or whose
    reading fails; the caller reads that face again in order and reports its
    error there. Valid only when no face is being refined, since refinement
    rewrites triangulations that located instances share. Calls reading one
    set of unchanged triangulations can share `instances`.
    """
    import numpy as np
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.BRepLib import BRepLib_ToolTriangulatedShape
    from OCP.GeomAbs import GeomAbs_SurfaceType
    from OCP.TopAbs import TopAbs_Orientation
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopoDS import TopoDS
    splines = {GeomAbs_SurfaceType.GeomAbs_BSplineSurface, GeomAbs_SurfaceType.GeomAbs_BezierSurface}
    node_total, cell_total = accepted
    # Located instances of a face share its triangulation, so its arrays and
    # trim polygons are read once. Its edges' polygons are found relative to
    # the face's own location.
    instances = {} if instances is None else instances
    read, fresh, computed, trims, deferred = [], {}, set(), _PreviewTrims(), []
    # Faces of one solid share its location; equal locations have equal
    # transformations; faces at equal locations share one location object.
    placements, counts = {}, {}
    triangulation, reversed_face = BRep_Tool.Triangulation_s, TopAbs_Orientation.TopAbs_REVERSED
    location = TopLoc_Location()
    for key, face, edges in entries:
        poly = triangulation(face, location)
        cell_count = 0 if poly is None else poly.NbTriangles()
        if not cell_count:
            break
        node_count = poly.NbNodes()
        node_total, cell_total = node_total + node_count, cell_total + cell_count
        if node_total > MAX_VERTICES or cell_total > MAX_TRIANGLES:
            break
        code = location.HashCode()
        if code in placements and placements[code][0].IsEqual(location):
            face_location, placement = placements[code]
        else:
            face_location, placement = location, _PreviewPlacement(location)
            placements[code] = location, placement
            location = TopLoc_Location()
        shared = fresh[poly] if poly in fresh else instances.get(poly)
        if shared is None or not shared.face.IsPartner(face):
            if poly in fresh:
                break  # Another face's triangulation; this face's normals would replace its.
            shared = fresh[poly] = _PreviewTriangulation(face)
            has_uv = poly.HasUVNodes()
            counts[poly] = node_count, cell_count, has_uv
            # Compute the normals as `_preview_face_normals` does, once for
            # every instance. They are written with the triangulation, read
            # before any other face's normals can replace them. A large
            # spline face's are evaluated in NumPy once its UV nodes are read.
            poly.RemoveNormals()
            if has_uv and node_count >= PREVIEW_SPLINE_NORMAL_NODES:
                # The triangulation's own coordinates are the face's at the
                # identity location.
                adaptor = BRepAdaptor_Surface(TopoDS.Face_s(face.Located(TopLoc_Location())), False)
                if adaptor.GetType() in splines:
                    deferred.append((shared, adaptor))
                    has_uv = False
            if has_uv:
                try:
                    BRepLib_ToolTriangulatedShape.ComputeNormals_s(face, poly)
                    computed.add(poly)
                except Exception:
                    pass  # The per-face reading recovers affected nodes.
        reverse = face.Orientation() == reversed_face
        mark = trims.mark()
        try:
            # The face's orientation also orients its edges' seam polygons.
            if reverse in shared.polygons:
                trims.add(shared.polygons[reverse], len(read))
            else:
                trims.read(face, edges, poly, face_location, len(read))
                shared.polygons[reverse] = trims.since(mark)
        except Exception:
            trims.truncate(mark)
            break
        read.append((key, face, edges, poly, face_location, placement, reverse, shared, mark))
    if not read:
        return {}
    try:
        arrays = _preview_read_triangulations(list(fresh), list(map(counts.get, fresh))) if fresh else []
    except Exception:
        return {}
    # Convert every new triangulation's triangles and normals at once.
    if arrays:
        native = np.concatenate([item[2] for item in arrays]).astype(np.int64) - 1
        native.flags.writeable = False
        first = 0
        for shared, (nodes, uv, triangles, _) in zip(fresh.values(), arrays):
            shared.nodes, shared.uv, shared.cells[False] = nodes, uv, native[first:first + len(triangles)]
            first += len(triangles)
    normalised = [(shared, stored) for (poly, shared), (*_, stored) in zip(fresh.items(), arrays)
                  if poly in computed and stored is not None]
    if normalised:
        unit = _preview_unit_normals(np.concatenate([stored for _, stored in normalised]))
        unit.flags.writeable = False
        ends = np.cumsum([len(stored) for _, stored in normalised])
        starts = np.concatenate(([0], ends[:-1]))
        finite = np.logical_and.reduceat(np.isfinite(unit).all(axis=1), starts)
        for (shared, _), start, end, whole in zip(normalised, starts.tolist(), ends.tolist(), finite.tolist()):
            if whole:
                shared.normals = unit[start:end]
    if deferred:
        _preview_spline_unit_normals(deferred)
    instances.update(fresh)
    _preview_place_linear([(shared, placement) for *_, placement, _, shared, _ in read if placement.kind == "linear"])
    # Every face's points are its triangulation's nodes, or a linear
    # placement's product, plus its placement's offset, as `points` gives
    # them, added at once; negative zeros leave unmoved points unchanged.
    unmoved = np.full(3, -0.0)
    bases, moves, normals = [], [], []
    for position, (key, face, edges, poly, location, placement, reverse, shared, mark) in enumerate(read):
        kind = placement.kind
        try:
            if kind == "native":
                base, move = shared.points(poly, placement), unmoved
            else:
                base = shared.products[placement.key] if kind == "linear" else shared.nodes
                move = unmoved if kind == "identity" else placement.offset
            face_normals = shared.turned.get((placement.key, reverse))
            if face_normals is None:
                face_normals = _preview_face_normals(face, poly, location, shared, placement, reverse)
        except Exception:
            del read[position:]
            trims.truncate(mark)
            break
        bases.append(base)
        moves.append(move)
        normals.append(face_normals)
    if not read:
        return {}
    triangles = [shared.triangles(reverse) for *_, reverse, shared, _ in read]
    sizes = np.fromiter(map(len, bases), dtype=np.int64, count=len(bases))
    cell_counts = np.fromiter(map(len, triangles), dtype=np.int64, count=len(triangles))
    offsets = np.concatenate(([0], np.cumsum(sizes)))
    xyz = np.concatenate(bases) + np.repeat(np.array(moves), sizes, axis=0)
    exact = np.concatenate(normals)
    cells = np.concatenate(triangles) + np.repeat(offsets[:-1], cell_counts)[:, None]
    ends = offsets.tolist()
    points = [xyz[start:end] for start, end in zip(ends, ends[1:])]
    # Retriangulation leaves a face unchanged without inward cells.
    cell_edges = _preview_cell_edges(xyz, cells)
    dots, lengths = _preview_cell_orientation(xyz, exact, cells, cell_edges)
    inward = np.zeros(len(read), dtype=bool)
    inward[np.repeat(np.arange(len(read)), cell_counts)[(lengths > 1e-12) & (dots < -1e-8 / 3)]] = True
    # A single native triangle needs no boundary graph.
    trivial = (sizes == 3) & (cell_counts == 1)
    defective = _preview_coverage_defects(xyz, cells, offsets, *trims.pairs(offsets), cell_edges)
    healthy = (~inward & (trivial | ~defective)).tolist()
    # Each edge's own polygon, as node indices of its face.
    trim_nodes = np.asarray(trims.nodes, dtype=np.int64) - 1
    starts = [0, *accumulate(trims.lengths)]
    polygons = [None if own < 0 else trim_nodes[starts[own]:starts[own + 1]] for own in trims.edges]
    result, first = {}, 0
    for index, (key, face, edges, poly, location, placement, reverse, shared, mark) in enumerate(read):
        result[key] = _PreviewFace(face, edges, poly, location, points[index], normals[index],
                                   triangles[index] if healthy[index] else None, shared.uv,
                                   polygons[first:first + len(edges)], triangles[index])
        first += len(edges)
    return result


def _preview_repair_coverage(face, poly, location, points, normals, triangles, edges, tolerance):
    """The complete coverage audit, completing small gaps at curved trim corners."""
    from collections import Counter, defaultdict
    from OCP.BRep import BRep_Tool
    from OCP.TopoDS import TopoDS
    # Collapse only endpoints of native zero-length mesh/pole edges for the
    # audit. Nearby nodes on unrelated trim curves retain distinct identities.
    parents = list(range(len(points)))
    def root(index):
        while parents[index] != index:
            parents[index] = parents[parents[index]]
            index = parents[index]
        return index
    def join_if_collapsed(a, b):
        if math.dist(points[a], points[b]) <= 1e-12:
            parents[root(b)] = root(a)
    for triangle in triangles:
        for a, b in zip(triangle, triangle[1:] + triangle[:1]):
            join_if_collapsed(a, b)
    boundary_pairs, seam_pairs = [], []
    for edge in edges:
        seam = BRep_Tool.IsClosed_s(edge, poly, location)
        for wrapped in (edge, TopoDS.Edge(edge.Reversed())):
            polygon = BRep_Tool.PolygonOnTriangulation_s(wrapped, poly, location)
            if polygon is None:
                continue
            nodes = polygon.Nodes()
            indices = [nodes.Value(index) - 1 for index in range(nodes.Lower(), nodes.Upper() + 1)]
            for a, b in zip(indices, indices[1:]):
                join_if_collapsed(a, b)
                boundary_pairs.append((a, b))
                if seam:
                    seam_pairs.append((a, b))
    keys = [root(index) for index in range(len(points))]
    def key(a, b):
        return tuple(sorted((keys[a], keys[b])))
    native = {key(a, b): (a, b) for a, b in boundary_pairs if keys[a] != keys[b]}
    seams = {key(a, b) for a, b in seam_pairs if keys[a] != keys[b]}
    incidence, directed, balance = Counter(), {}, Counter()
    for triangle in triangles:
        if len({keys[index] for index in triangle}) < 3:
            continue  # Collapsed pole facets contribute no surface boundary.
        for a, b in zip(triangle, triangle[1:] + triangle[:1]):
            if keys[a] != keys[b]:
                edge_key = key(a, b)
                incidence[edge_key] += 1
                balance[edge_key] += 1 if keys[a] < keys[b] else -1
                directed[edge_key] = (a, b)
    if any(count > 2 or (count == 2 and balance[edge_key] != 0) or
           (edge_key in native and count != 1 and edge_key not in seams) for edge_key, count in incidence.items()):
        raise _PreviewMeshError("the triangulation contains overlapping or nonmanifold surface edges")
    missing = {edge_key: pair for edge_key, pair in native.items() if edge_key not in incidence}
    extra = {edge_key: directed[edge_key] for edge_key, count in incidence.items()
             if count == 1 and edge_key not in native}
    if not missing and not extra:
        return triangles
    graph = defaultdict(list)
    pairs = {**missing, **extra}
    for a, b in pairs:
        graph[a].append(b)
        graph[b].append(a)
    if any(len(neighbors) != 2 for neighbors in graph.values()):
        raise _PreviewMeshError("the triangulation has an open or branched surface gap")
    while extra:
        edge_key, (a, b) = next(iter(extra.items()))
        # Start opposite the existing oriented mesh edge. The remaining path
        # must close through this same connected difference boundary.
        first, current, previous = keys[b], keys[a], keys[b]
        loop_keys = [first, current]
        while True:
            following = next(node for node in graph[current] if node != previous)
            if following == first:
                break
            if following in loop_keys:
                raise _PreviewMeshError("the triangulation has a repeated surface-gap boundary")
            loop_keys.append(following)
            previous, current = current, following
        node_indices = {keys[index]: index for pair in pairs.values() for index in pair}
        loop = [node_indices[node] for node in loop_keys]
        # Every extra mesh edge in this component must be cancelled by the
        # added patch, never doubled in the same direction.
        for left, right in zip(loop_keys, loop_keys[1:] + loop_keys[:1]):
            boundary_key = tuple(sorted((left, right)))
            if boundary_key in extra:
                x, y = extra[boundary_key]
                if (left, right) != (keys[y], keys[x]):
                    raise _PreviewMeshError("a surface gap has inconsistent edge directions")
                del extra[boundary_key]
            missing.pop(boundary_key, None)
        triangles.extend(_preview_patch_triangles(loop, points, normals, face, tolerance))
        if len(triangles) > MAX_TRIANGLES:
            raise _PreviewSizeError(f"{MAX_TRIANGLES:,} triangles")
    if missing:
        raise _PreviewMeshError("the triangulation omits native trim boundaries")
    # Check the completed mesh, rather than trusting the mesher's success flag.
    completed, balance = Counter(), Counter()
    for triangle in triangles:
        if len({keys[index] for index in triangle}) < 3:
            continue
        for a, b in zip(triangle, triangle[1:] + triangle[:1]):
            edge_key = key(a, b)
            completed[edge_key] += 1
            balance[edge_key] += 1 if keys[a] < keys[b] else -1
    if any(count > 2 or (count == 2 and balance[edge_key] != 0) or
           (count == 1 and edge_key not in native) or
           (edge_key in native and count != 1 and edge_key not in seams)
           for edge_key, count in completed.items()) or any(edge_key not in completed for edge_key in native):
        raise _PreviewMeshError("surface triangulation remains incomplete after trim repair")
    return triangles


def _preview_solid_faces(solid):
    """A solid's native faces with their edges, as `_shape_entities` lists
    them, in one traversal without CadQuery's wrappers."""
    from OCP.BRep import BRep_Tool
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_FACE
    from OCP.TopExp import TopExp
    from OCP.TopoDS import TopoDS
    from OCP.TopTools import TopTools_IndexedMapOfShape
    faces, result = TopTools_IndexedMapOfShape(), []
    TopExp.MapShapes_s(solid.wrapped, TopAbs_FACE, faces)
    for face in map(TopoDS.Face_s, map(faces.FindKey, range(1, faces.Extent() + 1))):
        edges = TopTools_IndexedMapOfShape()
        TopExp.MapShapes_s(face, TopAbs_EDGE, edges)
        result.append((face, list(filterfalse(BRep_Tool.Degenerated_s,
                                              map(TopoDS.Edge_s, map(edges.FindKey, range(1, edges.Extent() + 1)))))))
    return result


def _preview_solid_groups(solids, faces=None):
    """Partition solids that share native faces or edges, in solid order.

    A face's triangulation and its edges' boundary polygons live on the shared
    native subshapes, including every located instance of one solid. Cleaning
    and remeshing one solid would discard the display data of each solid it
    shares with, so those solids are meshed and retried together.

    A shared face shares its edges, so where `faces` lists every face of a
    solid with an edge, as `_preview_solid_faces` does, its edges alone find
    what it shares.
    """
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_FACE
    from OCP.TopExp import TopExp
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopoDS import TopoDS_Shape
    from OCP.TopTools import TopTools_IndexedMapOfShape
    parents = list(range(len(solids)))

    def root(index):
        while parents[index] != index:
            parents[index] = parents[parents[index]]
            index = parents[index]
        return index

    # owners[i] is the first solid holding the shared map's subshape i + 1.
    shared, owners, identity = TopTools_IndexedMapOfShape(), [], TopLoc_Location()
    # Located instances of one native solid share all its subshapes; only
    # the first is traversed.
    natives, firsts = TopTools_IndexedMapOfShape(), []
    for index, solid in enumerate(solids):
        native = natives.Add(solid.wrapped.Located(identity))
        if native <= len(firsts):
            parents[root(index)] = root(firsts[native - 1])
            continue
        firsts.append(index)
        edged = faces is not None and all(edges for _, edges in faces[index])
        for kind in (TopAbs_EDGE,) if edged else (TopAbs_FACE, TopAbs_EDGE):
            local = TopTools_IndexedMapOfShape()
            TopExp.MapShapes_s(solid.wrapped, kind, local)
            subshapes = map(local.FindKey, range(1, local.Extent() + 1))
            known = len(owners)
            keys = list(map(shared.Add, map(TopoDS_Shape.Located, subshapes, repeat(identity))))
            # Keys past those known before are this solid's own.
            owners.extend(repeat(index, shared.Extent() - known))
            for owner in {owners[key - 1] for key in keys if key <= known}:
                if root(owner) != root(index):
                    parents[root(index)] = root(owner)
    groups = {}
    for index in range(len(solids)):
        groups.setdefault(root(index), []).append(index)
    return list(groups.values())


class _PreviewPatches:
    """A solid group's native faces and the edges they share, so that a
    failed face can be remeshed with only the faces around it.

    Located instances of a face share its triangulation, so faces are
    numbered once per native face, as are edges. `native` maps each
    (solid, local) key to its face's number, `keys` lists each face's keys,
    `faces` holds its first located instance and `edges` that instance's
    edges by number; `owners` lists each edge's faces.
    """

    def __init__(self, solid_indices, faces):
        from OCP.TopLoc import TopLoc_Location
        from OCP.TopTools import TopTools_IndexedMapOfShape
        identity = TopLoc_Location()
        natives, edge_map = TopTools_IndexedMapOfShape(), TopTools_IndexedMapOfShape()
        self.native, self.keys, self.faces, self.edges, self.owners = {}, [], [], [], []
        for solid_index in solid_indices:
            for local_index, (face, edges) in enumerate(faces[solid_index]):
                index = natives.Add(face.Located(identity)) - 1
                self.native[solid_index, local_index] = index
                if index < len(self.faces):
                    self.keys[index].append((solid_index, local_index))
                    continue
                self.keys.append([(solid_index, local_index)])
                self.faces.append(face)
                numbered = {}
                for edge in edges:
                    number = edge_map.Add(edge.Located(identity)) - 1
                    if number == len(self.owners):
                        self.owners.append([])
                    self.owners[number].append(index)
                    numbered[number] = edge
                self.edges.append(numbered)

    def around(self, indices):
        """The faces `indices` with every face sharing an edge with one of them."""
        return set(indices).union(*(self.owners[number] for index in indices for number in self.edges[index]))

    def matched(self, patch):
        """Whether each edge between a face of `patch` and another face has
        one discretization on every face's current triangulation."""
        from OCP.BRep import BRep_Tool
        from OCP.TopLoc import TopLoc_Location
        for number in {number for index in patch for number in self.edges[index]}:
            owners, first = self.owners[number], None
            if all(index in patch for index in owners):
                continue
            for index in owners:
                location = TopLoc_Location()
                poly = BRep_Tool.Triangulation_s(self.faces[index], location)
                polygon = (None if poly is None else
                           BRep_Tool.PolygonOnTriangulation_s(self.edges[index][number], poly, location))
                if polygon is None or not polygon.HasParameters():
                    return False
                parameters = list(map(polygon.Parameter, range(1, polygon.NbNodes() + 1)))
                if first is None:
                    first = parameters
                elif parameters != first:
                    return False
        return True


def _preview_native_faces(solids, faces, groups):
    """A compound of the solids' native faces that BRepMesh models as it
    models the solids, in an order its threads mesh faster.

    BRepMesh meshes each native face once, at its first located instance,
    and its threads take consecutive faces at once. Neighboring faces share
    edges, vertices and locations, whose reference counts those threads then
    contend for: healing the PCB enclosures' meshing models took 55 ms, and
    16 ms with the faces of each group of solids sharing subshapes
    (_preview_solid_groups) spread evenly over the compound. A group's faces
    keep their order and no other group holds its edges, so every edge keeps
    the first face holding it, on which BRepMesh discretizes it, and every
    face its first instance. Later instances of a solid only repeat faces.
    `faces` holds each solid's faces as `_preview_solid_faces` lists them.
    """
    import numpy as np
    from OCP.BRep import BRep_Builder
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopoDS import TopoDS_Compound
    from OCP.TopTools import TopTools_IndexedMapOfShape
    natives, identity, firsts = TopTools_IndexedMapOfShape(), TopLoc_Location(), set()
    for index, solid in enumerate(solids):
        if natives.Add(solid.wrapped.Located(identity)) > len(firsts):
            firsts.add(index)
    sequences = [[face for index in group if index in firsts for face, _ in faces[index]] for group in groups]
    sequences = [sequence for sequence in sequences if sequence]
    # Each group's faces at even fractions of the compound; ties keep group order.
    order = np.argsort(np.concatenate([(np.arange(len(sequence)) + 0.5) / len(sequence) for sequence in sequences]),
                       kind="stable") if sequences else []
    every = [face for sequence in sequences for face in sequence]
    compound, builder = TopoDS_Compound(), BRep_Builder()
    builder.MakeCompound(compound)
    for index in order:
        builder.Add(compound, every[index])
    return compound


def _preview_surface_kinds(faces):
    """The GeomAbs_SurfaceType value of each of a meshing model's faces."""
    import numpy as np
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.IMeshData import IMeshData_Face
    return np.fromiter(map(int, map(BRepAdaptor_Surface.GetType, map(IMeshData_Face.GetSurface, faces))), dtype=np.int64,
                       count=len(faces))


def _preview_trims_cross(face):
    """Whether segments between a meshing model's nodes on a plane's edges
    meet other than in shared nodes, or nearly so."""
    import numpy as np
    from OCP.IMeshData import IMeshData_PCurve
    from OCP.gp import gp_Pnt2d
    native, trims = face.GetFace(), []
    for wire in map(face.GetWire, range(face.WiresNb())):
        for edge in map(wire.GetEdge, range(wire.EdgesNb())):
            trims += [trim for trim in map(edge.GetPCurve, range(edge.PCurvesNb())) if trim.GetFace().GetFace().IsSame(native)]
    sizes = list(map(IMeshData_PCurve.ParametersNb, trims))
    points = map(IMeshData_PCurve.GetPoint, chain.from_iterable(map(repeat, trims, sizes)), chain.from_iterable(map(range, sizes)))
    uv = np.fromiter(chain.from_iterable(map(gp_Pnt2d.Coord, points)), dtype=float, count=2 * sum(sizes)).reshape(-1, 2)
    first = np.delete(np.arange(len(uv)), np.cumsum(sizes) - 1)
    ends = np.stack((uv[first], uv[first + 1]))
    slack = 1e-12 * np.ptp(uv)
    low, high = ends.min(axis=0) - slack, ends.max(axis=0) + slack
    # Pairs of segments that overlap along one axis: the one with fewer pairs.
    sweeps = []
    for axis in range(2):
        order = np.argsort(low[:, axis])
        counts = np.searchsorted(low[order, axis], high[order, axis], side="right") - np.arange(1, len(order) + 1)
        sweeps.append((counts.sum(), axis, order, counts))
    total, axis, order, counts = min(sweeps, key=lambda sweep: sweep[0])
    if total > MAX_PREVIEW_CROSSING_PAIRS:
        return True  # The triangulation in NumPy finds out sooner.
    one = np.repeat(np.arange(len(order)), counts)
    two = order[one + 1 + np.arange(total) - np.repeat(np.cumsum(counts) - counts, counts)]
    one = order[one]
    close = (low[one, 1 - axis] <= high[two, 1 - axis]) & (low[two, 1 - axis] <= high[one, 1 - axis])
    (a, b), (c, d) = ends[:, one[close]], ends[:, two[close]]
    apart = ~np.any([(p == q).all(axis=1) for p in (a, b) for q in (c, d)], axis=0)
    a, b, c, d = a[apart], b[apart], c[apart], d[apart]

    def meets(a, b, c, d):
        """Whether c and d are on different sides of the line ab, or one is on it."""
        first, second = ((b[:, 0] - a[:, 0]) * (node[:, 1] - a[:, 1]) - (b[:, 1] - a[:, 1]) * (node[:, 0] - a[:, 0])
                         for node in (c, d))
        return (first * second <= 0) | (np.minimum(np.abs(first), np.abs(second)) <= slack * np.ptp(uv))
    return bool((meets(a, b, c, d) & meets(c, d, a, b)).any())


def _preview_watson_slow(faces, deflection):
    """The faces of a meshing model that Watson would or might take long on:
    a list of curved faces' indices, for Delabella, and the number of trim
    nodes by index of planes with PREVIEW_RISKY_PLANE_MIN_NODES or more.

    Watson triangulates a face's trim nodes alone and then inserts its
    interior nodes one at a time, recovering the trims as it goes. On a large
    sphere zone with dense trims that took 1.5 s, where Delabella, which
    triangulates all of a face's nodes at once, took 5 ms. Of curved faces,
    only spheres, tori and other surfaces of revolution qualify: their grid
    cells are symmetric, so Delabella's choices among tied diagonals shade
    like Watson's. On a twisted spline those choices steer surface
    refinement to other cells and left some visibly worse. Small trimmed
    spheres and tori fold more often under Delabella, so a face must span
    600 tolerances in both chart directions within at least 400 trim nodes.

    Planes take no interior nodes, and Watson's time on them grows with the
    square of their trim nodes: about 28 ms for 2200 nodes, 270 ms for 8500
    and 30 to 60 s for the 134,000 around 1600 round holes. It may not finish
    where trims cross, as around 18 holes 0.01 mm from a round rim. Delabella
    takes 20 ms for 8500 nodes around some holes, but on other layouts, such
    as concentric rings of 100 holes, it did not finish in minutes.
    """
    import numpy as np
    from OCP.BRepTools import BRepTools
    from OCP.GeomAbs import GeomAbs_SurfaceType
    from OCP.IMeshData import IMeshData_Curve, IMeshData_Edge, IMeshData_Failure, IMeshData_Reused, IMeshData_Wire
    from OCP.gp import gp_Pnt
    plane = int(GeomAbs_SurfaceType.GeomAbs_Plane)
    counted = [plane, *map(int, (GeomAbs_SurfaceType.GeomAbs_Sphere, GeomAbs_SurfaceType.GeomAbs_Torus,
                                 GeomAbs_SurfaceType.GeomAbs_SurfaceOfRevolution))]
    steps = [step / 20 for step in range(21)]

    def extent(surface, lines):
        """The mean length of parameter lines, as BRepMesh measures a chart to scale it."""
        return sum(sum(map(gp_Pnt.Distance, points, points[1:]))
                   for points in ([surface.Value(u, v) for u, v in line] for line in lines)) / len(lines)

    slow, planes, kinds = [], {}, _preview_surface_kinds(faces)
    # Count nodes in one pass over all wires, but not on planes with one wire
    # of few edges. A design can have thousands of those, and an edge gets
    # only about 40 nodes a turn.
    owners, wires = [], []
    for index in np.flatnonzero(np.isin(kinds, counted)).tolist():
        face = faces[index]
        count, first = face.WiresNb(), face.GetWire(0)
        if count > 1 or kinds[index] != plane or first.EdgesNb() >= 8:
            owners += [index] * count
            wires += [first, *map(face.GetWire, range(1, count))]
    sizes = list(map(IMeshData_Wire.EdgesNb, wires))
    edges = map(IMeshData_Wire.GetEdge, chain.from_iterable(map(repeat, wires, sizes)), chain.from_iterable(map(range, sizes)))
    nodes = np.fromiter(map(IMeshData_Curve.ParametersNb, map(IMeshData_Edge.GetCurve, edges)), dtype=np.int64)
    owners = np.repeat(np.array(owners, dtype=np.int64), np.array(sizes, dtype=np.int64))
    nodes = np.bincount(owners, nodes - 1, len(faces))
    for index in np.flatnonzero(nodes >= 400).tolist():
        face, surface = faces[index], faces[index].GetSurface()
        if face.IsSet(IMeshData_Reused) or face.IsSet(IMeshData_Failure):
            continue
        if kinds[index] == plane:
            if nodes[index] >= PREVIEW_RISKY_PLANE_MIN_NODES:
                planes[index] = nodes[index]
            continue
        u0, u1, v0, v1 = BRepTools.UVBounds_s(face.GetFace())
        if min(extent(surface, [[(u0 + (u1 - u0) * step, v) for step in steps] for v in (v0, (v0 + v1) / 2, v1)]),
               extent(surface, [[(u, v0 + (v1 - v0) * step) for step in steps] for u in (u0, (u0 + u1) / 2, u1)])
               ) >= 600 * deflection:
            slow.append(index)
    return slow, planes


class _PreviewPlaneBoundary:
    """A plane's trims in a meshing model: `uv` and `xyz` hold its nodes, the
    latter in the face's own coordinates, `segments` their consecutive pairs,
    with the face on the left, and `polygons` each wire edge's (model edge,
    index of its pcurve on the edge, node indices, pcurve parameters).

    Raises ValueError unless every wire is a closed chain of edges.
    """
    __slots__ = ("uv", "xyz", "segments", "polygons", "placement")

    def __init__(self, face):
        import numpy as np
        from OCP.TopAbs import TopAbs_Orientation
        from OCP.Precision import Precision
        from OCP.gp import gp_Pnt, gp_Pnt2d
        native = face.GetFace()
        self.placement = native.Location().Transformation()
        inverse = None if native.Location().IsIdentity() else self.placement.Inverted()
        every_uv, every_xyz, every_node, self.polygons, first = [], [], [], [], 0
        for wire in map(face.GetWire, range(face.WiresNb())):
            start, previous = first, len(every_uv)
            for position in range(wire.EdgesNb()):
                edge, orientation = wire.GetEdge(position), wire.GetEdgeOrientation(position)
                found = [index for index, pcurve in enumerate(map(edge.GetPCurve, range(edge.PCurvesNb())))
                         if pcurve.GetOrientation() == orientation and pcurve.GetFace().GetFace().IsSame(native)]
                curve, count = edge.GetCurve(), edge.GetCurve().ParametersNb()
                if edge.GetDegenerated() or len(found) != 1 or count < 2:
                    raise ValueError("a plane's edge has no single trim curve")
                pcurve = edge.GetPCurve(found[0])
                if pcurve.ParametersNb() != count:
                    raise ValueError("a plane's edge and trim curve differ")
                points = map(curve.GetPoint, range(count))
                if inverse is not None:
                    points = map(gp_Pnt.Transformed, points, repeat(inverse))
                xyz = np.fromiter(chain.from_iterable(map(gp_Pnt.Coord, points)), dtype=float,
                                  count=3 * count).reshape(-1, 3)
                uv = np.fromiter(chain.from_iterable(map(gp_Pnt2d.Coord, map(pcurve.GetPoint, range(count)))),
                                 dtype=float, count=2 * count).reshape(-1, 2)
                parameters = np.fromiter(map(pcurve.GetParameter, range(count)), dtype=float, count=count)
                nodes = first + np.arange(count)
                forward = slice(None, None, -1 if orientation == TopAbs_Orientation.TopAbs_REVERSED else 1)
                every_uv.append(uv[forward])
                every_xyz.append(xyz[forward])
                every_node.append(nodes)
                self.polygons.append((edge, found[0], nodes[forward], parameters))
                # The next edge's first node repeats this edge's last.
                first += count - 1
            if first == start:
                raise ValueError("a plane has an empty wire")
            every_node[-1][-1] = start  # In the last edge's polygon too, a view of the same nodes.
            for values in (every_uv, every_xyz):
                loop = values[previous:]
                if any(np.abs(last[-1] - following[0]).max() > Precision.Confusion_s()
                       for last, following in zip(loop, loop[1:] + loop[:1])):
                    raise ValueError("a plane's wire is not closed")
        self.uv = np.concatenate([values[:-1] for values in every_uv])
        self.xyz = np.concatenate([values[:-1] for values in every_xyz])
        self.segments = np.concatenate([np.stack((nodes[:-1], nodes[1:]), axis=1) for nodes in every_node])
        # Wires that touch share the node there. The squares that decide what
        # is one point are offset, as models have many round coordinates.
        near = np.floor(self.xyz / Precision.Confusion_s() + .3717)
        order = np.lexsort(near.T)
        new = np.concatenate(([True], (near[order[1:]] != near[order[:-1]]).any(axis=1)))
        if not new.all():
            names = np.empty(first, dtype=np.int64)
            names[order] = order[np.maximum.accumulate(np.where(new, np.arange(first), 0))]
            kept, names = np.unique(names, return_inverse=True)
            self.uv, self.xyz, self.segments = self.uv[kept], self.xyz[kept], names[self.segments]
            self.polygons = [(edge, pcurve, names[nodes], parameters)
                             for edge, pcurve, nodes, parameters in self.polygons]

    def divide(self, meetings):
        """Add nodes to the model's edges where segments meet although the
        edges do not: chords of edges that nearly touch cross. `meetings` has
        two segments' nodes in each row; each segment's edge gets a node
        opposite each end of the other segment. Returns whether any was added.
        """
        from OCP.BRepAdaptor import BRepAdaptor_Curve
        from OCP.BRepMesh import BRepMesh_EdgeDiscret
        from OCP.Precision import Precision
        from OCP.gp import gp_Pnt, gp_Vec
        places, opposite, divided = {}, {}, False
        for number, (_, _, nodes, _) in enumerate(self.polygons):
            for position, (a, b) in enumerate(zip(nodes[:-1].tolist(), nodes[1:].tolist())):
                places[a, b] = places[b, a] = number, position
        for a, b, c, d in meetings:
            for ends, others in (((a, b), (c, d)), ((c, d), (a, b))):
                if ends in places:  # Else a node on the other segment.
                    number, position = places[ends]
                    opposite.setdefault(number, {}).setdefault(position, set()).update(others)
        for number, positions in opposite.items():
            edge = self.polygons[number][0]
            curve, exact, added = edge.GetCurve(), BRepAdaptor_Curve(edge.GetEdge()), False
            known = [(gp_Pnt(*curve.GetPoint(index).Coord()), curve.GetParameter(index))
                     for index in range(curve.ParametersNb())]
            nodes = known[:1]
            for position, (last, end) in enumerate(zip(known, known[1:])):
                chord, between = gp_Vec(last[0], end[0]), []
                for node in positions.get(position, ()):
                    target = gp_Pnt(*self.xyz[node].tolist()).Transformed(self.placement)
                    share = gp_Vec(last[0], target).Dot(chord) / chord.SquareMagnitude()
                    parameter, point, tangent = last[1] + share * (end[1] - last[1]), gp_Pnt(), gp_Vec()
                    for _ in range(4):  # Newton's method, from close by.
                        parameter = min(max(parameter, last[1]), end[1])
                        exact.D1(parameter, point, tangent)
                        parameter += gp_Vec(point, target).Dot(tangent) / max(tangent.SquareMagnitude(), 1e-300)
                    if last[1] < parameter < end[1]:
                        between.append((exact.Value(parameter), parameter))
                for node in sorted(between, key=lambda node: node[1]):
                    if min(node[0].Distance(nodes[-1][0]), node[0].Distance(end[0])) > Precision.Confusion_s():
                        nodes.append(node)
                        added = True
                nodes.append(end)
            if added:
                edge.Clear(True)  # But for its ends.
                for index, (point, parameter) in enumerate(nodes[1:-1], 1):
                    curve.InsertPoint(index, point, parameter)
                BRepMesh_EdgeDiscret.Tessellate2d_s(edge, False)
                divided = True
        return divided


def _preview_exact_cross(ax, ay, bx, by):
    """ax * by - ay * bx with its exact sign, for integers up to 2^51 as floats."""
    import numpy as np

    def rounding(a, b, product):
        """What rounding took from a * b (Dekker's product), an integer too."""
        (a_high, a_low), (b_high, b_low) = _preview_split(a), _preview_split(b)
        return a_low * b_low - (((product - a_high * b_high) - a_low * b_high) - a_high * b_low)
    first, second = ax * by, ay * bx
    cross = first - second
    close = np.flatnonzero(np.abs(cross) < 4e-16 * (np.abs(first) + np.abs(second)))
    if len(close):  # There the products' difference is exact.
        cross[close] += (rounding(ax[close], by[close], first[close])
                         - rounding(ay[close], bx[close], second[close]))
    return cross


class _PreviewPlaneMesh:
    """A constrained Delaunay triangulation of a plane's trims, without added
    nodes, in time that grows about linearly with their number on any layout.

    The nodes go into a square around them in batches that double in size,
    every triangle taking one node at a time, and edges flip until each
    triangle's circle is empty (Lawson's algorithm), both as array passes. A
    batch takes nodes evenly along the wires, so that no layout, however
    regular, is entered in a bad order. A long segment is recovered while the
    nodes are still few: nodes join in stages by the length of their longer
    segment, up to STAGE_RATIO times the shortest's in a stage, and each stage
    ends by recovering the segments among its nodes.

    Coordinates are rounded to integers of 2^-50 of the plane's extent, about
    as finely as UV nodes are, so that orientation tests can be exact.
    Triangles therefore never fold or overlap, and `triangles` checks the
    result against the segments. `meetings` lists segments that meet other
    than in shared nodes, as (a, b, c, d) for segments ab and cd, or c twice
    for a node c on ab; `parts` maps ac and cb to ab. Nodes on one circle, as
    around every hole, leave ties; an edge flips only where it is better
    beyond rounding, so flipping always ends.

    Triangle t has the half-edges 3t to 3t + 2, counterclockwise: `origin`
    holds each one's first node, `twin` the half-edge on its other side, the
    last being beyond the square, and `fixed` whether it may not flip.
    `moved` and `claims` are scratch space for half-edges and triangles.
    """
    __slots__ = ("uv", "segments", "x", "y", "origin", "twin", "fixed", "count", "following", "preceding", "moved",
                 "claims", "meetings", "parts")
    STAGE_RATIO = 128

    def __init__(self, uv, segments):
        import numpy as np
        self.uv, self.segments, self.meetings, self.parts, size = uv, segments, [], {}, len(uv)
        low = uv.min(axis=0)
        grid = np.rint((uv - low) * (2.0 ** 50 / (uv.max(axis=0) - low).max()))
        near, far = -2.0 ** 49, 2.0 ** 50 + 2.0 ** 49
        self.x, self.y = np.concatenate((grid, [(near, near), (far, near), (far, far), (near, far)])).T.copy()
        beyond = 3 * (2 * size + 2)
        self.origin = np.zeros(beyond + 1, dtype=np.int64)
        self.twin = np.full(beyond + 1, beyond)
        self.fixed = np.zeros(beyond + 1, dtype=bool)
        self.origin[:6] = size, size + 1, size + 2, size, size + 2, size + 3
        self.twin[[2, 3]] = 3, 2
        self.fixed[[0, 1, 4, 5, beyond]] = True
        self.count = 2
        # Each half-edge's distance to the next and previous of its triangle.
        self.following = np.tile([1, 1, -2], 2 * size + 3)[:beyond + 1]
        self.preceding = np.tile([2, -1, -1], 2 * size + 3)[:beyond + 1]
        self.moved, self.claims = np.empty(beyond + 1, dtype=np.int64), np.empty(2 * size + 2, dtype=np.int64)

    def side(self, a, b, c):
        """Twice the area of each triangle a, b, c, with its exact sign;
        positive counterclockwise."""
        x, y = self.x, self.y
        ax, ay = x[a], y[a]
        return _preview_exact_cross(x[b] - ax, y[b] - ay, x[c] - ax, y[c] - ay)

    def triangles(self):
        """The triangles, counterclockwise in UV, or None if there are
        `meetings`. Raises ValueError if the segments do not bound a face."""
        import numpy as np
        segments, size = self.segments, len(self.uv)
        lengths = np.hypot(*(self.uv[segments[:, 1]] - self.uv[segments[:, 0]]).T)
        reach = np.zeros(size)
        np.maximum.at(reach, segments.ravel(), np.repeat(lengths, 2))
        order = np.argsort(-reach, kind="stable")
        # Multiples of the golden ratio, modulo one, space any first few nodes
        # evenly along the wires.
        spread = np.arange(size, dtype=np.uint64) * np.uint64(0x9E3779B97F4A7C15)
        inserted, waiting, first = np.empty(0, dtype=np.int64), np.ones(len(segments), dtype=bool), 0
        while first < size:
            limit = reach[order[first]] / self.STAGE_RATIO
            last = first + int(np.count_nonzero(reach[order[first:]] >= limit))
            stage, begin, end = order[first:last], 0, 32
            stage = stage[np.argsort(spread[stage])]
            while begin < len(stage):
                self.insert(stage[begin:end], inserted)
                inserted = np.sort(np.concatenate((inserted, stage[begin:end])))
                begin, end = end, 2 * end
            ready = waiting & (reach[segments] >= limit).all(axis=1)
            self.recover(segments[ready])
            waiting[ready] = False
            first = last
        return None if self.meetings else self.inside()

    def insert(self, nodes, inserted):
        """Add `nodes` to the triangulation, which holds the sorted nodes `inserted`."""
        import numpy as np
        origin, twin, fixed, moved, claims = self.origin, self.twin, self.fixed, self.moved, self.claims
        where = np.zeros(len(nodes), dtype=np.int64)
        if len(inserted):
            # Walk to each node from the nearest of three inserted ones: those
            # before and after it along the wires, and one in its square of a
            # grid with about as many squares as inserted nodes.
            across, above = math.isqrt(len(inserted)) + 1, np.searchsorted(inserted, nodes)
            squares = [((self.x[some] * (across / 2.0 ** 50)).astype(np.int64) * (across + 1)
                        + (self.y[some] * (across / 2.0 ** 50)).astype(np.int64)) for some in (inserted, nodes)]
            known = np.full((across + 1) ** 2, inserted[0])
            known[squares[0]] = inserted
            near = np.stack((known[squares[1]], inserted[np.maximum(above - 1, 0)],
                             inserted[np.minimum(above, len(inserted) - 1)]))
            nearest = (np.abs(self.x[near] - self.x[nodes]) + np.abs(self.y[near] - self.y[nodes])).argmin(axis=0)
            corner = np.empty(len(self.x), dtype=np.int64)
            corner[origin[:3 * self.count]] = np.arange(3 * self.count)
            where = corner[near[nearest, np.arange(len(nodes))]] // 3
        while len(nodes):
            self.locate(nodes, where)
            # The first node in each triangle divides it.
            rank = np.arange(len(nodes))
            claims[where[::-1]] = rank[::-1]
            chosen = claims[where] == rank
            node, start = nodes[chosen], 3 * where[chosen]
            a, b, c = origin[start], origin[start + 1], origin[start + 2]
            on = np.stack((self.side(a, b, node), self.side(b, c, node), self.side(c, a, node))) == 0
            crossing = np.flatnonzero(on.any(axis=0))
            if len(crossing):
                # A node on an edge also needs the triangle across, where
                # earlier nodes go first; the others wait.
                edges = start[crossing] + on[:, crossing].argmax(axis=0)
                if (on.sum(axis=0) > 1).any():
                    raise ValueError("a plane has two trim nodes in one place")
                across, rank = twin[edges] // 3, np.arange(len(node), 0, -1)
                claims[across] = 0
                claims[start // 3] = rank
                np.maximum.at(claims, across, rank[crossing])
                kept = claims[start // 3] == rank
                kept[crossing] &= claims[across] == rank[crossing]
                chosen[np.flatnonzero(chosen)[~kept]] = False
                node, start, a, b, c, on = node[kept], start[kept], a[kept], b[kept], c[kept], on[:, kept]
            second = 3 * (self.count + np.arange(len(node)))
            third = second + 3 * len(node)
            self.count += 2 * len(node)
            outer = [twin[start], twin[start + 1], twin[start + 2]]
            for edges in outer:
                moved[edges] = edges
            moved[start + 1], moved[start + 2] = second, third
            for edges, other in ((second, moved[outer[1]]), (third, moved[outer[2]])):
                twin[edges], twin[other] = other, edges
            origin[start + 2] = node
            origin[second], origin[second + 1], origin[second + 2] = b, c, node
            origin[third], origin[third + 1], origin[third + 2] = c, a, node
            fixed[second], fixed[third] = fixed[start + 1], fixed[start + 2]
            fixed[start + 1] = fixed[start + 2] = False
            for edges, other in ((start + 1, second + 2), (second + 1, third + 2), (third + 1, start + 2)):
                twin[edges], twin[other] = other, edges
            changed = np.stack((start, second, third))
            flat = changed[on]
            for edge in flat[fixed[flat]].tolist():
                a, b, node = origin[edge:edge + 3].tolist()
                self.meet(a, b, node)
                for half in (edge + 1, edge + 2):
                    fixed[half] = fixed[twin[half]] = True
            self.improve(np.concatenate((changed.ravel(), self.flip(flat))) if len(flat) else changed.ravel())
            nodes, where = nodes[~chosen], where[~chosen]

    def meet(self, a, b, c, d=None):
        """Note that the segment along ab meets the one along cd, or node c."""
        whole = self.parts.get((a, b), (a, b))
        if d is None:
            self.meetings.append((*whole, c, c))
            self.parts.update(dict.fromkeys(((a, c), (c, a), (b, c), (c, b)), whole))
        else:
            self.meetings.append((*whole, *self.parts.get((c, d), (c, d))))

    def locate(self, nodes, where):
        """Walk from each node's triangle in `where` to one holding it."""
        import numpy as np
        x, y, origin = self.x, self.y, self.origin
        active = np.arange(len(nodes))
        for turn in range(MAX_PREVIEW_PLANE_PASSES):
            start, node = 3 * where[active], nodes[active]
            px, py = x[node], y[node]
            (ax, bx, cx), (ay, by, cy) = [[values[origin[start + corner]] - at for corner in range(3)]
                                          for values, at in ((x, px), (y, py))]
            outside = np.stack((_preview_exact_cross(ax, ay, bx, by), _preview_exact_cross(bx, by, cx, cy),
                                _preview_exact_cross(cx, cy, ax, ay))) < 0
            leaving = np.flatnonzero(outside.any(axis=0))
            active = active[leaving]
            if not len(active):
                return
            # Preferring another side on each step keeps a walk from circling.
            sides = np.arange(turn, turn + 3) % 3
            sides = sides[outside[sides[:, None], leaving].argmax(axis=0)]
            where[active] = self.twin[start[leaving] + sides] // 3
        raise ValueError("a plane's trim node could not be located")

    def flip(self, edges):
        """Turn edges, no two in one triangle, to their quadrilaterals' other
        diagonals. Returns the quadrilaterals' sides."""
        import numpy as np
        origin, twin, fixed, moved = self.origin, self.twin, self.fixed, self.moved
        other = twin[edges]
        after, beyond = edges + self.following[edges], other + self.following[other]
        apex, opposite = origin[edges + self.preceding[edges]], origin[other + self.preceding[other]]
        first, second = twin[after], twin[beyond]
        moved[first], moved[second] = first, second
        moved[after], moved[beyond] = other, edges
        first, second = moved[first], moved[second]
        origin[after], origin[beyond] = opposite, apex
        for side, across in ((other, first), (edges, second), (after, beyond)):
            twin[side], twin[across] = across, side
        fixed[other], fixed[edges] = fixed[after], fixed[beyond]
        fixed[after] = fixed[beyond] = False
        return np.concatenate((edges, other, edges + self.preceding[edges], other + self.preceding[other]))

    def improve(self, edges):
        """Flip `edges`, and those around each flip, until none has the node
        across it inside its triangle's circle."""
        import numpy as np
        x, y, origin, twin, claims = self.x, self.y, self.origin, self.twin, self.claims
        for _ in range(MAX_PREVIEW_PLANE_PASSES):
            edges = edges[~self.fixed[edges]]
            if not len(edges):
                return
            other = twin[edges]
            corners = (origin[edges], origin[other], origin[edges + self.preceding[edges]])
            opposite = origin[other + self.preceding[other]]
            px, py = x[opposite], y[opposite]
            (ax, bx, cx), (ay, by, cy) = [[values[corner] - at for corner in corners] for values, at in ((x, px), (y, py))]
            better = 0.0
            for ux, uy, vx, vy, wx, wy in ((ax, ay, bx, by, cx, cy), (bx, by, cx, cy, ax, ay), (cx, cy, ax, ay, bx, by)):
                lift, first, second = ux * ux + uy * uy, vx * wy, wx * vy
                # The determinant's rounding error is below this fraction of
                # its products (Shewchuk's bound for exact differences).
                better = better + lift * (first - second - 1.2e-15 * (np.abs(first) + np.abs(second)))
            better = better > 0
            edges, other = edges[better], other[better]
            # The last edge claiming both its triangles flips; the rest wait.
            rank = np.arange(len(edges))
            pairs = np.stack((edges, other), axis=1) // 3
            claims[pairs.ravel()] = np.repeat(rank, 2)
            chosen = (claims[pairs] == rank[:, None]).all(axis=1)
            waiting = edges[~chosen]
            self.moved[waiting] = waiting
            sides = self.flip(edges[chosen])
            edges = np.concatenate((self.moved[waiting], sides))
        raise ValueError("a plane's triangulation could not be improved")

    def recover(self, segments):
        """Fix the edges along `segments`, whose nodes are all inserted.

        A missing segment's crossed triangles leave a polygon on each side of
        it. Every node of a polygon's chain sees the segment along an edge
        that crossed it, and those edges do not cross each other, so any three
        consecutive nodes that turn toward the segment can be cut off.
        """
        import numpy as np
        size, half = len(self.x), np.arange(3 * self.count)
        origin = self.origin[half]
        codes = origin * size + self.origin[half + self.following[half]]
        order, wanted = np.argsort(codes), segments[:, 0] * size + segments[:, 1]
        found = order[np.minimum(np.searchsorted(codes, wanted, sorter=order), len(order) - 1)]
        present = codes[found] == wanted
        self.fixed[found[present]] = self.fixed[self.twin[found[present]]] = True
        if present.all():
            return
        corners = np.empty(size, dtype=np.int64)
        corners[origin] = half
        # Python's integers keep the tests below exact.
        x, y, origin, twin, fixed, corner = map(memoryview, (self.x.astype(np.int64), self.y.astype(np.int64),
                                                             self.origin, self.twin, self.fixed, corners))
        following, preceding = (1, 1, -2), (2, -1, -1)

        def side(a, b, c):
            ax, ay = x[a], y[a]
            return (x[b] - ax) * (y[c] - ay) - (y[b] - ay) * (x[c] - ax)
        changed, missing = [], segments[~present].tolist()
        while missing:
            a, b = missing.pop()
            edge = first = corner[a]
            while True:
                right, left = origin[edge + following[edge % 3]], origin[edge + preceding[edge % 3]]
                turn = side(a, b, right)
                ahead = turn == 0 and (x[right] - x[a]) * (x[b] - x[a]) + (y[right] - y[a]) * (y[b] - y[a]) > 0
                if ahead or turn < 0 < side(a, b, left):
                    break
                edge = twin[edge + preceding[edge % 3]]
                if edge == first:
                    raise ValueError("a plane's trim could not be recovered")
            if right == b:  # Recovering another segment made this one.
                fixed[edge] = fixed[twin[edge]] = True
                continue
            if ahead:
                self.meet(a, b, right)
                fixed[edge] = fixed[twin[edge]] = True
                missing.append((right, b))
                continue
            # The chains right and left of the segment, from a to b, and the
            # half-edges along them, on the crossed triangles.
            free, rights, lefts, meets = [edge // 3], [right], [left], False
            along_rights, along_lefts = [edge], [edge + preceding[edge % 3]]
            edge += following[edge % 3]
            while True:
                if fixed[edge]:
                    self.meet(a, b, origin[edge], origin[twin[edge]])
                    meets = True
                edge = twin[edge]
                free.append(edge // 3)
                after, before = edge + following[edge % 3], edge + preceding[edge % 3]
                node = origin[before]
                turn = 0 if node == b else side(a, b, node)
                if turn >= 0:
                    along_lefts.append(before)
                if turn <= 0:
                    along_rights.append(after)
                if node == b:
                    break
                if turn == 0:
                    self.meet(a, b, node)
                    missing += (a, node), (node, b)
                    meets = True
                    break
                (lefts if turn > 0 else rights).append(node)
                edge = after if turn > 0 else before
            if meets:
                continue
            # New triangles' nodes with the links of their first two sides: a
            # half-edge the side replaces, or ~n for the third side of the
            # nth new triangle.
            built, bases = [], []
            for end, nodes, links in ((b, lefts[::-1] + [a], along_lefts[::-1]), (a, rights + [b], along_rights)):
                stack, open_links = [end], []
                for node, link in zip(nodes, links):
                    while len(stack) > 1 and side(stack[-2], stack[-1], node) > 0:
                        middle = stack.pop()
                        built.append(((stack[-1], middle, node), (open_links.pop(), link)))
                        link = ~(len(built) - 1)
                    stack.append(node)
                    open_links.append(link)
                bases += open_links
            if len(bases) != 2 or len(built) != len(free):
                raise ValueError("a plane's trim could not be recovered")
            # Both sides of an edge can lie along the chains, so every side is
            # replaced before any is joined.
            outside = {half: (twin[half], fixed[half]) for half in along_lefts + along_rights}
            replaced, joined = {}, [tuple(3 * free[~link] + 2 for link in bases)]
            for triangle, (nodes, links) in zip(free, built):
                for half, node in enumerate(nodes, 3 * triangle):
                    origin[half], fixed[half], corner[node] = node, False, half
                    changed.append(half)
                for half, link in enumerate(links, 3 * triangle):
                    if link < 0:
                        joined.append((half, 3 * free[~link] + 2))
                    else:
                        replaced[link] = half
            for link, half in replaced.items():
                across, fixed[half] = outside[link]
                joined.append((half, replaced.get(across, across)))
            for half, across in joined:
                twin[half], twin[across] = across, half
            fixed[joined[0][0]] = fixed[joined[0][1]] = True
        self.improve(np.array(changed, dtype=np.int64))

    def inside(self):
        """The triangles left of every segment, or None if rounding puts a
        node onto a segment. Raises ValueError unless they have exactly the
        segments as their boundary."""
        import numpy as np
        size, segments = len(self.uv), self.segments
        after, before = np.full(size, -1), np.full(size, -1)
        after[segments[:, 0]], before[segments[:, 1]] = segments[:, 1], segments[:, 0]
        cells = self.origin[:3 * self.count].reshape(-1, 3)
        inner = np.flatnonzero((cells < size).all(axis=1))
        cells = cells[inner]
        # A triangle lies on the face if it does so at one of its nodes: from
        # there, its next node is the segment's, or between the segment to
        # that node and the one from it. Wires do not touch at that node.
        single = np.bincount(segments[:, 0], minlength=size) == 1
        rows, corner = np.arange(len(cells)), single[cells].argmax(axis=1)
        node, following = cells[rows, corner], cells[rows, (corner + 1) % 3]
        ahead, behind = after[node], before[node]
        left, right = self.side(node, ahead, following) > 0, self.side(node, behind, following) < 0
        held = np.where(self.side(behind, node, ahead) > 0, left & right, left | right)
        inner = inner[(held | (following == ahead)) & (following != behind)]
        kept = np.zeros(len(self.twin) // 3 + 1, dtype=bool)
        kept[inner] = True
        half = (3 * inner[:, None] + np.arange(3)).ravel()
        border = self.fixed[half]
        triangles = self.origin[half].reshape(-1, 3)
        corners = self.uv[triangles]
        sides = np.roll(corners, -1, axis=1) - corners
        flat = np.flatnonzero(sides[:, 0, 0] * sides[:, 1, 1] - sides[:, 0, 1] * sides[:, 1, 0] <= 0)
        longest = half[3 * flat + (sides[flat] ** 2).sum(axis=2).argmax(axis=1)]
        if ((kept[self.twin[half] // 3] == border).any() or np.count_nonzero(border) != len(segments)
                or not self.fixed[longest].all()):
            raise ValueError("a plane's trims do not bound it")
        for edge in longest.tolist():
            self.meet(*self.origin[[edge, self.twin[edge], edge + self.preceding[edge]]].tolist())
        return None if len(flat) else triangles


def _preview_edges_touch(face, deflection, angle):
    """Whether edges of a plane touch, or are so close that their chords cross."""
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.BRepBuilderAPI import BRepBuilderAPI_Copy
    from OCP.BRepMesh import BRepMesh_EdgeDiscret, BRepMesh_ModelBuilder, BRepMesh_ModelHealer
    from OCP.GeomAbs import GeomAbs_SurfaceType
    from OCP.IMeshTools import IMeshTools_Context
    from OCP.Precision import Precision
    if BRepAdaptor_Surface(face, False).GetType() != GeomAbs_SurfaceType.GeomAbs_Plane:
        return False
    context = IMeshTools_Context()
    context.SetModelBuilder(BRepMesh_ModelBuilder())
    context.SetEdgeDiscret(BRepMesh_EdgeDiscret())
    context.SetModelHealer(BRepMesh_ModelHealer())
    context.SetShape(BRepBuilderAPI_Copy(face, False, False).Shape())  # Without its failed mesh.
    settings = context.ChangeParameters()
    settings.Deflection = settings.DeflectionInterior = deflection
    settings.Angle, settings.AngleInterior, settings.MinSize = angle, 2 * angle, Precision.Confusion_s()
    return (context.BuildModel() and context.DiscretizeEdges() and context.HealModel()
            and _preview_trims_cross(context.GetModel().GetFace(0)))


def _preview_plane_meshes(faces, planes, attach=True):
    """Store triangulations (`_PreviewPlaneMesh`) on the `planes` of a meshing
    model's faces, and return the indices of those that have one. Unless they
    `attach`, only divide edges as they need.

    Where edges nearly touch, their chords can cross. BRepMesh's healing
    leaves shallow crossings, on which Watson may not finish, so those edges
    get more nodes (`_PreviewPlaneBoundary.divide`), for every face they
    bound. A plane whose trims still cross is marked as failed. Watson meshes
    planes without a triangulation for other reasons, such as open wires.
    The two sides of a plate usually have the same trims in UV, and then share
    a triangulation.
    """
    import numpy as np
    from OCP.IMeshData import IMeshData_Failure
    meshes, known = {}, {}
    for divisions in range(MAX_PREVIEW_PLANE_DIVISIONS + 1):
        crossing, divided = [], False
        for index in planes:
            try:
                boundary = _PreviewPlaneBoundary(faces[index])
                if index in meshes and len(boundary.segments) == len(meshes[index][0].segments):
                    continue  # None of its edges was divided.
                meshes.pop(index, None)
                order, rank = np.lexsort(boundary.uv.T), np.empty(len(boundary.uv), dtype=np.int64)
                rank[order] = np.arange(len(order))
                segments = rank[boundary.segments]
                key = boundary.uv[order].tobytes(), segments[np.argsort(segments[:, 0], kind="stable")].tobytes()
                if key not in known:
                    mesh = _PreviewPlaneMesh(boundary.uv, boundary.segments)
                    triangles = mesh.triangles()
                    if triangles is None:
                        crossing.append(index)
                        if divisions < MAX_PREVIEW_PLANE_DIVISIONS:
                            divided |= boundary.divide(mesh.meetings)
                        continue
                    known[key] = rank[triangles]
                meshes[index] = boundary, (boundary.uv, boundary.xyz, order[known[key]])
            except Exception:
                continue
        if not divided:
            break
    if not attach:
        return []
    for index in crossing:
        faces[index].SetStatus(IMeshData_Failure)
    if meshes:
        try:
            _preview_grid_attach(faces, meshes)
        except Exception:
            return []  # Watson remeshes every face, replacing any mesh stored.
    return list(meshes)


def _preview_spline_basis(knots, degree, parameters, order, compact=False):
    """B-spline basis functions and their derivatives up to `order` at
    `parameters`, as dense (order + 1, parameters, poles) arrays, or with
    `compact` as each parameter's first pole and its degree + 1 nonzero
    values, (order + 1, degree + 1, parameters).

    The Cox-de Boor recurrences of Piegl and Tiller's DersBasisFuns, computed
    for all parameters at once. A parameter at or beyond the last knot uses
    the last nonempty span, as OpenCascade evaluates the end of a range.
    """
    import numpy as np
    count = len(knots) - degree - 1
    x = np.asarray(parameters, dtype=float)
    span = np.clip(np.searchsorted(knots, x, side="right") - 1, degree, count - 1)
    size = len(x)
    # left[j - 1] and right[j - 1] are DersBasisFuns' left[j] and right[j].
    steps = np.arange(1, degree + 1)[:, None]
    left, right = x - knots[span + 1 - steps], knots[span + steps] - x
    if not order:
        # BasisFuns: the same recurrence for the values alone, without the
        # table of knot differences that derivatives need, and as below for
        # all r < j at once.
        values = np.zeros((degree + 1, size))
        values[0] = 1.0
        for j in range(1, degree + 1):
            temp = values[:j] / (right[:j] + left[j - 1::-1])
            carried = left[j - 1::-1] * temp
            values[0] = 0.0 + right[0] * temp[0]
            values[1:j] = carried[:j - 1] + right[1:j] * temp[1:]
            values[j] = carried[j - 1]
        if compact:
            return span - degree, values[None]
        dense = np.zeros((1, size, count))
        dense[0][np.arange(size)[:, None], span[:, None] - degree + np.arange(degree + 1)] = values.T
        return dense
    ndu = np.zeros((degree + 1, degree + 1, size))
    ndu[0, 0] = 1.0
    for j in range(1, degree + 1):
        # DersBasisFuns' inner loop for all r < j at once: each quotient
        # depends only on the previous column, and each value adds the
        # product carried from r - 1, zero for r = 0, to its own.
        ndu[j, :j] = right[:j] + left[j - 1::-1]
        temp = ndu[:j, j - 1] / ndu[j, :j]
        carried = left[j - 1::-1] * temp
        ndu[0, j] = 0.0 + right[0] * temp[0]
        ndu[1:j, j] = carried[:j - 1] + right[1:j] * temp[1:]
        ndu[j, j] = carried[j - 1]
    derivatives = np.zeros((order + 1, degree + 1, size))
    derivatives[0] = ndu[:, degree]
    if order > 2:
        a = np.zeros((2, degree + 1, size))
        for r in range(degree + 1):
            s1, s2 = 0, 1
            a[:] = 0.0
            a[0, 0] = 1.0
            for k in range(1, order + 1):
                d = np.zeros(size)
                rk, pk = r - k, degree - k
                if r >= k:
                    a[s2, 0] = a[s1, 0] / ndu[pk + 1, rk]
                    d = a[s2, 0] * ndu[rk, pk]
                for j in range(1 if rk >= -1 else -rk, (k - 1 if r - 1 <= pk else degree - r) + 1):
                    a[s2, j] = (a[s1, j] - a[s1, j - 1]) / ndu[pk + 1, rk + j]
                    d = d + a[s2, j] * ndu[rk + j, pk]
                if r <= pk:
                    a[s2, k] = -a[s1, k - 1] / ndu[pk + 1, r]
                    d = d + a[s2, k] * ndu[r, pk]
                derivatives[k, r] = d
                s1, s2 = s2, s1
    elif order:
        # The same recurrences for the first two orders, for every r at once:
        # where a term is absent its operands are ignored, and a sum begun
        # without its first term begins from zero, as DersBasisFuns' does.
        r = np.arange(degree + 1)

        def at(rows, columns, valid):
            return ndu[np.where(valid, rows, 0), np.where(valid, columns, 0)]
        with np.errstate(divide="ignore", invalid="ignore"):
            ones = np.ones((degree + 1, size))
            first = (r >= 1)[:, None]
            last = (r <= degree - 1)[:, None]
            a0 = np.where(first, ones / at(degree, r - 1, r >= 1), 0.0)
            a1 = np.where(last, -ones / at(degree, r, r <= degree - 1), 0.0)
            d = np.where(first, a0 * at(r - 1, degree - 1, r >= 1), 0.0)
            derivatives[1] = np.where(last, d + a1 * at(r, degree - 1, r <= degree - 1), d)
            if order == 2:
                has = [(r >= 2)[:, None], ((r >= 1) & (r <= degree - 1))[:, None], (r <= degree - 2)[:, None]]
                b0 = a0 / at(degree - 1, r - 2, r >= 2)
                b1 = (a1 - a0) / at(degree - 1, r - 1, (r >= 1) & (r <= degree - 1))
                b2 = -a1 / at(degree - 1, r, r <= degree - 2)
                d = np.where(has[0], b0 * at(r - 2, degree - 2, r >= 2), 0.0)
                d = np.where(has[1], d + b1 * at(r - 1, degree - 2, (r >= 1) & (r <= degree - 1)), d)
                derivatives[2] = np.where(has[2], d + b2 * at(r, degree - 2, r <= degree - 2), d)
    if order:
        factor = float(degree)
        for k in range(1, order + 1):
            derivatives[k] *= factor
            factor *= degree - k
    if compact:
        return span - degree, derivatives
    dense = np.zeros((order + 1, size, count))
    rows, columns = np.arange(size)[:, None], span[:, None] - degree + np.arange(degree + 1)
    for k in range(order + 1):
        dense[k][rows, columns] = derivatives[k].T
    return dense


class _PreviewSpline:
    """A B-spline surface evaluated with NumPy on parameter grids and at
    scattered parameters.

    OpenCascade evaluates one parameter pair per native call, while the
    structured preview mesher (`_preview_grid_face`) evaluates whole grids.
    The surface's non-periodic form is read once: homogeneous poles as rows
    of u, flat knot sequences and degrees. Values agree with the native
    surface's to rounding; the mesh's boundary nodes are the native edge
    discretization's own, so no shared node depends on this rounding.

    The non-periodic form of a periodic surface covers one period, from its
    first knot. With `bounds`, a face's (u0, u1, v0, v1), it covers every
    period the face reaches; without, parameters must lie in the first.
    """
    __slots__ = ("poles", "uknots", "vknots", "udegree", "vdegree")

    def __init__(self, surface, bounds=None):
        import numpy as np
        from OCP.gp import gp_Pnt
        copy = surface.Copy()
        if copy.IsUPeriodic():
            copy.SetUNotPeriodic()
        if copy.IsVPeriodic():
            copy.SetVNotPeriodic()
        rows, columns = copy.NbUPoles(), copy.NbVPoles()
        us = [row for row in range(1, rows + 1) for _ in range(columns)]
        vs = list(range(1, columns + 1)) * rows
        poles = copy.Poles()
        xyz = np.fromiter(chain.from_iterable(map(gp_Pnt.Coord, map(poles.Value, us, vs))), dtype=float,
                          count=3 * rows * columns).reshape(-1, 3)
        weights = (np.fromiter(map(copy.Weight, us, vs), dtype=float, count=rows * columns)
                   if copy.IsURational() or copy.IsVRational() else np.ones(rows * columns))
        self.poles = np.concatenate((xyz * weights[:, None], weights[:, None]), axis=1).reshape(rows, columns * 4)
        self.uknots, self.vknots = (np.fromiter(map(sequence.Value, range(sequence.Lower(), sequence.Upper() + 1)),
                                                dtype=float, count=sequence.Length())
                                    for sequence in (copy.UKnotSequence(), copy.VKnotSequence()))
        self.udegree, self.vdegree = copy.UDegree(), copy.VDegree()
        if bounds is not None and surface.IsUPeriodic():
            row, self.uknots = self._reach(self.uknots, self.udegree, surface.NbUPoles(), *bounds[:2])
            self.poles = self.poles[row]
        if bounds is not None and surface.IsVPeriodic():
            column, self.vknots = self._reach(self.vknots, self.vdegree, surface.NbVPoles(), *bounds[2:])
            self.poles = self.poles.reshape(-1, columns, 4)[:, column].reshape(len(self.poles), -1)

    @staticmethod
    def _reach(knots, degree, count, low, high):
        """The indices of the poles, and the flat knots, of as many periods of
        a direction with `count` poles in each as reach from `low` to `high`,
        given the flat knots of its first period."""
        import numpy as np
        size = len(knots) - degree - 1
        first, period = knots[degree], knots[size] - knots[degree]
        # A face ending on a seam does not reach past it by rounding.
        start = math.floor((low - first) / period + 1e-9)
        end = max(start + 1, math.ceil((high - first) / period - 1e-9))
        if (start, end) == (0, 1):
            return slice(None), knots
        # Poles repeat, and knots advance by the period, every `count` indices.
        turns, index = np.divmod(np.arange(start * count, end * count + size - count + degree + 1), count)
        return index[:-degree - 1], knots[index] + turns * period

    def ubasis(self, parameters, order=0):
        return _preview_spline_basis(self.uknots, self.udegree, parameters, order)

    def vbasis(self, parameters, order=0):
        return _preview_spline_basis(self.vknots, self.vdegree, parameters, order)

    @staticmethod
    def _rational(homogeneous):
        """Positions and derivatives, keyed by (u order, v order), from homogeneous ones."""
        w = {key: value[..., 3:] for key, value in homogeneous.items()}
        a = {key: value[..., :3] for key, value in homogeneous.items()}
        result = {(0, 0): a[0, 0] / w[0, 0]}
        s = result[0, 0]
        if (1, 0) in homogeneous:
            result[1, 0] = su = (a[1, 0] - w[1, 0] * s) / w[0, 0]
            result[0, 1] = sv = (a[0, 1] - w[0, 1] * s) / w[0, 0]
        if (2, 0) in homogeneous:
            result[2, 0] = (a[2, 0] - 2 * w[1, 0] * su - w[2, 0] * s) / w[0, 0]
            result[1, 1] = (a[1, 1] - w[1, 0] * sv - w[0, 1] * su - w[1, 1] * s) / w[0, 0]
            result[0, 2] = (a[0, 2] - 2 * w[0, 1] * sv - w[0, 2] * s) / w[0, 0]
        return result

    def grid(self, ubasis, vbasis):
        """Positions and derivatives on the tensor grid of two bases, as
        (u, v, 3) arrays keyed by (u order, v order), up to the bases' order."""
        order = min(len(ubasis), len(vbasis)) - 1
        columns = len(self.vknots) - self.vdegree - 1
        us, vs = ubasis.shape[1], vbasis.shape[1]
        homogeneous = {}
        for k in range(order + 1):
            along = (ubasis[k] @ self.poles).reshape(us, columns, 4).transpose(0, 2, 1).reshape(us * 4, columns)
            for l in range(order + 1 - k):
                homogeneous[k, l] = (along @ vbasis[l].T).reshape(us, 4, vs).transpose(0, 2, 1)
        return self._rational(homogeneous)

    def points(self, u, v, order=0):
        """Positions at scattered parameters (u[i], v[i]), or with `order`
        1 positions and derivatives keyed as `grid`'s."""
        import numpy as np
        columns = len(self.vknots) - self.vdegree - 1
        ubasis, vbasis = self.ubasis(u, order), self.vbasis(v, order)
        homogeneous = {}
        for k in range(order + 1):
            along = (ubasis[k] @ self.poles).reshape(len(u), columns, 4)
            for l in range(order + 1 - k):
                homogeneous[k, l] = np.einsum("pjc,pj->pc", along, vbasis[l])
        result = self._rational(homogeneous)
        return result[0, 0] if order == 0 else result

    def scattered(self, u, v, order=0):
        """`points`, from each parameter pair's own poles alone on a spline
        with many more poles, in chunks."""
        import numpy as np
        columns = len(self.vknots) - self.vdegree - 1
        poles = self.poles.reshape(-1, columns, 4)
        if poles.shape[0] * columns <= 8 * (self.udegree + 1) * (self.vdegree + 1):
            return self.points(u, v, order)
        ufirst, ubasis = _preview_spline_basis(self.uknots, self.udegree, u, order, compact=True)
        vfirst, vbasis = _preview_spline_basis(self.vknots, self.vdegree, v, order, compact=True)
        rows = ufirst[:, None, None] + np.arange(self.udegree + 1)[None, :, None]
        homogeneous = {}
        step = max(1, 2_000_000 // ((self.udegree + 1) * (self.vdegree + 1) * 4))
        for start in range(0, len(u), step):
            part = slice(start, start + step)
            local = poles[rows[part], vfirst[part, None, None] + np.arange(self.vdegree + 1)[None, None, :]]
            for k in range(order + 1):
                along = (ubasis[k][:, part].T[:, :, None, None] * local).sum(axis=1)
                for l in range(order + 1 - k):
                    homogeneous.setdefault((k, l), []).append((vbasis[l][:, part].T[:, :, None] * along).sum(axis=1))
        result = self._rational({key: np.concatenate(values) for key, values in homogeneous.items()})
        return result[0, 0] if order == 0 else result

    def rows(self, u, v, order=0):
        """`points` for parameters that share few distinct v values, as a
        mesh's rows do: the surface is reduced to each v value's curve of
        homogeneous poles once, and each point takes only its own u span's."""
        import numpy as np
        columns = len(self.vknots) - self.vdegree - 1
        levels, inverse = np.unique(v, return_inverse=True)
        vbasis = self.vbasis(levels, order)
        poles = self.poles.reshape(-1, columns, 4)
        first, ubasis = _preview_spline_basis(self.uknots, self.udegree, u, order, compact=True)
        rows = len(self.uknots) - self.udegree - 1
        flat = inverse * rows + first
        homogeneous = {}
        for l in range(order + 1):
            curves = np.einsum("lb,abc->lac", vbasis[l], poles).reshape(-1, 4)
            # Sum each point's span in order, one pole at a time.
            terms = [curves.take(flat + a, axis=0) for a in range(self.udegree + 1)]
            for k in range(order + 1 - l):
                total = ubasis[k][0][:, None] * terms[0]
                for a in range(1, self.udegree + 1):
                    total = total + ubasis[k][a][:, None] * terms[a]
                homogeneous[k, l] = total
        result = self._rational(homogeneous)
        return result[0, 0] if order == 0 else result

    def checked(self, u, v, order=0):
        """`points` for samples that only decide, not place, mesh nodes: where
        v has many more poles than a span holds, each point's curve of
        poles along u is contracted with its own v span alone."""
        import numpy as np
        columns = len(self.vknots) - self.vdegree - 1
        if columns <= 4 * (self.vdegree + 1):
            return self.points(u, v, order)
        block = max(1, 1_000_000 // columns)  # Points whose curves of poles take 32 MB.
        if len(u) > block:
            parts = [self.checked(u[start:start + block], v[start:start + block], order) for start in range(0, len(u), block)]
            return {key: np.concatenate([part[key] for part in parts]) for key in parts[0]} if order else np.concatenate(parts)
        ubasis = self.ubasis(u, order)
        first, vbasis = _preview_spline_basis(self.vknots, self.vdegree, v, order, compact=True)
        flat = np.arange(len(u)) * columns + first
        homogeneous = {}
        for k in range(order + 1):
            along = (ubasis[k] @ self.poles).reshape(-1, 4)
            terms = [along.take(flat + b, axis=0) for b in range(self.vdegree + 1)]
            for l in range(order + 1 - k):
                total = vbasis[l][0][:, None] * terms[0]
                for b in range(1, self.vdegree + 1):
                    total = total + vbasis[l][b][:, None] * terms[b]
                homogeneous[k, l] = total
        result = self._rational(homogeneous)
        return result[0, 0] if order == 0 else result

    def tangents(self, u, v):
        """The cross products of the u and v derivatives at scattered parameters,
        normal to the surface in its natural orientation."""
        import numpy as np
        derivatives = self.points(u, v, 1)
        return np.cross(derivatives[1, 0], derivatives[0, 1])


def _preview_unit(vectors):
    """Vectors scaled to unit length along the last axis; NaN where zero."""
    import numpy as np
    with np.errstate(invalid="ignore", divide="ignore"):
        return vectors / np.linalg.norm(vectors, axis=-1, keepdims=True)


def _preview_grid_lines(lines, counts, least=1):
    """Lines from the first to the last of `lines` spaced so that each
    interval covers one unit of `counts`, the fractional numbers of
    intervals wanted between consecutive `lines`; at least `least`."""
    import numpy as np
    cumulative = np.concatenate(([0.0], np.cumsum(counts)))
    total = max(least, math.ceil(cumulative[-1] - 1e-9))
    inner = np.interp(np.linspace(0.0, cumulative[-1], total + 1)[1:-1], cumulative, lines)
    return np.concatenate((lines[:1], inner, lines[-1:]))


def _preview_grid_refine(lines, factors, reach=2):
    """Lines with the intervals near each whose factor exceeds 1 respread to
    that many times as many intervals.

    Only runs of intervals within `reach` of one to refine move, so lines
    elsewhere, already verified, stay. A run shares the fractional
    intervals it gains instead of splitting each refined interval in two.
    """
    import numpy as np
    near = np.convolve(factors > 1.0, np.ones(2 * reach + 1))[reach:reach + len(factors)] > 0
    bounds = np.flatnonzero(np.diff(np.concatenate(([0], near.astype(np.int8), [0]))))
    pieces, kept = [], 0
    for start, end in zip(bounds[::2].tolist(), bounds[1::2].tolist()):
        pieces += [lines[kept:start], _preview_grid_lines(lines[start:end + 1], factors[start:end])[:-1]]
        kept = end
    return np.concatenate(pieces + [lines[kept:]])


def _preview_grid_samples(spline, bounds):
    """Parameters sampling a face's parameter rectangle, a few per knot span,
    and the surface's derivatives up to second order on their tensor grid.

    A sample takes about 500 bytes while the grid is planned, so a surface of
    very many spans takes fewer in each, but at least one: its features are as
    small as its spans.
    """
    import numpy as np
    u0, u1, v0, v1 = bounds
    spans, steps = [], []
    for knots, degree, low, high in ((spline.uknots, spline.udegree, u0, u1), (spline.vknots, spline.vdegree, v0, v1)):
        margin = 1e-9 * (high - low)  # Knots closer to an end add only a sliver.
        breaks = np.concatenate(([low], np.unique(knots[(knots > low + margin) & (knots < high - margin)]), [high]))
        spans.append(breaks)
        steps.append(max(4, degree + 1))
    excess = math.sqrt(math.prod((len(breaks) - 1) * step for breaks, step in zip(spans, steps)) / MAX_PREVIEW_GRID_SAMPLES)
    if excess > 1:
        steps = [max(1, int(step / excess)) for step in steps]
    us, vs = (np.append((breaks[:-1, None] + np.diff(breaks)[:, None] * np.linspace(0.0, 1.0, step + 1)[:-1]).ravel(),
                        breaks[-1]) for breaks, step in zip(spans, steps))
    return us, vs, spline.grid(spline.ubasis(us, 2), spline.vbasis(vs, 2))


def _preview_grid_sheared(samples):
    """Whether a tenth of the samples' u and v derivatives are within 15
    degrees of parallel, where grid cells would be long slivers."""
    import numpy as np
    _, _, s = samples
    with np.errstate(invalid="ignore", divide="ignore"):
        sine = (np.linalg.norm(np.cross(s[1, 0], s[0, 1]), axis=-1)
                / (np.linalg.norm(s[1, 0], axis=-1) * np.linalg.norm(s[0, 1], axis=-1)))
    return not np.isfinite(sine).all() or np.percentile(sine, 10) < math.sin(math.radians(15))


def _preview_grid_plan(samples, deflection, angle, shading):
    """Initial u and v grid lines over a face's parameter rectangle from its
    `_preview_grid_samples`.

    Over each sample interval, a parameter step along u and along v is
    bounded by its chordal deviation, normal curvature over eight times the
    step's square, by its normal turn, and by the error of interpolated
    normals, the normal's second derivative in arc length without its
    normal part, times the square of the step over eight, against
    `shading`. Their inverses, the densities, are maximized across the other
    direction, since every grid line crosses the whole face, and integrated
    into line positions.
    """
    import numpy as np
    us, vs, s = samples
    cross = np.cross(s[1, 0], s[0, 1])
    normal = _preview_unit(cross)
    lines = []
    for axis, first, second, values in ((0, s[1, 0], s[2, 0], us), (1, s[0, 1], s[0, 2], vs)):
        def ends(array):
            """The larger of each pair of neighbours along this direction."""
            return np.fmax(array.take(range(array.shape[axis] - 1), axis=axis),
                           array.take(range(1, array.shape[axis]), axis=axis))
        steps = np.diff(values).reshape((-1, 1) if axis == 0 else (1, -1))
        change = np.diff(normal, axis=axis)
        arc = np.linalg.norm(np.diff(s[0, 0], axis=axis), axis=-1)
        with np.errstate(invalid="ignore", divide="ignore"):
            density = np.fmax(ends(np.sqrt(np.abs(np.einsum("abi,abi->ab", normal, second)) / (8 * deflection))),
                              np.linalg.norm(change, axis=-1) / steps / angle)
            # The normal's derivative in arc length over each interval, and
            # its second derivative at interior samples.
            slope = change / arc[..., None]
            middle = arc.take(range(arc.shape[axis] - 1), axis=axis) + arc.take(range(1, arc.shape[axis]), axis=axis)
            curl = np.diff(slope, axis=axis) / (middle / 2)[..., None]
            inner = normal.take(range(1, normal.shape[axis] - 1), axis=axis)
            curl -= np.einsum("abi,abi->ab", curl, inner)[..., None] * inner
            speed = np.linalg.norm(first, axis=-1).take(range(1, normal.shape[axis] - 1), axis=axis)
            shade = speed * np.sqrt(np.linalg.norm(curl, axis=-1) / (8 * shading))
        pad = [(0, 0), (0, 0)]
        pad[axis] = (1, 1)
        density = np.fmax(density, ends(np.pad(shade, pad, mode="edge")))
        density = np.where(np.isfinite(density), density, 0.0).max(axis=1 - axis)
        lines.append(_preview_grid_lines(values, (density + 1e-9 / (values[-1] - values[0])) * np.diff(values), 2))
    return lines


def _preview_grid_zipper(outer, inner, outer_keys, inner_keys, lead=False):
    """Triangles between two node chains on parallel parameter lines that run
    the same way, counterclockwise in UV when `outer` lies to the right.

    Every triangle joins consecutive nodes of one chain to a node of the
    other. Merging both chains by their running parameter advances the one
    whose next node comes first, so each triangle spans the shorter step.
    The quadrilateral of both chains is convex, so every such triangle has
    positive UV area. Also returns each triangle's first outer node's
    position on its chain and whether the triangle advances the outer chain.
    With `lead`, the outer chain advances first, as where the inner chain's
    first nodes lie on a line through the outer chain's first.
    """
    import numpy as np
    advance = np.concatenate((np.ones(len(outer) - 1, dtype=bool), np.zeros(len(inner) - 1, dtype=bool)))
    moves = advance[np.argsort(np.concatenate((outer_keys[1:], inner_keys[1:])), kind="stable")]
    if lead and len(outer) > 1 and not moves[0]:
        first = int(np.argmax(moves))
        moves[1:first + 1], moves[0] = False, True
    i = np.concatenate(([0], np.cumsum(moves)[:-1]))
    j = np.concatenate(([0], np.cumsum(~moves)[:-1]))
    following = np.where(moves, outer[np.minimum(i + 1, len(outer) - 1)], inner[np.minimum(j + 1, len(inner) - 1)])
    return np.stack((outer[i], following, inner[j]), axis=1), i, moves


def _preview_grid_face(spline, boundary, deflection, angle, lines):
    """A structured triangulation of a face whose trims are its parameter
    rectangle's sides, or None.

    Interior nodes lie on a tensor grid of u and v lines strictly inside the
    rectangle; `lines` holds `_preview_grid_plan`'s, and verification moves
    them. Each grid cell takes the diagonal nearer the
    surface. A ring of zipper triangles (`_preview_grid_zipper`) joins each
    side's boundary nodes, exactly the native edge discretization, to the
    nearest grid row or column. Verification evaluates the exact surface at
    every inner edge midpoint, cell centre and triangle centroid, and at
    every ring triangle's centroid and edge midpoints: their distances from
    the mesh along its normals must stay within `deflection`, beyond the sag
    of a ring triangle's own boundary segments, and the normal must turn by
    at most `angle` along each inner edge. Lines in failing intervals are
    respread more densely, and a failing ring halves the interval next to
    its side. A ring as thin as its side's nodes allow can still deviate
    between them, and beside a long straight side of a wavy face its
    triangles fan out from few nodes and fold over, however thin it is; the
    grid stops there. Returns UV nodes, nodes and 0-based triangles,
    counterclockwise in UV, with the boundary nodes first, or None if the
    grid does not verify.
    """
    import numpy as np
    chains, boundary_uv = boundary.chains, boundary.uv
    target = 0.8 * deflection  # Refined intervals aim below the limit.
    # Normals at the boundary nodes, and the sag of each side's boundary
    # segments: the surface at their parameter midpoints from their chords,
    # along the mean of their ends' normals.
    segments = np.concatenate([np.stack((chain[:-1], chain[1:]), axis=1) for chain in chains])
    derivatives = spline.checked(boundary_uv[:, 0], boundary_uv[:, 1], 1)
    boundary_normals = _preview_unit(np.cross(derivatives[1, 0], derivatives[0, 1]))
    sags = np.abs(np.einsum("pi,pi->p", _preview_unit(boundary_normals[segments].sum(axis=1)),
                            spline.checked(*boundary_uv[segments].mean(axis=1).T) - boundary.xyz[segments].mean(axis=1)))
    if not (np.isfinite(sags).all() and np.isfinite(boundary_normals).all()):
        return None
    boundary_sags = np.split(sags, np.cumsum([len(chain) - 1 for chain in chains])[:-1])
    thinned = {}  # The deviation of each side's ring before only its thickness changed.
    for attempt in range(6):
        U, V = lines
        m, n = len(U) - 1, len(V) - 1
        if (m - 1) * (n - 1) > MAX_PREVIEW_GRID_NODES:
            return None
        ui, vi = U[1:-1], V[1:-1]
        # Interior lines, then their midpoints and thirds, share one basis evaluation.
        parts = []
        for inner in (ui, vi):
            starts, widths = inner[:-1], np.diff(inner)
            parts.append((inner, starts + widths / 2, starts + widths / 3, starts + 2 * widths / 3))
        ub = np.split(spline.ubasis(np.concatenate(parts[0]), 1), np.cumsum(list(map(len, parts[0])))[:-1], axis=1)
        vb = np.split(spline.vbasis(np.concatenate(parts[1]), 1), np.cumsum(list(map(len, parts[1])))[:-1], axis=1)

        def at(i, j):
            return spline.grid(ub[i][:1], vb[j][:1])[0, 0]
        nodes = spline.grid(ub[0], vb[0])
        points = nodes[0, 0]
        normals = _preview_unit(np.cross(nodes[1, 0], nodes[0, 1]))
        if not np.isfinite(normals).all():
            return None  # A singular interior point.
        factors = [np.ones(m), np.ones(n)]  # Wanted refinement per interval of U and of V.
        worst = 0.0
        edge_errors = []
        for axis in (0, 1):
            if (m, n)[axis] <= 2:
                edge_errors.append(None)
                continue
            middle = at(1, 0) if axis == 0 else at(0, 1)
            ends = (points[:-1], points[1:]) if axis == 0 else (points[:, :-1], points[:, 1:])
            ends_normals = (normals[:-1], normals[1:]) if axis == 0 else (normals[:, :-1], normals[:, 1:])
            error = np.abs(np.einsum("abi,abi->ab", _preview_unit(ends_normals[0] + ends_normals[1]),
                                     middle - (ends[0] + ends[1]) / 2))
            turn = np.arccos(np.clip(np.einsum("abi,abi->ab", *ends_normals), -1.0, 1.0))
            edge_errors.append(error)
            worst = max(worst, error.max() / deflection, turn.max() / angle)
            largest, steepest = error.max(axis=1 - axis), turn.max(axis=1 - axis)
            factor = np.where(largest > deflection, np.sqrt(largest / target), 1.0)
            factors[axis][1:-1] = np.fmax(factor, np.where(steepest > angle, steepest / (0.8 * angle), 1.0))
        diagonal = np.ones((max(m - 2, 0), max(n - 2, 0)), dtype=bool)  # Each cell's a-c diagonal.
        if m > 2 and n > 2:
            a, b, c, d = points[:-1, :-1], points[1:, :-1], points[1:, 1:], points[:-1, 1:]
            centre = at(1, 1)
            normal = _preview_unit(normals[:-1, :-1] + normals[1:, :-1] + normals[1:, 1:] + normals[:-1, 1:])
            across = np.abs(np.einsum("abi,abi->ab", normal, centre - (a + c) / 2))
            other = np.abs(np.einsum("abi,abi->ab", normal, centre - (b + d) / 2))
            diagonal = across <= other

            def plane(sample, first, second, third):
                facet = _preview_unit(np.cross(second - first, third - first))
                return np.abs(np.einsum("abi,abi->ab", facet, sample - first))
            # Centroids sit at thirds of their cells.
            error = np.where(diagonal, np.fmax(across, np.fmax(plane(at(3, 2), a, b, c), plane(at(2, 3), a, c, d))),
                             np.fmax(other, np.fmax(plane(at(2, 2), a, b, d), plane(at(3, 3), b, c, d))))
            worst = max(worst, error.max() / deflection)
            failing = error > deflection
            if failing.any():
                # Refine the direction whose edges deviate more, or both
                # where neither dominates, as across a twist.
                along_u = np.fmax(edge_errors[0][:, :-1], edge_errors[0][:, 1:])
                along_v = np.fmax(edge_errors[1][:-1], edge_errors[1][1:])
                factor = np.where(failing, np.sqrt(error / target), 1.0)
                factors[0][1:-1] = np.fmax(factors[0][1:-1], np.where(along_u < along_v / 2, 1.0, factor).max(axis=1))
                factors[1][1:-1] = np.fmax(factors[1][1:-1], np.where(along_v < along_u / 2, 1.0, factor).max(axis=0))
        ids = len(boundary_uv) + np.arange((m - 1) * (n - 1)).reshape(m - 1, n - 1)
        a, b, c, d = ids[:-1, :-1], ids[1:, :-1], ids[1:, 1:], ids[:-1, 1:]
        cells = np.concatenate((np.where(diagonal[..., None], np.stack((a, b, c), -1), np.stack((a, b, d), -1)),
                                np.where(diagonal[..., None], np.stack((a, c, d), -1), np.stack((b, c, d), -1))))
        # Sides counterclockwise: bottom, right, top and left.
        zippers = [_preview_grid_zipper(chains[0], ids[:, 0], boundary_uv[chains[0], 0], ui),
                   _preview_grid_zipper(chains[1], ids[-1], boundary_uv[chains[1], 1], vi),
                   _preview_grid_zipper(chains[2], ids[::-1, -1], -boundary_uv[chains[2], 0], -ui[::-1]),
                   _preview_grid_zipper(chains[3], ids[0, ::-1], -boundary_uv[chains[3], 1], -vi[::-1])]
        rings = [triangles for triangles, _, _ in zippers]
        ring = np.concatenate(rings)
        # Each ring triangle may deviate as much as the boundary segments at
        # its outer node, which no interior node can straighten.
        excused = np.concatenate([np.where(moves, sags[i], np.fmax(sags[np.maximum(i - 1, 0)], sags[i]))
                                  for (_, i, moves), sags in zip(zippers, boundary_sags)])
        grid_u, grid_v = np.meshgrid(ui, vi, indexing="ij")
        uv = np.concatenate((boundary_uv, np.stack((grid_u.ravel(), grid_v.ravel()), axis=1)))
        xyz = np.concatenate((boundary.xyz, points.reshape(-1, 3)))
        # Ring triangles' centroids and edge midpoints.
        corners, corner_uv = xyz[ring], uv[ring]
        exact_normals = np.concatenate((boundary_normals, normals.reshape(-1, 3)))
        facing, areas = _preview_cell_orientation(xyz, exact_normals, ring)
        if ((areas > 1e-12) & (facing < -1e-8 / 3)).any():
            return None  # Acceptance would find these triangles inward.
        corner_normals = exact_normals[ring]
        directions = _preview_unit(np.concatenate((corner_normals.sum(axis=1)[:, None],
                                                   corner_normals + corner_normals[:, [1, 2, 0]]), axis=1))
        samples = np.concatenate((corner_uv.mean(axis=1)[:, None], (corner_uv + corner_uv[:, [1, 2, 0]]) / 2),
                                 axis=1).reshape(-1, 2)
        exact = spline.checked(samples[:, 0], samples[:, 1]).reshape(-1, 4, 3)
        linear = np.concatenate((corners.mean(axis=1)[:, None], (corners + corners[:, [1, 2, 0]]) / 2), axis=1)
        error = np.abs(np.einsum("pki,pki->pk", exact - linear, directions)).max(axis=1) - excused
        if not np.isfinite(error).all():
            return None
        worst = max(worst, error.max() / deflection)
        deviating = {}
        for side, ring_error in enumerate(np.split(error, np.cumsum(list(map(len, rings)))[:-1])):
            if len(ring_error) and ring_error.max() > deflection:
                if ring_error.max() >= thinned.get(side, math.inf):
                    return None
                # A thinner ring follows the side's own discretization.
                deviating[side] = ring_error.max()
                axis, position = ((1, 0), (0, -1), (1, -1), (0, 0))[side]
                factors[axis][position] = max(factors[axis][position], 2.0, math.sqrt(ring_error.max() / target))
        # Refining the lines that run into a side changes its ring as well.
        thinned = {side: deviation for side, deviation in deviating.items() if not (factors[side % 2] > 1.0).any()}
        if not worst > 1.0 and all((factor <= 1.0).all() for factor in factors):
            if not np.isfinite(xyz).all():
                return None
            return uv, xyz, np.concatenate((cells.reshape(-1, 3), ring))
        lines = [_preview_grid_refine(line, factor) for line, factor in zip(lines, factors)]
    return None


def _preview_grid_strip_triangles(cycle, key, sizes):
    """`_preview_grid_zipper`'s triangles, with `lead`, of every strip at once.

    Each strip is a convex polygon of `sizes` consecutive nodes of `cycle`,
    counterclockwise, with `key` a parameter linear over it. Its two chains
    run counterclockwise and clockwise from its lowest key to its highest,
    the first occurrence of each; with only one side between them it is a
    fan. Returns triangles in strip order and each triangle's strip.
    """
    import numpy as np
    count = len(sizes)
    starts = np.concatenate(([0], np.cumsum(sizes)[:-1]))
    strip = np.repeat(np.arange(count), sizes)
    place = np.arange(len(cycle)) - starts[strip]
    lowest, highest = np.minimum.reduceat(key, starts), np.maximum.reduceat(key, starts)
    # The first node of each strip at its lowest and its highest key.
    first, last = (place[hits[np.unique(strip[hits], return_index=True)[1]]]
                   for hits in (np.flatnonzero(key == extreme[strip]) for extreme in (lowest, highest)))
    split = (last - first) % sizes
    # Counterclockwise from the lowest key, as the strip's rolled cycle.
    rolled = (place - first[strip]) % sizes[strip]
    order = np.argsort(strip * sizes.max() + rolled, kind="stable")
    forward, forward_key, forward_place = cycle[order], key[order], rolled[order]
    on_outer = forward_place <= split[strip]
    outer_sizes, inner_sizes = split + 1, sizes - split - 1
    # Outer chains: forward[0..split]; inner: forward[n - 1] down to forward[split + 1].
    outer = forward[on_outer]
    outer_key = forward_key[on_outer]
    inner_order = np.argsort(strip[~on_outer] * sizes.max() - forward_place[~on_outer], kind="stable")
    inner = forward[~on_outer][inner_order]
    inner_key = forward_key[~on_outer][inner_order]
    outer_starts = np.concatenate(([0], np.cumsum(outer_sizes)[:-1]))
    inner_starts = np.concatenate(([0], np.cumsum(inner_sizes)[:-1]))
    pieces, owners = [], []
    fans = inner_sizes == 0
    for position in np.flatnonzero(fans).tolist():
        chain = outer[outer_starts[position]:outer_starts[position] + outer_sizes[position]]
        pieces.append(np.stack((np.full(len(chain) - 2, chain[0]), chain[1:-1], chain[2:]), axis=1))
        owners.append(np.full(len(chain) - 2, position))
    zipped = np.flatnonzero(~fans)
    if len(zipped):
        # Each strip's moves: the outer chain's nodes after its first, then
        # the inner's, merged stably by key.
        outer_moves, inner_moves = outer_sizes[zipped] - 1, inner_sizes[zipped] - 1
        picks = []
        for chain_starts, chain_sizes in ((outer_starts, outer_sizes), (inner_starts, inner_sizes)):
            # Every node of a zipped strip's chain after its first.
            keep = ~fans[np.repeat(np.arange(count), chain_sizes)]
            keep[chain_starts[chain_sizes > 0]] = False
            picks.append(np.flatnonzero(keep))
        outer_pick, inner_pick = picks
        move_strip = np.concatenate((np.repeat(zipped, outer_moves), np.repeat(zipped, inner_moves)))
        move_key = np.concatenate((outer_key[outer_pick], inner_key[inner_pick]))
        move_outer = np.concatenate((np.ones(len(outer_pick), dtype=bool), np.zeros(len(inner_pick), dtype=bool)))
        rank = np.concatenate((np.arange(len(outer_pick)) - np.repeat(np.cumsum(outer_moves) - outer_moves, outer_moves),
                               np.arange(len(inner_pick)) - np.repeat(np.cumsum(inner_moves) - inner_moves, inner_moves)
                               + np.repeat(outer_moves, inner_moves)))
        sequence = np.lexsort((rank, move_key, move_strip))
        moves, move_strip = move_outer[sequence], move_strip[sequence]
        totals = outer_moves + inner_moves
        move_starts = np.concatenate(([0], np.cumsum(totals)[:-1]))
        for begin in move_starts[~moves[move_starts]].tolist():
            # The outer chain leads: its first move goes first.
            lead = begin + int(np.argmax(moves[begin:]))
            moves[begin], moves[begin + 1:lead + 1] = True, False
        within = np.repeat(move_starts, totals)
        advanced = np.cumsum(moves) - moves
        i = advanced - advanced[within]
        j = (np.arange(len(moves)) - within) - i
        outer_base = np.repeat(outer_starts[zipped], totals)
        inner_base = np.repeat(inner_starts[zipped], totals)
        outer_last = np.repeat(outer_starts[zipped] + outer_sizes[zipped] - 1, totals)
        inner_last = np.repeat(inner_starts[zipped] + inner_sizes[zipped] - 1, totals)
        following = np.where(moves, outer[np.minimum(outer_base + i + 1, outer_last)],
                             inner[np.minimum(inner_base + j + 1, inner_last)])
        pieces.append(np.stack((outer[outer_base + i], following, inner[inner_base + j]), axis=1))
        owners.append(move_strip)
    triangles, owner = np.concatenate(pieces), np.concatenate(owners)
    order = np.argsort(owner, kind="stable")
    return triangles[order], owner[order]


def _preview_grid_strips(spline, boundary, samples, deflection, angle, least=0):
    """A triangulation of a face trimmed by its parameter rectangle whose
    chart is sheared and whose u sides are the two sides of one seam, or None.

    On a helically swept surface the v derivative runs nearly along the u
    derivative, so a grid aligned with u and v would be long slivers. The
    face is cut instead into strips between rows of constant v, each row
    placed at one of the seam's own nodes so that its ends are boundary
    nodes. Every row holds nodes spaced by the u density
    `_preview_grid_plan` gives, shifted along the shear (the mean of F/E
    over u, integrated over v), so that consecutive rows' nodes run
    orthogonally to the rows on the surface; row spacing bounds the chordal
    deviation and normal turn along that orthogonal direction. Each strip is
    a convex rectangle in UV, zipped (`_preview_grid_zipper`) between its two
    chains of increasing sheared parameter. Verification samples every
    triangle as the grid's ring does. Returns UV nodes, nodes and 0-based
    triangles, counterclockwise in UV, with the boundary nodes first; None
    also where the planned rows hold fewer than `least` nodes.
    """
    import numpy as np
    u0, u1, v0, v1 = boundary.bounds
    chains, boundary_uv = boundary.chains, boundary.uv
    left, right = chains[3][::-1], chains[1]  # Both by increasing v.
    levels = boundary_uv[right, 1]
    if len(left) != len(right) or np.abs(boundary_uv[left, 1] - levels).max() > 1e-9 * (v1 - v0):
        return None  # Not one seam.
    us, vs, s = samples
    su, sv = s[1, 0], s[0, 1]
    e, f, g = (np.einsum("abi,abi->ab", first, second) for first, second in ((su, su), (su, sv), (sv, sv)))
    normal = _preview_unit(np.cross(su, sv))
    if not np.isfinite(normal).all():
        return None
    shear = f / e
    mean = shear.mean(axis=0)
    if np.abs(shear - mean).max() > 0.25 * np.abs(mean).max():
        return None  # Not a uniform shear along u.
    # Integrated shear: a node at (u, v) lies on the column u + phase(v).
    phase = np.concatenate(([0.0], np.cumsum(np.diff(vs) * (mean[:-1] + mean[1:]) / 2)))
    # Along the orthogonal direction Sv - shear Su, per unit v: the second
    # derivative's normal part bounds the chord, Weingarten's equations the
    # normal turn.
    second = s[0, 2] - 2 * shear[..., None] * s[1, 1] + shear[..., None] ** 2 * s[2, 0]
    big_l, big_m, big_n = (np.einsum("abi,abi->ab", normal, s[key]) for key in ((2, 0), (1, 1), (0, 2)))
    determinant = e * g - f * f
    w00, w01 = (g * big_l - f * big_m) / determinant, (g * big_m - f * big_n) / determinant
    w10, w11 = (e * big_m - f * big_l) / determinant, (e * big_n - f * big_m) / determinant
    turn = (w01 - shear * w00)[..., None] * su + (w11 - shear * w10)[..., None] * sv
    # Zipped edges between rows also cross up to half a column step, and
    # centroids add both: rows aim at 0.6 of the deflection.
    density = np.fmax(np.sqrt(np.abs(np.einsum("abi,abi->ab", normal, second)) / (8 * 0.6 * deflection)),
                      np.linalg.norm(turn, axis=-1) / angle).max(axis=0)
    density = np.fmax(density[:-1], density[1:])
    wanted = _preview_grid_lines(vs, (density + 1e-9 / (v1 - v0)) * np.diff(vs), 1)[1:-1]
    # Rows at the seam nodes nearest the wanted levels.
    rows = np.unique(np.clip(np.searchsorted(levels, wanted), 1, len(levels) - 2)) if len(levels) > 2 else []
    rows = np.concatenate(([0], np.asarray(rows, dtype=np.int64), [len(levels) - 1]))
    # Shifted columns cannot follow a varying density: every row takes the
    # densest the plan asks for. A row's gap to its seam nodes reaches 1.3
    # steps, where nodes nearer than 0.3 steps are dropped.
    columns = math.ceil(1.3 * (u1 - u0) / np.diff(_preview_grid_plan(samples, 0.9 * deflection, angle,
                                                                      PREVIEW_GRID_SHADING)[0]).min() - 1e-9)
    if (len(rows) - 2) * columns < least:
        return None
    period, target = u1 - u0, 0.8 * deflection
    derivatives = spline.checked(boundary_uv[:, 0], boundary_uv[:, 1], 1)
    boundary_normals = _preview_unit(np.cross(derivatives[1, 0], derivatives[0, 1]))
    pairs = np.concatenate([np.stack((chain[:-1], chain[1:]), axis=1) for chain in chains])
    sags = np.abs(np.einsum("pi,pi->p", _preview_unit(boundary_normals[pairs].sum(axis=1)),
                            spline.checked(*boundary_uv[pairs].mean(axis=1).T) - boundary.xyz[pairs].mean(axis=1)))
    if not (np.isfinite(sags).all() and np.isfinite(boundary_normals).all()):
        return None
    count = len(boundary_uv)
    node_sags = np.zeros(count)
    np.maximum.at(node_sags, pairs.ravel(), np.repeat(sags, 2))
    for attempt in range(6):
        if len(rows) * columns > MAX_PREVIEW_GRID_NODES:
            return None
        # Each interior row: its seam nodes and the shifted columns between.
        step = period / columns
        uv, members, last = [boundary_uv], [], count
        for position, row in enumerate(rows):
            if position == 0:
                members.append(chains[0])
                continue
            if position == len(rows) - 1:
                members.append(chains[2][::-1])
                continue
            level = levels[row]
            offset = (np.arange(columns) * step - np.interp(level, vs, phase)) % period
            offset = np.sort(offset[(offset > 0.3 * step) & (offset < period - 0.3 * step)])
            uv.append(np.stack((u0 + offset, np.full(len(offset), level)), axis=1))
            members.append(np.concatenate(([left[row]], last + np.arange(len(offset)), [right[row]])))
            last += len(offset)
        uv = np.concatenate(uv)
        heights = levels[rows]
        shifts = np.interp(heights, vs, phase)
        slopes = (shifts[1:] - shifts[:-1]) / (heights[1:] - heights[:-1])
        cycles = [np.concatenate((members[position], right[low + 1:high], members[position + 1][::-1],
                                  left[high - 1:low:-1]))
                  for position, (low, high) in enumerate(zip(rows[:-1].tolist(), rows[1:].tolist()))]
        sizes = np.fromiter(map(len, cycles), dtype=np.int64, count=len(cycles))
        strip = np.repeat(np.arange(len(cycles)), sizes)
        cycle = np.concatenate(cycles)
        key = uv[cycle, 0] + slopes[strip] * (uv[cycle, 1] - heights[:-1][strip])
        triangles, strip_of = _preview_grid_strip_triangles(cycle, key, sizes)
        corners_uv = uv[triangles]
        first, second = corners_uv[:, 1] - corners_uv[:, 0], corners_uv[:, 2] - corners_uv[:, 0]
        if not (first[:, 0] * second[:, 1] - first[:, 1] * second[:, 0] > 0).all():
            return None
        nodes = spline.rows(uv[count:, 0], uv[count:, 1], 1)
        xyz = np.concatenate((boundary.xyz, nodes[0, 0]))
        normals = np.concatenate((boundary_normals, _preview_unit(np.cross(nodes[1, 0], nodes[0, 1]))))
        if not np.isfinite(normals).all():
            return None
        corners, corner_normals = xyz[triangles], normals[triangles]
        directions = _preview_unit(np.concatenate((corner_normals.sum(axis=1)[:, None],
                                                   corner_normals + corner_normals[:, [1, 2, 0]]), axis=1))
        # Each edge's midpoint is evaluated once, for both its triangles.
        ends = np.sort(np.stack((triangles, triangles[:, [1, 2, 0]]), axis=-1), axis=-1)
        _, once, shared = np.unique((ends[..., 0] * len(uv) + ends[..., 1]).ravel(), return_index=True,
                                    return_inverse=True)
        points = np.concatenate((corners_uv.mean(axis=1), ((corners_uv + corners_uv[:, [1, 2, 0]]) / 2)
                                 .reshape(-1, 2)[once]))
        exact = spline.rows(points[:, 0], points[:, 1])
        exact = np.concatenate((exact[:len(triangles), None], exact[len(triangles):][shared].reshape(-1, 3, 3)), axis=1)
        linear = np.concatenate((corners.mean(axis=1)[:, None], (corners + corners[:, [1, 2, 0]]) / 2), axis=1)
        error = np.abs(np.einsum("pki,pki->pk", exact - linear, directions))
        # As in the grid's ring, a triangle at a boundary node may deviate as
        # much as the boundary segments there, which no interior node can
        # straighten.
        error -= np.where(triangles < count, node_sags[np.minimum(triangles, count - 1)], 0.0).max(axis=1)[:, None]
        if not np.isfinite(error).all():
            return None
        if not error.max() > deflection:
            return uv, xyz, triangles
        # A row edge, joining two nodes of one row, deviates with the
        # columns' spacing: refine the columns for it. Split each strip
        # failing elsewhere at seam nodes between its rows, or, between
        # adjacent seam nodes, refine the columns too.
        along = ((np.abs(corners_uv[:, :, 1] - corners_uv[:, [1, 2, 0], 1]) <= 1e-12 * (v1 - v0))
                 & (np.fmax(triangles, triangles[:, [1, 2, 0]]) >= count))
        row_error = np.where(along, error[:, 1:], 0.0).max()
        worst = np.zeros(len(rows) - 1)
        np.maximum.at(worst, strip_of, np.fmax(np.where(along, 0.0, error[:, 1:]).max(axis=1), error[:, 0]))
        added, crowded = [], 0.0
        for position in np.flatnonzero(worst > deflection).tolist():
            low, high = rows[position], rows[position + 1]
            parts = min(high - low, max(2, math.ceil(math.sqrt(worst[position] / target))))
            if parts > 1:
                added += [low + (high - low) * part // parts for part in range(1, parts)]
            else:
                crowded = max(crowded, worst[position])
        if max(row_error, crowded) > deflection:
            columns = math.ceil(columns * math.sqrt(max(row_error, crowded) / target))
        rows = np.unique(np.concatenate((rows, np.asarray(added, dtype=np.int64))))
    return None


class _PreviewGridBoundary:
    """A model face's boundary nodes along its parameter rectangle.

    `uv` and `xyz` hold the nodes, those shared by consecutive edges once;
    `chains` lists each side's node indices counterclockwise from its first
    corner: bottom, right, top and left; `polygons` lists each wire edge's
    (model edge, index of its pcurve on the edge, node indices, pcurve
    parameters).
    """
    __slots__ = ("bounds", "uv", "xyz", "chains", "polygons")


def _preview_grid_bounds(face):
    """The parameter rectangle of a model face with one wire whose every
    edge's pcurve starts and ends on one side of it, from the pcurves' end
    nodes alone, or None.

    A necessary condition for `_preview_grid_boundary`, checked before its
    native call per node: most faces fail it.
    """
    import numpy as np
    if face.WiresNb() != 1:
        return None
    wire, native, ends = face.GetWire(0), face.GetFace(), []
    for position in range(wire.EdgesNb()):
        edge, orientation = wire.GetEdge(position), wire.GetEdgeOrientation(position)
        if edge.GetDegenerated():
            return None
        for index in range(edge.PCurvesNb()):
            pcurve = edge.GetPCurve(index)
            if pcurve.GetOrientation() == orientation and pcurve.GetFace().GetFace().IsSame(native):
                break
        else:
            return None
        if pcurve.ParametersNb() < 2:
            return None
        ends.append((pcurve.GetPoint(0).Coord(), pcurve.GetPoint(pcurve.ParametersNb() - 1).Coord()))
    ends = np.array(ends)
    (u0, v0), (u1, v1) = ends.reshape(-1, 2).min(axis=0), ends.reshape(-1, 2).max(axis=0)
    tolerance = 1e-9 * max(u1 - u0, v1 - v0)
    if not (u1 - u0 > tolerance and v1 - v0 > tolerance):
        return None
    on = [np.abs(ends[..., axis] - value).max(axis=1) <= tolerance for axis, value in ((1, v0), (0, u1), (1, v1), (0, u0))]
    if not np.logical_or.reduce(on).all():
        return None
    return u0, u1, v0, v1


def _preview_grid_boundary(face):
    """The `_PreviewGridBoundary` of a model face with one wire whose every
    edge's pcurve runs along one side of the face's parameter rectangle, or
    None.

    The edges' discretizations are read from the meshing model: each pcurve
    holds a UV node for each of its edge curve's nodes. Every node of the
    sides' chains must belong to exactly one consecutive pair of one edge.
    """
    import numpy as np
    from OCP.gp import gp_Pnt, gp_Pnt2d
    if face.WiresNb() != 1:
        return None
    wire, native = face.GetWire(0), face.GetFace()
    curves = []
    for position in range(wire.EdgesNb()):
        edge, orientation = wire.GetEdge(position), wire.GetEdgeOrientation(position)
        if edge.GetDegenerated():
            return None
        for index in range(edge.PCurvesNb()):
            pcurve = edge.GetPCurve(index)
            if pcurve.GetOrientation() == orientation and pcurve.GetFace().GetFace().IsSame(native):
                break
        else:
            return None
        curve = edge.GetCurve()
        count = curve.ParametersNb()
        if count < 2 or pcurve.ParametersNb() != count:
            return None
        xyz = np.fromiter(chain.from_iterable(map(gp_Pnt.Coord, map(curve.GetPoint, range(count)))), dtype=float,
                          count=3 * count).reshape(-1, 3)
        uv = np.fromiter(chain.from_iterable(map(gp_Pnt2d.Coord, map(pcurve.GetPoint, range(count)))), dtype=float,
                         count=2 * count).reshape(-1, 2)
        parameters = np.fromiter(map(pcurve.GetParameter, range(count)), dtype=float, count=count)
        curves.append((edge, index, xyz, uv, parameters))
    every = np.concatenate([uv for _, _, _, uv, _ in curves])
    (u0, v0), (u1, v1) = every.min(axis=0), every.max(axis=0)
    tolerance = 1e-9 * max(u1 - u0, v1 - v0)
    if not (u1 - u0 > tolerance and v1 - v0 > tolerance):
        return None
    # Each edge's interior nodes are its own; its end nodes, numbered after
    # all of those, may be shared with the next edge.
    interior_uv, interior_xyz, ends, sides, polygons, count = [], [], [], ([], [], [], []), [], 0
    for edge, pcurve, xyz, uv, parameters in curves:
        for side, (axis, value) in enumerate(((1, v0), (0, u1), (1, v1), (0, u0))):
            if (np.abs(uv[:, axis] - value) <= tolerance).all():
                break
        else:
            return None
        running = np.diff(uv[:, 1 - axis])
        if not ((running > tolerance).all() or (running < -tolerance).all()):
            return None
        indices = np.empty(len(uv), dtype=np.int64)
        indices[1:-1] = count + np.arange(len(uv) - 2)
        count += len(uv) - 2
        interior_uv.append(uv[1:-1])
        interior_xyz.append(xyz[1:-1])
        for end in (0, -1):
            known = [index for index, (other, _) in enumerate(ends) if np.abs(other - uv[end]).max() <= tolerance]
            if not known:
                known = [len(ends)]
                ends.append((uv[end], xyz[end]))
            indices[end] = -1 - known[0]
        sides[side].append(indices)
        polygons.append((edge, pcurve, indices, parameters))
    for _, _, indices, _ in polygons:
        indices[[0, -1]] = count - 1 - indices[[0, -1]]
    result = _PreviewGridBoundary()
    result.bounds, result.polygons = (u0, u1, v0, v1), polygons
    result.uv = np.concatenate(interior_uv + [np.array([uv for uv, _ in ends])])
    result.xyz = np.concatenate(interior_xyz + [np.array([xyz for _, xyz in ends])])
    chains = []
    for side, members in enumerate(sides):
        if not members:
            return None
        indices = np.unique(np.concatenate(members))
        order = np.argsort(result.uv[indices, side % 2])
        chains.append(indices[order if side < 2 else order[::-1]])
    segments = sum(len(indices) - 1 for _, _, indices, _ in polygons)
    if (len(result.uv) != segments or sum(map(len, chains)) - 4 != segments
            or any(chains[side][-1] != chains[(side + 1) % 4][0] for side in range(4))):
        return None
    result.chains = chains
    return result


def _preview_grid_meshes(faces, angle):
    """Store structured meshes (`_preview_grid_face`) on the faces of a
    meshing model that suit them, and return those faces' indices.

    Watson spends most of a preview's native meshing time on a few large
    spline faces. B-spline faces trimmed by exactly their parameter
    rectangle qualify, at the identity location, whose native face no other
    model face shares: a located instance would need its own edge polygons.
    A sheared chart with a seam on both u sides is meshed in strips
    (`_preview_grid_strips`) instead of a grid. A face with fewer boundary
    or mesh nodes than PREVIEW_GRID_MIN_BOUNDARY_NODES or
    PREVIEW_GRID_MIN_NODES meshes as fast with Watson in parallel. BRepMesh
    bisects its spline grids' parameter steps until every iso-line meets its
    limits and then adds nodes wherever a triangle still deviates, so its
    meshes lie well inside its deflection and interior angle; grids and
    strips aim at fractions of both (PREVIEW_GRID_DEFLECTION,
    PREVIEW_GRID_STRIP_DEFLECTION, PREVIEW_GRID_ANGLE) so that their mean
    deviation, silhouettes and shading are no worse. A face neither can
    mesh, or whose mesh cannot be stored, is left to Watson.
    """
    from collections import Counter
    import numpy as np
    from OCP.GeomAbs import GeomAbs_SurfaceType
    from OCP.IMeshData import IMeshData_Failure, IMeshData_Reused
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopTools import TopTools_IndexedMapOfShape
    splines, natives, identity = [], TopTools_IndexedMapOfShape(), TopLoc_Location()
    for index in np.flatnonzero(_preview_surface_kinds(faces) == int(GeomAbs_SurfaceType.GeomAbs_BSplineSurface)).tolist():
        splines.append((index, natives.Add(faces[index].GetFace().Located(identity))))
    shared = Counter(key for _, key in splines)
    candidates = []
    for index, key in splines:
        face = faces[index]
        if (shared[key] > 1 or face.IsSet(IMeshData_Failure) or face.IsSet(IMeshData_Reused)
                or not face.GetFace().Location().IsIdentity() or face.WiresNb() != 1):
            continue
        wire = face.GetWire(0)
        if (sum(wire.GetEdge(position).GetCurve().ParametersNb() for position in range(wire.EdgesNb()))
                >= PREVIEW_GRID_MIN_BOUNDARY_NODES):
            candidates.append(index)

    def plan(index):
        """How to mesh the face at `index`: its spline and, for strips, its
        parameter samples or, for a grid, its planned lines; None to leave it
        to Watson."""
        face = faces[index]
        bounds = _preview_grid_bounds(face)
        if bounds is None:
            return None
        # Plan before reading every boundary node: most faces are declined.
        spline = _PreviewSpline(face.GetSurface().BSpline(), bounds)
        samples = _preview_grid_samples(spline, bounds)
        if _preview_grid_sheared(samples):
            return spline, samples, None
        lines = _preview_grid_plan(samples, 0.9 * PREVIEW_GRID_DEFLECTION * face.GetDeflection(),
                                   PREVIEW_GRID_ANGLE * angle, PREVIEW_GRID_SHADING)
        if not PREVIEW_GRID_MIN_NODES <= (len(lines[0]) - 2) * (len(lines[1]) - 2) <= MAX_PREVIEW_GRID_NODES:
            return None
        return spline, None, lines

    def mesh(index, spline, samples, lines):
        """The boundary and mesh of the face at `index`, or None."""
        face = faces[index]
        boundary = _preview_grid_boundary(face)
        if lines is None:
            result = boundary and _preview_grid_strips(
                spline, boundary, samples, PREVIEW_GRID_STRIP_DEFLECTION * face.GetDeflection(),
                PREVIEW_GRID_ANGLE * angle, PREVIEW_GRID_MIN_NODES)
        else:
            result = boundary and _preview_grid_face(spline, boundary, PREVIEW_GRID_DEFLECTION * face.GetDeflection(),
                                                     PREVIEW_GRID_ANGLE * angle, lines)
        return (boundary, result) if result else None

    def attempt(function, *arguments):
        try:
            return function(*arguments)
        except Exception:
            return None  # Watson meshes what the grids cannot.
    planned = [(index, plans) for index, plans in zip(candidates, (attempt(plan, index) for index in candidates))
               if plans is not None]
    # Faces mesh independently, each the same on any thread. NumPy releases
    # the GIL in large array passes, so strips and large grids mesh in
    # parallel; smaller grids, mostly small array passes, run faster in turn.
    parallel = [item for item in planned
                if item[1][2] is None or (len(item[1][2][0]) - 2) * (len(item[1][2][1]) - 2) >= 8 * PREVIEW_GRID_MIN_NODES]
    results = {}
    if len(parallel) > 1:
        from concurrent.futures import ThreadPoolExecutor
        with ThreadPoolExecutor(min(len(parallel), 8)) as pool:
            results.update(zip((index for index, _ in parallel),
                               pool.map(lambda item: attempt(mesh, item[0], *item[1]), parallel)))
    for index, plans in planned:
        if index not in results:
            results[index] = attempt(mesh, index, *plans)
    meshes = {index: results[index] for index, _ in planned if results[index]}
    if not meshes:
        return []
    try:
        _preview_grid_attach(faces, meshes)
    except Exception:
        return []  # Watson remeshes every face, replacing any mesh stored.
    return list(meshes)


def _preview_grid_attach(faces, meshes):
    """Store structured meshes on their native faces, with each edge's
    polygon on them, as BRepMesh's post-processing stores the meshes it made.

    Building a triangulation natively costs a call per node and triangle,
    so all are read at once from OpenCascade's binary shape format (see
    `_preview_read_triangulations`): written for faces holding empty
    triangulations, then given each mesh's records. A seam's two polygons
    are stored in the order of their pcurves on its model edge, as BRepMesh
    does.
    """
    import io
    from OCP.BinTools import BinTools
    from OCP.BRep import BRep_Builder, BRep_Tool
    from OCP.Poly import Poly_PolygonOnTriangulation, Poly_Triangulation
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopoDS import TopoDS, TopoDS_Compound, TopoDS_Face, TopoDS_Iterator, TopoDS_Shape
    from OCP.TopTools import TopTools_IndexedMapOfShape
    builder, compound = BRep_Builder(), TopoDS_Compound()
    builder.MakeCompound(compound)
    for _ in meshes:
        holder = TopoDS_Face()
        builder.MakeFace(holder, Poly_Triangulation())
        builder.Add(compound, holder)
    stream = io.BytesIO()
    BinTools.Write_s(compound, stream)
    template = stream.getvalue()
    header = f"\nTriangulations {len(meshes)}\n".encode()
    start = template.index(header) + len(header)
    # An empty triangulation's record: no nodes, triangles, UV nodes or
    # normals, and zero deflection.
    if template[start:start + 18 * len(meshes)] != bytes(18 * len(meshes)):
        raise ValueError("unexpected triangulation record")
    records = [template[:start]]
    for index, (_, (uv, xyz, triangles)) in meshes.items():
        records += [struct.pack("<iiBBd", len(xyz), len(triangles), 1, 0, faces[index].GetDeflection()),
                    xyz.astype("<f8").tobytes(), uv.astype("<f8").tobytes(), (triangles + 1).astype("<i4").tobytes()]
    records.append(template[start + 18 * len(meshes):])
    shape = TopoDS_Shape()
    BinTools.Read_s(shape, io.BytesIO(b"".join(records)))
    holders = TopoDS_Iterator(shape)
    for index, (boundary, (_, xyz, triangles)) in meshes.items():
        poly = BRep_Tool.Triangulation_s(TopoDS.Face_s(holders.Value()), TopLoc_Location())
        holders.Next()
        if (poly.NbNodes(), poly.NbTriangles()) != (len(xyz), len(triangles)):
            raise ValueError("unexpected triangulation order")
        face = faces[index].GetFace()
        builder.UpdateFace(face, poly)
        location, deflection, natives, polygons = face.Location(), poly.Deflection(), TopTools_IndexedMapOfShape(), []
        for edge, pcurve, indices, parameters in boundary.polygons:
            polygon = Poly_PolygonOnTriangulation(len(indices), True)
            deque(map(polygon.SetNode, range(1, len(indices) + 1), (indices + 1).tolist()), maxlen=0)
            deque(map(polygon.SetParameter, range(1, len(indices) + 1), parameters.tolist()), maxlen=0)
            polygon.Deflection(deflection)
            native = edge.GetEdge()
            number = natives.Add(native)
            if number > len(polygons):
                polygons.append((native, []))
            polygons[number - 1][1].append((pcurve, polygon))
        for native, items in polygons:
            items.sort(key=lambda item: item[0])
            builder.UpdateEdge(native, *[polygon for _, polygon in items], poly, location)


class _PreviewNativeMesh:
    """BRepMesh_IncrementalMesh with Watson, except that Delabella meshes the
    curved faces Watson would take long on (_preview_watson_slow), NumPy the
    planes (_preview_plane_meshes), and structured grids the spline faces they
    suit (_preview_grid_meshes).

    One native model serves them all, so every edge keeps one discretization
    and every other face its Watson mesh. `delabella` and `structured` list
    the faces Delabella and the grids meshed, and `planes` the planes with
    many trim nodes, whichever meshed them. A `retry` meshes every face with
    the triangulator of its parameters, as BRepMesh_IncrementalMesh does,
    except the planes that triangulator would or might take long on and, for
    Delabella, the extrusions.

    The edges of `touching` planes meet inside, or their chords cross however
    often healing divides them, so these planes are left to NumPy before
    healing. Those found so are added to it.
    """

    def __del__(self):
        # The model's faces live in the allocator of the model the context
        # owns. CPython releases attributes in name order, the context first,
        # so the faces go here, while the model is still alive.
        self._faces = []

    def __init__(self, target, parameters, retry=False, touching=()):
        self._faces, self._status, self.touching = [], None, list(touching)
        self.delabella, self.planes, self.structured = [], [], []
        while found := self._mesh(target, parameters, retry):
            self.touching += found

    def _mesh(self, target, parameters, retry):
        """Mesh the target, or return planes to add to `touching` before that."""
        from OCP.BRepMesh import (BRepMesh_DelabellaMeshAlgoFactory, BRepMesh_EdgeDiscret, BRepMesh_FaceDiscret,
                                  BRepMesh_MeshAlgoFactory, BRepMesh_ModelBuilder, BRepMesh_ModelHealer,
                                  BRepMesh_ModelPostProcessor, BRepMesh_ModelPreProcessor)
        from OCP.GeomAbs import GeomAbs_SurfaceType
        from OCP.IMeshData import IMeshData_Reused, IMeshData_SelfIntersectingWire
        from OCP.IMeshTools import IMeshTools_Context, IMeshTools_MeshAlgoType, IMeshTools_Parameters
        from OCP.Message import Message_ProgressRange
        from OCP.Precision import Precision
        context = IMeshTools_Context()
        context.SetModelBuilder(BRepMesh_ModelBuilder())
        context.SetEdgeDiscret(BRepMesh_EdgeDiscret())
        context.SetModelHealer(BRepMesh_ModelHealer())
        context.SetPreProcessor(BRepMesh_ModelPreProcessor())
        delabella = retry and parameters.MeshAlgo == IMeshTools_MeshAlgoType.IMeshTools_MeshAlgoType_Delabella
        context.SetFaceDiscret(BRepMesh_FaceDiscret(BRepMesh_DelabellaMeshAlgoFactory() if delabella
                                                    else BRepMesh_MeshAlgoFactory()))
        context.SetPostProcessor(BRepMesh_ModelPostProcessor())
        context.SetShape(target)
        # BRepMesh_IncrementalMesh's derived defaults for these parameters.
        settings = context.ChangeParameters()
        settings.Deflection = settings.DeflectionInterior = parameters.Deflection
        settings.Angle, settings.AngleInterior = parameters.Angle, 2 * parameters.Angle
        settings.MinSize = max(IMeshTools_Parameters.RelMinSize_s() * parameters.Deflection, Precision.Confusion_s())
        settings.Relative, settings.InParallel = parameters.Relative, parameters.InParallel
        settings.ControlSurfaceDeflection = parameters.ControlSurfaceDeflection
        settings.CleanModel = False
        self._faces = []  # Of an earlier context, before it goes (see __del__).
        self._context = context
        if not context.BuildModel():
            return
        # Each edge's discretization allocates its points from the model's one
        # locked allocator, so on thousands of edges the pool's threads mostly
        # wait for each other: one thread discretized the PCB enclosures' edges
        # in half the time. Fewer edges, such as long spline trims, cost more
        # each and keep the pool. The discretization of an edge does not
        # depend on the thread that computes it.
        settings.InParallel = parameters.InParallel and context.GetModel().EdgesNb() < 2000
        edges = context.DiscretizeEdges()
        settings.InParallel = parameters.InParallel
        if not edges:
            return
        model = context.GetModel()
        self._faces = faces = list(map(model.GetFace, range(model.FacesNb())))
        touching = [index for index, face in enumerate(faces)
                    if any(map(face.GetFace().IsPartner, self.touching))] if self.touching else []
        if touching:
            _preview_plane_meshes(faces, touching, attach=False)
        if not context.HealModel():
            return
        # Healing divides edges whose chords cross again and again, for
        # seconds of meshing, and never ends the crossing where two touch.
        crossing = [face for index, face in enumerate(faces)
                    if index not in touching and face.GetStatusMask() & int(IMeshData_SelfIntersectingWire)]
        found = [face.GetFace() for face, kind in zip(crossing, _preview_surface_kinds(crossing))
                 if kind == int(GeomAbs_SurfaceType.GeomAbs_Plane)]
        if found:
            return found
        if not context.PreProcessModel():
            return
        # Planar and structured meshes replace Watson's on the faces they
        # suit; both passes skip those faces as if their meshes were reused.
        # The planes come first, as they can add nodes to edges.
        slow, planes = _preview_watson_slow(faces, parameters.Deflection)
        dense = touching + [
            index for index, nodes in planes.items() if index not in touching
            and (delabella or nodes >= PREVIEW_PLANE_MIN_NODES or _preview_trims_cross(faces[index]))]
        planar = _preview_plane_meshes(faces, dense)
        structured = [] if retry else _preview_grid_meshes(faces, settings.AngleInterior)
        for index in planar + structured:
            faces[index].SetStatus(IMeshData_Reused)
        if retry:
            # Delabella might not finish on a plane NumPy could not mesh. The
            # extrusions around a patch keep their meshes.
            slow = [index for index in dense if index not in planar] + [
                index for index in self.extrusions() if not faces[index].IsSet(IMeshData_Reused)] if delabella else []
        # Each pass skips the other's faces as if their meshes were reused.
        for index in slow:
            faces[index].SetStatus(IMeshData_Reused)
        done = context.DiscretizeFaces(Message_ProgressRange())
        if slow:
            for index in slow:
                faces[index].UnsetStatus(IMeshData_Reused)
            chosen = set(slow)
            others = [face for index, face in enumerate(faces) if index not in chosen and not face.IsSet(IMeshData_Reused)]
            for face in others:
                face.SetStatus(IMeshData_Reused)
            context.SetFaceDiscret(BRepMesh_FaceDiscret(BRepMesh_MeshAlgoFactory() if delabella
                                                        else BRepMesh_DelabellaMeshAlgoFactory()))
            done = context.DiscretizeFaces(Message_ProgressRange()) and done
            for face in others:
                face.UnsetStatus(IMeshData_Reused)
        if done and context.PostProcessModel():
            self.delabella = [] if retry else [faces[index].GetFace() for index in slow]
        for index in planar + structured:
            faces[index].UnsetStatus(IMeshData_Reused)
        self.planes = [faces[index].GetFace() for index in planes]
        self.structured = [faces[index].GetFace() for index in structured]

    def extrusions(self):
        """The indices of the model's faces that Delabella leaves without triangles."""
        from OCP.GeomAbs import GeomAbs_SurfaceType
        extrusion = int(GeomAbs_SurfaceType.GeomAbs_SurfaceOfExtrusion)
        return [index for index, kind in enumerate(_preview_surface_kinds(self._faces)) if kind == extrusion]

    def IsDone(self):
        return True  # As BRepMesh_IncrementalMesh, which reports failures per face.

    def GetStatusFlags(self):
        if self._status is None:
            from OCP.IMeshData import IMeshData_Face
            status = 0
            for face, mask in zip(self._faces, map(IMeshData_Face.GetStatusMask, self._faces)):
                status |= mask
                if mask:  # BRepMesh marks a wire open only with its face outdated.
                    for index in range(face.WiresNb()):
                        status |= face.GetWire(index).GetStatusMask()
            self._status = status
        return self._status


def _preview_mesh(shape, solids, tolerance, widening=1):
    from OCP.BRep import BRep_Builder, BRep_Tool
    from OCP.BRepMesh import BRepMesh_IncrementalMesh, BRepMesh_ShapeTool
    from OCP.BRepTools import BRepTools
    from OCP.IMeshData import IMeshData_Reused
    from OCP.IMeshTools import IMeshTools_Parameters, IMeshTools_MeshAlgoType
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopoDS import TopoDS_Compound
    watson = IMeshTools_MeshAlgoType.IMeshTools_MeshAlgoType_Watson
    delabella = IMeshTools_MeshAlgoType.IMeshTools_MeshAlgoType_Delabella
    mixed = "Watson, Delabella where Watson is slow"  # See _PreviewNativeMesh.
    faces = [_preview_solid_faces(solid) for solid in solids]
    # Retain healthy native meshes; retry a face whose display candidate
    # failed with the faces sharing its edges (_PreviewPatches), never the
    # whole assembly. Watson can report success with folded facets and large
    # missing areas on trimmed analytic spheres, so try the independent
    # native triangulator at the same angle before a finer one: small
    # connector blends can need finer boundary angles even when the
    # assembly-wide linear deflection is already adequate, but a finer angle
    # multiplies the triangles of threads and other long curved trims.
    # Watson alone follows for faces whose first mesh used Delabella.
    # `widening` multiplies every angle.
    attempts = [(algorithm, angle * widening, tolerance, False) for algorithm, angle in (
        (mixed, 0.15), (delabella, 0.16), (watson, 0.15), (watson, 0.07), (delabella, 0.14), (delabella, 0.18),
        (delabella, 0.20))]
    # Pole-adjacent trims can still fold an analytic sphere's native mesh at
    # every ordinary angle. Refine its boundary and surface sampling together
    # before giving up; do not flip those facets or alter the exact geometry.
    attempts += [(delabella, 0.20 * widening, tolerance * factor, False) for factor in (0.25, 0.125)]
    result = [None] * len(solids)
    accepted = [0, 0]  # Nodes and triangles of solids whose meshes passed.
    # A face's surface projector, shared by its audits across attempts.
    projectors = {}
    touching = []  # Planes with a failed mesh, whose edges might touch.

    def projector(key):
        if key not in projectors:
            solid_index, local_index = key
            projectors[key] = _SurfaceProjector(faces[solid_index][local_index][0])
        return projectors[key]

    def mesh(target, attempt):
        algorithm, angle, linear_deflection, refine_surface = attempt
        parameters = IMeshTools_Parameters()
        parameters.Deflection, parameters.Angle = linear_deflection, angle
        parameters.Relative, parameters.InParallel = False, True
        parameters.ControlSurfaceDeflection = refine_surface != "every face"
        options = {"touching": touching} if touching else {}
        if algorithm == mixed:
            mesher = _PreviewNativeMesh(target, parameters, **options)
        else:
            parameters.MeshAlgo = algorithm
            if not (perforated or touching or extruded and algorithm == delabella):
                return BRepMesh_IncrementalMesh(target, parameters)
            mesher = _PreviewNativeMesh(target, parameters, retry=True, **options)
        touching[:] = mesher.touching  # It may have found more.
        return mesher

    def compound(shapes):
        target, builder = TopoDS_Compound(), BRep_Builder()
        builder.MakeCompound(target)
        for item in shapes:
            builder.Add(target, item)
        return target

    def candidate(group, mesher, patched=False, probe=False, prefetched=None):
        """Try the group's next attempt on its current native meshes.

        Faces in `group["kept"]` passed an earlier candidate and keep that
        mesh; every other face is read and audited again. A probe audits
        only the face that failed last and, if it passes, keeps the attempt
        for the whole group. `prefetched` holds faces an acceptance pass over
        the mesher's meshes already read.
        """
        attempt = group["attempts"].pop(0)
        algorithm, angle, linear_deflection, refine_surface = attempt
        status = mesher.GetStatusFlags()
        if patched:
            status &= ~int(IMeshData_Reused)  # The faces around a patch keep their meshes on purpose.
        group.update(attempt=attempt, status=status, feature=None)
        if not mesher.IsDone():
            group["failure"] = "OpenCascade did not complete triangulation"
            return False
        total_nodes, total_triangles = accepted
        kept, passed = group["kept"], []
        entries = [((solid_index, local_index), face, edges) for solid_index in group["solids"]
                   for local_index, (face, edges) in enumerate(faces[solid_index])]
        meshes = {solid_index: [] for solid_index in group["solids"]}
        read, instances, position, ahead, batch = {}, {}, 0, 0, 16
        try:
            # A face that failed an earlier attempt usually fails again, and its
            # audit alone proves the group fails. Check it before reading the
            # whole group, whose audit then reuses the result; refinement
            # rewrites meshes, so it takes the full audit.
            checked = {}
            checking = [key for key in ([] if refine_surface else [group["last"]] if probe else group["failed"])
                        if key not in kept]
            # Read them as the array passes read faces, or face by face where
            # those stop.
            prepared = _preview_accept_faces([(key, *faces[key[0]][key[1]]) for key in checking],
                                             [total_nodes, total_triangles], instances) if checking else {}
            for solid_index, local_index in checking:
                face, edges = faces[solid_index][local_index]
                known = prepared.get((solid_index, local_index))
                if known is not None:
                    if known.triangles is None:
                        known.points, known.normals, known.triangles = _preview_face_triangles(
                            face, known.poly, known.location, known.points, known.normals, edges, linear_deflection,
                            False, known.native, known.uv, projector((solid_index, local_index)))
                    checked[solid_index, local_index] = known
                    continue
                location = TopLoc_Location()
                poly = BRep_Tool.Triangulation_s(face, location)
                if poly is None or not poly.NbTriangles():
                    raise _PreviewMeshError("OpenCascade returned no surface triangles")
                points = _preview_face_points(poly, location)
                normals = _preview_face_normals(face, poly, location)
                checked[solid_index, local_index] = _PreviewFace(face, edges, poly, location, *_preview_face_triangles(
                    face, poly, location, points, normals, edges, linear_deflection,
                    projector=projector((solid_index, local_index))))
            if probe:
                group["attempts"].insert(0, attempt)
                return True
            # Array passes read only the faces neither kept nor checked.
            fresh = [entry for entry in entries if entry[0] not in kept and entry[0] not in checked]
            if prefetched:
                read = prefetched
                ahead = next((index for index, (key, _, _) in enumerate(fresh) if key not in read),
                             len(fresh))
            for (solid_index, local_index), face, edges in entries:
                known = kept.get((solid_index, local_index)) or checked.get((solid_index, local_index))
                if known is None:
                    if position == ahead and not refine_surface:
                        # Accept healthy faces in array passes; the loop keeps each
                        # face's order, size limits and errors. Batches grow, since
                        # a failing face, usually early, ends the whole attempt.
                        read = _preview_accept_faces(fresh[ahead:ahead + batch], [total_nodes, total_triangles],
                                                     instances)
                        ahead, batch = ahead + batch, batch * 4
                    position += 1
                    known = read.get((solid_index, local_index))
                if known is None:
                    location = TopLoc_Location()
                    poly = BRep_Tool.Triangulation_s(face, location)
                else:
                    poly = known.poly
                if poly is None or not poly.NbTriangles():
                    raise _PreviewMeshError("OpenCascade returned no surface triangles")
                if total_nodes + poly.NbNodes() > MAX_VERTICES or total_triangles + poly.NbTriangles() > MAX_TRIANGLES:
                    raise _PreviewSizeError(f"{MAX_TRIANGLES:,} triangles")
                if known is None:
                    points = _preview_face_points(poly, location)
                    known = _PreviewFace(face, edges, poly, location, points,
                                         _preview_face_normals(face, poly, location), None)
                if known.triangles is None:
                    known.points, known.normals, known.triangles = _preview_face_triangles(
                        face, poly, known.location, known.points, known.normals, edges, linear_deflection,
                        refine_surface, known.native, known.uv, projector((solid_index, local_index)))
                total_nodes += len(known.points)
                total_triangles += len(known.triangles)
                if total_nodes > MAX_VERTICES or total_triangles > MAX_TRIANGLES:
                    raise _PreviewSizeError(f"{MAX_TRIANGLES:,} triangles")
                meshes[solid_index].append(known)
                passed.append(((solid_index, local_index), known))
        except _PreviewMeshError as error:
            key = solid_index, local_index
            group["failure"] = f"part {solid_index + 1}, face {local_index + 1}: {error}"
            group["feature"] = feature_id("face", solid_index, local_index)
            group["failed"][key], group["last"] = None, key
            if contact := _flat_outline(face, solids[solid_index]):
                raise exhausted(group, contact) from error  # No setting meshes it, and one might never end.
            # Accepted faces keep their meshes unless a later remesh replaces them.
            kept.update(passed)
            # A prefetched first-pass read also holds other groups' faces.
            members = set(group["solids"])
            kept.update((other, face) for other, face in read.items()
                        if face.triangles is not None and other != key and other[0] in members)
            if error.refine_surface and not group["refinement_queued"]:
                # A highly sheared chart can make native surface refinement
                # manufacture hundreds of thousands of folded cells. Try one
                # coarse seed instead, with LAD's independent, bounded exact-
                # surface refinement and complete trim audit on every face.
                group["attempts"].insert(0, (algorithm, angle, linear_deflection, "every face"))
                group["refinement_queued"] = True
            elif not any(map(face.IsPartner, touching)) and _preview_edges_touch(face, linear_deflection, angle):
                # Triangulate it in NumPy, dividing edges whose chords cross.
                touching.append(face)
                group["attempts"].insert(0, attempt)
            elif group["tried"].get(key, group["base"]) != attempt:
                # The face kept a mesh from an earlier attempt; give it this one.
                group["attempts"].insert(0, attempt)
            if error.folded and not group["repair_queued"]:
                # Some faces fold at every native setting. Once the others are
                # spent, mesh the group as at first and refine what still folds.
                group["attempts"].append((*attempts[0][:3], "folded faces"))
                group["repair_queued"] = True
            return False
        for solid_index, chunks in meshes.items():
            result[solid_index] = chunks
        accepted[:] = total_nodes, total_triangles
        return True

    def exhausted(group, contact=None):
        contact = contact or next(filter(None, (_line_contact(solids[index]) for index in group["solids"])), None)
        algorithm, angle, linear_deflection, refine_surface = group["attempt"]
        diagnostic = {"stage": "preview_meshing", "geometryScope": "native_candidate",
                      "openCascadeMeshingStatus": group["status"],
                      "linearDeflectionMM": linear_deflection, "angularDeflectionRadians": angle,
                      "independentSurfaceRefinement": bool(refine_surface),
                      "meshingAlgorithm": "Watson" if algorithm == watson else
                      "Delabella" if algorithm == delabella else algorithm}
        if group["feature"] is not None:
            diagnostic["feature"] = group["feature"]
        return ModelError(_line_contact_message(contact) if contact else
                          f"OpenCascade could not produce a complete design preview ({group['failure']}).",
                          diagnostic=diagnostic)

    # A group's faces were meshed by its `base` attempt, except those that
    # `tried` maps to the attempt of a later patch. `last` is the face that
    # failed last, `kept` holds faces that passed with their current meshes
    # and `patches` the group's faces by native face once one fails.
    groups = [{"solids": solids_in_group, "attempts": list(attempts), "failed": {}, "refinement_queued": False,
               "repair_queued": False, "last": None, "kept": {}, "base": attempts[0], "tried": {}, "patches": None}
              for solids_in_group in _preview_solid_groups(solids, faces)]
    # One assembly-wide pass gives the native mesher every face at once, and
    # one acceptance pass reads all their meshes: no face has failed yet.
    natives = _preview_native_faces(solids, faces, [group["solids"] for group in groups])
    # BRepMesh would keep a mesh that the program or a STEP file left on them,
    # at whatever angle it was made. A face without a surface keeps its own.
    BRepTools.Clean_s(natives)
    mesher = mesh(natives, attempts[0])
    perforated = bool(mesher.planes)
    prefetched = _preview_accept_faces([((solid_index, local_index), face, edges) for group in groups
                                        for solid_index in group["solids"]
                                        for local_index, (face, edges) in enumerate(faces[solid_index])], [0, 0])
    pending = [group for group in groups if not candidate(group, mesher, prefetched=prefetched)]
    extruded = bool(pending and mesher.extrusions())
    for group in pending:
        if not any(faces[solid_index][local_index][0].IsPartner(other)
                   for other in mesher.delabella + mesher.structured for solid_index, local_index in group["failed"]):
            group["attempts"].remove((watson, *attempts[0][1:]))  # It would repeat the first mesh.
    while pending:
        for group in pending:
            if not group["attempts"]:
                raise exhausted(group)
        # Remesh only failed groups; groups at the same attempt share a pass.
        batches = {}
        for group in pending:
            batches.setdefault(group["attempts"][0], []).append(group)
        pending = []
        for attempt, members in batches.items():
            algorithm, angle, linear_deflection, refine_surface = attempt
            meshers, whole, patched, probed, failing = {}, [], [], [], []
            for group in members:
                # Surface refinement and a finer deflection reach every face.
                base = group["base"]
                if refine_surface or base[3] or linear_deflection != base[2] or group["last"] is None:
                    whole.append(group)
                    continue
                if group["patches"] is None:
                    group["patches"] = _PreviewPatches(group["solids"], faces)
                patches = group["patches"]
                patch = patches.around([patches.native[group["last"]]])
                if len(patch) == len(patches.faces):
                    whole.append(group)
                elif angle < base[1]:
                    probed.append((group, patch))
                else:
                    patched.append((group, sorted(patch), sorted(patches.around(patch) - patch)))
            if probed:
                # No face of a group may stay coarser than the attempt that
                # passes, so a finer angle remeshes the whole group. It usually
                # fails again on the face that failed, though: first mesh only
                # that face, with the edges its patch would give it. Its
                # neighbours keep their meshes without their polygons of the
                # face's edges, which BRepMesh therefore rediscretizes.
                for group, patch in probed:
                    patches, index = group["patches"], group["patches"].native[group["last"]]
                    BRepTools.Clean_s(patches.faces[index])
                    for other in patch - {index}:
                        location = TopLoc_Location()
                        poly = BRep_Tool.Triangulation_s(patches.faces[other], location)
                        for number, edge in patches.edges[other].items():
                            if poly is not None and index in patches.owners[number]:
                                BRepMesh_ShapeTool.NullifyEdge_s(edge, poly, location)
                    for key in (key for other in patch for key in patches.keys[other]):
                        group["kept"].pop(key, None)
                    for key in patches.keys[index]:
                        group["tried"][key] = attempt
                mesher = mesh(compound(group["patches"].faces[index] for group, patch in probed for index in patch),
                              attempt)
                for group, _ in probed:
                    (whole if candidate(group, mesher, True, probe=True) else failing).append(group)
            if patched:
                # Remesh a failed face with the faces sharing its edges, so that
                # the attempt rediscretizes every edge of the face. Each face
                # around that patch keeps its mesh, from which BRepMesh reads
                # the discretization of the edges it shares with the patch.
                BRepTools.Clean_s(compound(group["patches"].faces[index] for group, patch, _ in patched
                                           for index in patch))
                lent = [[BRep_Tool.Triangulation_s(group["patches"].faces[index], TopLoc_Location()) for index in ring]
                        for group, _, ring in patched]
                mesher = mesh(compound(group["patches"].faces[index] for group, patch, ring in patched
                                       for index in patch + ring), attempt)
                for (group, patch, ring), polys in zip(patched, lent):
                    patches = group["patches"]
                    # Healing can amplify a lent edge; then the patch would
                    # leave a crack beside the face that lent it.
                    if (any(BRep_Tool.Triangulation_s(patches.faces[index], TopLoc_Location()) is not poly
                            for index, poly in zip(ring, polys)) or not patches.matched(patch)):
                        whole.append(group)
                        continue
                    for key in (key for index in patch for key in patches.keys[index]):
                        group["kept"].pop(key, None)
                        group["tried"][key] = attempt
                    meshers[id(group)] = mesher, True
            if whole:
                target = compound(solids[solid_index].wrapped for group in whole for solid_index in group["solids"])
                BRepTools.Clean_s(target)
                mesher = mesh(target, attempt)
                for group in whole:
                    group["kept"].clear()
                    group["tried"].clear()
                    group["base"] = attempt
                    meshers[id(group)] = mesher, False
            pending += failing + [group for group in members if id(group) in meshers
                                  and not candidate(group, *meshers[id(group)])]
        pending.sort(key=lambda group: group["solids"][0])
    return result


def _preview_cross(a, b):
    """np.cross of broadcast 3-vectors with its products and differences, without its axis handling."""
    import numpy as np
    return np.stack((a[..., 1] * b[..., 2] - a[..., 2] * b[..., 1],
                     a[..., 2] * b[..., 0] - a[..., 0] * b[..., 2],
                     a[..., 0] * b[..., 1] - a[..., 1] * b[..., 0]), axis=-1)


def _preview_shading_distance_score(excess):
    """The score of cells `excess` times as far from the surface as they may
    be: the cosine of as many times the angle that shading may be off by."""
    import numpy as np
    return np.cos(np.minimum(excess * math.acos(PREVIEW_SHADING_NORMAL_DOT), math.pi))


def _preview_shading_scores(corners, normals, samples, tolerance):
    """How well each cell shows its surface at exact samples at its center
    and its sides, and which of its sides stray from the surface.

    A score is the cosine between the shaded and the exact normal, compared
    at projected XYZ positions, accounting for nonuniform UV spacing, or
    less at a side further than the tolerance from the surface.
    """
    import numpy as np
    first, second = corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0]
    plane = _preview_cross(first, second)
    area_squared = np.einsum("ni,ni->n", plane, plane)[:, None]
    offset = samples[..., :3] - corners[:, None, 0]
    # Barycentric weights of each sample's projection onto its cell's plane,
    # (offset x second).plane and (first x offset).plane over the plane's
    # squared area, expanded by the Binet-Cauchy identity into dot products.
    along_first, along_second = np.einsum("nsi,ni->ns", offset, first), np.einsum("nsi,ni->ns", offset, second)
    first_first = np.einsum("ni,ni->n", first, first)[:, None]
    first_second = np.einsum("ni,ni->n", first, second)[:, None]
    second_second = np.einsum("ni,ni->n", second, second)[:, None]
    w1 = (along_first * second_second - along_second * first_second) / area_squared
    w2 = (along_second * first_first - along_first * first_second) / area_squared
    weights = np.stack((1 - w1 - w2, w1, w2), axis=-1)
    # A curved edge may project just outside the flat cell. Ignore samples
    # that leave it substantially, especially on sheared or singular charts.
    within_cell = weights.min(axis=-1) >= -0.1
    weights = np.maximum(weights, 0)
    blend = weights @ normals
    length = np.linalg.norm(blend, axis=-1)
    valid = within_cell & np.isfinite(length) & (length > 1e-12)
    dot = np.einsum("nsi,nsi->ns", blend, samples[..., 3:])
    scores = np.divide(dot, length, out=np.ones_like(dot), where=valid)
    # A sample at the middle of a side's parameters may lie beside the
    # chord, so measure from the chord along the surface's normal.
    chords, beside = corners[:, [1, 2, 0]] - corners, samples[:, 1:, :3] - corners
    along = np.einsum("nsi,nsi->ns", beside, chords) / np.einsum("nsi,nsi->ns", chords, chords)
    distances = np.abs(np.einsum("nsi,nsi->ns", beside - along[..., None] * chords, samples[:, 1:, 3:]))
    centers = np.abs(np.einsum("ni,ni->n", offset[:, 0], plane)) / np.sqrt(area_squared[:, 0])
    # A cell's center nears the surface as its sides do. Sides that already
    # follow the surface closely cannot bring it nearer: a chord of the
    # face's outline, which never splits, may hold it off.
    limits = np.where(within_cell[:, 0] & (centers > tolerance), tolerance / 4, tolerance)
    excess = distances / limits[:, None]
    strays = within_cell[:, 1:] & (excess > 1)
    if strays.any():
        scores[:, 1:][strays] = np.minimum(scores[:, 1:][strays], _preview_shading_distance_score(excess[strays]))
    return scores, strays


def _preview_shading_project_midpoint(surface, parameters, position, tolerance):
    """Find the chord midpoint's nearest surface point on this local patch."""
    from OCP.GeomAPI import GeomAPI_ProjectPointOnSurf
    from OCP.gp import gp_Pnt
    u_min, u_max, v_min, v_max = surface.Bounds()
    low = parameters.min(axis=0)
    high = parameters.max(axis=0)
    try:
        projection = GeomAPI_ProjectPointOnSurf(
            gp_Pnt(*position), surface, max(u_min, low[0]), min(u_max, high[0]),
            max(v_min, low[1]), min(v_max, high[1]), 1e-7)
        if projection.NbPoints() and projection.LowerDistance() <= tolerance:
            return projection.LowerDistanceParameters()
    except Exception:
        pass  # This optional split needs a solution on the local surface.
    return None


def _preview_split_cells(cells, pairs, first):
    """_preview_split_triangle for many cells, numbering sorted pairs' midpoints from first.

    Returns the children of all cells in order and each cell's child count.
    """
    import numpy as np
    codes = pairs[:, 0] * first + pairs[:, 1]
    order = np.argsort(codes)
    following = cells[:, [1, 2, 0]]
    sides = np.minimum(cells, following) * first + np.maximum(cells, following)
    found = order[np.minimum(np.searchsorted(codes, sides, sorter=order), len(order) - 1)]
    marked = codes[found] == sides
    count = marked.sum(axis=1)
    # Rotate each cell to start where _preview_split_triangle does, then take
    # its children from the rotated corners and their sides' midpoints.
    start = np.where(count == 1, marked.argmax(axis=1), np.where(count == 2, marked.argmin(axis=1) + 1, 0))
    rows = np.arange(len(cells))[:, None]
    rotation = (start[:, None] + np.arange(3)) % 3
    nodes = np.concatenate((cells[rows, rotation], (first + found)[rows, rotation]), axis=1)
    patterns = np.asarray((((0, 1, 2),) * 4,
                           ((0, 3, 2), (3, 1, 2)) + ((0, 1, 2),) * 2,
                           ((1, 4, 3), (0, 3, 2), (3, 4, 2), (0, 1, 2)),
                           ((0, 3, 5), (3, 1, 4), (5, 4, 2), (3, 4, 5))))
    children = nodes[rows[..., None], patterns[count]][np.arange(4) < count[:, None] + 1]
    return children, count + 1


def _preview_shading_split(xyz, normals, uv, cells, selected, owners, signs, faces, projected_parameters=None,
                           project=None, straying=frozenset()):
    """Retry folded children at physical midpoints and keep independent splits.

    `signs` and `faces` hold each cell's face orientation and face number.
    Faces split independently: a face whose children still fold after the
    retries, or that loses every edge it selected, keeps its cells, except
    that its `straying` edges still split wherever no child folds. Returns
    the nodes, normals and UVs with the kept splits' new nodes appended, the
    unsplit cells followed by the children, which cells were kept, each
    child's parent cell and each new node's face, or None if no split is
    kept; and the faces that kept their cells.
    """
    import numpy as np
    projected_parameters = dict(projected_parameters or {})
    splitting = {int(faces[owners[key][0]]) for key in selected}

    def split(selected):
        additions = np.asarray(list(selected.values()))
        candidate_xyz = np.concatenate((xyz, additions[:, :3]))
        candidate_normals = np.concatenate((normals, additions[:, 3:]))
        keys = np.asarray(list(selected))
        split_uv = uv[keys].mean(axis=1)
        for index, key in enumerate(selected):
            if key in projected_parameters:
                split_uv[index] = projected_parameters[key]
        candidate_uv = np.concatenate((uv, split_uv))
        affected = sorted({cell for key in selected for cell in owners[key]})
        children, sizes = _preview_split_cells(cells[affected], keys, len(xyz))
        return candidate_xyz, candidate_normals, candidate_uv, affected, children, np.repeat(affected, sizes)

    attempt = 0
    while selected:
        candidate_xyz, candidate_normals, candidate_uv, affected, children, parents = split(selected)
        new_corners, new_uv = candidate_xyz[children], candidate_uv[children]
        first, second = new_uv[:, 1] - new_uv[:, 0], new_uv[:, 2] - new_uv[:, 0]
        cross_uv = signs[parents] * (first[:, 0] * second[:, 1] - first[:, 1] * second[:, 0])
        plane = _preview_cross(new_corners[:, 1] - new_corners[:, 0], new_corners[:, 2] - new_corners[:, 0])
        outward = np.einsum("ni,ni->n", plane, candidate_normals[children].mean(axis=1))
        invalid = ~((cross_uv > 1e-16) & (outward > 1e-12))
        if not np.any(invalid):
            break
        attempt, rejected = attempt + 1, set(parents[invalid])
        if attempt > 2:
            folding = set(faces[parents[invalid]].tolist())
            selected = {key: sample for key, sample in selected.items() if faces[owners[key][0]] not in folding
                        or key in straying and rejected.isdisjoint(owners[key])}
            continue
        retry = {}
        for edge, sample in selected.items():
            if rejected.isdisjoint(owners[edge]):
                retry[edge] = sample
            elif project is not None and edge not in projected_parameters:
                # Thin neighboring cells may fold from a small sideways
                # displacement that was within the chord's distance tolerance.
                projected = project(edge, owners[edge])
                if projected is not None:
                    retry[edge], _, projected_parameters[edge] = projected
        selected = retry
    added_faces = faces[[owners[key][0] for key in selected]] if selected else None
    unchanged = splitting - set(np.unique(added_faces).tolist() if selected else ())
    if not selected:
        return None, unchanged
    keep = np.ones(len(cells), dtype=bool)
    keep[affected] = False
    return (candidate_xyz, candidate_normals, candidate_uv, np.concatenate((cells[keep], children)), keep, parents,
            added_faces), unchanged


def _preview_shading_select(keys, codes, adjacent, eligible, near, dots, squared, samples, nodes_left, project,
                            at_once=None):
    """Choose the edges failing shading cells split, in order of their worst score.

    Per failing cell and side: its sorted node pair, code and two cells,
    whether it is a usable edge off the native boundary, whether its sample
    is near its chord, and its squared length; per cell, its scores and
    samples at its center and sides. A cell's options are its eligible
    sides, at their sample if near the chord, else at their projection; it
    picks the first least by score, then by descending squared length, if
    that or its center scores below the threshold. Selection stops once
    nodes_left edges are selected.

    Before the cell listing the nodes_left-th distinct eligible edge, no
    cell can stop the selection, so the first `at_once` cells, by default
    all of those, select at once, running their projections in the same
    order; the rest select one by one. Returns the selected edges' samples,
    their two cells and their projected UV parameters, by node pair.
    """
    import numpy as np
    owners, selected, projected_parameters = {}, {}, {}
    if at_once is None:
        listed = np.flatnonzero(eligible)
        _, firsts = np.unique(codes.ravel()[listed], return_index=True)
        at_once = len(keys) if len(firsts) < nodes_left else listed[np.sort(firsts)[nodes_left - 1]] // 3
    options, option_dots = eligible[:at_once] & near[:at_once], dots[:at_once, 1:].copy()
    found = {}
    for row, offset in zip(*np.nonzero(eligible[:at_once] & ~near[:at_once])):
        # A UV midpoint can be displaced along the surface even when the
        # physical midpoint can move onto it within tolerance. Only search
        # the two incident cells' UV patch.
        projected = project(tuple(keys[row, offset].tolist()), adjacent[row, offset].tolist())
        if projected is not None:
            found[row, offset] = projected
            options[row, offset], option_dots[row, offset] = True, projected[1]
    lengths = -squared[:at_once]
    best, best_dots, best_lengths = np.zeros(at_once, dtype=np.int64), option_dots[:, 0], lengths[:, 0]
    for offset in (1, 2):
        better = options[:, offset] & (~options[:, :offset].any(axis=1) | (option_dots[:, offset] < best_dots) | (
            (option_dots[:, offset] == best_dots) & (lengths[:, offset] < best_lengths)))
        best = np.where(better, offset, best)
        best_dots = np.where(better, option_dots[:, offset], best_dots)
        best_lengths = np.where(better, lengths[:, offset], best_lengths)
    # A bad sample on a locked edge is not fixable by splitting the interior
    # unless there is also error at the center or a usable edge.
    chosen = np.flatnonzero(options.any(axis=1) & ((dots[:at_once, 0] < PREVIEW_SHADING_NORMAL_DOT)
                                                   | (best_dots < PREVIEW_SHADING_NORMAL_DOT)))
    offsets = best[chosen]
    for row, offset, key, pair in zip(chosen.tolist(), offsets.tolist(), map(tuple, keys[chosen, offsets].tolist()),
                                      adjacent[chosen, offsets].tolist()):
        owners[key] = pair
        if (row, offset) in found:
            selected[key], _, projected_parameters[key] = found[row, offset]
        else:
            selected[key] = samples[row, offset + 1]
    for cell_keys, neighbors, edge_eligible, edge_near, edge_dots, edge_squared, edge_samples in zip(
            keys[at_once:].tolist(), adjacent[at_once:].tolist(), eligible[at_once:].tolist(),
            near[at_once:].tolist(), dots[at_once:].tolist(), squared[at_once:].tolist(), samples[at_once:]):
        if len(selected) == nodes_left:
            break
        choices = []
        for offset in range(3):
            if not edge_eligible[offset]:
                continue
            key = tuple(cell_keys[offset])
            owners[key] = neighbors[offset]
            sample, dot, midpoint_uv = edge_samples[offset + 1], edge_dots[offset + 1], None
            if not edge_near[offset]:
                projected = project(key, owners[key])
                if projected is None:
                    continue
                sample, dot, midpoint_uv = projected
            choices.append((dot, -edge_squared[offset], key, sample, midpoint_uv))
        if not choices:
            continue
        dot, _, key, sample, midpoint_uv = min(choices, key=lambda choice: choice[:2])
        if min(edge_dots[0], dot) >= PREVIEW_SHADING_NORMAL_DOT:
            continue
        selected[key] = sample
        if midpoint_uv is not None:
            projected_parameters[key] = midpoint_uv
    return selected, owners, projected_parameters


def _preview_spline_arrays(surfaces):
    """Geom_BSplineSurfaces' non-periodic forms as arrays: for each, its
    homogeneous poles (u rows, v columns, x w, y w, z w, w), flat u and v
    knot sequences, and u and v degrees.

    Reading poles through Python costs native calls per pole. OpenCascade's
    binary geometry format writes all surfaces' in one native pass: a count
    line, then for each a type byte, rational and periodic flags, degrees as
    16-bit and counts as 32-bit integers, each pole's coordinates and, for
    rational surfaces, weight as doubles, then each knot and its
    multiplicity, little-endian. Raises ValueError if the layout is not the
    expected one.
    """
    import io
    import numpy as np
    from OCP.BinTools import BinTools_SurfaceSet
    written = BinTools_SurfaceSet()
    for surface in surfaces:
        if surface.IsUPeriodic() or surface.IsVPeriodic():
            surface = surface.Copy()
            if surface.IsUPeriodic():
                surface.SetUNotPeriodic()
            if surface.IsVPeriodic():
                surface.SetVNotPeriodic()
        written.Add(surface)
    stream = io.BytesIO()
    written.Write(stream)
    data = stream.getvalue()
    header = f"Surfaces {len(surfaces)}\n".encode()
    if not data.startswith(header):
        raise ValueError("unexpected surface header")
    position, result = len(header), []
    knot_records = np.dtype([("knot", "<f8"), ("multiplicity", "<i4")])
    for _ in surfaces:
        if data[position] != 9:  # The B-spline surface type.
            raise ValueError("unexpected surface record")
        rational = any(data[position + 1:position + 3])
        udegree, vdegree, rows, columns, ucount, vcount = struct.unpack_from("<HHiiii", data, position + 5)
        position += 25
        width = 4 if rational else 3
        values = np.frombuffer(data, "<f8", rows * columns * width, position).reshape(rows, columns, width)
        position += 8 * values.size
        knots = []
        for count in (ucount, vcount):
            records = np.frombuffer(data, knot_records, count, position)
            position += 12 * count
            knots.append(np.repeat(records["knot"], records["multiplicity"]))
        if (len(knots[0]) != rows + udegree + 1 or len(knots[1]) != columns + vdegree + 1
                or not udegree or not vdegree):
            raise ValueError("unexpected surface data")
        poles = np.empty((rows, columns, 4))
        poles[..., 3] = values[..., 3] if rational else 1.0
        poles[..., :3] = values[..., :3] * poles[..., 3:] if rational else values
        result.append((poles, knots[0], knots[1], udegree, vdegree))
    if position != len(data):
        raise ValueError("unexpected surface data")
    return result


def _preview_spline_local_basis(knots, degree, parameters, span=None):
    """The B-spline basis functions of `degree` nonzero at `parameters`, and
    their first derivatives.

    Returns each parameter's knot span, whose functions span - degree to
    span are nonzero there, and their values and derivatives as
    (degree + 1, parameters) arrays: the triangle of Piegl and Tiller's
    BasisFuns, one degree at a time for all parameters, and its last row of
    quotients for the derivatives. Spans are chosen as
    `_preview_spline_basis` chooses them, unless given as indices into
    `knots`. Knots of a single span give the Bernstein polynomials
    (`_preview_bernstein_basis`).
    """
    import numpy as np
    x = np.asarray(parameters, dtype=float)
    if span is None and len(knots) == 2 * degree + 2 and knots[degree + 1] > knots[degree]:
        return _preview_bernstein_basis(knots[degree], knots[degree + 1], degree, x)
    if span is None:
        span = np.clip(np.searchsorted(knots, x, side="right") - 1, degree, len(knots) - degree - 2)
    steps = np.arange(1, degree + 1)[:, None]
    # left[j - 1] and right[j - 1] are x's distances from knots span + 1 - j and span + j.
    left, right = x - knots[span + 1 - steps], knots[span + steps] - x
    values = np.ones((1, len(x)))
    for j in range(1, degree + 1):
        reach = left[j - 1::-1]
        quotients = values / (right[:j] + reach)
        values = np.zeros((j + 1, len(x)))
        values[:j] = right[:j] * quotients
        values[1:] += reach * quotients
    derivatives = np.zeros_like(values)
    derivatives[:-1] -= degree * quotients
    derivatives[1:] += degree * quotients
    return span, values, derivatives


def _preview_bernstein_basis(low, high, degree, x):
    """`_preview_spline_local_basis` for the single span [low, high]: the
    Bernstein polynomials of `degree` in (x - low) / (high - low) and their
    derivatives, (degree / width)(B[i - 1] - B[i]) of one degree less.

    Powers and binomial coefficients take a few array operations at any
    degree, where the recurrence's triangle takes a row per degree.
    """
    import numpy as np
    width = high - low
    t = (x - low) / width
    count = len(t)
    powers, complements = np.ones((degree + 1, count)), np.ones((degree + 1, count))
    if degree:
        np.cumprod(np.broadcast_to(t, (degree, count)), axis=0, out=powers[1:])
        np.cumprod(np.broadcast_to(1 - t, (degree, count)), axis=0, out=complements[1:])
    binomials = np.asarray([math.comb(degree, i) for i in range(degree + 1)], dtype=float)
    values = binomials[:, None] * powers * complements[::-1]
    lower = np.asarray([math.comb(degree - 1, i) for i in range(degree)], dtype=float)[:, None] * (
        powers[:-1] * complements[-2::-1])
    derivatives = np.zeros((degree + 1, count))
    derivatives[1:] += lower
    derivatives[:-1] -= lower
    derivatives *= degree / width
    return np.full(count, degree), values, derivatives


def _preview_spline_normals(point, along_u, along_v, rational):
    """Positions and natural normals, the cross products of the u and v
    derivatives, from homogeneous positions and derivatives."""
    import numpy as np
    if not rational:
        return point[:, :3], _preview_cross(along_u[:, :3], along_v[:, :3])
    weight = point[:, 3:]
    with np.errstate(invalid="ignore", divide="ignore"):
        position = point[:, :3] / weight
        along_u = (along_u[:, :3] - along_u[:, 3:] * position) / weight
        along_v = (along_v[:, :3] - along_v[:, 3:] * position) / weight
    return position, _preview_cross(along_u, along_v)


class _PreviewSplineSampler:
    """A B-spline surface's arrays for evaluating its positions and normals
    at scattered parameters in NumPy (`_preview_spline_samples`).

    OpenCascade evaluates one parameter pair per native call. A periodic
    surface's parameters wrap into the period its non-periodic form spans,
    as OpenCascade normalizes them. Values agree with OpenCascade's to
    rounding.
    """
    __slots__ = ("poles", "rows", "columns", "uknots", "vknots", "udegree", "vdegree", "periods", "rational",
                 "terms", "dense", "matrix")

    def __init__(self, surface, arrays):
        poles, self.uknots, self.vknots, self.udegree, self.vdegree = arrays
        self.rows, self.columns = poles.shape[:2]
        self.poles = poles.reshape(-1, 4)
        self.rational = surface.IsURational() or surface.IsVRational()
        self.periods = tuple((knots[degree], knots[-degree - 1]) if periodic else None
                             for knots, degree, periodic in ((self.uknots, self.udegree, surface.IsUPeriodic()),
                                                             (self.vknots, self.vdegree, surface.IsVPeriodic())))
        # Products of dense basis rows with every pole take fewer operations
        # per parameter than sums over each parameter's patch of poles,
        # unless the surface has many poles for its degrees or the rows
        # many columns.
        self.terms = (self.udegree + 1) * (self.vdegree + 1)
        self.dense = (self.rows * self.columns < 25 * self.terms - 200
                      and max(self.rows, self.columns) <= PREVIEW_SPLINE_DENSE_POLES)
        self.matrix = None

    def __call__(self, parameters):
        import numpy as np
        return _preview_spline_samples([self], np.zeros(len(parameters), dtype=np.int64), parameters)

    def wrapped(self, parameters):
        """u and v parameters, a periodic direction's wrapped into its period."""
        import numpy as np
        result = []
        for values, period in zip(parameters.T, self.periods):
            if period is not None:
                low, high = period
                outside = (values < low) | (values > high)
                if outside.any():
                    values = np.where(outside, low + np.mod(values - low, high - low), values)
            result.append(values)
        return result

    def dense_samples(self, parameters):
        """`_preview_spline_samples` for this surface: dense basis rows along
        the direction with more poles times every pole, then each
        parameter's few columns along the other, in blocks of parameters."""
        import numpy as np
        u, v = self.wrapped(parameters)
        bases = (_preview_spline_local_basis(self.uknots, self.udegree, u),
                 _preview_spline_local_basis(self.vknots, self.vdegree, v))
        along = 0 if self.rows >= self.columns else 1  # The dense direction.
        degrees, counts = (self.udegree, self.vdegree), (self.rows, self.columns)
        if self.matrix is None:
            poles = self.poles.reshape(self.rows, self.columns, 4)
            self.matrix = (poles if along == 0 else poles.transpose(1, 0, 2)).reshape(counts[along], -1).copy()
        (span, values, derivatives), (other_span, other_values, other_derivatives) = bases[along], bases[1 - along]
        degree, other_degree, other_count = degrees[along], degrees[1 - along], counts[1 - along]
        point, along_dense, along_other = (np.empty((len(u), 4)) for _ in range(3))
        block = max(64, (1 << 20) // (counts[along] + 4 * other_count))
        for start in range(0, len(u), block):
            stop = min(len(u), start + block)
            rows = np.arange(stop - start)[:, None]
            dense = np.zeros((2 * (stop - start), counts[along]))
            columns = span[start:stop, None] - degree + np.arange(degree + 1)
            dense[rows, columns] = values[:, start:stop].T
            dense[stop - start + rows, columns] = derivatives[:, start:stop].T
            product = (dense @ self.matrix).reshape(2, stop - start, other_count, 4)
            patch = product[:, rows, other_span[start:stop, None] - other_degree + np.arange(other_degree + 1)]
            point[start:stop] = np.einsum("jn,njc->nc", other_values[:, start:stop], patch[0])
            along_other[start:stop] = np.einsum("jn,njc->nc", other_derivatives[:, start:stop], patch[0])
            along_dense[start:stop] = np.einsum("jn,njc->nc", other_values[:, start:stop], patch[1])
        along_u, along_v = (along_dense, along_other) if along == 0 else (along_other, along_dense)
        return _preview_spline_normals(point, along_u, along_v, self.rational)


def _preview_spline_patch_samples(group, parameters):
    """`_preview_spline_samples` for samplers of one degree pair: each
    parameter's nonzero basis functions and derivatives
    (`_preview_spline_local_basis`) weight its patch of homogeneous poles,
    one pole offset at a time for every parameter of every surface.
    `group` lists (sampler, number of parameters), in the order of
    `parameters`."""
    import numpy as np
    p, q = group[0][0].udegree, group[0][0].vdegree
    count = len(parameters)
    if len(group) == 1:
        sampler = group[0][0]
        u, v = sampler.wrapped(parameters)
        poles, uknots, vknots, columns = sampler.poles, sampler.uknots, sampler.vknots, sampler.columns
        uspan, ubasis, uderivatives = _preview_spline_local_basis(uknots, p, u)
        vspan, vbasis, vderivatives = _preview_spline_local_basis(vknots, q, v)
        first = (uspan - p) * columns + (vspan - q)
        rational = sampler.rational
    else:
        # Every surface's knots and poles in one array each; spans index them.
        u, v, uspan, vspan, offsets = (np.empty(count), np.empty(count), np.empty(count, dtype=np.int64),
                                       np.empty(count, dtype=np.int64), [0, 0, 0])
        first, columns, start = np.empty(count, dtype=np.int64), np.empty(count, dtype=np.int64), 0
        single = ([], [])  # Each direction's rows on a single span, as (start, stop, low, high).
        for sampler, size in group:
            stop = start + size
            u[start:stop], v[start:stop] = sampler.wrapped(parameters[start:stop])
            for spans, knots, degree in zip(single, (sampler.uknots, sampler.vknots), (p, q)):
                if len(knots) == 2 * degree + 2 and knots[degree + 1] > knots[degree]:
                    spans.append((start, stop, knots[degree], knots[degree + 1]))
            for target, values, knots, degree, offset in ((uspan, u, sampler.uknots, p, offsets[0]),
                                                          (vspan, v, sampler.vknots, q, offsets[1])):
                target[start:stop] = offset + np.clip(np.searchsorted(knots, values[start:stop], side="right") - 1,
                                                      degree, len(knots) - degree - 2)
            first[start:stop] = (offsets[2] + (uspan[start:stop] - offsets[0] - p) * sampler.columns
                                 + (vspan[start:stop] - offsets[1] - q))
            columns[start:stop] = sampler.columns
            offsets = [offsets[0] + len(sampler.uknots), offsets[1] + len(sampler.vknots),
                       offsets[2] + len(sampler.poles)]
            start = stop
        uknots = np.concatenate([sampler.uknots for sampler, _ in group])
        vknots = np.concatenate([sampler.vknots for sampler, _ in group])
        poles = np.concatenate([sampler.poles for sampler, _ in group])
        _, ubasis, uderivatives = _preview_spline_local_basis(uknots, p, u, uspan)
        _, vbasis, vderivatives = _preview_spline_local_basis(vknots, q, v, vspan)
        # Single spans take the Bernstein polynomials, as a surface evaluated
        # alone does.
        for spans, degree, x, values, derivatives in zip(single, (p, q), (u, v), (ubasis, vbasis),
                                                          (uderivatives, vderivatives)):
            if spans:
                sizes = [stop - start for start, stop, _, _ in spans]
                rows = np.concatenate([np.arange(start, stop) for start, stop, _, _ in spans])
                _, values[:, rows], derivatives[:, rows] = _preview_bernstein_basis(
                    np.repeat([low for *_, low, _ in spans], sizes), np.repeat([high for *_, high in spans], sizes),
                    degree, x[rows])
        rational = any(sampler.rational for sampler, _ in group)
    point, along_u, along_v = np.zeros((count, 4)), np.zeros((count, 4)), np.zeros((count, 4))
    for i in range(p + 1):
        row, row_v = np.zeros((count, 4)), np.zeros((count, 4))
        for j in range(q + 1):
            patch = poles.take(first + (i * columns + j), axis=0)
            row += vbasis[j, :, None] * patch
            row_v += vderivatives[j, :, None] * patch
        point += ubasis[i, :, None] * row
        along_u += uderivatives[i, :, None] * row
        along_v += ubasis[i, :, None] * row_v
    return _preview_spline_normals(point, along_u, along_v, rational)


def _preview_spline_samples(samplers, which, parameters):
    """Positions and natural normals, the cross products of the u and v
    derivatives, at rows of UV parameters, row r on samplers[which[r]].

    A surface whose sampler prefers dense products takes `dense_samples`
    where its rows' patch sums would cost more than a dense call's fixed
    cost: over 10,000 rows times its patch's terms beyond 20. The other
    rows take `_preview_spline_patch_samples` together, by degrees. Each
    row's values depend on its surface, parameters and row count alone.
    """
    import numpy as np
    if len(samplers) == 1:
        sampler = samplers[0]
        if sampler.dense and len(parameters) * (sampler.terms - 20) > 10_000:
            return sampler.dense_samples(parameters)
        return _preview_spline_patch_samples([(sampler, len(parameters))], parameters)
    positions, normals = np.empty((len(parameters), 3)), np.empty((len(parameters), 3))
    order = np.argsort(which, kind="stable")
    ends = np.flatnonzero(np.diff(which[order])).tolist()
    patches = {}
    for start, stop in zip([0, *(end + 1 for end in ends)], [*(end + 1 for end in ends), len(order)]):
        sampler, rows = samplers[which[order[start]]], order[start:stop]
        if sampler.dense and len(rows) * (sampler.terms - 20) > 10_000:
            positions[rows], normals[rows] = sampler.dense_samples(parameters[rows])
        else:
            patches.setdefault((sampler.udegree, sampler.vdegree), []).append((sampler, rows))
    for group in patches.values():
        rows = np.concatenate([rows for _, rows in group])
        positions[rows], normals[rows] = _preview_spline_patch_samples(
            [(sampler, len(rows)) for sampler, rows in group], parameters[rows])
    return positions, normals


def _preview_spline_samplers(adaptors):
    """A `_PreviewSplineSampler` for each adaptor's B-spline or Bezier
    surface, in the adaptor's coordinates, or None for another type."""
    from OCP.GeomAbs import GeomAbs_SurfaceType
    from OCP.GeomConvert import GeomConvert
    surfaces = []
    for adaptor in adaptors:
        kind = adaptor.GetType()
        if kind == GeomAbs_SurfaceType.GeomAbs_BSplineSurface:
            surfaces.append(adaptor.BSpline())
        elif kind == GeomAbs_SurfaceType.GeomAbs_BezierSurface:
            surfaces.append(GeomConvert.SurfaceToBSplineSurface_s(adaptor.Bezier()))
        else:
            surfaces.append(None)
    present = [surface for surface in surfaces if surface is not None]
    try:
        arrays = iter(_preview_spline_arrays(present) if present else ())
    except ValueError:
        return [None] * len(surfaces)  # OpenCascade evaluates them instead.
    return [None if surface is None else _PreviewSplineSampler(surface, next(arrays)) for surface in surfaces]


@cache
def _preview_sample_slots():
    """Scratch native points and vectors that `_preview_surface_samples`
    evaluates blocks of samples into."""
    from OCP.gp import gp_Pnt, gp_Vec
    return [gp_Pnt() for _ in range(1024)], [gp_Vec() for _ in range(1024)]


def _preview_surface_samples(sample, parameters):
    """sample(u, v, point, vector) at each row of UV parameters in order, as
    rows of the point, the vector and its magnitude; NaN where it raises.

    Samples are evaluated a block at a time into distinct scratch points and
    vectors, which are read back together; evaluation resumes after a sample
    that raises.
    """
    import numpy as np
    from OCP.gp import gp_Pnt, gp_Vec
    points, vectors = _preview_sample_slots()
    values = np.full((len(parameters), 7), math.nan)
    us, vs = parameters[:, 0].tolist(), parameters[:, 1].tolist()
    start = 0
    while start < len(values):
        stop = min(len(values), start + len(points))
        remaining = iter(us[start:stop])
        try:
            for _ in map(sample, remaining, vs[start:stop], points, vectors):
                pass
            done = stop - start
        except Exception:
            done = stop - start - length_hint(remaining) - 1
            stop = start + done + 1
        values[start:start + done, :3] = np.fromiter(chain.from_iterable(map(gp_Pnt.Coord, points[:done])),
                                                     dtype=float, count=3 * done).reshape(-1, 3)
        values[start:start + done, 3:6] = np.fromiter(chain.from_iterable(map(gp_Vec.Coord, vectors[:done])),
                                                      dtype=float, count=3 * done).reshape(-1, 3)
        values[start:start + done, 6] = np.fromiter(map(gp_Vec.Magnitude, vectors[:done]), dtype=float, count=done)
        start = stop
    return values


def _refine_preview_shading_faces(chunks, tolerance, samples_left, nodes_left, projections_left):
    """Improve accepted faces' display meshes without touching their native polygons.

    The faces' nodes and cells are numbered together, faces in the order
    given, so that each pass measures, samples, scores and splits the cells
    of every face at once; only exact evaluation, projection and trim
    polygons are per face. Earlier faces take the budgets first: each pass
    evaluates new samples and selects edges in face order. A face stops
    refining once a pass finds nothing to improve or its splits fold, and
    all stop once a budget is spent. Returns the faces, refined or as
    given, and the samples and projections used.
    """
    import numpy as np
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.BRepGProp import BRepGProp_Face
    from OCP.TopAbs import TopAbs_Orientation

    count = len(chunks)
    reversed_face = TopAbs_Orientation.TopAbs_REVERSED
    signs = np.array([-1 if chunk.face.Orientation() == reversed_face else 1 for chunk in chunks])
    sizes = np.fromiter((len(chunk.points) for chunk in chunks), dtype=np.int64, count=count)
    cell_counts = np.fromiter((len(chunk.triangles) for chunk in chunks), dtype=np.int64, count=count)
    offsets = np.concatenate(([0], np.cumsum(sizes)))
    xyz = np.concatenate([chunk.points for chunk in chunks])
    exact = np.concatenate([chunk.normals for chunk in chunks])
    cells = np.concatenate([chunk.triangles for chunk in chunks]) + np.repeat(offsets[:-1], cell_counts)[:, None]
    node_faces = np.repeat(np.arange(count), sizes)
    cell_faces = np.repeat(np.arange(count), cell_counts)
    # Node pairs and cells are coded as integers. Refinement adds at most
    # nodes_left nodes, and every cell's code lies above every pair's.
    base = len(xyz) + nodes_left
    uv = None
    sample_codes, sample_values = np.empty(0, dtype=np.int64), np.empty((0, 6))
    boundary_codes, boundaries = np.empty(0, dtype=np.int64), set()
    projections, surfaces, samplers, exact_surfaces = {}, {}, {}, {}
    candidate_limit = samples_left // 4

    def unit(values):
        """Rows of positions and unit normals from rows of positions, normal
        vectors and their lengths; NaN where a normal is undefined."""
        # A singular or unavailable sample cannot justify a split.
        length = values[:, 6:]
        defined = ((length > 1e-12) & np.isfinite(length))[:, 0]
        if defined.all():
            result = np.empty((len(values), 6))
            result[:, :3] = values[:, :3]
            result[:, 3:] = values[:, 3:6] / length
            return result
        result = np.full((len(values), 6), math.nan)
        result[defined, :3] = values[defined, :3]
        result[defined, 3:] = values[defined, 3:6] / length[defined]
        return result

    def native(index, parameters):
        """BRepGProp_Face's positions and normal vectors on face `index`."""
        if index not in surfaces:
            surfaces[index] = BRepGProp_Face(chunks[index].face)
        return _preview_surface_samples(surfaces[index].Normal, parameters)

    def evaluate(indices, parameters):
        """Exact positions and unit normals on faces `indices` at rows of UV
        parameters, NaN where undefined.

        NumPy evaluates B-spline and Bezier faces' parameters together
        (`_preview_spline_samples`), with BRepGProp_Face's normal: the
        derivatives' cross product, located and reversed with the face.
        """
        values = np.empty((len(parameters), 7))
        faces = [int(indices[0])] if count == 1 else np.unique(indices).tolist()
        missing = [index for index in faces if index not in samplers]
        if missing:
            samplers.update(zip(missing, _preview_spline_samplers(
                [BRepAdaptor_Surface(chunks[index].face, False) for index in missing])))
        spline = np.fromiter((samplers[index] is not None for index in faces), dtype=bool, count=len(faces))
        numbered = np.zeros(len(indices), dtype=np.int64) if count == 1 else np.searchsorted(faces, indices)
        rows = np.flatnonzero(spline[numbered])
        if len(rows):
            listed = [samplers[index] for index in faces]
            values[rows, :3], values[rows, 3:6] = _preview_spline_samples(listed, numbered[rows], parameters[rows])
            values[rows, 3:6] *= signs[indices[rows], None]
            values[rows, 6] = np.sqrt(np.einsum("ni,ni->n", values[rows, 3:6], values[rows, 3:6]))
        for index in np.asarray(faces)[~spline].tolist():
            rows = np.flatnonzero(indices == index)
            values[rows] = native(index, parameters[rows])
        return unit(values)

    def probe(codes, midpoints, faces):
        """Exact samples at coded node tuples' UV midpoints on their `faces`,
        in request order.

        New tuples are evaluated in order of first request until the sample
        budget is spent; later new ones are unavailable (NaN).
        """
        nonlocal sample_codes, sample_values
        keys, first, inverse = np.unique(codes, return_index=True, return_inverse=True)
        found = np.searchsorted(sample_codes, keys)
        known = found < len(sample_codes)
        known[known] = sample_codes[found[known]] == keys[known]
        values = np.full((len(keys), 6), math.nan)
        values[known] = sample_values[found[known]]
        new = np.flatnonzero(~known)
        new = new[np.argsort(first[new])][:max(0, samples_left - len(sample_codes))]
        if len(new):
            values[new] = evaluate(faces[first[new]], midpoints[first[new]])
        # Merge the new tuples, in key order, into the sorted samples.
        new.sort()
        at = np.searchsorted(sample_codes, keys[new])
        sample_codes = np.insert(sample_codes, at, keys[new])
        sample_values = np.insert(sample_values, at, values[new], axis=0)
        return values[inverse]

    def project(key, adjacent):
        if key not in projections and len(projections) < projections_left:
            index = int(node_faces[key[0]])
            if index not in exact_surfaces:
                exact_surfaces[index] = BRep_Tool.Surface_s(chunks[index].face)
            parameters = uv[cells[adjacent]].reshape(-1, 2)
            start, end = key
            chord = xyz[end] - xyz[start]
            midpoint = (xyz[start] + xyz[end]) / 2
            # A chord that strays from the surface has to move further, but
            # by less than to its ends.
            result = _preview_shading_project_midpoint(exact_surfaces[index], parameters, midpoint,
                                                       max(tolerance, np.linalg.norm(chord) / 2))
            projections[key] = None
            if result is not None:
                # A single sample evaluates faster natively.
                sample = unit(native(index, np.asarray([result])))[0]
                fraction = np.dot(sample[:3] - xyz[start], chord) / np.dot(chord, chord)
                if np.all(np.isfinite(sample)) and 0.1 <= fraction <= 0.9:
                    blend = (1 - fraction) * exact[start] + fraction * exact[end]
                    length = np.linalg.norm(blend)
                    if length > 1e-12:
                        dot = float(np.dot(blend, sample[3:]) / length)
                        distance = math.dist(sample[:3], midpoint)
                        if distance > tolerance:
                            dot = min(dot, float(_preview_shading_distance_score(distance / tolerance)))
                        projections[key] = sample, dot, result
        return projections.get(key)

    def measure(cells):
        """Per cell: squared side lengths, the longest, whether its size and
        shape merit sampling, and its sides' sorted node pairs and codes."""
        corners = xyz[cells]
        sides = corners[:, [1, 2, 0]] - corners
        side_squared = np.einsum("nsi,nsi->ns", sides, sides)
        longest = side_squared.max(axis=1)
        plane = _preview_cross(sides[:, 0], -sides[:, 2])
        area_squared = np.einsum("ni,ni->n", plane, plane)
        # Skip kernel-sized slivers and cells whose chords are already small
        # compared to the preview's positional tolerance.
        suitable = (longest >= tolerance ** 2) & (area_squared > longest * GEOMETRY_TOLERANCE_MM ** 2)
        following = cells[:, [1, 2, 0]]
        edge_keys = np.stack((np.minimum(cells, following), np.maximum(cells, following)), axis=-1)
        return [side_squared, longest, suitable, edge_keys, edge_keys[..., 0] * base + edge_keys[..., 1]]

    def wound(cells, faces):
        """Whether each cell winds with its face in parameter space."""
        parameters = uv[cells]
        first, second = parameters[:, 1] - parameters[:, 0], parameters[:, 2] - parameters[:, 0]
        return signs[faces] * (first[:, 0] * second[:, 1] - first[:, 1] * second[:, 0]) > 1e-16

    def rate(cells, edge_keys, edge_codes, faces):
        """Each cell's samples, and its scores and straying sides at them."""
        # Request each cell's sorted nodes, then its three edges. Midpoints
        # add the sorted nodes' UVs in order and divide once, as NumPy's
        # mean does. Scored cells request only known samples, so the unknown
        # ones keep their order of first request.
        nodes = np.sort(cells, axis=1)
        codes = np.column_stack((((nodes[:, 0] + 1) * base + nodes[:, 1]) * base + nodes[:, 2], edge_codes))
        midpoints = np.concatenate(
            (((uv[nodes[:, 0]] + uv[nodes[:, 1]]) + uv[nodes[:, 2]])[:, None] / 3,
             (uv[edge_keys[..., 0]] + uv[edge_keys[..., 1]]) / 2), axis=1)
        values = probe(codes.ravel(), midpoints.reshape(-1, 2), np.repeat(faces, 4)).reshape(len(cells), 4, 6)
        return values, *_preview_shading_scores(xyz[cells], exact[cells], values, tolerance)

    def read_boundaries(faces):
        """List the node pairs of the native trim polygons of `faces`."""
        nonlocal boundary_codes
        for index in faces:
            if index not in boundaries:
                boundaries.add(index)
                chunk, offset = chunks[index], offsets[index]
                trims = _preview_boundary_edges(chunk.edges, chunk.poly, chunk.location)
                boundary_codes = np.concatenate((boundary_codes, np.fromiter(
                    ((first + offset) * base + second + offset for first, second in trims),
                    dtype=np.int64, count=len(trims))))
        boundary_codes.sort()

    def neighbors(rows):
        """Per side of cells `rows`: whether two cells share it, and which."""
        # Every cell sharing a cell's edge also shares its nodes; list those
        # cells by edge in ascending order.
        codes, touched = edge_codes[rows], np.zeros(len(xyz), dtype=bool)
        touched[cells[rows]] = True
        nearby = np.flatnonzero(touched[cells].any(axis=1))
        order = np.argsort(edge_codes[nearby].ravel(), kind="stable")
        owner_codes, owner_cells = edge_codes[nearby].ravel()[order], nearby[order // 3]
        start = np.searchsorted(owner_codes, codes)
        shared = np.searchsorted(owner_codes, codes, side="right") - start == 2
        return shared, owner_cells[np.stack((start, np.where(shared, start + 1, start)), axis=-1)]

    def turn(rows):
        """Join the other two corners of the pairs of cells whose shared chord
        strays from the surface, where that shows the surface better.

        On a sheared chart, cells that are compact in parameter space can
        reach far around a curved wall: a fan of nearly parallel chords, all
        of which stray. Splitting one folds the cells between it and the
        next. `rows` are the cells with a straying side. Returns whether any
        pair changed; it takes the place of the cells it replaces.
        """
        read_boundaries(np.unique(cell_faces[rows]).tolist())
        shared, adjacent = neighbors(rows)
        usable = (strays[rows] & shared & (suitable[adjacent] & scored[adjacent]).all(axis=-1)
                  & ~_preview_sorted_isin(edge_codes[rows].ravel(), boundary_codes).reshape(-1, 3))
        codes, unique = np.unique(edge_codes[rows][usable], return_index=True)
        pairs = adjacent[usable][unique]
        # Each pair's cells are (a, b, c) and (b, a, d), and become (c, a, d) and (c, d, b).
        sides = np.argmax(edge_codes[pairs] == codes[:, None, None], axis=2)
        a, b, c = cells[pairs[:, :1], (sides[:, :1] + np.arange(3)) % 3].T
        d = cells[pairs[:, 1], (sides[:, 1] + 2) % 3]
        new_codes = np.minimum(c, d) * base + np.maximum(c, d)
        keep = np.flatnonzero((cells[pairs[:, 1], sides[:, 1]] == b) & (c != d) & ~np.isin(new_codes, edge_codes))
        a, b, c, d, pairs, sides, new_codes = (values[keep] for values in (a, b, c, d, pairs, sides, new_codes))
        made = np.stack((c, a, d, c, d, b), axis=1).reshape(-1, 3)
        made_faces = np.repeat(cell_faces[pairs[:, 0]], 2)
        made_measured = measure(made)
        made_measured[2] &= wound(made, made_faces) & (_preview_cell_orientation(xyz, exact, made)[0] > 0)
        keep = np.flatnonzero(made_measured[2].reshape(-1, 2).all(axis=1))
        if not len(keep):
            return False
        chosen = (2 * keep[:, None] + np.arange(2)).ravel()
        made, made_faces, made_measured = made[chosen], made_faces[chosen], [values[chosen] for values in made_measured]
        pairs, sides, new_codes = pairs[keep], sides[keep], new_codes[keep]
        made_samples, made_scores, made_strays = rate(made, *made_measured[3:], made_faces)
        # The chord's and both centers' worst score, as the pair's other sides stay.
        before = np.minimum(scores[pairs, 0], scores[pairs, 1 + sides]).min(axis=1)
        side = 1 + np.argmax(made_measured[4] == np.repeat(new_codes, 2)[:, None], axis=1)
        after = np.minimum(made_scores[:, 0], made_scores[np.arange(len(made)), side]).reshape(-1, 2).min(axis=1)
        better = np.isfinite(made_samples).all(axis=(1, 2)).reshape(-1, 2).all(axis=1) & (after > before + 1e-9)
        # The worst first; a cell changes once, and an edge joins two cells.
        changed, taken = [], set()
        for index in np.flatnonzero(better)[np.argsort(before[better], kind="stable")].tolist():
            uses = {*pairs[index].tolist(), -1 - int(new_codes[index])}
            if taken.isdisjoint(uses):
                taken |= uses
                changed.append(index)
        if not changed:
            return False
        target, source = pairs[changed].ravel(), (2 * np.asarray(changed)[:, None] + np.arange(2)).ravel()
        cells[target], samples[target] = made[source], made_samples[source]
        scores[target], strays[target] = made_scores[source], made_strays[source]
        for values, made_values in zip(measured, made_measured):
            values[target] = made_values[source]
        turned.update(cell_faces[target].tolist())
        return True

    # Per-cell values, which depend only on each cell's own nodes. A pass
    # keeps every cell it does not split, so later passes measure only the
    # children, and sample and score only candidates not scored before: the
    # samples a cell requests are all known once it is scored, unless the
    # budget ran out, which ends refinement. Each cell's values are computed
    # alone, so they do not depend on the other cells measured with it.
    measured = measure(cells)
    active = np.zeros(count, dtype=bool)  # Faces still refining.
    active[cell_faces[measured[2]]] = True
    if not active.any():
        return chunks, 0, 0
    # Only faces with a cell to sample need their parameters.
    uv = np.concatenate([
        np.full((len(chunk.points), 2), math.nan) if not refining
        else chunk.uv if chunk.uv is not None
        else np.asarray([chunk.poly.UVNode(i).Coord() for i in range(1, len(chunk.points) + 1)])
        for chunk, refining in zip(chunks, active.tolist())])
    measured[2] &= wound(cells, cell_faces)
    samples, scores, scored = np.empty((len(cells), 4, 6)), np.empty((len(cells), 4)), np.zeros(len(cells), dtype=bool)
    # Sides that stray from the surface, and faces with turned cells.
    strays, turned = np.zeros((len(cells), 3), dtype=bool), set()
    for _ in range(MAX_PREVIEW_SHADING_PASSES):
        if len(measured[0]) < len(cells):
            # Measure the children the last pass appended.
            added = measure(cells[len(measured[0]):])
            added[2] &= wound(cells[len(measured[0]):], cell_faces[len(measured[0]):])
            measured = [np.concatenate((kept, new)) for kept, new in zip(measured, added)]
            samples = np.concatenate((samples, np.empty((len(added[0]), 4, 6))))
            scores = np.concatenate((scores, np.empty((len(added[0]), 4))))
            scored = np.concatenate((scored, np.zeros(len(added[0]), dtype=bool)))
            strays = np.concatenate((strays, np.zeros((len(added[0]), 3), dtype=bool)))
        side_squared, longest, suitable, edge_keys, edge_codes = measured
        candidates = np.flatnonzero(suitable & active[cell_faces])
        if not len(candidates):
            break
        # Each face's candidates in cell order, faces in order.
        candidate_faces = cell_faces[candidates]
        if (candidate_faces[1:] < candidate_faces[:-1]).any():
            order = np.argsort(candidate_faces, kind="stable")
            candidates, candidate_faces = candidates[order], candidate_faces[order]
        per_face = np.bincount(candidate_faces, minlength=count)
        if per_face.max() > candidate_limit:
            # A face's first candidate_limit candidates of a stable sort by
            # descending length: every cell longer than the last one kept,
            # then its earliest ties.
            pieces, ends = [], np.cumsum(per_face).tolist()
            for start, end in zip([0, *ends], ends):
                piece = candidates[start:end]
                if len(piece) > candidate_limit:
                    lengths = -longest[piece]
                    last = np.partition(lengths, candidate_limit - 1)[candidate_limit - 1]
                    priority = np.concatenate((np.flatnonzero(lengths < last), np.flatnonzero(lengths == last)))
                    priority = priority[:candidate_limit]
                    piece = piece[priority[np.argsort(lengths[priority], kind="stable")]]
                pieces.append(piece)
            candidates = np.concatenate(pieces)
            candidate_faces = cell_faces[candidates]
        fresh = candidates[~scored[candidates]]
        if len(fresh):
            samples[fresh], scores[fresh], strays[fresh] = rate(cells[fresh], edge_keys[fresh], edge_codes[fresh],
                                                                cell_faces[fresh])
            scored[fresh] = True
        for _ in range(MAX_PREVIEW_SHADING_TURNS):
            straying = candidates[strays[candidates].any(axis=1)]
            if not len(straying) or not turn(straying):
                break
        dots = scores[candidates]
        worst = dots.min(axis=1)
        failing = np.flatnonzero(worst < PREVIEW_SHADING_NORMAL_DOT)
        # A face without failing candidates is done.
        active[:] = False
        active[candidate_faces[failing]] = True
        if not len(failing):
            break
        read_boundaries(np.flatnonzero(active).tolist())
        # Each face's failing cells by their worst score, faces in order.
        failing = failing[np.lexsort((worst[failing], candidate_faces[failing]))]
        failing_cells = candidates[failing]
        sampled = samples[failing_cells]
        # An edge must be shared by two cells with sound UV winding. A native
        # trim, a seam or an edge bordering a collapsed cell retains its chord.
        failing_codes = edge_codes[failing_cells]
        shared, adjacent = neighbors(failing_cells)
        usable = shared & suitable[adjacent].all(axis=-1) & np.isfinite(sampled[:, 1:]).all(axis=-1)
        # Bound the change in positions and keep the new vertex away from
        # either endpoint even when the UV parameter is stretched. Stacked
        # matmul takes np.dot's BLAS dot product per edge; einsum may round
        # differently.
        rows, offsets_in_cell = np.nonzero(usable)
        ends = edge_keys[failing_cells[rows], offsets_in_cell]
        chord = xyz[ends[:, 1]] - xyz[ends[:, 0]]
        delta = sampled[rows, offsets_in_cell + 1, :3] - xyz[ends[:, 0]]
        fraction = (delta[:, None] @ chord[..., None])[:, 0, 0] / side_squared[failing_cells[rows], offsets_in_cell]
        deviation = delta - fraction[:, None] * chord
        near = np.zeros_like(usable)
        near[rows, offsets_in_cell] = ((0.1 <= fraction) & (fraction <= 0.9)
                                       & (np.sqrt((deviation[:, None] @ deviation[..., None])[:, 0, 0]) <= tolerance))
        eligible = usable & ~_preview_sorted_isin(failing_codes.ravel(), boundary_codes).reshape(usable.shape)
        selected, owners, projected_parameters = _preview_shading_select(
            edge_keys[failing_cells], failing_codes, adjacent, eligible, near, dots[failing],
            side_squared[failing_cells], sampled, nodes_left, project)
        straying = set(edge_codes[strays].tolist())
        # A face that selects no edge is done.
        active[:] = False
        if not selected:
            break
        active[cell_faces[[owners[key][0] for key in selected]]] = True
        refined, unchanged = _preview_shading_split(xyz, exact, uv, cells, selected, owners, signs[cell_faces],
                                                    cell_faces, projected_parameters, project,
                                                    {key for key in selected if key[0] * base + key[1] in straying})
        active[list(unchanged)] = False
        if refined is None:
            break
        new_xyz, exact, uv, cells, kept, parents, added_faces = refined
        nodes_left -= len(new_xyz) - len(xyz)
        xyz = new_xyz
        node_faces = np.concatenate((node_faces, added_faces))
        cell_faces = np.concatenate((cell_faces[kept], cell_faces[parents]))
        if not nodes_left or len(sample_codes) == samples_left:
            break
        measured = [values[kept] for values in measured]
        samples, scores, scored, strays = samples[kept], scores[kept], scored[kept], strays[kept]
    if len(xyz) == offsets[-1] and not turned:
        return chunks, len(sample_codes), len(projections)
    if count == 1:
        chunk = chunks[0]
        return ([_PreviewFace(chunk.face, chunk.edges, chunk.poly, chunk.location, xyz, exact, cells, uv,
                              chunk.polygons)], len(sample_codes), len(projections))
    # Each face's nodes, its own followed by those it gained, and cells, in
    # order, numbered within the face.
    node_order, cell_order = np.argsort(node_faces, kind="stable"), np.argsort(cell_faces, kind="stable")
    node_bounds = np.searchsorted(node_faces[node_order], np.arange(count + 1)).tolist()
    cell_bounds = np.searchsorted(cell_faces[cell_order], np.arange(count + 1)).tolist()
    local = np.empty(len(xyz), dtype=np.int64)
    local[node_order] = np.arange(len(xyz)) - np.repeat(node_bounds[:-1], np.diff(node_bounds))
    result = list(chunks)
    for index in sorted(turned.union(np.flatnonzero(np.diff(node_bounds) > sizes).tolist())):
        chunk = chunks[index]
        nodes = node_order[node_bounds[index]:node_bounds[index + 1]]
        result[index] = _PreviewFace(chunk.face, chunk.edges, chunk.poly, chunk.location, xyz[nodes], exact[nodes],
                                     local[cells[cell_order[cell_bounds[index]:cell_bounds[index + 1]]]], uv[nodes],
                                     chunk.polygons)
    return result, len(sample_codes), len(projections)


def _refine_preview_shading(mesh, tolerance):
    """Spend a bounded assembly-wide budget on lighting after mesh acceptance."""
    from OCP.BRep import BRep_Tool
    from OCP.Geom import Geom_BezierSurface, Geom_BSplineSurface, Geom_RectangularTrimmedSurface
    from OCP.TopLoc import TopLoc_Location
    samples_left = MAX_PREVIEW_SHADING_SAMPLES
    projections_left = MAX_PREVIEW_SHADING_PROJECTIONS
    nodes_left = min(MAX_PREVIEW_SHADING_NODES,
                     MAX_VERTICES - sum(len(chunk.points) for solid in mesh for chunk in solid),
                     (MAX_TRIANGLES - sum(len(chunk.triangles) for solid in mesh for chunk in solid)) // 2)
    if samples_left < 4 or nodes_left <= 0:
        return
    # Start with the most heavily tessellated spline faces so small blends
    # cannot consume the entire budget before the main surfaces are sampled.
    location, kinds = TopLoc_Location(), (Geom_BSplineSurface, Geom_BezierSurface)

    def spline(face):
        """Whether a face's surface is a B-spline or Bezier surface, as
        geomType() reports it, without a native adaptor."""
        surface = BRep_Tool.Surface_s(face, location)
        while isinstance(surface, Geom_RectangularTrimmedSurface):
            surface = surface.BasisSurface()
        return isinstance(surface, kinds)
    spline_faces = sorted(((solid, index) for solid in mesh for index, chunk in enumerate(solid)
                           if spline(chunk.face) and chunk.poly.HasUVNodes()
                           and chunk.poly.NbNodes() == len(chunk.points)),
                          key=lambda item: -len(item[0][item[1]].triangles))
    # Faces with more than PREVIEW_SHADING_BATCH_CELLS cells refine one at a
    # time, each spending the budgets before the next; the smaller rest
    # refine together.
    large = next((position for position, (solid, index) in enumerate(spline_faces)
                  if len(solid[index].triangles) <= PREVIEW_SHADING_BATCH_CELLS), len(spline_faces))
    groups = [[item] for item in spline_faces[:large]] + ([spline_faces[large:]] if large < len(spline_faces) else [])
    for group in groups:
        chunks = [solid[index] for solid, index in group]
        refined, sampled, projected = _refine_preview_shading_faces(
            chunks, tolerance, samples_left, nodes_left, projections_left)
        for (solid, index), chunk, new in zip(group, chunks, refined):
            solid[index] = new
            nodes_left -= len(new.points) - len(chunk.points)
        projections_left -= projected
        samples_left -= sampled
        if samples_left < 4 or not nodes_left:
            break


def _preview_instance_classes(solids):
    """Per solid, the key of the located instances it describes alike, or None.

    Located instances of one native solid share its subshapes. Where no
    subshape is located relative to the native solid, each subshape of an
    instance carries exactly the instance's location. Native adaptors move
    derivatives, directions and radii by the linear part of that placement
    alone, so instances with equal orientation, placement form, scale factor
    and matrix have equal types, lengths, perimeters and analytic directions
    and radii; only their positions differ. Solids without another instance
    of their class get None.
    """
    from collections import Counter
    from OCP.TopExp import TopExp
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopTools import TopTools_IndexedMapOfShape
    natives, identity, keys = TopTools_IndexedMapOfShape(), TopLoc_Location(), []
    for solid in solids:
        shape = solid.wrapped
        transform = shape.Location().Transformation()
        matrix = transform.HVectorialPart()
        values = map(matrix.Value, (1, 1, 1, 2, 2, 2, 3, 3, 3), (1, 2, 3, 1, 2, 3, 1, 2, 3))
        keys.append((natives.Add(shape.Located(identity)), shape.Orientation().value, transform.Form().value,
                     struct.pack("<10d", *values, transform.ScaleFactor())))
    counts, unlocated = Counter(keys), {}
    for index, key in enumerate(keys):
        if counts[key] < 2:
            keys[index] = None
            continue
        native = key[0]
        if native not in unlocated:
            # A first located subshape on any path makes its own location,
            # composed from the unlocated native solid, non-identity.
            subshapes = TopTools_IndexedMapOfShape()
            TopExp.MapShapes_s(natives.FindKey(native), subshapes)
            unlocated[native] = all(subshapes.FindKey(position).Location().IsIdentity()
                                    for position in range(1, subshapes.Extent() + 1))
        if not unlocated[native]:
            keys[index] = None
    return keys


class _PreviewInstance:
    """What describing a solid's topology reads that the other solids of its
    `_preview_instance_classes` class share, filled by the first one.

    Per face in mesh order, its description and the map indices of its
    edges; per edge map index, whether it is a smooth seam of the face first
    listing it, whether it is closed, whether it is degenerate and its
    description; and the hidden seam vertices. None where not read.
    """
    __slots__ = ("faces", "face_edges", "seams", "closed", "degenerated", "edges", "hidden")

    def __init__(self, faces, edges):
        self.faces, self.face_edges = [None] * faces, [None] * faces
        self.seams, self.closed, self.degenerated, self.edges = ([None] * (edges + 1) for _ in range(4))
        self.hidden = None


@contextmanager
def _gc_paused():
    """Defer cyclic garbage collection while building large acyclic results.

    Each collection of the oldest generation rescans every live list and
    dict, and a large preview allocates millions; reference counting still
    frees everything outside a cycle. The previous state is restored after.
    """
    import gc
    enabled = gc.isenabled()
    gc.disable()
    try:
        yield
    finally:
        if enabled:
            gc.enable()


@_gc_paused()
def make_preview(shape, preview_stats=None):
    """The design's display mesh, its topology and measurements.

    Display arrays are NumPy arrays: vertices, normals, triangles and edge
    segments as rows, and each triangle's and segment's solid and feature.
    """
    prepared = None
    if preview_stats is not None:
        prepared = dict(preview_stats)
        preview_stats.clear()
        if prepared.pop("shape", None) is not shape:
            raise ModelError("Preview measurements belong to a different or already consumed build.")
    solids = prepared["solids"] if prepared is not None else _shape_entities(shape, "Solid")
    if not solids:
        raise ModelError("A design preview requires closed solid geometry.")
    # Derive whole-design dimensions from the same exact part bounds already
    # needed by measurements. Do this once before meshing: a triangulation-aware
    # bounding box can otherwise change with an existing coarse display mesh,
    # and traversing every face again for the whole assembly repeats the work.
    solid_bounds, bounds = ((prepared["solidBounds"], prepared["bounds"]) if prepared is not None
                            else _preview_bounds(solids))
    diagonal = math.sqrt(sum((bounds[axis + 3] - bounds[axis]) ** 2 for axis in range(3)))
    if prepared is not None and prepared["faces"] >= PREVIEW_JSON_PARALLEL_FACES:
        _preview_json_pool()  # Start the interpreters that will encode the topology while meshing.
    usual = _preview_deflection(diagonal)
    settings, limit = [(usual, 1)], None
    for factor, widening in PREVIEW_COARSER_SETTINGS:
        deflection = min(usual * factor, max(usual, diagonal / 1000) * widening)
        if widening > 1 or deflection == usual * factor:  # Less would save hardly any triangles.
            settings.append((deflection, widening))
    for tolerance, widening in settings:
        try:
            preview = _preview_at(shape, solids, prepared, solid_bounds, bounds, tolerance, widening)
        except _PreviewSizeError as error:
            limit = str(error)
            continue
        except ModelError:
            if limit is None:
                raise
            continue  # Faces can fold at a coarse setting only.
        if tolerance != usual:
            preview["displayDeflection"] = tolerance
        return preview
    faces = sum(len(_shape_entities(solid, "Face")) for solid in solids)
    raise ModelError(f"The design has too much detail to display: even drawn coarsely, its {faces:,} faces need more "
                     f"than {limit}. Use fewer small repeated details, such as holes, fillets, threads or text.")


def _preview_at(shape, solids, prepared, solid_bounds, bounds, tolerance, widening):
    """make_preview's result, meshed at a deflection and at `widening` times
    the usual angles. Raises _PreviewSizeError where that takes too much."""
    import numpy as np
    from OCP.BRep import BRep_Tool
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_VERTEX
    from OCP.TopExp import TopExp
    from OCP.TopoDS import TopoDS
    from OCP.TopTools import TopTools_IndexedMapOfShape
    mesh = _preview_mesh(shape, solids, tolerance, widening)
    _refine_preview_shading(mesh, tolerance)
    describe_face, describe_edge, describe_instance_face, describe_instance_edge, placed_curves = _topology_describers()
    closed = BRep_Tool.IsClosed_s
    # Keep an explicit triangle-to-solid mapping for native part picking. A
    # fused body is one selectable solid; a disconnected union/pattern has
    # multiple selectable solids. Tessellating each solid retains CadQuery's
    # per-face vertex boundaries and correct face orientation.
    face_points, face_normals, face_triangles, face_solids = [], [], [], []
    node_total = triangle_total = 0
    topology = {"vertices": [], "edges": [], "faces": [], "parts": []}
    solid_edges = []
    mesh_edge_segments = 0
    # Mesh polylines by number: their face polygon's nodes, closed with the
    # first node where a closed edge's polygon is open, the first point of
    # their face in the combined vertices, and whether their edge is closed.
    polygon_nodes, polygon_offsets, polygon_closed = [], [], []
    # Validation already integrated every face of the solids it handed over.
    measured_faces = prepared.get("faceSurfaces") if prepared is not None else None
    # Solids of one instance class share what the first one's description
    # read; every other solid reads its own.
    classes, instances = _preview_instance_classes(solids), {}
    for solid_index, solid in enumerate(solids):
        topology["parts"].append(prepared["solidProperties"][solid_index] if prepared is not None
                                 else part_metadata(solid, solid_index, bounds=solid_bounds[solid_index]))
        measured = measured_faces[solid_index] if measured_faces is not None else None
        if measured is not None and len(measured) != len(mesh[solid_index]):
            measured = None
        # Native maps give `_shape_entities` order without CadQuery wrappers.
        # The solid's vertices are listed with its edges, which read most of
        # their positions.
        vertex_map = TopTools_IndexedMapOfShape()
        TopExp.MapShapes_s(solid.wrapped, TopAbs_VERTEX, vertex_map)
        # Per map index of the solid's edges: whether it is a seam (None
        # until a face lists it), the number of the mesh polyline its first
        # meshed face gave, the edge as the first face lists it and what
        # describing its faces measured. Faces list edges as the solid's map
        # keeps them: both explore the solid's faces in order, composing
        # orientations and locations alike.
        edge_map = TopTools_IndexedMapOfShape()
        TopExp.MapShapes_s(solid.wrapped, TopAbs_EDGE, edge_map)
        seams, polylines, listed, lengths = ([None] * (edge_map.Extent() + 1) for _ in range(4))
        key = classes[solid_index]
        instance = instances.get(key) if key is not None else None
        if instance is None:
            instance = _PreviewInstance(len(mesh[solid_index]), edge_map.Extent())
            if key is not None:
                instances[key] = instance
        seam_candidates, find_index = [], edge_map.FindIndex
        face_edges = find_index, lengths, instance.seams
        # Keep the native face order and node positions, including separate
        # boundaries for hard lighting normals and the original stroke nodes.
        for local_index, chunk in enumerate(mesh[solid_index]):
            face, face_nodes = chunk.face, chunk.points
            described = instance.faces[local_index]
            if described and measured is not None:
                item = describe_instance_face(described, solid_index, local_index, measured[local_index])
            elif described is None and key is not None:
                # The integrator measures splines on the placed curve.
                edge_kinds = []
                item = describe_face(face, solid_index, local_index,
                                     None if measured is None else measured[local_index], face_edges, edge_kinds)
                instance.faces[local_index] = placed_curves.isdisjoint(edge_kinds) and item
            else:
                item = describe_face(face, solid_index, local_index,
                                     None if measured is None else measured[local_index], face_edges)
            topology["faces"].append(item)
            node_count, triangle_count = len(face_nodes), len(chunk.triangles)
            if node_total + node_count > MAX_VERTICES or triangle_total + triangle_count > MAX_TRIANGLES:
                raise _PreviewSizeError(f"{MAX_TRIANGLES:,} triangles")
            offset = node_total
            node_total += node_count
            triangle_total += triangle_count
            face_points.append(chunk.points)
            face_normals.append(chunk.normals)
            face_triangles.append(chunk.triangles)
            face_solids.append(solid_index)
            # Independent curve sampling can place a coarse chord inside its
            # own finer curved face, making depth-tested rims appear dashed.
            # Reuse the exact edge polygon from this face's triangulation so
            # strokes and adjacent surface triangles have identical boundaries.
            # A seam joins the two parametric sides of one periodic or closed
            # face, such as a sphere's meridian. It bounds no other face and
            # the surface is smooth across it, so it is neither drawn nor
            # picked; its arbitrary placement would otherwise read as a crease.
            # Where the sides meet at an angle, the edge is a crease.
            polygons = chunk.polygons
            indices = instance.face_edges[local_index]
            if indices is None:
                indices = instance.face_edges[local_index] = list(map(find_index, chunk.edges))
            for position, edge in enumerate(chunk.edges):
                index = indices[position]
                seam = seams[index]
                if seam is None:
                    seam = instance.seams[index]
                    if seam is None:
                        seam = instance.seams[index] = closed(edge, face) and _smooth_seam(face, edge, item["type"])
                    seams[index] = seam
                    listed[index] = edge
                    if seam:
                        seam_candidates.append(index)
                elif seam:
                    # A face lists each edge once, so this is a second face.
                    seam = seams[index] = False
                if seam or polylines[index] is not None:
                    continue
                nodes = polygons[position] if polygons is not None else chunk.polygon(position)
                if nodes is None:
                    continue
                count = len(nodes)
                if count < 2:
                    continue
                if count > MAX_EDGE_SEGMENTS + 1:
                    raise _PreviewSizeError(f"{MAX_EDGE_SEGMENTS:,} edge segments")
                # The polygon's nodes are the face's own points, read for all
                # polylines at once below.
                ends = instance.closed[index]
                if ends is None:
                    ends = instance.closed[index] = closed(edge)
                if ends and face_nodes[nodes[-1]].tolist() != face_nodes[nodes[0]].tolist():
                    nodes = np.append(nodes, nodes[0])
                    count += 1
                mesh_edge_segments += count - 1
                if mesh_edge_segments > MAX_EDGE_SEGMENTS:
                    raise _PreviewSizeError(f"{MAX_EDGE_SEGMENTS:,} edge segments")
                polylines[index] = len(polygon_nodes)
                polygon_nodes.append(nodes)
                polygon_offsets.append(offset)
                polygon_closed.append(ends)
        seam_edges, hidden = {index for index in seam_candidates if seams[index]}, ()
        if seam_edges:
            if instance.hidden is None:
                instance.hidden = _preview_seam_vertices(solid, vertex_map, edge_map, seam_edges)
            hidden = instance.hidden
        solid_edges.append((edge_map, seams, polylines, listed, lengths, instance, vertex_map, hidden))
    # Read every mesh polyline's points in one pass, in the order the edges
    # below list them: as rows for the topology and as display segments.
    vertices = np.concatenate(face_points)
    numbers = [number for _, _, polylines, *_ in solid_edges for number in polylines if number is not None]
    sizes = np.fromiter(map(len, polygon_nodes), dtype=np.int64, count=len(polygon_nodes))
    meshed = np.empty((0, 3))
    if numbers:
        meshed = vertices[np.concatenate([polygon_nodes[number] for number in numbers])
                          + np.repeat(np.asarray(polygon_offsets)[numbers], sizes[numbers])]
    rows, sizes = meshed.tolist(), sizes.tolist()
    # Display polylines are runs of mesh rows between sampled ones.
    lines, line_lengths, line_solids, line_features, segment_total = [], [], [], [], 0
    run = cursor = 0
    for solid_index, (edge_map, seams, polylines, listed, lengths, instance, vertex_map, hidden) in enumerate(solid_edges):
        # Vertex positions by map index, as the edges' bounds read them.
        positions = [None] * (vertex_map.Extent() + 1)
        vertex_positions = vertex_map.FindIndex, positions
        local_index = 0
        for index in range(1, edge_map.Extent() + 1):
            seam, edge = seams[index], listed[index]
            if edge is None:
                # Faces list no degenerate edges; skip those `_shape_entities` skips.
                if instance.degenerated[index]:
                    continue
                edge = TopoDS.Edge_s(edge_map.FindKey(index))
                if instance.degenerated[index] is None:
                    instance.degenerated[index] = BRep_Tool.Degenerated_s(edge)
                    if instance.degenerated[index]:
                        continue
            # Keep shared edges per owner so hiding a part removes all its
            # boundaries without also hiding a visible neighboring body.
            # Seams keep their topology identity with no display polyline.
            ends = None
            if seam:
                points = []
            elif polylines[index] is not None:
                number = polylines[index]
                points, ends = rows[cursor:cursor + sizes[number]], polygon_closed[number]
                cursor += sizes[number]
            else:
                points = _preview_edge_polyline(edge, tolerance)
                if len(points) > 1:
                    lines += [meshed[run:cursor], np.asarray(points, dtype=float).reshape(-1, 3)]
                    run = cursor
            edge_index = len(topology["edges"])
            described = instance.edges[index]
            if described is not None:
                item = describe_instance_edge(described, edge, solid_index, local_index, points, vertex_positions,
                                              lengths[index])
            else:
                item = instance.edges[index] = describe_edge(edge, solid_index, local_index, points, ends,
                                                             vertex_positions, lengths[index])
            local_index += 1
            if seam:
                item["seam"] = True
            topology["edges"].append(item)
            if len(points) > 1:
                line_lengths.append(len(points))
                line_solids.append(solid_index)
                line_features.append(edge_index)
                segment_total += len(points) - 1
            if segment_total > MAX_EDGE_SEGMENTS:
                raise _PreviewSizeError(f"{MAX_EDGE_SEGMENTS:,} edge segments")
        for index in range(1, len(positions)):
            if positions[index] is None:
                positions[index] = list(BRep_Tool.Pnt_s(TopoDS.Vertex_s(vertex_map.FindKey(index))).Coord())
        solid_vertices = [{"id": {"kind": "vertex", "solidIndex": solid_index, "localIndex": index}, "position": position}
                          for index, position in enumerate(positions[1:])]
        for index in hidden:
            solid_vertices[index]["seam"] = True
        topology["vertices"] += solid_vertices
    lines.append(meshed[run:])
    node_counts = np.fromiter(map(len, face_points), dtype=np.int64, count=len(face_points))
    triangle_counts = np.fromiter(map(len, face_triangles), dtype=np.int64, count=len(face_triangles))
    node_offsets = np.concatenate(([0], np.cumsum(node_counts)[:-1]))
    # Each polyline's consecutive points make its segments.
    line_lengths = np.asarray(line_lengths, dtype=np.int64)
    line_points = np.concatenate(lines)
    within = np.ones(max(len(line_points) - 1, 0), dtype=bool)
    within[np.cumsum(line_lengths)[:-1] - 1] = False
    parts = getattr(shape, "_lad_parts", None)
    if parts is None:
        parts = [{"id": f"solid/{index}", "name": f"Part {index + 1}",
                  "solidIndices": [index], "children": None} for index in range(len(solids))]
    preview = {
        "vertices": vertices,
        "normals": np.concatenate(face_normals),
        "triangles": np.concatenate(face_triangles) + np.repeat(node_offsets, triangle_counts)[:, None],
        "triangleSolids": np.repeat(face_solids, triangle_counts),
        "triangleFaces": np.repeat(np.arange(len(face_triangles)), triangle_counts),
        "edges": np.concatenate((line_points[:-1], line_points[1:]), axis=1)[within],
        "edgeSolids": np.repeat(line_solids, line_lengths - 1),
        "edgeFeatures": np.repeat(line_features, line_lengths - 1),
        "topology": topology,
        "parts": parts,
        "bounds": bounds,
        "volume": prepared["volume"] if prepared is not None else _shape_measurements(shape, volume=True)[0],
        "area": prepared["area"] if prepared is not None else _shape_measurements(shape)[0],
        "solids": len(solids),
        "faces": prepared["faces"] if prepared is not None else len(_shape_entities(shape, "Face")),
    }
    motion = getattr(shape, "_lad_assembly_motion", None)
    if motion is not None:
        preview["assemblyMotion"] = motion
    if getattr(shape, "_lad_print_version", False):
        preview["printVersion"] = True
    pins = getattr(shape, "_lad_print_down", None)
    if pins:
        preview["printDown"] = [{"solid": index, "direction": pins[index]} for index in sorted(pins)]
    return preview


# Display arrays travel to the app as packed little-endian 4-byte sections in
# mesh.bin, beside compact JSON metadata: (preview key, section, array code,
# values per item). Float32 matches the GPU attributes the app uploads.
PREVIEW_SECTIONS = (
    ("vertices", "positions", "f", 3), ("normals", "normals", "f", 3), ("triangles", "triangles", "I", 3),
    ("edges", "edges", "f", 6), ("triangleSolids", "triangleSolids", "i", 1), ("triangleFaces", "triangleFaces", "i", 1),
    ("edgeSolids", "edgeSolids", "i", 1), ("edgeFeatures", "edgeFeatures", "i", 1),
)


# A topology of at least this many faces is encoded in parallel by
# `_preview_json_pool`, which make_preview starts for it in advance.
PREVIEW_JSON_PARALLEL_FACES = 1000
PREVIEW_JSON_WORKERS = max(1, min(8, os.cpu_count() or 1))


def _preview_json_items(blob):
    """The JSON of a marshalled list's items, as a preview result writes
    them, without the list's brackets.

    It runs in a `_preview_json_pool` subinterpreter, which recreates the
    function from its code, so it imports what it uses and reads no globals.
    """
    import json
    import marshal
    return json.dumps(marshal.loads(blob), separators=(",", ":"), allow_nan=False, check_circular=False)[1:-1]


@cache
def _preview_json_pool():
    """Subinterpreters, each with its own GIL, that encode a large preview's
    topology lists in parallel. Every worker starts its interpreter at once,
    on its own thread, and keeps it for the process."""
    import marshal
    from concurrent.futures import InterpreterPoolExecutor
    pool = InterpreterPoolExecutor(max_workers=PREVIEW_JSON_WORKERS)
    for _ in range(PREVIEW_JSON_WORKERS):
        pool.submit(_preview_json_items, marshal.dumps([]))
    return pool


def _preview_json(result):
    """json.dumps of a preview result, with a large topology's lists encoded
    in parallel chunks.

    A dict's JSON joins its keys' and values' JSON, and a list's its items',
    so the text is identical. Marshal keeps every float's bits. A result the
    chunks cannot carry or encode is encoded whole again, raising as before.
    """
    import marshal
    options = {"separators": (",", ":"), "allow_nan": False, "check_circular": False}
    topology = result.get("topology")
    if (not isinstance(topology, dict) or not isinstance(topology.get("faces"), list)
            or len(topology["faces"]) < PREVIEW_JSON_PARALLEL_FACES
            or any(type(key) is not str for key in chain(result, topology))):
        return json.dumps(result, **options)
    pool, chunks, pending = _preview_json_pool(), 2 * PREVIEW_JSON_WORKERS, {}
    try:
        for key, value in topology.items():
            if type(value) is list and len(value) >= chunks:
                size = -(-len(value) // chunks)
                pending[key] = [pool.submit(_preview_json_items, marshal.dumps(value[start:start + size]))
                                for start in range(0, len(value), size)]
        # Encode everything else while the chunks are encoded.
        texts = {key: json.dumps(value, **options) for key, value in result.items() if key != "topology"}
        inner = {key: json.dumps(value, **options) for key, value in topology.items() if key not in pending}
        for key, items in pending.items():
            inner[key] = "[" + ",".join(item.result() for item in items) + "]"
        texts["topology"] = "{" + ",".join(json.dumps(key) + ":" + inner[key] for key in topology) + "}"
        return "{" + ",".join(json.dumps(key) + ":" + texts[key] for key in result) + "}"
    except Exception:
        for items in pending.values():
            for item in items:
                item.cancel()
        return json.dumps(result, **options)


def write_preview_result(preview, output):
    """Publish result.json, moving any display arrays into mesh.bin first.

    Arrays are lists of rows (or values) or NumPy arrays. NumPy casts float64
    to float32 with the same rounding as the array module.
    """
    from array import array
    from itertools import chain
    result = dict(preview)
    sections, offset = {}, 0
    mesh = output / "mesh.bin"
    temporary = output / "mesh.bin.tmp"
    try:
        with temporary.open("wb") as stream:
            for key, name, code, width in PREVIEW_SECTIONS:
                values = result.pop(key, None)
                if values is None:
                    continue
                if hasattr(values, "dtype"):
                    if values.shape != ((len(values), width) if width > 1 else (len(values),)):
                        raise ModelError(f"The preview {key} data is malformed.")
                    data = values.astype({"f": "<f4", "I": "<u4", "i": "<i4"}[code]).tobytes()
                else:
                    packed = array(code, chain.from_iterable(values) if width > 1 else values)
                    if len(packed) != len(values) * width or packed.itemsize != 4:
                        raise ModelError(f"The preview {key} data is malformed.")
                    if sys.byteorder != "little":
                        packed.byteswap()
                    data = packed.tobytes()
                stream.write(data)
                sections[name] = {"offset": offset, "count": len(data) // 4}
                offset += len(data)
    except BaseException:
        temporary.unlink(missing_ok=True)
        raise
    if sections:
        temporary.replace(mesh)
        result["meshBuffers"] = {"path": mesh.name, "sections": sections}
    else:
        temporary.unlink()
    staged = output / "result.json.tmp"
    # The result has no reference cycles; skip the encoder's cycle tracking.
    staged.write_text(_preview_json(result))
    staged.replace(output / "result.json")


def validate_parts(parts, solid_count):
    """Check semantic ownership independently of disposable tessellation data.

    The app refuses the same parts (ProjectStore.validatePartHierarchy), but
    only after the whole build, and cannot tell the program's author why.
    """
    if not isinstance(parts, list):
        raise ModelError("The parts hierarchy is invalid.")
    pending = [(part, 0) for part in parts]
    identifiers, owners, count = set(), set(), 0
    while pending:
        part, depth = pending.pop()
        count += 1
        if (not isinstance(part, dict) or not {"id", "name", "solidIndices"} <= set(part)
                or set(part) - {"id", "name", "solidIndices", "children", "color"}):
            raise ModelError("The parts hierarchy contains invalid items.")
        shown = None
        try:
            name = assembly_name(part["name"], "part name")
            shown = INVALID_PART_ID
            identity = assembly_id(part["id"], "lad_id", f" of {quoted(name)}")
        except AssemblyMotionError as error:
            raise ModelError(str(error), shown=shown) from error
        if depth > MAX_PART_DEPTH:
            raise nested_too_deeply(name)
        if identity in identifiers:
            raise ModelError(f"The parts hierarchy contains the ID {quoted(identity)} twice.")
        identifiers.add(identity)
        if part.get("color") is not None:
            validate_part_color(part["color"])
        indices, children = part["solidIndices"], part.get("children")
        if (not isinstance(indices, list) or (children is not None and not isinstance(children, list))
                or (children is None and not indices)):
            raise ModelError("The parts hierarchy contains invalid ownership.")
        for index in indices:
            if isinstance(index, bool) or not isinstance(index, int) or not 0 <= index < solid_count or index in owners:
                raise ModelError("Each solid must belong to exactly one part.")
            owners.add(index)
        pending.extend((child, depth + 1) for child in children or [])
        if count + len(pending) > MAX_PARTS:
            raise ModelError(f"The design has more than {MAX_PARTS:,} parts and subassemblies.")
    if owners != set(range(solid_count)):
        raise ModelError("The parts hierarchy must include every solid.")
    return parts


def _outline_contacts(face):
    """The vertices at each point in which two outlines of a face meet, as
    where a hole touches the edge of the face from inside."""
    from OCP.BRep import BRep_Tool
    from OCP.TopAbs import TopAbs_VERTEX
    from OCP.TopExp import TopExp
    from OCP.TopTools import TopTools_IndexedMapOfShape
    from OCP.TopoDS import TopoDS, TopoDS_Iterator
    if face.NbChildren() < 2:
        return []
    contacts, outlines = {}, TopoDS_Iterator(face)
    while outlines.More():
        vertices, points = TopTools_IndexedMapOfShape(), {}
        TopExp.MapShapes_s(outlines.Value(), TopAbs_VERTEX, vertices)
        for index in range(1, vertices.Extent() + 1):
            vertex = TopoDS.Vertex(vertices.FindKey(index))
            points.setdefault(BRep_Tool.Pnt_s(vertex).Coord(), []).append(vertex)
        for point, found in points.items():
            contacts.setdefault(point, []).append(found)
        outlines.Next()
    return [sum(found, []) for found in contacts.values() if len(found) > 1]


def _outlines_touch_soundly(shapes):
    """Whether every shape in which outlines of a face meet is valid."""
    from OCP.BRepCheck import BRepCheck_Analyzer
    return all(BRepCheck_Analyzer(apply_geometry_tolerance(shape).wrapped).IsValid() for shape in shapes
               if any(_outline_contacts(face.wrapped) for face in _shape_entities(shape, "Face")))


def _join_outlines(path, cq):
    """Read the parts of a STEP in which outlines of a face touch, or None.

    Reading gives each outline vertices of its own, also where two meet in
    one. OpenCascade then takes them for crossing, and repairs them by dividing
    their edges. Read them as they are instead, and join their vertices. The
    file lacks the tolerance of such a vertex, which spans the length over
    which the outlines are too close to tell apart.
    """
    from OCP.BRep import BRep_Builder
    from OCP.BRepTools import BRepTools_ReShape
    from OCP.Resource import Resource_DataMapOfAsciiStringAsciiString
    from OCP.STEPControl import STEPControl_Reader
    from OCP.TCollection import TCollection_AsciiString
    reader, repairs = STEPControl_Reader(), Resource_DataMapOfAsciiStringAsciiString()
    repairs.Bind(TCollection_AsciiString("FixShape.FixIntersectingWiresMode"), TCollection_AsciiString("0"))
    with step_precision("read"):
        reader.ReadFile(str(path))
        reader.SetShapeFixParameters(repairs)
        reader.TransferRoots()
    values = [cq.Shape.cast(reader.Shape(index + 1)) for index in range(reader.NbShapes())]
    joined, shared = BRepTools_ReShape(), []
    for face in (face for value in values for face in _shape_entities(value, "Face")):
        for first, *others in _outline_contacts(face.wrapped):
            shared.append(first)
            for vertex in others:
                if not vertex.IsSame(first):
                    joined.Replace(vertex, first.Oriented(vertex.Orientation()))
    values = [cq.Shape.cast(joined.Apply(value.wrapped)) for value in values]
    for tolerance in (GEOMETRY_TOLERANCE_MM, 1e-3, 1e-2):
        for vertex in shared:
            BRep_Builder().UpdateVertex(vertex, tolerance)
        if _outlines_touch_soundly(values):
            return values
    return None


def import_step(path, cq, preview_stats=None, validate=True):
    # A STEP can have multiple transfer roots. Workplane.val() silently keeps
    # only the first one; combine every imported root in its stored order.
    with step_precision("read"):
        values = cq.importers.importStep(str(path)).vals()
    if not values or any(not isinstance(value, cq.Shape) for value in values):
        raise ModelError("The saved STEP contains no solid geometry.")
    if not _outlines_touch_soundly(values):
        values = _join_outlines(path, cq) or values
    shape = values[0] if len(values) == 1 else cq.Compound.makeCompound(values)
    return validate_shape(shape, preview_stats=preview_stats) if validate else trusted_input(shape)


def trusted_input(shape):
    """A design's saved input, validated once when it was imported into the design.

    Only that import validates an input. Later builds keep the structural
    checks every input needs and apply the same boundary tolerance as
    validation, so programs receive identical shapes.
    """
    if shape.isNull() or not _only_solids(shape) or not 0 < len(_shape_entities(shape, "Solid")) <= 4_096:
        raise ModelError("The imported geometry does not contain closed solids.")
    return apply_geometry_tolerance(shape)


def import_input_asset(path, format, cq, validate=True):
    """Read an app-staged recipe input, never an arbitrary program path.

    `validate` False reads a design's trusted input (see trusted_input).
    """
    input_asset = _validation_input.get() or {"name": path.name, "format": format}
    with validation_scope("input_asset", input_asset):
        try:
            return _read_input_asset(path, format, cq, validate)
        except ModelError as error:
            if error.diagnostic is None:
                error.diagnostic = {"stage": "input_import", "geometryScope": "input_asset", "inputAsset": input_asset}
            raise
        except Exception as error:
            raise ModelError(f"Input geometry import failed: {type(error).__name__}: {error}",
                             diagnostic={"stage": "input_import", "geometryScope": "input_asset",
                                         "inputAsset": input_asset}) from error


def _read_input_asset(path, format, cq, validate=True):
    import stat
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 0 < info.st_size <= MAX_GEOMETRY_BYTES:
        raise ModelError("Imported geometry must be a regular private file of at most 512 MB.")
    if format in {"step", "stp"}:
        return import_step(path, cq, validate=validate)
    if format == "brep":
        shape = _read_brep_file(path, cq, "imported BREP asset")
        return validate_shape(shape) if validate else trusted_input(shape)
    if format in {"stl", "obj"}:
        polygons, source = read_mesh(path, format)
        return mesh_to_solid(polygons, cq, validate=validate, source=source)
    raise ModelError("Unsupported imported geometry format.")


def _read_brep_file(path, cq, label):
    from OCP.BRep import BRep_Builder
    from OCP.BRepTools import BRepTools
    from OCP.TopoDS import TopoDS_Shape
    with path.open("rb") as stream:
        if not stream.read(128).startswith(b"DBRep_DrawableShape\n"):
            raise ModelError(f"The {label} is invalid.")
    wrapped = TopoDS_Shape()
    if not BRepTools.Read_s(wrapped, str(path), BRep_Builder()) or wrapped.IsNull():
        raise ModelError(f"The {label} could not be read.")
    return cq.Shape.cast(wrapped)


def read_mesh(path, format):
    """An STL's or OBJ's polygons, and the OBJ itself, which knows how they were written."""
    from mesh_files import MeshFileError, read_obj, read_stl
    try:
        if format == "stl":
            return read_stl(path.read_bytes(), LIMIT * 10).tolist(), None
        mesh = read_obj(path.read_bytes(), LIMIT * 10)
        return mesh.polygons, mesh
    except MeshFileError as error:
        raise ModelError(str(error)) from None


def _has_width(polygon, tolerance):
    """Whether a polygon's corners leave every straight line by more than a tolerance."""
    first = max(polygon, key=lambda point: math.dist(point, polygon[0]))
    last = max(polygon, key=lambda point: math.dist(point, first))
    length = math.dist(first, last)
    if length <= tolerance:
        return False
    x, y, z = ((b - a) / length for a, b in zip(first, last))
    for point in polygon:
        a, b, c = (value - start for value, start in zip(point, first))
        if math.hypot(b * z - c * y, c * x - a * z, a * y - b * x) > tolerance:
            return True
    return False


def _polygon_faces(polygon, source, tolerance, cq):
    """A mesh polygon's surface: one planar face, or triangles between its corners.

    Rounding moves the corners of a flat polygon off its plane. The face then
    lies on their best-fitting plane, and its edges still run between the
    corners themselves, as those of its neighbors do. That is exact to the
    tolerance every boundary has. Where the corners are farther off, though no
    farther than rounding moves them, triangles take the face's place.
    """
    def outline(corners):
        return cq.Wire.makePolygon([cq.Vector(*corner) for corner in corners], close=True)

    def sound(face):
        return face.isValid() and face.Area() > 1e-14

    try:
        face = cq.Face.makeFromWires(outline(polygon))
        if sound(face):
            return [face]
    except ValueError:
        pass  # The corners do not lie in one plane.
    import numpy as np
    from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeFace
    from OCP.gp import gp_Dir, gp_Pln, gp_Pnt
    from OCP.ShapeFix import ShapeFix_Face, ShapeFix_ShapeTolerance
    from OCP.TopAbs import TopAbs_WIRE
    center = np.mean(polygon, axis=0)
    corners = np.array(polygon) - center
    normal = np.linalg.svd(corners, full_matrices=False)[2][2]
    if normal @ np.cross(corners, np.roll(corners, -1, axis=0)).sum(axis=0) < 0:
        normal = -normal
    gap = float(np.abs(corners @ normal).max())
    uneven = ModelError(f"is not flat: its corners are up to {gap:.2g} mm from a common plane. "
                        "Divide the mesh's faces into triangles before importing it.")
    if gap > max(tolerance, source.rounding(polygon) * np.abs(normal).sum() if source else 0):
        raise uneven
    # A face with holes is one outline that leads to each hole and back.
    loops, path = [], {}
    for corner in map(tuple, polygon):
        if corner in path:
            loop = [corner]
            while next(reversed(path)) != corner:
                loop.append(path.popitem()[0])
            loops.append(loop[:1] + loop[:0:-1])
        path[corner] = None
    loops = [loop for loop in (*loops, list(path)) if len(loop) > 2]
    turns = [normal @ np.cross(loop - center, np.roll(loop - center, -1, axis=0)).sum(axis=0) for loop in map(np.array, loops)]
    outer = [loop for loop, turn in zip(loops, turns) if turn > 0]
    if len(outer) == 1:
        builder = BRepBuilderAPI_MakeFace(gp_Pln(gp_Pnt(*center), gp_Dir(*normal)), outline(outer[0]).wrapped, True)
        for loop, turn in zip(loops, turns):
            if turn <= 0:
                builder.Add(outline(loop).wrapped)
        if builder.IsDone():
            fix = ShapeFix_Face(builder.Face())
            fix.FixOrientation()
            ShapeFix_ShapeTolerance().LimitTolerance(fix.Face(), max(tolerance, gap * 1.001), 0.0, TopAbs_WIRE)
            face = cq.Face(fix.Face())
            if sound(face):
                if gap <= GEOMETRY_TOLERANCE_MM:
                    return [face]
                triangles = _split_polygon(polygon, corners - np.outer(corners @ normal, normal), normal, tolerance)
                faces = [cq.Face.makeFromWires(outline(triangle)) for triangle in triangles]
                if faces and all(map(sound, faces)):
                    return faces
                raise uneven
    raise ModelError("has no area or an outline that crosses or touches itself.")


def _split_polygon(polygon, flat, normal, tolerance):
    """Triangles between a polygon's corners that fill its outline, or none if it cannot be split.

    `flat` holds the corners moved onto the polygon's plane. The outline may be
    concave, and may lead to holes along edges that it follows both ways.
    """
    import numpy as np
    if len(polygon) > MAX_SPLIT_CORNERS:
        return []
    seen = {}
    names = np.array([seen.setdefault(tuple(corner), len(seen)) for corner in polygon])
    left = np.flatnonzero(names != np.roll(names, 1))
    triangles = []
    while len(left) > 3:
        points = flat[left]
        before, after = np.roll(points, 1, axis=0), np.roll(points, -1, axis=0)
        across = np.linalg.norm(after - before, axis=1)
        heights = np.cross(points - before, after - points) @ normal
        for ear in np.argsort(across, kind="stable"):
            if heights[ear] <= tolerance * across[ear]:
                continue
            corners = before[ear], points[ear], after[ear]
            inside = ~np.isin(names[left], names[left[[ear - 1, ear, (ear + 1) % len(left)]]])
            for start, end in zip(corners, corners[1:] + corners[:1]):
                side = end - start
                inside &= np.cross(side, points - start) @ normal >= -tolerance * np.linalg.norm(side)
            if not inside.any():
                break
        else:
            return []
        triangles.append([polygon[index] for index in left[[ear - 1, ear, (ear + 1) % len(left)]]])
        left = np.delete(left, ear)
    triangles.append([polygon[index] for index in left])
    return [triangle for triangle in triangles if _has_width(triangle, tolerance)]


def mesh_to_solid(polygons, cq, validate=True, source=None):
    """Sew closed faceted surfaces into exact BRep faces, retaining voids.

    Exporters write triangles without area: collapsed ones at poles and cone
    tips, and ones with all corners on one line, which join an edge to the
    split edge beside it. The faces around a triangle no wider than the sewing
    tolerance meet without it, so it is left out. Any wider gap still leaves
    the mesh open.

    `source` is the ObjMesh that the polygons come from, if any.
    """
    from OCP.BRep import BRep_Tool
    from OCP.BRepBuilderAPI import BRepBuilderAPI_Sewing
    from OCP.BRepExtrema import BRepExtrema_DistShapeShape
    from OCP.ShapeFix import ShapeFix_Solid
    tolerance = 1e-7
    sewing = BRepBuilderAPI_Sewing(tolerance)
    try:
        count = 0
        for index, polygon in enumerate(polygons):
            if not _has_width(polygon, tolerance):
                continue
            try:
                faces = _polygon_faces(polygon, source, tolerance, cq)
            except ModelError as error:
                place = f"The face at line {source.lines[index]:,}" if source else f"Triangle {index + 1:,}"
                raise ModelError(f"{place} of the imported mesh {error}") from None
            for face in faces:
                sewing.Add(face.wrapped)
            count += len(faces)
        if not count:
            raise ModelError("Import a nonempty closed mesh.")
        sewing.Perform()
        sewn = cq.Shape.cast(sewing.SewedShape())
        shells = sewn.Shells()
        if not shells or len(sewn.Faces()) != count or any(not BRep_Tool.IsClosed_s(shell.wrapped) for shell in shells):
            raise ModelError("The imported mesh is open or non-manifold; a closed watertight mesh is required.")
        solids = [cq.Shape.cast(ShapeFix_Solid().SolidFromShell(shell.wrapped)) for shell in shells]
        if any(not solid.isValid() or solid.Volume() <= 1e-10 for solid in solids):
            raise ModelError("The imported mesh could not be converted to valid closed solids.")
        # A sealed cavity is a second shell, not a second filled body. First
        # prove that shell surfaces are disjoint: one inside vertex alone can
        # misclassify an intersecting body as a cavity and discard its exterior.
        # Once connected closed boundaries cannot cross or touch, a point on
        # either boundary classifies the containment of that entire shell.
        samples = [solid.Vertices()[0].Center() for solid in solids]
        bounds = []
        for solid in solids:
            box = solid.BoundingBox()
            bounds.append((box.xmin, box.ymin, box.zmin, box.xmax, box.ymax, box.zmax))
        containers = [set() for _ in solids]
        for i, solid in enumerate(solids):
            for j in range(i):
                a, b = bounds[i], bounds[j]
                if any(a[axis + 3] < b[axis] - tolerance or b[axis + 3] < a[axis] - tolerance for axis in range(3)):
                    continue
                distance = BRepExtrema_DistShapeShape(shells[i].wrapped, shells[j].wrapped)
                if not distance.IsDone() or not math.isfinite(distance.Value()):
                    raise ModelError("The imported mesh's closed shells could not be classified reliably.")
                if distance.Value() <= tolerance:
                    raise ModelError("The imported mesh contains intersecting or touching closed shells; use disjoint bodies or fully enclosed cavities.")
                if solids[j].isInside(samples[i], tolerance):
                    containers[i].add(j)
                if solid.isInside(samples[j], tolerance):
                    containers[j].add(i)
        depths = [len(owners) for owners in containers]
        bodies = []
        for index, solid in enumerate(solids):
            if depths[index] % 2:
                continue
            voids = [other for j, other in enumerate(solids) if depths[j] == depths[index] + 1 and index in containers[j]]
            bodies.append(solid.cut(*voids) if voids else solid)
        result = bodies[0] if len(bodies) == 1 else cq.Compound.makeCompound(bodies)
        return validate_shape(result) if validate else trusted_input(result)
    except ModelError:
        raise
    except Exception as error:
        raise ModelError("The imported mesh could not be sewn into a closed faceted solid.") from error


def preview_step(spec, asset_directory, output, cq, threads):
    """Tessellate exact saved geometry; never evaluate a generated program."""
    if (set(spec) - {"operation", "stepAsset", "parts"} or spec.get("stepAsset") != "preview.step"):
        raise ModelError("Saved previews require the private preview.step asset and optional parts hierarchy.")
    import stat
    source = asset_directory / "preview.step"
    info = source.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 0 < info.st_size <= MAX_GEOMETRY_BYTES:
        raise ModelError("The saved STEP must be a regular private file of at most 512 MB.")
    data = source.read_bytes()
    if not data[:512].lstrip().startswith(b"ISO-10303-21;") or b"END-ISO-10303-21;" not in data[-512:]:
        raise ModelError("The saved STEP asset is incomplete.")
    configure_threads(threads)
    preview_stats = {}
    with validation_scope("saved_step", {"name": source.name, "format": "step"}):
        shape = import_step(source, cq, preview_stats=preview_stats)
    if spec.get("parts") is not None:
        shape._lad_parts = validate_parts(spec["parts"], len(shape.Solids()))
    preview = make_preview(shape, preview_stats=preview_stats)
    # Exporting again could change the exact model or its STEP entity order.
    # This file is temporary worker IPC, and retains the saved bytes verbatim.
    step = output / "model.step"
    step.write_bytes(data)
    brep = (output / "model.brep").resolve()
    write_brep(shape, brep)
    preview["brepPath"] = str(brep)
    return preview


def write_brep(shape, path):
    """Private session artifact: exact geometry, with no preview triangulation."""
    from OCP.BRepTools import BRepTools
    from OCP.TopTools import TopTools_FormatVersion
    if not BRepTools.Write_s(shape.wrapped, str(path), False, False,
                            TopTools_FormatVersion.TopTools_FormatVersion_VERSION_3):
        raise ModelError("The CAD engine could not retain the native solid for export.")


def read_brep(spec, asset_directory, cq, threads):
    """Read only the private, app-staged native geometry, without meshing.

    The app marks a solid `validatedNative` when this worker validated it before
    writing it; reading it again checks only that it holds closed solids. A
    serving worker reuses the solid for repeated requests with the same
    `nativeIdentity`.
    """
    if spec.get("brepAsset") != "source.brep":
        raise ModelError("Native operations require the private source.brep asset.")
    identity = spec.get("nativeIdentity") if _serving else None
    if identity is not None and (not isinstance(identity, str) or not 0 < len(identity) <= 4096):
        raise ModelError("The native solid identity is invalid.")
    if identity in _native_shapes:
        configure_threads(threads)
        shape = _native_shapes.pop(identity)
        _native_shapes[identity] = shape
        return shape
    import stat
    from OCP.BRep import BRep_Builder
    from OCP.BRepTools import BRepTools
    from OCP.TopoDS import TopoDS_Shape
    source = asset_directory / "source.brep"
    info = source.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 0 < info.st_size <= MAX_GEOMETRY_BYTES:
        raise ModelError("The native solid must be a regular private file of at most 512 MB.")
    with source.open("rb") as stream:
        if not stream.read(128).startswith(b"DBRep_DrawableShape\n"):
            raise ModelError("The native solid asset is invalid.")
    configure_threads(threads)
    wrapped = TopoDS_Shape()
    if not BRepTools.Read_s(wrapped, str(source), BRep_Builder()) or wrapped.IsNull():
        raise ModelError("The native solid asset could not be read.")
    shape = cq.Shape.cast(wrapped)
    if spec.get("validatedNative") is True:
        if shape.isNull() or not _only_solids(shape) or not 0 < len(_shape_entities(shape, "Solid")) <= 4_096:
            raise ModelError("The native solid asset does not contain the validated solids.")
    else:
        with validation_scope("native_artifact", {"name": source.name, "format": "brep"}):
            shape = validate_shape(shape)
    if identity is not None:
        _native_shapes[identity] = shape
        while len(_native_shapes) > NATIVE_CACHE_SIZE:
            _native_shapes.pop(next(iter(_native_shapes)))
    return shape


def selected_solids(spec, solids, required=False):
    indices = spec.get("solidIndices")
    if indices is None:
        if required:
            return []
        return list(range(len(solids)))
    if (not isinstance(indices, list) or len(indices) > len(solids)
            or any(isinstance(index, bool) or not isinstance(index, int) or not 0 <= index < len(solids) for index in indices)
            or len(set(indices)) != len(indices)):
        raise ModelError("The selected parts contain invalid or duplicate solid indices.")
    return indices


def export_solid_colors(records, solid_count):
    """Validate the complete color request before creating any export output."""
    if not isinstance(records, list) or len(records) > solid_count:
        raise ModelError("STEP colors must be a list of uniquely indexed solid colors.")
    colors = {}
    for record in records:
        if not isinstance(record, dict) or set(record) != {"solidIndex", "color"}:
            raise ModelError("Each STEP color must contain a solidIndex and a color.")
        index = record["solidIndex"]
        if isinstance(index, bool) or not isinstance(index, int) or not 0 <= index < solid_count or index in colors:
            raise ModelError("STEP colors contain invalid or duplicate solid indices.")
        colors[index] = validate_part_color(record["color"])
    return colors


def export_names(names, solid_count):
    """Check the names of an export: the design with its folders and parts, each
    a `name`, its own `solidIndices` and, unless it is a part, its `children`."""
    pending, owners = [names], []
    while pending:
        item = pending.pop()
        if (not isinstance(item, dict) or not {"name", "solidIndices"} <= set(item) <= {"name", "solidIndices", "children"}
                or not isinstance(item["name"], str) or not isinstance(item["solidIndices"], list)
                or not isinstance(item.get("children", []), list)):
            raise ModelError("The names of the exported parts are invalid.")
        owners += item["solidIndices"]
        pending += item.get("children", [])
    if any(type(index) is not int for index in owners) or sorted(owners) != list(range(solid_count)):
        raise ModelError("The names of the exported parts must include every solid once.")
    return names


def _step_string(text):
    """Text as a STEP file writes it (ISO 10303-21): in printable ASCII, with
    codes for other characters, of eight digits beyond the first 65,536."""
    def coded(characters):
        wide = ord(characters[0][0]) > 0xFFFF
        digits = characters[0].encode("utf-32-be" if wide else "utf-16-be").hex().upper()
        return f"\\X{4 if wide else 2}\\{digits}\\X0\\"

    text = text.replace("\\", "\\\\").replace("'", "''")
    text = re.sub("[^ -~\U00010000-\U0010ffff]+|[\U00010000-\U0010ffff]+", coded, text)
    return f"'{text}'".encode("ascii")


def _named_assembly(solids, names, indices, color, cq):
    """A design's tree of folders and parts with only the solids of `indices`,
    and the names to write for those the assembly has.

    CadQuery wants unique names, and OpenCascade's STEP writer neither codes
    them as STEP requires nor keeps the codes of a long one together. Theirs
    are therefore placeholders.
    """
    exported, texts = set(indices), []

    def named(name, shape=None, color=None):
        texts.append(_step_string(name))
        return cq.Assembly(shape, name=f"LAD-{len(texts) - 1}", color=color)

    def item(node):
        own = [index for index in node["solidIndices"] if index in exported]
        items = [child for child in map(item, node.get("children", [])) if child is not None]
        if own:
            # A part of several solids stays one part, with several bodies.
            shape = solids[own[0]] if len(own) == 1 else cq.Workplane().newObject([solids[index] for index in own])
            items.insert(0, named(node["name"], shape, color(own[0])))
        if not items or "children" not in node:
            return items[0] if items else None
        folder = named(node["name"])
        for child in items:
            folder.add(child)
        return folder

    return item(names), texts


def _export_assembly(assembly, path):
    """CadQuery's `exportAssembly`, which leaves a folder without a name where
    the folder around it holds it. Other programs then show it as a number."""
    from cadquery.occ_impl.assembly import toCAF
    from OCP.IFSelect import IFSelect_ReturnStatus
    from OCP.Interface import Interface_Static
    from OCP.STEPCAFControl import STEPCAFControl_Writer
    from OCP.STEPControl import STEPControl_StepModelType
    from OCP.TDataStd import TDataStd_Name
    from OCP.TDF import TDF_Label, TDF_LabelSequence
    from OCP.XCAFDoc import XCAFDoc_DocumentTool
    from OCP.XSControl import XSControl_WorkSession
    _, document = toCAF(assembly, True)
    tool, items = XCAFDoc_DocumentTool.ShapeTool_s(document.Main()), TDF_LabelSequence()
    tool.GetShapes(items)
    # The end of a loop over a sequence itself is a C++ exception, which takes milliseconds.
    for number in range(1, items.Length() + 1):
        held = TDF_LabelSequence()
        tool.GetComponents_s(items.Value(number), held)
        for position in range(1, held.Length() + 1):
            place, item, name = held.Value(position), TDF_Label(), TDataStd_Name()
            if tool.GetReferredShape_s(place, item) and item.FindAttribute(TDataStd_Name.GetID_s(), name):
                TDataStd_Name.Set_s(place, name.Get())
    writer = STEPCAFControl_Writer(XSControl_WorkSession(), False)
    writer.SetColorMode(True)
    writer.SetNameMode(True)
    for setting, value in (("write.surfacecurve.mode", 1), ("write.stepcaf.subshapes.name", 1)):
        Interface_Static.SetIVal_s(setting, value)
    for setting in ("xstep.cascade.unit", "write.step.unit"):
        Interface_Static.SetCVal_s(setting, "MM")
    writer.Transfer(document, STEPControl_StepModelType.STEPControl_AsIs)
    return writer.Write(str(path)) == IFSelect_ReturnStatus.IFSelect_RetDone


def _write_step_names(path, texts):
    """Put the names in the STEP file of a `_named_assembly`."""
    import mmap
    named = path.with_name(f"{path.name}.named")
    with (path.open("rb") as source, mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data,
          named.open("wb") as target):
        end = 0
        for match in re.finditer(rb"'LAD-(\d+)'", data):
            target.write(data[end:match.start()])
            target.write(texts[int(match[1])])
            end = match.end()
        target.write(data[end:])
    named.replace(path)


def write_step(solids, path, cq, colors=None, indices=None, names=None):
    """Use one STEP serializer for candidate verification and actual exports.

    Exports keep the design's `names` (see `export_names`).
    """
    indices = range(len(solids)) if indices is None else indices

    def color(index):
        value = (colors or {}).get(index)
        # The STEP writer stores alpha below 1 as surface transparency.
        return (cq.Color(value["red"], value["green"], value["blue"], value.get("alpha", 1))
                if value is not None else None)

    for index in indices:
        apply_geometry_tolerance(solids[index])
    if names is None:
        assembly = cq.Assembly(name="Parts")
        for index in indices:
            assembly.add(solids[index], name=f"Part {index + 1}", color=color(index))
    else:
        assembly, texts = _named_assembly(solids, names, indices, color, cq)
    try:
        with step_precision("write"):
            if not _export_assembly(assembly, path):
                raise ModelError("STEP export could not write the design parts; the CAD exporter reported failure.",
                                 diagnostic={"stage": "step_export"})
        if names is not None:
            _write_step_names(path, texts)
    except ModelError:
        raise
    except Exception as error:
        raise ModelError(f"STEP export failed: {type(error).__name__}: {error}",
                         diagnostic={"stage": "step_export"}) from error


def _spline_copy(solid):
    """An OCCT solid with splines in place of its offset and revolved geometry.

    None when there is nothing to replace. Everything else stays as it is, the
    splines are within 0.000001 mm, and the original does not change.
    """
    from OCP.GeomAbs import GeomAbs_C2
    from OCP.ShapeCustom import ShapeCustom, ShapeCustom_RestrictionParameters
    precision, degree, segments = 1e-6, 25, 100_000
    kinds = ShapeCustom_RestrictionParameters()
    kinds.ConvertExtrusionSurf = kinds.ConvertCurve3d = kinds.ConvertCurve2d = kinds.SegmentSurfaceMode = False
    # High limits leave the solid's own splines alone.
    kinds.GMaxDegree, kinds.GMaxSeg = degree, segments
    try:
        copy = ShapeCustom.BSplineRestriction_s(solid, precision, precision, degree, segments,
                                                GeomAbs_C2, GeomAbs_C2, True, False, kinds)
    except Exception:
        return None
    return None if copy.IsNull() or copy.IsSame(solid) else copy


def step_solids(solids, folder, cq, indices=None):
    """The solids to write to STEP: each as it is, or a spline copy if its own file reads back wrong.

    STEP stores no curves in a surface's parameters, so reading works out anew
    where each face lies on its surface. It can take the wrong part of an
    offset or revolved surface that closes in a point, as at a shelled corner
    whose radius is twice its fillet or at a round bend of a pipe, and it
    misplaces offset spline edges. Spline copies of these read back right.
    """
    import tempfile
    from OCP.TopLoc import TopLoc_Location
    from OCP.TopTools import TopTools_IndexedMapOfShape
    # Instances of one solid share its copy and its check.
    unplaced, copies, places = TopTools_IndexedMapOfShape(), {}, {}
    for index in range(len(solids)) if indices is None else indices:
        solid = solids[index].wrapped.Located(TopLoc_Location())
        key = unplaced.Add(solid)
        if key not in copies:
            copies[key] = _spline_copy(solid)
        if copies[key] is not None:
            places.setdefault(key, []).append(index)
    if not places:
        return solids

    def reads_back(solid, written, path):
        try:
            stats = {}
            validate_shape(solid, preview_stats=stats, exact=False)
            write_step([written], path, cq)
            validate_step_roundtrip(solid, cq, path, preview_stats=stats)
        except ModelError:
            return False
        return True

    result = list(solids)
    # A repeated build skips the exact checks it passed before, but this file is new.
    token = _validated_replay.set(False)
    try:
        with tempfile.TemporaryDirectory(prefix=".step-copy-", dir=folder) as directory:
            path = Path(directory) / "solid.step"
            for key, indices in places.items():
                placed = [cq.Shape.cast(copies[key].Moved(solids[index].wrapped.Location())) for index in indices]
                solid = solids[indices[0]]
                if not reads_back(solid, solid, path) and reads_back(solid, placed[0], path):
                    for index, copy in zip(indices, placed):
                        result[index] = copy
    finally:
        _validated_replay.reset(token)
    return result


def _misread_faces(solids, folder, cq):
    """The curved faces of a design that change or break in a STEP file of their own.

    Areas and gaps may differ as those of a whole part in `validate_step_roundtrip`.
    """
    import tempfile
    from OCP.BRepCheck import BRepCheck_Analyzer
    found = []
    curved = [(solid_index, index, face) for solid_index, solid in enumerate(solids)
              for index, face in enumerate(_shape_entities(solid, "Face")) if face.geomType() != "PLANE"]
    with tempfile.TemporaryDirectory(prefix=".step-face-", dir=folder) as directory:
        path = Path(directory) / "face.step"
        for solid_index, index, face in curved[:MAX_STEP_FACE_CHECKS]:
            area = _shape_measurements(face)[0]
            write_step([face], path, cq)
            with step_precision("read"):
                readback = cq.Compound.makeCompound(cq.importers.importStep(str(path)).vals())
            apply_geometry_tolerance(readback, _greatest_tolerance(face) + GEOMETRY_TOLERANCE_MM)
            if (not math.isclose(area, _shape_measurements(readback)[0], rel_tol=1e-6,
                                 abs_tol=4 * GEOMETRY_TOLERANCE_MM * math.sqrt(area))
                    or not BRepCheck_Analyzer(readback.wrapped, True, False, True).IsValid()):
                found.append({"entity": feature_id("face", solid_index, index), "surface": face.geomType().lower(),
                              "bounds": exact_bounds(face)})
                if len(found) == MAX_VALIDATION_FAILURES:
                    break
    return found


def write_verified_step(shape, path, cq, preview_stats, colors=None, names=None):
    """Write a design to STEP and check that it reads back as the same design.

    Only a file that does not is written again, with spline copies of the
    solids that need them. The design itself never changes.
    """
    solids = preview_stats["solids"]
    write_step(solids, path, cq, colors=colors, names=names)
    try:
        validate_step_roundtrip(shape, cq, path, preview_stats=preview_stats)
        return
    except ModelError as error:
        failure = error
    copies = step_solids(solids, path.parent, cq)
    if any(copy is not solid for copy, solid in zip(copies, solids)):
        write_step(copies, path, cq, colors=colors, names=names)
        try:
            validate_step_roundtrip(shape, cq, path, preview_stats=preview_stats)
            return
        except ModelError as error:
            failure = error
    try:
        faces = _misread_faces(copies, path.parent, cq)
    except Exception:
        faces = []  # The failure itself matters more than where it is.
    if not faces:
        raise failure
    lines = [str(failure), "Faces of the design that STEP does not preserve:"]
    lines += [f"solid[{face['entity']['solidIndex']}]/face[{face['entity']['localIndex']}] ({face['surface']}); bounds (mm): ["
              + ", ".join(f"{value:.9g}" for value in face["bounds"]) + "]" for face in faces]
    if any(face["surface"] == "sphere" for face in faces):
        lines.append("Turning the sphere a quarter turn about X, Y or Z before the Boolean usually avoids this.")
    raise ModelError("\n".join(lines), diagnostic={**(failure.diagnostic or {}), "designFaces": faces}) from failure


def _print_surface_samples(solid):
    """Area-weighted exact-surface normals; never create or read a mesh.

    Planes contribute their complete trimmed area. Curves use bounded UV
    quadrature, rejecting samples outside the face and weighting by the surface
    Jacobian before normalizing to its native area. Sampling is done once, not
    once per candidate orientation.
    """
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.BRepClass import BRepClass_FaceClassifier
    from OCP.BRepGProp import BRepGProp_Face
    from OCP.GeomAbs import (GeomAbs_Plane, GeomAbs_Cylinder, GeomAbs_Cone,
                             GeomAbs_Sphere, GeomAbs_Torus, GeomAbs_SurfaceOfRevolution)
    from OCP.TopAbs import TopAbs_IN, TopAbs_ON
    from OCP.gp import gp_Pnt, gp_Pnt2d, gp_Vec
    normals, points, weights, planes, axes = [], [], [], [], []
    for face in _shape_entities(solid, "Face"):
        area, center = _shape_measurements(face)
        if not math.isfinite(area) or area <= 0:
            continue
        adaptor = BRepAdaptor_Surface(face.wrapped)
        kind = adaptor.GetType()
        if kind == GeomAbs_Plane:
            normal = face.normalAt().toTuple()
            planes.append((normal, center, area, face))
            normals.append(normal); points.append(center); weights.append(area)
            continue
        if kind in (GeomAbs_Cylinder, GeomAbs_Cone, GeomAbs_Torus, GeomAbs_SurfaceOfRevolution):
            axis = {GeomAbs_Cylinder: adaptor.Cylinder, GeomAbs_Cone: adaptor.Cone,
                    GeomAbs_Torus: adaptor.Torus,
                    GeomAbs_SurfaceOfRevolution: adaptor.AxeOfRevolution}[kind]()
            if kind != GeomAbs_SurfaceOfRevolution:
                axis = axis.Axis()
            axes.append((axis.Direction().Coord(), area))
        surface = BRepGProp_Face(face.wrapped)
        u0, u1, v0, v1 = surface.Bounds()
        if not all(math.isfinite(value) for value in (u0, u1, v0, v1)):
            raise ModelError("A part has an unbounded surface and cannot be arranged for 3D printing.")
        # More angular samples for complete round surfaces; small blends use a
        # short rule. Midpoints avoid poles and periodic seams.
        nu = 12 if kind in (GeomAbs_Cylinder, GeomAbs_Cone, GeomAbs_Sphere, GeomAbs_Torus) else 6
        nv = 8 if kind in (GeomAbs_Sphere, GeomAbs_Torus) else 4
        classifier = BRepClass_FaceClassifier()
        point, normal = gp_Pnt(), gp_Vec()
        samples = []
        for refinement in (1, 2, 4):
            for i in range(nu * refinement):
                u = u0 + (u1 - u0) * (i + 0.5) / (nu * refinement)
                for j in range(nv * refinement):
                    v = v0 + (v1 - v0) * (j + 0.5) / (nv * refinement)
                    classifier.Perform(face.wrapped, gp_Pnt2d(u, v), 1e-7)
                    if classifier.State() not in (TopAbs_IN, TopAbs_ON):
                        continue
                    surface.Normal(u, v, point, normal)
                    jacobian = normal.Magnitude()
                    if jacobian > 1e-20 and math.isfinite(jacobian):
                        samples.append((tuple(value / jacobian for value in normal.Coord()),
                                        point.Coord(), jacobian))
            if samples:
                break
        if not samples:
            # Extremely thin trimmed patches can evade the bounded grid. Use a
            # point on a boundary p-curve, still evaluated on the exact surface.
            from OCP.BRepAdaptor import BRepAdaptor_Curve2d
            for edge in _shape_entities(face, "Edge"):
                curve = BRepAdaptor_Curve2d(edge.wrapped, face.wrapped)
                uv = curve.Value((curve.FirstParameter() + curve.LastParameter()) / 2)
                surface.Normal(uv.X(), uv.Y(), point, normal)
                jacobian = normal.Magnitude()
                if jacobian > 1e-20 and math.isfinite(jacobian):
                    samples.append((tuple(value / jacobian for value in normal.Coord()), point.Coord(), jacobian))
        if not samples:
            raise ModelError("A part's surface normals could not be evaluated for 3D printing.")
        scale = area / sum(sample[2] for sample in samples)
        for normal, point, jacobian in samples:
            normals.append(normal); points.append(point); weights.append(jacobian * scale)
    return normals, points, weights, planes, axes


def _print_candidates(solid, planes, axes, properties=None):
    """Shortlist geometry directions, grouping equivalent face/axis evidence."""
    import numpy as np
    from OCP.BRepGProp import BRepGProp
    from OCP.GProp import GProp_GProps
    grouped = {}

    def add(direction, importance=0):
        direction = np.asarray(direction, dtype=float)
        length = np.linalg.norm(direction)
        if not np.isfinite(length) or length < 1e-12:
            return
        direction /= length
        key = tuple(round(float(value), 6) for value in direction)
        if key in grouped:
            grouped[key][1] += importance
        else:
            grouped[key] = [direction, importance]

    for normal, _, area, _ in planes:
        add([-value for value in normal], area)
    for axis, area in axes:
        axis = np.asarray(axis)
        reference = np.eye(3)[np.argmin(np.abs(axis))]
        perpendicular = np.cross(axis, reference)
        for direction in (axis, perpendicular, np.cross(axis, perpendicular)):
            add(direction, area); add(-direction, area)
    # Limit only the ranked CAD shortlist; flat faces split into many pieces
    # accumulate their areas instead of receiving extra candidate votes.
    directions = [item[0] for item in sorted(grouped.values(), key=lambda item: -item[1])[:48]]
    grouped.clear()
    add((0, 0, 1))  # Keep the supplied pose first in equal-score ties.
    for direction in directions:
        add(direction)
    if properties is None:
        properties = GProp_GProps()
        BRepGProp.VolumeProperties_s(solid.wrapped, properties)
    principal = properties.PrincipalProperties()
    for axis in (principal.FirstAxisOfInertia(), principal.SecondAxisOfInertia(), principal.ThirdAxisOfInertia()):
        vector = np.asarray(axis.Coord())
        add(vector); add(-vector)
    for axis in np.eye(3):
        add(axis); add(-axis)
    # Deterministic equal-area sphere coverage supplies oblique/freeform poses.
    for index in range(32):
        z = 1 - 2 * (index + 0.5) / 32
        angle = index * math.pi * (3 - math.sqrt(5))
        radius = math.sqrt(1 - z * z)
        add((radius * math.cos(angle), radius * math.sin(angle), z))
    return np.asarray([item[0] for item in grouped.values()])


def _print_rotation(direction):
    from OCP.gp import gp_Quaternion, gp_Trsf, gp_Vec
    transform = gp_Trsf()
    transform.SetRotation(gp_Quaternion(gp_Vec(*direction), gp_Vec(0, 0, 1)))
    return transform


def _print_contact_is_stable(faces, direction, centroid, boundary_points=None):
    """Require gravity to fall inside real planar support, not a bounding box.

    A convex hull of native boundary points is conservative: its points lie on
    the actual contact faces, including circular rims and disconnected feet.
    This is a two-dimensional support polygon, with no solid tessellation.
    """
    import numpy as np
    from OCP.BRepAdaptor import BRepAdaptor_Curve
    from OCP.GeomAbs import GeomAbs_Line
    if boundary_points is None:
        boundary_points = {}
    points = []
    for face in faces:
        key = id(face)
        if key not in boundary_points:
            boundary = []
            for edge in _shape_entities(face, "Edge"):
                curve = BRepAdaptor_Curve(edge.wrapped)
                count = 1 if curve.GetType() == GeomAbs_Line else 16
                first, last = curve.FirstParameter(), curve.LastParameter()
                boundary.extend(curve.Value(first + (last - first) * index / count).Coord()
                                for index in range(count + 1))
            boundary_points[key] = boundary
        points.extend(boundary_points[key])
    if len(points) < 3:
        return False
    normal = np.asarray(direction)
    tangent = np.cross(normal, np.eye(3)[np.argmin(np.abs(normal))])
    tangent /= np.linalg.norm(tangent)
    other = np.cross(normal, tangent)
    relative = np.asarray(points) - np.asarray(centroid)
    projected = sorted(set(zip(relative @ tangent, relative @ other)))

    def cross(a, b, c):
        return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])

    lower, upper = [], []
    for chain, sequence in ((lower, projected), (upper, reversed(projected))):
        for point in sequence:
            while len(chain) >= 2 and cross(chain[-2], chain[-1], point) <= 0:
                chain.pop()
            chain.append(point)
    hull = lower[:-1] + upper[:-1]
    if len(hull) < 3:
        return False
    tolerance = max(1e-7, float(np.ptp(relative, axis=0).max()) * 1e-9)
    return all(cross(a, b, (0, 0)) > tolerance * math.hypot(b[0] - a[0], b[1] - a[1])
               for a, b in zip(hull, hull[1:] + hull[:1]))


def print_orientation(solid, cq):
    """Minimize a 45-degree overhang integral over the bounded CAD shortlist.

    Prefer a stable planar bed when one exists, then minimize overhang within
    those feasible poses. Otherwise an oblique pose balancing on an edge could
    beat every usable base. Smooth parts without a stable planar base retain
    the unrestricted search. All scoring varies the bed normal against fixed
    CAD samples; exact contact checks use shared native reference-frame locations.
    """
    import numpy as np
    from OCP.BRepGProp import BRepGProp
    from OCP.GProp import GProp_GProps
    normals, points, weights, planes, axes = _print_surface_samples(solid)
    properties = GProp_GProps()
    BRepGProp.VolumeProperties_s(solid.wrapped, properties)
    spanned = _spanned_faces(solid)
    centroid = (_shape_measurements(solid, volume=True, spanned=spanned)[1] if spanned[0]
                else properties.CentreOfMass().Coord())
    directions = _print_candidates(solid, planes, axes, properties)
    normals, points, weights = np.asarray(normals), np.asarray(points), np.asarray(weights)
    # Centre the dot products to preserve precision for parts far from origin.
    origin = points[0].copy()
    points -= origin
    costs = np.zeros(len(directions))
    lows, highs = np.full(len(directions), np.inf), np.full(len(directions), -np.inf)
    threshold = math.sqrt(0.5)
    # Bounded intermediate storage on large assemblies.
    for start in range(0, len(weights), 2048):
        block = slice(start, start + 2048)
        penalties = np.maximum(0, -normals[block] @ directions.T - threshold)
        costs += weights[block] @ (penalties * penalties)
        heights = points[block] @ directions.T
        lows = np.minimum(lows, heights.min(axis=0)); highs = np.maximum(highs, heights.max(axis=0))
    possible_contacts = [[] for _ in directions]
    contact_limits = np.zeros(len(directions))
    for normal, center, area, face in planes:
        normal = np.asarray(normal)
        candidates = np.flatnonzero(directions @ normal < -1 + 1e-10)
        for index in candidates:
            height = float((np.asarray(center) - origin) @ directions[index])
            tolerance = max(1e-6, (highs[index] - lows[index]) * 1e-8)
            if height > lows[index] + tolerance:
                continue
            possible_contacts[index].append((height, area, tolerance, face))
            contact_limits[index] += area
    relief = (1 - threshold) ** 2
    lower_costs = np.maximum(0, costs - contact_limits * relief)
    epsilon = max(1e-10, float(weights.sum()) * 1e-9)
    heights = highs - lows
    # Evaluate optimistic scores first. Once a pose cannot beat the verified
    # winner, skip its native extrema. This matters on spline-heavy assemblies,
    # where each exact bound is much dearer than all the cached dot products.
    order = sorted(range(len(directions)), key=lambda index:
                   (round(float(lower_costs[index]) / epsilon), -contact_limits[index], heights[index], index))
    best, best_cost, best_contact = None, math.inf, -1.0
    support_bounds = {}
    verified_contacts, boundary_points = {}, {}
    for require_stable_bed in (True, False):
        for index in order:
            if lower_costs[index] > best_cost + epsilon:
                continue
            if lower_costs[index] >= best_cost - epsilon and contact_limits[index] < best_contact - 1e-10:
                continue
            if require_stable_bed:
                # A subset of these possible faces cannot provide a larger
                # support hull. Reject impossible support before native extrema.
                faces = [entry[3] for entry in possible_contacts[index]]
                if not _print_contact_is_stable(faces, directions[index], centroid, boundary_points):
                    continue
            if index not in verified_contacts:
                contacts = []
                if possible_contacts[index]:
                    located = solid.moved(cq.Location(_print_rotation(directions[index])))
                    support_bounds[index] = exact_bounds(located)
                    bottom = support_bounds[index][2] - float(origin @ directions[index])
                    contacts = [entry for entry in possible_contacts[index]
                                if abs(entry[0] - bottom) <= entry[2]]
                verified_contacts[index] = contacts
            contacts = verified_contacts[index]
            if require_stable_bed and not _print_contact_is_stable(
                    [entry[3] for entry in contacts], directions[index], centroid, boundary_points):
                continue
            contact = sum(entry[1] for entry in contacts)
            cost = max(0, costs[index] - contact * relief)
            if (cost < best_cost - epsilon or
                    (abs(cost - best_cost) <= epsilon and
                     (best is None or (-contact, heights[index], index) < (-best_contact, heights[best], best)))):
                best, best_cost, best_contact = index, cost, contact
        if best is not None:
            break
    rotation = _print_rotation(directions[best])
    return rotation, support_bounds.get(best) or exact_bounds(solid.moved(cq.Location(rotation)))


def _print_matrix(transform):
    """Row-major 4x4 rigid matrix acting on column position vectors."""
    return [transform.Value(row, column) for row in range(1, 4) for column in range(1, 5)] + [0.0, 0.0, 0.0, 1.0]


def print_orientations(solids, cq, pins=None):
    """Orient each exact solid for printing, independently of the others.

    Returns one (matrix, bounds) pair per solid: a world-space rigid delta from
    the built solid to its printing orientation, and the oriented solid's exact
    bounds. A pinned outward bed direction replaces the overhang search for its
    solid. Rigid locations preserve analytic geometry, native solid order and
    colors; no Boolean operation, tessellation or change to the design is
    needed. Placement on the bed is left to the caller.
    """
    from OCP.gp import gp_Ax1, gp_Dir, gp_Pnt, gp_Trsf, gp_Vec
    results = []
    oriented_instances = {}
    for position, solid in enumerate(solids):
        pin = pins[position] if pins is not None else None
        pin = tuple(pin) if pin is not None else None
        # Assembly instances often share native geometry and rotation. Remove
        # translation only, retaining the supplied build direction and sphere
        # candidates. Reuse within this request, with an equality collision
        # guard; never retain measurements on mutable shapes or across builds.
        pose = solid.wrapped.Location().Transformation()
        canonical = solid.located(cq.Location())
        rotation = tuple(pose.Value(row, column) for row in range(1, 4) for column in range(1, 4))
        key = (hash(canonical.wrapped), solid.wrapped.Orientation(), rotation, pin)
        shift = gp_Trsf()
        shift.SetTranslation(gp_Vec(*(-pose.Value(row, 4) for row in range(1, 4))))
        match = next((entry for entry in oriented_instances.get(key, ())
                      if entry[0].wrapped.IsPartner(solid.wrapped)), None)
        if match is None:
            pose.SetTranslationPart(gp_Vec())
            unshifted = solid.located(cq.Location(pose))
            if pin is None:
                turn, bounds = print_orientation(unshifted, cq)
            else:
                turn = _print_rotation(tuple(-value for value in pin))
                bounds = exact_bounds(unshifted.moved(cq.Location(turn)))
            width, depth = bounds[3] - bounds[0], bounds[4] - bounds[1]
            # In-plane quarter turns reduce long narrow rows without changing
            # the printing direction or overhang score.
            if depth > width:
                quarter = gp_Trsf()
                quarter.SetRotation(gp_Ax1(gp_Pnt(), gp_Dir(0, 0, 1)), math.pi / 2)
                turn = quarter.Multiplied(turn)
                bounds = [-bounds[4], bounds[0], bounds[2], -bounds[1], bounds[3], bounds[5]]
            oriented_instances.setdefault(key, []).append((solid, turn, bounds))
        else:
            _, turn, bounds = match
        results.append((_print_matrix(turn.Multiplied(shift)), [float(value) for value in bounds]))
    return results


def print_orient_brep(spec, asset_directory, cq, threads):
    """Printing orientations of the requested native solids, without meshing."""
    if set(spec) - NATIVE_SOURCE_FIELDS - {"operation", "solidIndices", "printDown"}:
        raise ModelError("The printing orientation request contains unsupported fields.")
    shape = read_brep(spec, asset_directory, cq, threads)
    solids = _shape_entities(shape, "Solid")
    indices = selected_solids(spec, solids)
    records = spec.get("printDown", [])
    if not isinstance(records, list) or len(records) > len(solids):
        raise ModelError("Pinned printing directions must be a list of uniquely indexed solids.")
    pins = {}
    for record in records:
        if not isinstance(record, dict) or set(record) != {"solid", "direction"}:
            raise ModelError("Each pinned printing direction requires a solid index and a direction.")
        index = record["solid"]
        if isinstance(index, bool) or not isinstance(index, int) or not 0 <= index < len(solids) or index in pins:
            raise ModelError("Pinned printing directions contain invalid or duplicate solid indices.")
        pins[index] = print_down_direction(record["direction"])
    oriented = print_orientations([solids[index] for index in indices], cq, [pins.get(index) for index in indices])
    return {"orientations": [{"solid": index, "matrix": matrix, "bounds": bounds}
                             for index, (matrix, bounds) in zip(indices, oriented)]}


def export_brep(spec, asset_directory, output, cq, threads):
    """Create whole or selected STEP without replaying or tessellating."""
    if (set(spec) - NATIVE_SOURCE_FIELDS - {"operation", "solidIndices", "solidColors", "individualParts", "solidTransforms", "names"}
            or spec.get("brepAsset") != "source.brep"):
        raise ModelError("STEP export requires the private source.brep asset.")
    shape = read_brep(spec, asset_directory, cq, threads)
    solids = posed_solids(shape.Solids(), spec.get("solidTransforms", []), cq)
    indices = selected_solids(spec, solids)
    colors = export_solid_colors(spec.get("solidColors", []), len(solids))
    names = export_names(spec["names"], len(solids)) if "names" in spec else None
    if not indices:
        raise ModelError("Select at least one part to export.")
    parts = spec.get("individualParts")
    if "individualParts" in spec:
        if not isinstance(parts, list) or not 1 <= len(parts) <= len(indices):
            raise ModelError("Individual STEP files require a nonempty list of available parts.")
        used, selected = set(), set(indices)
        for part in parts:
            if (not isinstance(part, list) or not part
                    or any(isinstance(index, bool) or not isinstance(index, int)
                           or index not in selected for index in part)
                    or len(set(part)) != len(part) or used.intersection(part)):
                raise ModelError("Individual STEP files must contain distinct selected parts.")
            used.update(part)
        if used != selected:
            raise ModelError("Individual STEP files must include every selected part exactly once.")
    if set(indices) != set(range(len(solids))):
        chosen = [solids[index] for index in indices]
        shape = chosen[0] if len(chosen) == 1 else cq.Compound.makeCompound(chosen)
    else:
        indices = list(range(len(solids)))
    report = {"solids": len(shape.Solids()), "faces": len(shape.Faces())}
    solids = step_solids(solids, output, cq, indices)
    if parts is not None:
        files, total = [], 0
        for position, part in enumerate(parts):
            name = f"part-{position:04d}.step"
            step = output / name
            write_step(solids, step, cq, colors=colors, indices=part, names=names)
            size = step.stat().st_size
            if size < 100 or size > MAX_GEOMETRY_BYTES - total:
                raise ModelError("The exported STEP parts are invalid or exceed 512 MB in total.")
            total += size
            files.append({"path": name, "solidIndices": part})
        report["partFiles"] = files
    else:
        write_step(solids, output / "model.step", cq, colors=colors, indices=indices, names=names)
    return report


def face_drawing_plane(face, cq):
    """Frame a planar face as seen from outside its solid.

    Local Z is the oriented outward normal. Local Y follows world +Z projected
    onto the face, so side faces read upright; horizontal faces keep world +X to
    the right. The origin is the face's area centroid, the same center its
    measurements report. Projecting it onto the exact plane keeps axis-aligned
    drawings at exactly zero depth.
    """
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    normal = face.normalAt()
    up = cq.Vector(0, 0, 1) - normal * normal.z
    x_dir = up.normalized().cross(normal) if up.Length > 1e-7 else cq.Vector(1, 0, 0)
    point = cq.Vector(BRepAdaptor_Surface(face.wrapped).Plane().Location())
    center = cq.Vector(*_shape_measurements(face)[1])
    return cq.Plane(center - normal * (center - point).dot(normal), x_dir, normal)


def _dxf_edge(edge, cq):
    """An edge CadQuery can draw, with the parameters of the edge given.

    Lines, circles, ellipses, Bézier curves and splines are drawn exactly.
    CadQuery cannot draw a hyperbola or parabola, whose whole curve is
    infinite, nor a spline of too high a degree, as filleting leaves and as it
    makes of an offset curve. These become cubic splines within
    DXF_CURVE_TOLERANCE_MM.

    CadQuery cuts the edge's range out of its curve with OpenCascade's
    SplitBSplineCurve, which returns a different curve when a periodic
    spline's range falls short of the full period by less than its tolerance.
    Reading a closed edge from BREP text leaves it such a range: the end
    parameter can be one rounding step off. A periodic spline's edge therefore
    moves to the same curve without its period.
    """
    from OCP.Approx import Approx_Curve3d
    from OCP.BRepAdaptor import BRepAdaptor_Curve
    from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeEdge
    from OCP.GeomAbs import (GeomAbs_BezierCurve, GeomAbs_BSplineCurve, GeomAbs_C1, GeomAbs_Circle,
                             GeomAbs_Ellipse, GeomAbs_Line)
    from OCP.Precision import Precision
    adaptor = BRepAdaptor_Curve(edge.wrapped)
    kind = adaptor.GetType()
    if kind in (GeomAbs_Line, GeomAbs_Circle, GeomAbs_Ellipse):
        return edge
    if kind not in (GeomAbs_BezierCurve, GeomAbs_BSplineCurve) or adaptor.Degree() > MAX_DXF_SPLINE_DEGREE:
        approximation = Approx_Curve3d(adaptor, DXF_CURVE_TOLERANCE_MM, GeomAbs_C1, 1000, 3)
        return cq.Edge(BRepBuilderAPI_MakeEdge(approximation.Curve()).Edge())
    if kind == GeomAbs_BezierCurve:
        return edge
    curve = adaptor.BSpline()
    if not curve.IsPeriodic():
        return edge
    first, last = adaptor.FirstParameter(), adaptor.LastParameter()
    curve.SetOrigin(first, Precision.PConfusion_s())
    curve.SetNotPeriodic()
    return cq.Edge(BRepBuilderAPI_MakeEdge(
        curve, max(first, curve.FirstParameter()), min(last, curve.LastParameter())).Edge())


def _dxf_deviation(entity, edge, plane):
    """The largest distance between a DXF entity and the edge it draws, at
    equal fractions of their parameter ranges.

    An entity's parameter is a linear function of its edge's, in the same or
    the opposite direction. A full circle or ellipse records no start.
    """
    import numpy as np
    from ezdxf.math import BSpline, Vec3
    from OCP.BRepAdaptor import BRepAdaptor_Curve
    kind, fractions = entity.dxftype(), np.linspace(0, 1, 17)
    if kind == "SPLINE":
        curve = BSpline(entity.control_points, entity.dxf.degree + 1, entity.knots, entity.weights or None)
        knots = np.unique(curve.knots())
        # Enough points in every span to tell two polynomials apart.
        steps = np.arange(curve.order) / curve.order
        parameters = np.append((knots[:-1, None] + np.diff(knots)[:, None] * steps).ravel(), knots[-1])
        fractions = (parameters - knots[0]) / (knots[-1] - knots[0])
        drawn = curve.points(parameters)
    elif kind == "LINE":
        drawn = [entity.dxf.start.lerp(entity.dxf.end, fraction) for fraction in fractions]
    elif kind == "ARC":
        start, end = entity.dxf.start_angle, entity.dxf.end_angle
        drawn = entity.vertices(start + (end - start) % 360 * fractions)
    elif kind == "ELLIPSE":
        start, end = entity.dxf.start_param, entity.dxf.end_param
        drawn = entity.vertices(start + (end - start if end > start else end - start + math.tau) * fractions)

    adaptor, to_drawing = BRepAdaptor_Curve(edge.wrapped), plane.fG.wrapped.Trsf()
    first, last = adaptor.FirstParameter(), adaptor.LastParameter()
    exact = [Vec3(adaptor.Value(first + (last - first) * fraction).Transformed(to_drawing).Coord())
             for fraction in fractions]
    if kind == "CIRCLE":
        center, radius = entity.dxf.center, entity.dxf.radius
        drawn = [center + Vec3(point.x - center.x, point.y - center.y).normalize(radius) for point in exact]
    elif kind == "ELLIPSE" and edge.IsClosed():
        drawn = entity.vertices(entity.construction_tool().params_from_vertices(exact))

    def deviation(points):
        return max(a.distance(b) for a, b in zip(points, drawn))

    drawn = list(drawn)
    return min(deviation(exact), deviation(exact[::-1]))


def export_face_dxf(spec, asset_directory, output, cq, threads):
    """Draw one planar face as a true-size 2D DXF, without replaying or meshing.

    Face indices follow the native topology order of previews and measurements.
    Lines, circles, arcs and ellipses remain analytic. Other curves become
    splines: exact ones, or within DXF_CURVE_TOLERANCE_MM where `_dxf_edge`
    must approximate them.
    """
    if set(spec) - NATIVE_SOURCE_FIELDS - {"operation", "feature"}:
        raise ModelError("The DXF export request contains unsupported fields.")
    feature = spec.get("feature")
    if not isinstance(feature, dict) or set(feature) != {"kind", "solidIndex", "localIndex"} or feature["kind"] != "face":
        raise ModelError("DXF export requires one selected face.")
    owner, local = feature["solidIndex"], feature["localIndex"]
    if isinstance(owner, bool) or not isinstance(owner, int) or isinstance(local, bool) or not isinstance(local, int):
        raise ModelError("The selected face reference is invalid.")
    shape = read_brep(spec, asset_directory, cq, threads)
    solids = _shape_entities(shape, "Solid")
    faces = _shape_entities(solids[owner], "Face") if 0 <= owner < len(solids) else []
    if not 0 <= local < len(faces):
        raise ModelError("The selected face is missing.")
    face = faces[local]
    if face.geomType() != "PLANE":
        raise ModelError("Only a flat face can be exported as a DXF drawing.")
    from cadquery.occ_impl.exporters.dxf import DxfDocument
    from ezdxf import zoom
    document, plane = DxfDocument(), face_drawing_plane(face, cq)
    edges = [edge for wire in face.Wires() for edge in wire]
    # The exporter moves a workplane's contents from its plane onto the
    # drawing's XY plane. A bare shape would also skip its spline conversion.
    try:
        document.add_shape(cq.Workplane(plane).add([_dxf_edge(edge, cq) for edge in edges]))
    except Exception as error:
        raise ModelError("An edge of the selected face has a curve that cannot be drawn as DXF.") from error
    for edge, entity in zip(edges, document.msp, strict=True):
        if entity.dxftype() == "ELLIPSE" and edge.IsClosed():
            # Only these parameters mean a full ellipse to every reader, wherever its edge starts.
            entity.dxf.start_param, entity.dxf.end_param = 0, math.tau
    if any(not _dxf_deviation(entity, edge, plane) <= GEOMETRY_TOLERANCE_MM
           for edge, entity in zip(edges, document.msp, strict=True)):
        raise ModelError("The DXF drawing does not follow the edges of the selected face.")
    zoom.extents(document.msp)
    path = output / "face.dxf"
    document.document.saveas(path)
    if not 100 <= path.stat().st_size <= MAX_GEOMETRY_BYTES:
        raise ModelError("The DXF drawing is invalid or exceeds 512 MB.")
    return {"entities": len(document.msp)}


def crossed_origin(first, last):
    """The multiple of 2π inside a parameter range, or None."""
    from OCP.Precision import Precision
    tolerance = Precision.PConfusion_s()
    origin = math.tau * (math.floor((first + tolerance) / math.tau) + 1)
    return origin if origin < last - tolerance else None


def box_gaps(first, second):
    """Distances between axis-aligned boxes, given as arrays of their lowest
    and highest corners."""
    import numpy as np
    return np.linalg.norm(np.maximum(0.0, np.maximum(first[0] - second[1], second[0] - first[1])), axis=-1)


class DistanceShape:
    """What ClosestPoints needs of a shape, in the coordinates it has without
    its location, so that every pose of the shape shares it."""

    def __init__(self, shape, cq):
        from OCP.TopLoc import TopLoc_Location
        self.cq = cq
        self.shape = cq.Shape.cast(shape.wrapped.Located(TopLoc_Location()))
        self.box = self._bounds(self.shape.wrapped)

    @cached_property
    def projection(self):
        """An extrema solver for the points projected onto this shape. A
        solid is its boundary here, so no point is classified against it."""
        from OCP.BRepExtrema import BRepExtrema_DistShapeShape
        solver, shape = BRepExtrema_DistShapeShape(), self.shape
        if shape.ShapeType() == "Solid":
            shape = self.cq.Compound.makeCompound(_shape_entities(shape, "Shell"))
        solver.LoadS1(shape.wrapped)
        return solver

    @cached_property
    def curves(self):
        from OCP.BRepAdaptor import BRepAdaptor_Curve
        return [BRepAdaptor_Curve(edge.wrapped) for edge in _shape_entities(self.shape, "Edge")]

    @cached_property
    def pieces(self):
        """Pieces of the edges: their curves, parameter ranges, whether each
        is on a line or circle, samples, and boxes around them."""
        import numpy as np
        from OCP.GeomAbs import GeomAbs_BSplineCurve, GeomAbs_Circle, GeomAbs_Line
        curves, ranges = [], []
        for curve in self.curves:
            count = 1 + curve.NbKnots() // 8 if curve.GetType() == GeomAbs_BSplineCurve else 1
            bounds = np.linspace(curve.FirstParameter(), curve.LastParameter(), count + 1)
            curves += [curve] * count
            ranges += zip(bounds, bounds[1:])
        ranges = np.array(ranges).reshape(-1, 2)
        simple = np.array([curve.GetType() in (GeomAbs_Line, GeomAbs_Circle) for curve in curves], bool)
        points, steps = self.sampled(curves, ranges, 33)
        return curves, ranges, simple, points, (points.min(axis=1) - steps, points.max(axis=1) + steps)

    @staticmethod
    def sampled(curves, ranges, count):
        """Points at even parameters of each curve's range, and the longest
        distance between two neighbors, as a column."""
        import numpy as np
        points = np.array([[curve.Value(value).Coord() for value in values] for curve, values in
                           zip(curves, np.linspace(*ranges.T, count, axis=1).tolist())]).reshape(-1, count, 3)
        return points, np.linalg.norm(np.diff(points, axis=1), axis=2).max(axis=1)[:, None]

    @cached_property
    def surfaces(self):
        from OCP.BRepAdaptor import BRepAdaptor_Surface
        return [BRepAdaptor_Surface(face.wrapped) for face in _shape_entities(self.shape, "Face")]

    @cached_property
    def analytic_gaps(self):
        """The cylinders, cones, spheres and tori with minima the solver
        misses, as one array per property, or None. The properties are the
        lowest and highest corners of their boxes, a point and the direction
        of their axes, the radius and angle of a straight profile or the
        center and radius of a round one, whether it is round, whether lines
        and circles are solved in closed form, and whether minima are only
        missed for points beyond the apex of a cone."""
        import numpy as np
        from OCP.GeomAbs import GeomAbs_Cone, GeomAbs_Cylinder, GeomAbs_Sphere, GeomAbs_Torus
        faces = []
        for surface in self.surfaces:
            kind = surface.GetType()
            if kind == GeomAbs_Cylinder:
                shape = surface.Cylinder()
                profile = (shape.Radius(), 0.0, False, True)
            elif kind == GeomAbs_Cone:
                shape = surface.Cone()
                profile = (shape.RefRadius(), shape.SemiAngle(), False, False)
            elif kind == GeomAbs_Sphere:
                shape = surface.Sphere()
                profile = (0.0, shape.Radius(), True, True)
            elif kind == GeomAbs_Torus:
                shape = surface.Torus()
                profile = (shape.MajorRadius(), shape.MinorRadius(), True, False)
            else:
                continue
            crossed = crossed_origin(surface.FirstUParameter(), surface.LastUParameter()) is not None or (
                kind == GeomAbs_Torus and crossed_origin(surface.FirstVParameter(), surface.LastVParameter()) is not None)
            if crossed or kind == GeomAbs_Cone:
                axis, box = shape.Position().Axis(), self._bounds(surface.Face())
                faces.append((box.CornerMin().Coord(), box.CornerMax().Coord(), axis.Location().Coord(),
                              axis.Direction().Coord(), *profile, not crossed))
        return [np.array(values) for values in zip(*faces)] or None

    @cached_property
    def other_surfaces(self):
        """The surfaces that are neither flat nor analytic, with their faces'
        bounding boxes."""
        from OCP.GeomAbs import GeomAbs_Cone, GeomAbs_Cylinder, GeomAbs_Plane, GeomAbs_Sphere, GeomAbs_Torus
        analytic = (GeomAbs_Plane, GeomAbs_Cylinder, GeomAbs_Cone, GeomAbs_Sphere, GeomAbs_Torus)
        return [(surface, self._bounds(surface.Face())) for surface in self.surfaces if surface.GetType() not in analytic]

    @cached_property
    def arc_gaps(self):
        """The circular and elliptical edges that cross the origin of their
        angle: curves, ranges below the origin, and the edges' bounding boxes."""
        from OCP.BRep import BRep_Tool
        from OCP.GeomAbs import GeomAbs_Circle, GeomAbs_Ellipse
        arcs = [(curve, crossed_origin(curve.FirstParameter(), curve.LastParameter())) for curve in self.curves
                if curve.GetType() in (GeomAbs_Circle, GeomAbs_Ellipse)]
        return [(BRep_Tool.Curve_s(curve.Edge(), 0.0, 0.0), curve.FirstParameter(), origin, self._bounds(curve.Edge()))
                for curve, origin in arcs if origin is not None]

    @staticmethod
    def _bounds(shape):
        from OCP.Bnd import Bnd_Box
        from OCP.BRepBndLib import BRepBndLib
        box = Bnd_Box()
        BRepBndLib.Add_s(shape, box)
        return box


class ClosestPoints:
    """Finds the closest points OpenCascade's extrema solver misses.

    To pair an edge with a cylinder, cone, sphere or torus, the solver maps
    points of the edge to surface parameters in [0, 2π), and moves them all up
    a period when the face's range ends beyond 2π. If the range also starts
    below 2π, as on a rim revolved from one arc, no minimum between its start
    and 2π is found. Points beyond the apex of a cone, along its axis, are
    mapped to the wrong side of it. Circular and elliptical edges have the
    first gap in their own angle when paired with any other curved surface.
    Points near the minima in these gaps are found here.

    From there, and from the solver's result, which can be off where it
    samples too coarsely or underestimates a face's bounding box, the closest
    points move until each is the nearest to the other. The result is always
    the distance between two points of the shapes, so it can only correct an
    overstated distance.
    """

    def __init__(self, cq):
        self.cq = cq
        self.shapes = {}

    def nearer(self, first, second, distance, points, owners):
        """The shorter (distance, points, supporting subshapes, owners), or
        None if the given distance is the minimum.

        `first` and `second` map stable keys to each side's located shapes.
        `owners` are the keys of the shapes with the given closest points.
        """
        from OCP.Precision import Precision
        sides = []
        for group in (first, second):
            for key, shape in group.items():
                if key not in self.shapes:
                    self.shapes[key] = DistanceShape(shape, self.cq)
            sides.append({key: (self.shapes[key], shape.wrapped.Location()) for key, shape in group.items()})
        limit, best = distance - Precision.Confusion_s(), None
        starts = [] if None in owners else [(0.0, points[0], owners, False)]
        boxes = [{key: shape.box.Transformed(location.Transformation()) for key, (shape, location) in side.items()}
                 for side in sides]
        for a, b in ((a, b) for a in first for b in second if boxes[0][a].Distance(boxes[1][b]) < limit):
            for reverse in (False, True):
                pair = (sides[0][a], sides[1][b])[::-1 if reverse else 1]
                starts += [(bound, point, [a, b], reverse) for bound, point in self._missed(*pair, limit)]
        for bound, point, owners, reverse in sorted(starts, key=lambda start: start[0]):
            if bound >= limit:
                break
            pair = (sides[0][owners[0]], sides[1][owners[1]])[::-1 if reverse else 1]
            found = self._settled(*pair, point)
            if found is not None and found[0] < limit:
                limit = found[0] - Precision.Confusion_s()
                best = (found[0], *(ends[::-1 if reverse else 1] for ends in found[1:]), owners)
        return best

    def _missed(self, edged, faced, limit):
        """Points of the first shape's edges near a minimum the solver misses
        on the second shape's faces, each with a lower bound of the distance
        there, if that is below the limit."""
        from OCP.Extrema import Extrema_ExtCS, Extrema_POnCurv, Extrema_POnSurf
        from OCP.GeomAdaptor import GeomAdaptor_Curve
        from OCP.gp import gp_Pnt
        from OCP.Precision import Precision
        (edged, edged_location), (faced, faced_location) = edged, faced
        starts, to_faces = [], faced_location.Inverted().Multiplied(edged_location).Transformation()
        if edged.curves and faced.analytic_gaps:
            starts += [(bound, gp_Pnt(*point).Transformed(edged_location.Transformation()))
                       for bound, point in self._near_analytic(edged.pieces, faced.analytic_gaps, to_faces, limit)]
        for curve, first, last, box in edged.arc_gaps if faced.other_surfaces else ():
            arc, box = GeomAdaptor_Curve(curve.Transformed(to_faces), first, last), box.Transformed(to_faces)
            for surface, face_box in faced.other_surfaces:
                if box.Distance(face_box) >= limit:
                    continue
                extrema = Extrema_ExtCS(arc, surface, Precision.PConfusion_s(), Precision.PConfusion_s())
                if not extrema.IsDone() or extrema.IsParallel():
                    continue
                for index in range(1, extrema.NbExt() + 1):
                    distance = math.sqrt(extrema.SquareDistance(index))
                    if distance < limit:
                        on_edge = Extrema_POnCurv()
                        extrema.Points(index, on_edge, Extrema_POnSurf())
                        starts.append((distance, on_edge.Value().Transformed(faced_location.Transformation())))
        return [(bound, point.Coord()) for bound, point in starts]

    @staticmethod
    def _near_analytic(pieces, gaps, to_faces, limit):
        """The part of _missed for analytic faces, in the edges' coordinates.

        The distance to a face is at least that to its whole surface, and
        that to its box. The least of either along an edge is found among
        samples, then among finer ones around each low one.
        """
        import numpy as np
        curves, ranges, simple, samples, corners = pieces
        low, high, origins, axes, sizes, others, rounded, solved, beyond = gaps
        matrix = np.array([[to_faces.Value(row, column) for column in range(1, 5)] for row in range(1, 4)])
        turn, shift = matrix[:, :3].T, matrix[:, 3]

        def distances(points, faces):
            points = points @ turn + shift
            offsets = points - origins[faces, None]
            heights = (offsets * axes[faces, None]).sum(axis=2)
            radii = np.linalg.norm(offsets - heights[..., None] * axes[faces, None], axis=2)
            size, other = sizes[faces, None], others[faces, None]
            result = np.abs(np.where(rounded[faces, None], np.hypot(radii - size, heights) - other,
                                     (radii - size) * np.cos(other) - heights * np.sin(other)))
            result = np.maximum(result, box_gaps((points, points), (low[faces, None], high[faces, None])))
            return np.where(beyond[faces, None] & (size + heights * np.tan(other) >= 0.0), np.inf, result)

        center, half = (corners[0] + corners[1]) / 2 @ turn + shift, (corners[1] - corners[0]) / 2 @ np.abs(turn)
        boxes = center - half, center + half
        faces = np.flatnonzero((box_gaps((low, high), (boxes[0].min(axis=0), boxes[1].max(axis=0))) < limit)
                               & ~(solved & simple.all()))
        if not len(faces):
            return []
        near = box_gaps((low[faces, None], high[faces, None]), boxes) < limit
        rows, edges = np.nonzero(near & ~(solved[faces, None] & simple))
        faces = faces[rows]
        result = distances(samples[edges], faces)
        # Among equal neighbors, as along a coaxial circle, only one is low.
        sides = np.pad(result, ((0, 0), (1, 1)), constant_values=np.inf)
        rows, columns = np.nonzero((result < sides[:, :-2] - 1e-9) & (result <= sides[:, 2:] + 1e-9))
        faces, edges = faces[rows], edges[rows]
        if not len(faces):
            return []
        first, last = ranges[edges].T
        step = (last - first) / (samples.shape[1] - 1)
        middle = first + columns * step
        points, steps = DistanceShape.sampled([curves[edge] for edge in edges], np.stack(
            [np.maximum(middle - step, first), np.minimum(middle + step, last)], axis=1), 9)
        result = distances(points, faces)
        bounds = result.min(axis=1) - steps[:, 0]
        return [(float(bounds[row]), points[row, result[row].argmin()].tolist()) for row in np.flatnonzero(bounds < limit)]

    def _settled(self, first, second, start):
        """The (distance, points, supporting subshapes) of points that are
        each the nearest to the other, from a point near the first shape.

        Projecting from one shape to the other and back converges slowly
        between nearly parallel boundaries. Anderson acceleration makes up
        for it; a step that leads away restarts from the best points.
        """
        import numpy as np
        from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeVertex
        from OCP.gp import gp_Pnt

        def project(point, side):
            shape, location = side
            solver = shape.projection
            solver.LoadS2(BRepBuilderAPI_MakeVertex(
                gp_Pnt(*map(float, point)).Transformed(location.Inverted().Transformation())).Vertex())
            if not solver.Perform() or not solver.NbSolution():
                return None
            nearest = solver.PointOnShape1(1).Transformed(location.Transformation()).Coord()
            return solver.Value(), nearest, solver.SupportOnShape1(1).Moved(location)

        best, start, steps = None, np.array(start), []
        for _ in range(40):
            across = project(start, second)
            back = across and project(across[1], first)
            if not back:
                break
            step = np.array(back[1]) - start
            if best is None or back[0] < best[0]:
                best = (back[0], [list(back[1]), list(across[1])], [back[2], across[2]])
            elif steps:
                steps, start = [], np.array(best[1][0])
                continue
            if best[0] <= CONTACT_DISTANCE or np.linalg.norm(step) <= 1e-5 * best[0]:
                break
            steps = (steps + [(step, np.array(back[1]))])[-4:]
            start = steps[-1][1]
            if len(steps) > 1:
                changes = [np.diff(column, axis=0).T for column in map(np.array, zip(*steps))]
                start = start - changes[1] @ np.linalg.lstsq(changes[0], step, rcond=1e-10)[0]
        return best


def measure_brep(spec, asset_directory, cq, threads):
    """Exact selected properties and separation on native rigidly posed solids.

    The app supplies precomputed single-item properties. This operation does
    not mesh, execute programs, or serialize STEP; all closest points come from
    OpenCascade's extrema solver on the selected trimmed topology.
    """
    if set(spec) - NATIVE_SOURCE_FIELDS - {"operation", "features", "solidIndices", "solidTransforms"}:
        raise ModelError("The measurement request contains unsupported fields.")
    shape = read_brep(spec, asset_directory, cq, threads)
    posed = "solidTransforms" in spec
    solids = posed_solids(_shape_entities(shape, "Solid"), spec.get("solidTransforms", []), cq)
    indices = selected_solids(spec, solids, required=True)
    features = spec.get("features", [])
    if not isinstance(features, list) or len(features) > (8192 if posed else 2):
        raise ModelError("The selected measurement features are invalid or too numerous.")
    entities, topology_maps = [], {}
    seen = set()
    for feature in features:
        if not isinstance(feature, dict) or set(feature) != {"kind", "solidIndex", "localIndex"}:
            raise ModelError("The selected topology reference is invalid.")
        kind, owner, local = feature["kind"], feature["solidIndex"], feature["localIndex"]
        if (kind not in ("vertex", "edge", "face") or isinstance(owner, bool) or not isinstance(owner, int)
                or not 0 <= owner < len(solids) or isinstance(local, bool) or not isinstance(local, int)):
            raise ModelError("The selected topology reference is invalid.")
        key = kind, owner
        if key not in topology_maps:
            topology_maps[key] = _shape_entities(solids[owner], kind.capitalize())
        values = topology_maps[key]
        if not 0 <= local < len(values) or (kind, owner, local) in seen:
            raise ModelError("The selected topology reference is missing or duplicated.")
        seen.add((kind, owner, local))
        entities.append(values[local])
    entities.extend(solids[index] for index in indices)
    report = {"title": "Measurements", "metrics": [], "features": features, "solidIndices": indices,
              "solids": len(solids), "faces": len(_shape_entities(shape, "Face"))}
    if posed:
        if not entities:
            raise ModelError("Select a part, face, edge, or vertex to measure.")
        topology = {"vertices": [], "edges": [], "faces": [],
                    "parts": [part_metadata(solids[index], index) for index in indices]}
        for feature, entity in zip(features, entities):
            kind, owner, local = feature["kind"], feature["solidIndex"], feature["localIndex"]
            if kind == "vertex":
                topology["vertices"].append({"id": feature_id(kind, owner, local), "position": list(entity.toTuple())})
            elif kind == "edge":
                topology["edges"].append(edge_metadata(entity.wrapped, owner, local, []))
            else:
                topology["faces"].append(face_metadata(entity.wrapped, owner, local))
        report["topology"] = topology
    if len(entities) != 2:
        if posed:
            return report
        raise ModelError("Choose two items for an exact distance measurement.")
    from OCP.BRepExtrema import BRepExtrema_DistShapeShape
    extrema = BRepExtrema_DistShapeShape()
    extrema.LoadS1(entities[0].wrapped)
    extrema.LoadS2(entities[1].wrapped)
    extrema.SetMultiThread(True)
    extrema.Perform()
    if not extrema.IsDone() or not extrema.NbSolution():
        raise ModelError("OpenCascade could not determine a minimum distance between these items.")
    distance = extrema.Value()
    first, second = list(extrema.PointOnShape1(1).Coord()), list(extrema.PointOnShape2(1).Coord())
    owners, finder = [feature["solidIndex"] for feature in features] + list(indices), FeatureFinder(solids)
    report["closestFeatures"] = closest_features(extrema, finder, [owners[0]], [owners[1]])
    if distance > CONTACT_DISTANCE:
        nearer = ClosestPoints(cq).nearer({0: entities[0]}, {1: entities[1]}, distance, [first, second], [0, 1])
        if nearer is not None:
            distance, (first, second), supports, _ = nearer
            report["closestFeatures"] = [finder.find(support, [owner]) for support, owner in zip(supports, owners)]
    metrics = []

    def metric(identity, label, values, unit):
        metrics.append({"id": identity, "label": label, "values": values, "unit": unit})

    metric("pair:distance", "Minimum distance", [distance], "mm")
    metric("pair:delta", "Delta X, Y, Z", [b - a for a, b in zip(first, second)], "mm")
    metric("pair:first", "Closest point 1", first, "mm")
    metric("pair:second", "Closest point 2", second, "mm")

    def direction(entity):
        from OCP.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Surface
        if entity.ShapeType() == "Edge" and entity.geomType() == "LINE":
            return "line", BRepAdaptor_Curve(entity.wrapped).Line().Direction().Coord()
        if entity.ShapeType() == "Face" and entity.geomType() == "PLANE":
            return "plane", entity.normalAt().toTuple()
        if entity.ShapeType() == "Edge" and entity.geomType() in {"CIRCLE", "ELLIPSE"}:
            adaptor = BRepAdaptor_Curve(entity.wrapped)
            curve = adaptor.Circle() if entity.geomType() == "CIRCLE" else adaptor.Ellipse()
            return "axis", curve.Axis().Direction().Coord()
        if entity.ShapeType() == "Face" and entity.geomType() in {"CYLINDER", "CONE", "TORUS"}:
            adaptor = BRepAdaptor_Surface(entity.wrapped)
            surface = {"CYLINDER": adaptor.Cylinder, "CONE": adaptor.Cone, "TORUS": adaptor.Torus}[entity.geomType()]()
            return "axis", surface.Axis().Direction().Coord()
        return None

    a, b = direction(entities[0]), direction(entities[1])
    if a is not None and b is not None:
        dot = max(0, min(1, abs(sum(x * y for x, y in zip(a[1], b[1])))))
        if (a[0] == "plane") != (b[0] == "plane"):
            angle = math.asin(dot)
            label = "Line–plane angle" if "line" in {a[0], b[0]} else "Axis–plane angle"
        else:
            angle = math.acos(dot)
            label = "Plane angle" if a[0] == b[0] == "plane" else "Line angle" if a[0] == b[0] == "line" else "Axis angle"
        metric("pair:angle", label + " (acute)", [angle * 180 / math.pi], "°")

    if all(entity.ShapeType() == "Edge" and entity.geomType() == "CIRCLE" for entity in entities):
        from OCP.BRepAdaptor import BRepAdaptor_Curve
        centers = [list(BRepAdaptor_Curve(entity.wrapped).Circle().Location().Coord()) for entity in entities]
        delta = [b - a for a, b in zip(*centers)]
        metric("pair:centerDistance", "Circle center distance", [math.sqrt(sum(value * value for value in delta))], "mm")
        metric("pair:centerDelta", "Circle center delta X, Y, Z", delta, "mm")
    report.update(metrics=metrics, closestPoints=[first, second])
    return report


MAX_CLEARANCE_PAIRS = 8
MAX_CLEARANCE_POSES = 361
CONTACT_DISTANCE = 1e-6


def clearance_brep(spec, asset_directory, cq, threads):
    """Exact minimum separation between part groups at each rigid assembly pose.

    Each pose is a sparse list of rigid world-space deltas, as in measurement.
    A zero distance includes the common volume, which separates surface contact
    from interference; it is None where the Boolean fails or loses some of it.
    Nothing is meshed, serialized or rebuilt.
    """
    if not {"operation", "brepAsset", "pairs", "poses"} <= set(spec) or set(spec) - NATIVE_SOURCE_FIELDS - {"operation", "pairs", "poses"}:
        raise ModelError("The clearance request contains unsupported fields.")
    shape = read_brep(spec, asset_directory, cq, threads)
    solids = _shape_entities(shape, "Solid")
    pairs, poses = spec["pairs"], spec["poses"]
    if not isinstance(pairs, list) or not 1 <= len(pairs) <= MAX_CLEARANCE_PAIRS:
        raise ModelError("A clearance check requires between 1 and 8 part pairs.")
    if not isinstance(poses, list) or not 1 <= len(poses) <= MAX_CLEARANCE_POSES:
        raise ModelError("A clearance check requires between 1 and 361 poses.")
    groups = []
    for pair in pairs:
        if not isinstance(pair, list) or len(pair) != 2:
            raise ModelError("Each clearance pair requires two groups of solid indices.")
        selected = [selected_solids({"solidIndices": group}, solids) for group in pair]
        if not all(selected) or set(selected[0]) & set(selected[1]):
            raise ModelError("Each clearance pair requires two nonempty, disjoint groups of solids.")
        groups.append(selected)

    from OCP.BRepExtrema import BRepExtrema_DistShapeShape

    def combined(posed, indices):
        return posed[indices[0]] if len(indices) == 1 else cq.Compound.makeCompound([posed[index] for index in indices])

    samples, closest = [], ClosestPoints(cq)
    for records in poses:
        posed = posed_solids(solids, records, cq)
        finder = FeatureFinder(posed)
        results = []
        for first, second in groups:
            a, b = combined(posed, first), combined(posed, second)
            extrema = BRepExtrema_DistShapeShape()
            extrema.LoadS1(a.wrapped)
            extrema.LoadS2(b.wrapped)
            extrema.SetMultiThread(True)
            extrema.Perform()
            if not extrema.IsDone() or not extrema.NbSolution():
                raise ModelError("OpenCascade could not determine the clearance between these parts.")
            distance = max(0.0, extrema.Value())
            points = [list(extrema.PointOnShape1(1).Coord()), list(extrema.PointOnShape2(1).Coord())]
            features = closest_features(extrema, finder, first, second)
            if distance > CONTACT_DISTANCE:
                nearer = closest.nearer({index: posed[index] for index in first}, {index: posed[index] for index in second},
                                        distance, points, [feature and feature["solidIndex"] for feature in features])
                if nearer is not None:
                    distance, points, supports, owners = nearer
                    features = [finder.find(support, [owner]) for support, owner in zip(supports, owners)]
            item = {"distance": distance, "closestPoints": points, "closestFeatures": features}
            if distance <= CONTACT_DISTANCE:
                common = common_shape(a, b)
                volume = None
                if common.IsDone():
                    overlap = _shape_measurements(cq.Shape.cast(common.Shape()), volume=True)[0]
                    # A lost overlap can also leave an inside-out solid.
                    if overlap >= -CONTACT_DISTANCE and math.isfinite(overlap) and not lost_overlap(
                            common, overlap, *([posed[index] for index in side] for side in (first, second)), cq):
                        volume = max(0.0, overlap)
                item["overlapVolume"] = volume
                if common.IsDone() and volume is not None and volume > CONTACT_DISTANCE:
                    item["interferenceFeatures"] = [interfering_faces(common, posed, side) for side in (first, second)]
            results.append(item)
        samples.append(results)
    return {"samples": samples}


def common_shape(first, second):
    """The Boolean common shape of two shapes.

    It leaves both as they are. By default the Boolean widens the tolerances
    of its operands, by whole millimetres in time, and a clearance check poses
    the same parts again and again.
    """
    from OCP.BRepAlgoAPI import BRepAlgoAPI_Common
    from OCP.TopTools import TopTools_ListOfShape
    common, arguments, tools = BRepAlgoAPI_Common(), TopTools_ListOfShape(), TopTools_ListOfShape()
    arguments.Append(first.wrapped)
    tools.Append(second.wrapped)
    common.SetArguments(arguments)
    common.SetTools(tools)
    common.SetNonDestructive(True)
    common.Build()
    return common


class _PartSide:
    """The solids of one side of a clearance pair, for `lost_overlap`."""

    def __init__(self, solids):
        import numpy as np
        from OCP.BRep import BRep_Tool
        from OCP.BRepBndLib import BRepBndLib
        from OCP.BRepClass3d import BRepClass3d_SolidClassifier
        from OCP.Bnd import Bnd_Box
        from OCP.Geom import Geom_Plane
        from OCP.TopAbs import TopAbs_REVERSED
        from OCP.TopLoc import TopLoc_Location
        self.solids, self.surfaces, planes = [], [], []
        for solid in solids:
            box = Bnd_Box()
            BRepBndLib.Add_s(solid.wrapped, box, False)
            self.solids.append((solid, box, BRepClass3d_SolidClassifier(solid.wrapped)))
            for face in _faces(solid):
                location, sign = TopLoc_Location(), -1.0 if face.Orientation() == TopAbs_REVERSED else 1.0
                surface = BRep_Tool.Surface_s(face, location)
                if isinstance(surface, Geom_Plane):
                    frame = surface.Pln().Position().Transformed(location.Transformation())
                    normal = frame.XDirection().Crossed(frame.YDirection())
                    planes.append([sign * value for value in normal.Coord()] + list(frame.Location().Coord()))
                else:
                    self.surfaces.append((face, surface, location, sign))
        self.planes = np.array(planes).reshape(-1, 6)

    def holder(self, point):
        """The solid that a point is inside, deeper than the geometry
        tolerance, or None."""
        from OCP.TopAbs import TopAbs_IN
        from OCP.gp import gp_Pnt
        point = gp_Pnt(*point)
        for solid, box, classifier in self.solids:
            if not box.IsOut(point):
                classifier.Perform(point, GEOMETRY_TOLERANCE_MM)
                if classifier.State() == TopAbs_IN:
                    return solid
        return None

    def points_inside(self):
        """Points just inside a few places of each curved face."""
        import numpy as np
        from OCP.BRepTools import BRepTools
        from OCP.gp import gp_Pnt, gp_Vec
        point, along_u, along_v = gp_Pnt(), gp_Vec(), gp_Vec()
        for face, surface, location, sign in self.surfaces:
            first_u, last_u, first_v, last_v = BRepTools.UVBounds_s(face)
            for u, v in product((0.2, 0.5, 0.8), repeat=2):
                surface.D1(first_u + u * (last_u - first_u), first_v + v * (last_v - first_v), point, along_u, along_v)
                normal = along_u.Crossed(along_v)
                if normal.Magnitude() > 1e-12:
                    placement = location.Transformation()
                    yield (np.array(point.Transformed(placement).Coord())
                           - 2 * GEOMETRY_TOLERANCE_MM * sign * np.array(normal.Transformed(placement).Normalized().Coord()))

    def normals(self, edge, parameter, point, tolerance):
        """The outward normals of the faces that a point of an edge lies on.

        Flat faces count wherever their plane passes through the point.
        """
        import numpy as np
        from OCP.BRep import BRep_Tool
        from OCP.gp import gp_Pnt, gp_Vec
        directions, origins = self.planes[:, :3], self.planes[:, 3:]
        normals = list(directions[np.abs(((point - origins) * directions).sum(axis=1)) <= tolerance])
        position, along_u, along_v = gp_Pnt(), gp_Vec(), gp_Vec()
        for _, surface, location, sign in self.surfaces:
            trace = BRep_Tool.CurveOnSurface_s(edge, surface, location, 0.0, 0.0)
            if trace is None:
                continue
            surface.D1(*trace.Value(parameter).Coord(), position, along_u, along_v)
            normal = along_u.Crossed(along_v).Transformed(location.Transformation())
            if normal.Magnitude() > 1e-12:
                normals.append(sign * np.array(normal.Normalized().Coord()))
        return normals


def _behind_nearest_face(solid, point, cq):
    """Whether a point that a classifier finds inside a solid is behind the
    nearest face. The classifier's ray can miss a freeform face."""
    from OCP.BRepExtrema import BRepExtrema_DistShapeShape, BRepExtrema_SupportType
    from OCP.BRepGProp import BRepGProp_Face
    from OCP.TopoDS import TopoDS
    from OCP.gp import gp_Pnt, gp_Vec
    nearest = BRepExtrema_DistShapeShape(cq.Vertex.makeVertex(*point).wrapped, cq.Compound.makeCompound(solid.Shells()).wrapped)
    if nearest.SupportTypeShape2(1) != BRepExtrema_SupportType.BRepExtrema_IsInFace:
        return True
    place, normal = gp_Pnt(), gp_Vec()
    BRepGProp_Face(TopoDS.Face_s(nearest.SupportOnShape2(1))).Normal(*nearest.ParOnFaceS2(1), place, normal)
    return gp_Vec(gp_Pnt(*point), place).Dot(normal) > 0


def lost_overlap(common, volume, first, second, cq):
    """Whether two lists of solids overlap where their Boolean common shape,
    of the given volume, has nothing.

    OpenCascade sometimes leaves out a common solid, or all there are, without
    an error, though it found the curves in which the parts' faces cross. Such
    a curve is an edge of the common shape if there is common material beside
    it. So this looks for a point inside both parts beside each curve that is
    not an edge. The faces meeting there divide its surroundings into sectors,
    each wholly inside or outside a part, and a sector inside both lies behind
    a face of each.

    It can also take curved faces that nearly match, such as those of a part
    pressed into its own pocket, for the same face. It finds no curves then,
    so where there is no common volume, this also looks just behind a few
    places of each curved face of one side. An overlap about as deep as the
    geometry tolerance is contact.
    """
    import numpy as np
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Curve
    from OCP.TopAbs import TopAbs_EDGE
    from OCP.TopExp import TopExp
    from OCP.TopoDS import TopoDS
    from OCP.TopTools import TopTools_IndexedMapOfShape
    from OCP.gp import gp_Pnt, gp_Vec
    kept, crossings = TopTools_IndexedMapOfShape(), common.SectionEdges()
    TopExp.MapShapes_s(common.Shape(), TopAbs_EDGE, kept)
    # Stop at the native list's size: its iterator ends by raising.
    lost = [TopoDS.Edge_s(edge) for _, edge in zip(range(crossings.Extent()), crossings) if not kept.Contains(edge)]
    if not lost and volume > CONTACT_DISTANCE:
        return False
    sides = [_PartSide(solids) for solids in (first, second)]

    def overlap(point):
        holders = [side.holder(point) for side in sides]
        return None not in holders and all(_behind_nearest_face(solid, point, cq) for solid in holders)
    if volume <= CONTACT_DISTANCE:
        # Faces that match are on both sides, so the simpler one will do.
        side, other = sorted(sides, key=lambda side: len(side.surfaces))
        if any(other.holder(point) is not None and overlap(point) for point in side.points_inside()):
            return True
    for edge in lost:
        curve, position, tangent = BRepAdaptor_Curve(edge), gp_Pnt(), gp_Vec()
        parameter = (curve.FirstParameter() + curve.LastParameter()) / 2
        curve.D1(parameter, position, tangent)
        if tangent.Magnitude() < 1e-12:
            continue
        point, axis = np.array(position.Coord()), np.array(tangent.Normalized().Coord())
        tolerance = GEOMETRY_TOLERANCE_MM + BRep_Tool.Tolerance_s(edge)
        normals = [side.normals(edge, parameter, point, tolerance) for side in sides]
        across = np.cross(axis, np.eye(3)[np.abs(axis).argmin()])
        across /= np.linalg.norm(across)
        frame = np.array([across, np.cross(axis, across)])
        # Each face leaves the edge at right angles to its normal, on either side.
        angles = sorted((math.atan2(*(frame @ np.cross(axis, normal))[::-1]) + turn) % math.tau
                        for normal in normals[0] + normals[1] for turn in (0, math.pi))
        for start, end in zip(angles, angles[1:] + [angle + math.tau for angle in angles[:1]]):
            half = (end - start) / 2
            direction = np.array([math.cos(start + half), math.sin(start + half)]) @ frame
            if any(min((direction @ normal for normal in side), default=0) >= 0 for side in normals):
                continue
            # Near the edge, but deep enough in a narrow sector.
            reach = 2 * tolerance / math.sin(min(half, math.pi / 2)) if half else math.inf
            if reach < 1:
                inside = point + reach * direction
                if overlap(inside) and _PartSide(_shape_entities(cq.Shape.cast(common.Shape()), "Solid")).holder(inside) is None:
                    return True
    return False


MAX_INTERFERENCE_FACES = 64


def interfering_faces(common, posed, indices):
    """Faces of one side that bound the common volume: those the Boolean
    kept, whole or trimmed. At most MAX_INTERFERENCE_FACES per side."""
    faces = []
    for index in indices:
        for local, face in enumerate(_shape_entities(posed[index], "Face")):
            if not common.IsDeleted(face.wrapped):
                faces.append(feature_id("face", index, local))
                if len(faces) == MAX_INTERFERENCE_FACES:
                    return faces
    return faces


def verify_brep(spec, asset_directory, output, cq, threads):
    """Run the checks a preview build deferred, on that build's own native solid.

    Exact topology and shell validation and STEP roundtrip verification are
    what acceptance requires, not what a display needs. A build may defer them
    so its design displays first; this performs exactly those checks, and a
    design is accepted only after they pass.
    """
    if set(spec) - {"operation", "expectedParts"} - NATIVE_SOURCE_FIELDS:
        raise ModelError("Verification accepts only a build's native solid and its part measurements.")
    import tempfile
    # The build already checked closed solids; the exact checks follow here.
    shape = read_brep({**spec, "validatedNative": True}, asset_directory, cq, threads)
    stats = {}
    validate_shape(shape, preview_stats=stats)
    # Compare the STEP readback with the parts the build measured on the shape
    # it produced, as a build that runs these checks does.
    expected = _expected_parts(spec.get("expectedParts"), len(stats["solids"]))
    with tempfile.TemporaryDirectory(prefix=".step-validation-", dir=output) as directory:
        write_verified_step(shape, Path(directory) / "candidate.step", cq, {**stats, "solidProperties": expected})
    return {"verified": True}


def remesh_brep(spec, asset_directory, output, cq, threads):
    """Display a cached build's native solid again, without replaying its program.

    The app keeps each validated build's solid in its viewport geometry cache.
    After the engine changes, the solid is still what its program constructs
    while the program's validation receipt still matches: the receipt binds
    the program, its inputs, the runtime versions and VALIDATION_RULES_VERSION,
    which changes whenever the geometry a program constructs does. `program`
    is the build request whose staged inputs the receipt is checked against;
    a receipt that no longer matches is refused, and the app replays the
    program. Only the display and its measurements are derived again; part
    structure, motion and printing state belong to the program, and the app
    keeps those of the cached build.
    """
    if set(spec) - {"operation", "brepAsset", "validatedNative", "program", "receipt"} or not isinstance(spec.get("receipt"), str):
        raise ModelError("Displaying a cached solid requires its program and validation receipt.")
    program = validate_spec(spec.get("program"))
    if validation_hash(program, asset_directory, cq) != spec["receipt"]:
        raise ModelError("The cached solid no longer matches its program's validation receipt.")
    # The solid passed validation before it was cached.
    shape = read_brep({"brepAsset": spec.get("brepAsset"), "validatedNative": True}, asset_directory, cq, threads)
    stats = {}
    validate_shape(shape, preview_stats=stats, exact=False)
    preview = make_preview(shape, preview_stats=stats)
    brep = (output / "model.brep").resolve()
    os.replace(asset_directory / "source.brep", brep)
    preview.update(brepPath=str(brep), validatedHash=spec["receipt"])
    return preview


def _expected_parts(records, count):
    """A verification's per-part measurements from its build, one per solid."""
    def numbers(value, length):
        return (isinstance(value, list) and len(value) == length
                and all(isinstance(item, (int, float)) and not isinstance(item, bool) and math.isfinite(item)
                        for item in value))
    if (not isinstance(records, list) or len(records) != count
            or any(not isinstance(record, dict) or set(record) != {"volume", "area", "bounds", "centroid"}
                   or not numbers([record["volume"], record["area"]], 2)
                   or not numbers(record["bounds"], 6) or not numbers(record["centroid"], 3) for record in records)):
        raise ModelError("Verification requires the build's measurements for each of its solids.")
    return [{key: record[key] for key in ("volume", "area", "bounds", "centroid")} for record in records]


def runtime_info(cq):
    import platform
    from importlib.metadata import PackageNotFoundError, version
    try:
        ocp_version = version("cadquery-ocp")
    except PackageNotFoundError:
        import OCP
        ocp_version = getattr(OCP, "__version__", "unknown")
    return {"python": platform.python_version(), "cadquery": cq.__version__, "ocp": ocp_version}


# The validation rules a receipt certifies. A matching receipt lets replay skip
# exact BRep/shell checks and STEP roundtrip verification, so bump this when
# those checks change or when anything changes the geometry they validated:
# program execution, input import, tolerance handling, assembly and motion
# adaptation, or STEP export and readback. Other worker edits keep receipts.
VALIDATION_RULES_VERSION = 3


def validation_hash(spec, directory, cq):
    """Bind validation to exact replay inputs, kernel versions and worker rules.

    This is an accidental-change detector, not an authenticity signature.
    Never hash a user-supplied flag or generated geometry into the receipt.
    """
    import stat
    digest = hashlib.sha256()
    def add(data):
        digest.update(len(data).to_bytes(8, "big"))
        digest.update(data)
    add(f"lad-validation-rules-{VALIDATION_RULES_VERSION}".encode())
    add(json.dumps(runtime_info(cq), sort_keys=True, separators=(",", ":")).encode())
    # Match the app's validated-preview reuse contract: display metadata can
    # change between a successful candidate and its final saved revision.
    # Imported-assets insertion order remains significant to Python programs.
    construction = {"units": spec["units"], "script": spec["script"],
                    "sourceAsset": bool(spec.get("sourceAsset")),
                    "inputAssets": [{"id": asset["id"], "format": asset["format"]}
                                    for asset in spec.get("inputAssets", [])]}
    # The printing version is a different construction of the same program.
    # `checking` only adds checks that raise, so it constructs the same geometry.
    if spec.get("print"):
        construction["print"] = True
    add(json.dumps(construction, sort_keys=True, separators=(",", ":")).encode())
    paths = ([directory / "source.step"] if spec.get("sourceAsset") else [])
    paths += [directory / asset["path"] for asset in spec.get("inputAssets", [])]
    for path in paths:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 0 < info.st_size <= MAX_GEOMETRY_BYTES:
            raise ModelError("Imported geometry must be a regular private file of at most 512 MB.")
        add(path.read_bytes())
    return digest.hexdigest()


def run(request, output, threads, defer_step=False, validated_hash=None, native_only=False, verify_later=False):
    if not 1 <= threads <= 256:
        raise HostError("Thread count must be between 1 and 256.")
    size = request.stat().st_size
    if size > 16 * 1024 * 1024:
        raise ModelError("CAD request exceeds the 16 MiB size limit.")
    spec = json.loads(request.read_text())
    if native_only and not (isinstance(spec, dict) and spec.get("operation") in NATIVE_OPERATIONS):
        # The serving worker outlives requests; each program gets its own process.
        raise ModelError("This worker performs only native geometry operations.")
    if isinstance(spec, dict) and str(spec.get("operation", "")).startswith("mesh_"):
        from mesh_tools import execute, envelope, diagnostic, canonical
        try:
            # Lend mesh tools this loaded module (__main__ when run as a script).
            return execute(spec, request.parent.resolve(), output, threads, worker=sys.modules[__name__])
        except Exception as error:
            # Domain failures remain inspectable tool results. The native host
            # never receives a candidate artifact from an unsuccessful call.
            message = str(error)
            if not message or not isinstance(error, (ValueError, RuntimeError)):  # Its own words say little, or nothing.
                message = f"LAD could not finish this step: {type(error).__name__}" + (f": {message}" if message else "")
            result = envelope({}, None, "error", [diagnostic(getattr(error, "code", "INVALID_REQUEST"), message)])
            output.mkdir(parents=True, exist_ok=True)
            (output / "mesh-result.json").write_bytes(canonical(result))
            (output / "mesh-record.json").write_bytes(canonical(result))
            return result
    is_preview = isinstance(spec, dict) and spec.get("operation") == "preview"
    is_export = isinstance(spec, dict) and spec.get("operation") == "export"
    is_parts_export = is_export and "individualParts" in spec
    is_drawing = isinstance(spec, dict) and spec.get("operation") == "dxf"
    is_measurement = isinstance(spec, dict) and spec.get("operation") in ("measure", "clearance", "print_orient", "verify")
    is_runtime = spec == {"operation": "runtime"}
    is_remesh = isinstance(spec, dict) and spec.get("operation") == "remesh"
    if not is_preview and not is_export and not is_drawing and not is_measurement and not is_runtime and not is_remesh:
        if size > 2 * 1024 * 1024:
            raise ModelError("Design specification exceeds the 2 MiB size limit.")
        validate_spec(spec)
    output.mkdir(parents=True, exist_ok=True)
    # Imported modules may cache font information; keep all such files local.
    os.environ.setdefault("MPLCONFIGDIR", str(output / ".matplotlib"))
    import cadquery as cq
    started = time.perf_counter()
    step = (output / "model.step").resolve()
    if is_runtime:
        preview = {}
    elif is_measurement and spec["operation"] == "clearance":
        preview = clearance_brep(spec, request.parent.resolve(), cq, threads)
    elif is_measurement and spec["operation"] == "print_orient":
        preview = print_orient_brep(spec, request.parent.resolve(), cq, threads)
    elif is_measurement and spec["operation"] == "verify":
        preview = verify_brep(spec, request.parent.resolve(), output, cq, threads)
    elif is_measurement:
        preview = measure_brep(spec, request.parent.resolve(), cq, threads)
    elif is_export:
        preview = export_brep(spec, request.parent.resolve(), output, cq, threads)
    elif is_drawing:
        preview = export_face_dxf(spec, request.parent.resolve(), output, cq, threads)
    elif is_preview:
        preview = preview_step(spec, request.parent.resolve(), output, cq, threads)
    elif is_remesh:
        preview = remesh_brep(spec, request.parent.resolve(), output, cq, threads)
    else:
        fingerprint = validation_hash(spec, request.parent.resolve(), cq)
        reuse_validation = validated_hash == fingerprint
        # A preview can display before its exact checks and STEP roundtrip;
        # a separate `verify` of its native solid must pass before acceptance.
        deferred = verify_later and defer_step and not reuse_validation
        preview_stats = {}
        token = _validated_replay.set(reuse_validation)
        try:
            shape = build_shape(spec, threads, request.parent.resolve(), preview_stats=preview_stats,
                                validated_copies=output, exact=not deferred)
            # A successful native build is not sufficient: STEP translation can
            # turn closed native geometry into open shells. Verify it before the
            # candidate can be accepted, here or in its deferred verification.
            # Export the same unique physical solids as the app's colored exporter.
            if reuse_validation:
                if not defer_step:
                    write_step(step_solids(preview_stats["solids"], output, cq), step, cq)
            elif deferred:
                pass
            elif defer_step:
                import tempfile
                with tempfile.TemporaryDirectory(prefix=".step-validation-", dir=output) as directory:
                    write_verified_step(shape, Path(directory) / "candidate.step", cq, preview_stats)
            else:
                write_verified_step(shape, step, cq, preview_stats)
            try:
                preview = make_preview(shape, preview_stats=preview_stats)
            except ModelError:
                if deferred:
                    # Report the deferred exact check's failure, which names the
                    # defective topology, rather than its display consequence.
                    validate_shape(shape)
                raise
        finally:
            _validated_replay.reset(token)
        preview["pendingValidationHash" if deferred else "validatedHash"] = fingerprint
    if not is_export and not is_drawing and not is_measurement and not is_preview and not is_runtime and not is_remesh:
        # Both STEP imports and generated previews retain the identical native
        # topology so later measurements cannot be remapped by a STEP roundtrip.
        brep = (output / "model.brep").resolve()
        write_brep(shape, brep)
        preview["brepPath"] = str(brep)
    if (not is_runtime and not is_measurement and not is_drawing and not is_parts_export and not is_remesh
            and (not defer_step or is_preview or is_export) and (not step.is_file() or step.stat().st_size < 100)):
        raise ModelError("STEP export did not produce a design file.")
    preview.update(buildSeconds=time.perf_counter() - started, threads=threads, runtime=runtime_info(cq))
    if not is_parts_export and not is_drawing:
        preview["stepPath"] = str(step)
    write_preview_result(preview, output)
    return preview


def serve():
    """Answer native-geometry requests from the app, one JSON line each.

    Each request names a request file, an output folder and a thread count; the
    reply reports completion or the error, and results stay in that folder.
    Native output and stray prints go to stderr so they cannot corrupt replies.
    The loop ends when the app closes stdin, including when it exits.
    """
    global _serving
    _serving = True
    replies = os.fdopen(os.dup(1), "w", buffering=1, encoding="utf-8")
    os.dup2(2, 1)
    for line in sys.stdin:
        message, output = None, None
        try:
            message = json.loads(line)
            output = Path(message["output"])
            run(Path(message["request"]), output, int(message["threads"]), native_only=True)
            reply = {"id": message["id"], "status": "complete"}
        except Exception as error:
            if output is not None:
                try:
                    write_error_report(error, output)
                except Exception:
                    pass
            reply = {"id": message.get("id") if isinstance(message, dict) else None, "status": "error",
                     "message": f"LAD CAD engine: {error}"[:16_000]}
        replies.write(json.dumps(reply) + "\n")
    return 0


BUILD_OPTIONS = {"threads", "deferStep", "validatedHash", "verifyLater"}


def await_build(start):
    """Load the CAD runtime, then wait for one build's options on `start`.

    The app starts a sandboxed worker before its next build is requested, so
    Python, CadQuery and NumPy are already imported when it is. The app stages
    the request in the output directory and writes the options as one line to
    this private FIFO, whose other end it keeps open. The worker runs exactly
    one program.
    """
    import cadquery  # noqa: F401 -- the import this worker loads ahead of its build
    import numpy  # noqa: F401
    with open(start, "rb") as stream:
        options = json.loads(stream.readline(4_096))
    if (not isinstance(options, dict) or set(options) - BUILD_OPTIONS
            or isinstance(options.get("threads"), bool) or not isinstance(options.get("threads"), int)
            or any(not isinstance(options.get(name, False), bool) for name in ("deferStep", "verifyLater"))
            or not isinstance(options.get("validatedHash", ""), str)):
        raise HostError("The CAD build options are invalid.")
    return options


def report_crashes():
    """Write every Python thread's stack to stderr when native code crashes.

    The app names the program's line from it. A crash in one of the kernel's
    own threads shows in the stack of the Python thread waiting for them.
    """
    import faulthandler
    import signal
    faulthandler.enable(file=2, c_stack=False)
    # A trap, such as a failed check in a system library, which `enable` leaves out.
    faulthandler.register(signal.SIGTRAP, file=2, chain=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serve", action="store_true", help="Answer native-geometry requests on stdin.")
    parser.add_argument("--request", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--threads", type=int, default=max(1, min(32, os.cpu_count() or 1)))
    parser.add_argument("--defer-step", action="store_true",
                        help="Verify a temporary STEP, then retain only the preview and private native solid.")
    parser.add_argument("--validated-hash", help="Reuse successful validation of identical replay inputs.")
    parser.add_argument("--verify-later", action="store_true",
                        help="With --defer-step, leave exact checks and STEP verification to a separate verify request.")
    parser.add_argument("--await-build", type=Path,
                        help="Load the CAD runtime, then read one build's options from this FIFO; the request is in --output.")
    arguments = parser.parse_args()
    if arguments.serve:
        return serve()
    report_crashes()
    if arguments.await_build is not None and arguments.output is not None:
        try:
            options = await_build(arguments.await_build)
        except Exception as error:
            try:
                write_error_report(error, arguments.output)
            except Exception:
                pass
            print(f"LAD CAD engine: {error}", file=sys.stderr)
            return 1
        arguments.request = arguments.output / "request.json"
        arguments.threads = options["threads"]
        arguments.defer_step = options.get("deferStep", False)
        arguments.verify_later = options.get("verifyLater", False)
        arguments.validated_hash = options.get("validatedHash")
    if arguments.request is None or arguments.output is None:
        parser.error("--request and --output are required")
    try:
        result = run(arguments.request, arguments.output, arguments.threads, arguments.defer_step, arguments.validated_hash,
                     verify_later=arguments.verify_later)
        print(json.dumps({"status": "complete", "solids": result.get("solids"), "faces": result.get("faces")}))
    except Exception as error:
        try:
            write_error_report(error, arguments.output)
        except Exception:
            # Report publication must not replace the original CAD failure.
            pass
        print(f"LAD CAD engine: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
