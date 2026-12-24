"""The first native mesh uses Watson except on faces it would take long on, and a failed display
candidate remeshes the failed face with the faces sharing its edges, or the solids that share its
native meshes."""
from collections import Counter
import math
import os
from pathlib import Path
import subprocess
import sys
import textwrap
import unittest
from unittest import mock

import cadquery as cq
import numpy as np
import OCP.BRepMesh as BRepMesh
from OCP.BRep import BRep_Tool
from OCP.GeomAbs import GeomAbs_SurfaceType
from OCP.IMeshTools import IMeshTools_Context, IMeshTools_MeshAlgoType, IMeshTools_Parameters
from OCP.Poly import Poly_Triangle
from OCP.TopAbs import TopAbs_EDGE
from OCP.TopExp import TopExp
from OCP.TopLoc import TopLoc_Location
from OCP.TopTools import TopTools_IndexedMapOfShape
from OCP.TopoDS import TopoDS

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker

WATSON = IMeshTools_MeshAlgoType.IMeshTools_MeshAlgoType_Watson
DELABELLA = IMeshTools_MeshAlgoType.IMeshTools_MeshAlgoType_Delabella
FIRST = "first native mesh"  # _PreviewNativeMesh: Watson, except where Watson is slow.


def spheres_only(faces, deflection):
    """A stand-in for _preview_watson_slow that picks every sphere.

    Patch it in as itself: a mock's call records would keep the faces,
    which live in their model's allocator, past the model, and release them
    into freed memory when the garbage collector finds the mock.
    """
    return [index for index, face in enumerate(faces)
            if face.GetSurface().GetType() == GeomAbs_SurfaceType.GeomAbs_Sphere], {}


def trimmed_sphere(radius=5):
    return cq.Solid.makeSphere(radius, angleDegrees1=-90, angleDegrees2=90).cut(
        cq.Solid.makeBox(4 * radius, 4 * radius, 4 * radius, cq.Vector(-2 * radius, -2 * radius, 0.4 * radius)))


def bossed_bar():
    """A bar with two cylindrical bosses, whose top faces come last in face order."""
    return cq.Solid.makeBox(30, 10, 4).fuse(cq.Solid.makeCylinder(2, 3, cq.Vector(5, 5, 4))).fuse(
        cq.Solid.makeCylinder(2, 3, cq.Vector(25, 5, 4))).clean()


def boss_top(x):
    return lambda face: face.geomType() == "PLANE" and abs(face.Center().z - 7) < 1e-6 and abs(face.Center().x - x) < 1


def triangulations(shape):
    return [BRep_Tool.Triangulation_s(face.wrapped, TopLoc_Location()) for face in worker._shape_entities(shape, "Face")]


class PreviewMeshRetryTests(unittest.TestCase):
    def preview_failing_once(self, shape, fails, passes=1):
        """Turn the first `passes` native meshes of faces selected by `fails` inward;
        record meshing and each face's candidate reads (one per meshing pass)."""
        return self.preview_failing(shape, lambda face, number: number <= passes and fails(face))

    def preview_failing(self, shape, fails):
        """Turn native meshes inward where `fails(face, number)` holds for the
        face's `number`th meshing pass (from 1); record meshing as (solids,
        faces, algorithm, angle, deflection) and each face's candidate reads.
        The first pass and patches mesh compounds of faces, without solids."""
        read = worker._preview_face_normals
        audited, meshed = Counter(), []

        def candidate(face, poly, location, *triangulation):
            audited[tuple(round(value, 6) for value in cq.Face(face).Center().toTuple())] += 1
            return read(face, poly, location, *triangulation)

        def capture(mesher, algorithm=None):
            def mesh(native, parameters, retry=False):
                meshed.append((len(worker._shape_entities(cq.Shape.cast(native), "Solid")),
                               parameters.MeshAlgo if retry else algorithm or parameters.MeshAlgo, parameters.Angle,
                               parameters.Deflection, len(worker._shape_entities(cq.Shape.cast(native), "Face"))))
                result = mesher(native, parameters, retry=True) if retry else mesher(native, parameters)
                # Reversed winding faces the exact surface normals: a genuinely
                # inward candidate for both batch acceptance and per-face audit.
                for face in worker._shape_entities(cq.Shape.cast(native), "Face"):
                    if fails(face, len(meshed)):
                        poly = BRep_Tool.Triangulation_s(face.wrapped, TopLoc_Location())
                        for index in range(1, poly.NbTriangles() + 1):
                            a, b, c = poly.Triangle(index).Get()
                            poly.SetTriangle(index, Poly_Triangle(a, c, b))
                return result
            return mesh

        with (mock.patch.object(worker, "_preview_face_normals", side_effect=candidate),
              mock.patch.object(BRepMesh, "BRepMesh_IncrementalMesh",
                                side_effect=capture(BRepMesh.BRepMesh_IncrementalMesh)),
              mock.patch.object(worker, "_PreviewNativeMesh", side_effect=capture(worker._PreviewNativeMesh, FIRST))):
            preview = worker.make_preview(shape)
        return preview, audited, meshed

    def test_failed_solid_retries_alone_with_the_independent_triangulator_first(self):
        shape = cq.Compound.makeCompound([cq.Solid.makeBox(2, 3, 4),
                                          cq.Solid.makeCylinder(2, 5, cq.Vector(10, 0, 0))])
        preview, audited, meshed = self.preview_failing_once(shape, lambda face: face.Center().x > 5)
        self.assertEqual(len(meshed), 2)
        (first_solids, first_algorithm, first_angle, deflection, _), retry = meshed
        self.assertEqual((first_solids, first_algorithm, first_angle), (0, FIRST, 0.15))
        self.assertEqual(retry[:4], (1, DELABELLA, 0.16, deflection),
                         "Only the failed solid is remeshed, first at the same angle and deflection.")
        box = [key for key in audited if key[0] < 5]
        self.assertEqual(len(box), 6)
        self.assertTrue(all(audited[key] == 1 for key in box), "A healthy solid keeps its first native mesh.")
        self.assertEqual(preview["solids"], 2)
        self.assertEqual(sorted(set(preview["triangleSolids"])), [0, 1])

    def test_a_retry_audits_the_face_that_failed_before_the_rest(self):
        shape = cq.Compound.makeCompound([cq.Solid.makeBox(2, 3, 4),
                                          cq.Solid.makeCylinder(2, 5, cq.Vector(10, 0, 0))])
        preview, audited, meshed = self.preview_failing_once(shape, lambda face: face.Center().x > 5, passes=2)
        self.assertEqual([attempt[:3] for attempt in meshed], [(0, FIRST, 0.15), (1, DELABELLA, 0.16), (1, WATSON, 0.07)],
                         "Watson at the first angle would mesh the cylinder exactly as it failed.")
        reads = {key[2]: count for key, count in audited.items() if key[0] > 5}
        self.assertEqual((reads[0], reads[5]), (2, 2), "The second candidate fails on the side before the caps are read.")
        self.assertEqual(reads[2.5], 3, "Each retry checks the side first; the passing audit reuses that check.")
        self.assertEqual(sorted(set(preview["triangleSolids"])), [0, 1])

    def test_a_solid_first_meshed_with_delabella_retries_watson_at_the_first_angle(self):
        shape = cq.Compound.makeCompound([trimmed_sphere(), cq.Solid.makeCylinder(2, 5, cq.Vector(10, 0, 0))])
        with mock.patch.object(worker, "_preview_watson_slow", spheres_only):
            preview, audited, meshed = self.preview_failing_once(shape, lambda face: face.Center().x < 5, passes=2)
        self.assertEqual([attempt[:3] for attempt in meshed], [(0, FIRST, 0.15), (1, DELABELLA, 0.16), (1, WATSON, 0.15)])
        self.assertEqual(sorted(set(preview["triangleSolids"])), [0, 1])

    def assert_one_discretization_per_edge(self, shape):
        """Each edge has the same polygon parameters on its faces' triangulations: no cracks."""
        numbers, owners = TopTools_IndexedMapOfShape(), {}
        for face in worker._shape_entities(shape, "Face"):
            location = TopLoc_Location()
            poly = BRep_Tool.Triangulation_s(face.wrapped, location)
            edges = TopTools_IndexedMapOfShape()
            TopExp.MapShapes_s(face.wrapped, TopAbs_EDGE, edges)
            for edge in map(TopoDS.Edge_s, map(edges.FindKey, range(1, edges.Extent() + 1))):
                if BRep_Tool.Degenerated_s(edge):
                    continue
                polygon = BRep_Tool.PolygonOnTriangulation_s(edge, poly, location)
                self.assertIsNotNone(polygon)
                seam = BRep_Tool.IsClosed_s(edge, face.wrapped)
                owners.setdefault(numbers.Add(edge.Located(TopLoc_Location())), []).append(
                    (seam, [polygon.Parameter(node) for node in range(1, polygon.NbNodes() + 1)]))
        for polygons in owners.values():
            self.assertEqual(len(polygons), 1 if polygons[0][0] else 2)
            self.assertTrue(all(parameters == polygons[0][1] for _, parameters in polygons))

    def test_a_failed_face_is_remeshed_with_only_the_faces_sharing_its_edges(self):
        shape = bossed_bar()
        first = []

        def remember(mesher):
            def mesh(native, parameters):
                result = mesher(native, parameters)
                first[:] = triangulations(shape)
                return result
            return mesh

        with mock.patch.object(worker, "_PreviewNativeMesh", side_effect=remember(worker._PreviewNativeMesh)):
            preview, audited, meshed = self.preview_failing_once(shape, boss_top(5))
        self.assertEqual([attempt[:3] + attempt[4:] for attempt in meshed], [(0, FIRST, 0.15, 10), (0, DELABELLA, 0.16, 3)],
                         "The boss top and side are remeshed beside the bar top, which lends its trim.")
        patch = [index for index, face in enumerate(worker._shape_entities(shape, "Face"))
                 if abs(face.Center().x - 5) < 1e-6 and face.Center().z > 4]
        self.assertEqual((len(patch), len(first)), (2, 10))
        for index, (before, after) in enumerate(zip(first, triangulations(shape))):
            self.assertEqual(before is after, index not in patch, "Only the patch has new meshes.")
        self.assertEqual(sorted(audited.values()), [1] * 8 + [2, 2],
                         "Faces outside the patch are read once; the retry reads the failed face once, first.")
        self.assert_one_discretization_per_edge(shape)
        self.assertEqual(len(preview["topology"]["faces"]), 10)
        self.assertEqual(set(preview["triangleFaces"]), set(range(10)))

    def test_a_delabella_retry_leaves_extrusions_to_watson(self):
        # Delabella gives a side extruded from an ellipse, spline or text no triangles.
        for failed, patch in (("bottom", 3), ("boss", 4)):
            with self.subTest(failed=failed):
                shape = cq.Workplane().ellipse(12, 7).extrude(4).union(
                    cq.Workplane(origin=(0, 0, 4)).circle(3).extrude(3)).val()
                kinds = {face.geomType(): face for face in worker._shape_entities(shape, "Face")}
                side, bottom = kinds["EXTRUSION"], next(face for face in worker._shape_entities(shape, "Face")
                                                        if abs(face.Center().z) < 1e-6)
                failing = bottom if failed == "bottom" else kinds["CYLINDER"]
                sides = []

                def fails(face):
                    sides.append(BRep_Tool.Triangulation_s(side.wrapped, TopLoc_Location()))
                    return face.isSame(failing)

                preview, audited, meshed = self.preview_failing_once(shape, fails)
                self.assertEqual([attempt[:3] + attempt[4:] for attempt in meshed],
                                 [(0, FIRST, 0.15, 5), (0, DELABELLA, 0.16, patch)])
                self.assertEqual(sides[0] is BRep_Tool.Triangulation_s(side.wrapped, TopLoc_Location()), failed == "boss",
                                 "The side is remeshed with the bottom, and only lends its trim to the plate's top.")
                self.assert_one_discretization_per_edge(shape)
                self.assertEqual(set(preview["triangleFaces"]), set(range(5)))

    def test_a_retry_reads_the_failed_face_as_the_array_passes_do(self):
        shape = bossed_bar()
        with mock.patch.object(worker, "_preview_face_points", side_effect=AssertionError("read node by node")):
            preview, audited, meshed = self.preview_failing_once(shape, boss_top(5), passes=2)
        self.assertEqual(len(meshed), 4)
        self.assertEqual(set(preview["triangleFaces"]), set(range(10)))

    def test_a_face_that_fails_later_takes_the_attempt_that_passed_before_it(self):
        shape = bossed_bar()
        left, right = boss_top(5), boss_top(25)
        preview, audited, meshed = self.preview_failing_once(shape, lambda face: left(face) or right(face))
        self.assertEqual([attempt[:3] + attempt[4:] for attempt in meshed],
                         [(0, FIRST, 0.15, 10), (0, DELABELLA, 0.16, 3), (0, DELABELLA, 0.16, 3)],
                         "The right boss kept its first mesh until the left passed; it then takes Delabella too.")
        self.assert_one_discretization_per_edge(shape)
        self.assertEqual(set(preview["triangleFaces"]), set(range(10)))

    def test_a_finer_angle_remeshes_the_whole_solid_once_the_failed_face_passes_it(self):
        shape = bossed_bar()
        preview, audited, meshed = self.preview_failing_once(shape, boss_top(5), passes=2)
        self.assertEqual([attempt[:3] + attempt[4:] for attempt in meshed],
                         [(0, FIRST, 0.15, 10), (0, DELABELLA, 0.16, 3), (0, WATSON, 0.07, 2), (1, WATSON, 0.07, 10)],
                         "The boss top passes Watson at 0.07 beside its side; then no face may stay coarser.")
        self.assert_one_discretization_per_edge(shape)
        self.assertEqual(set(preview["triangleFaces"]), set(range(10)))

    def test_a_finer_angle_that_fails_again_leaves_the_solid_to_the_next_patch(self):
        shape = bossed_bar()
        preview, audited, meshed = self.preview_failing_once(shape, boss_top(5), passes=4)
        self.assertEqual([attempt[:3] + attempt[4:] for attempt in meshed],
                         [(0, FIRST, 0.15, 10), (0, DELABELLA, 0.16, 3), (0, WATSON, 0.07, 2), (0, DELABELLA, 0.14, 2),
                          (0, DELABELLA, 0.18, 3)])
        self.assert_one_discretization_per_edge(shape)
        self.assertEqual(sorted(audited.values()), [1] * 8 + [2, 5],
                         "The boss top is checked by every attempt; its side is read again only after its patch.")
        self.assertEqual(set(preview["triangleFaces"]), set(range(10)))

    def test_a_patch_whose_shared_trims_disagree_remeshes_the_whole_solid(self):
        shape = bossed_bar()
        with mock.patch.object(worker._PreviewPatches, "matched", return_value=False):
            preview, audited, meshed = self.preview_failing_once(shape, boss_top(5))
        self.assertEqual([attempt[:3] + attempt[4:] for attempt in meshed],
                         [(0, FIRST, 0.15, 10), (0, DELABELLA, 0.16, 3), (1, DELABELLA, 0.16, 10)])
        self.assertEqual(sorted(audited.values()), [2] * 10, "The whole solid is read again.")
        self.assert_one_discretization_per_edge(shape)
        self.assertEqual(set(preview["triangleFaces"]), set(range(10)))

    def test_a_mesh_the_program_made_does_not_reach_the_display(self):
        def rounded():
            return cq.Workplane().box(60, 40, 10).edges("|Z").fillet(2).val().copy(mesh=False)

        expected = worker.make_preview(rounded())
        # Each quarter turn of radius 2 needs a point per 0.15 rad.
        self.assertGreaterEqual(len(expected["edges"]), 8 * math.ceil(math.pi / 2 / 0.15))
        # Both are finer than the display's deflection, which the native mesher would keep.
        for deflection, angle, coarser in ((0.02, 1.2, True), (0.0002, 0.02, False)):
            for whole in (True, False):
                with self.subTest(angle=angle, whole=whole):
                    shape = rounded()
                    target = shape if whole else next(face for face in shape.Faces() if face.geomType() == "CYLINDER")
                    BRepMesh.BRepMesh_IncrementalMesh(target.wrapped, deflection, False, angle)
                    count = sum(poly.NbTriangles() for face in shape.Faces()
                                if (poly := BRep_Tool.Triangulation_s(face.wrapped, TopLoc_Location())) is not None)
                    if whole:
                        self.assertEqual(count < len(expected["triangles"]), coarser)
                    # A program's fine mesh must not make the design too large to display either.
                    with mock.patch.object(worker, "MAX_TRIANGLES", len(expected["triangles"])):
                        preview = worker.make_preview(shape)
                    for key in ("vertices", "normals", "triangles", "edges"):
                        np.testing.assert_array_equal(preview[key], expected[key])

    def test_only_large_densely_trimmed_surfaces_of_revolution_and_planes_count_as_slow_for_watson(self):
        def holed(solid, holes, radius, direction):
            for index in range(holes):
                angle = 2 * math.pi * index / holes
                if direction == "radial":
                    axis = cq.Vector(math.cos(angle), math.sin(angle), 0)
                    solid = solid.cut(cq.Solid.makeCylinder(radius, 300, axis * -150, axis))
                else:
                    solid = solid.cut(cq.Solid.makeCylinder(radius, 300, cq.Vector(30 * math.cos(angle),
                                                                                    30 * math.sin(angle), -150)))
            return solid

        band = holed(cq.Solid.makeSphere(50, angleDegrees1=-90, angleDegrees2=90)
                     .cut(cq.Solid.makeBox(200, 200, 100, cq.Vector(-100, -100, 30)))
                     .cut(cq.Solid.makeBox(200, 200, 100, cq.Vector(-100, -100, -130))), 6, 6, "radial")
        tube = holed(cq.Solid.makeCylinder(50, 60, cq.Vector(0, 0, -30)), 6, 6, "radial").translate((0, 150, 0))
        plate = holed(cq.Solid.makeBox(120, 120, 5, cq.Vector(-60, -60, 0)), 12, 4, "axial").translate((0, -150, 0))
        spline = cq.Face.makeSplineApprox([[cq.Vector(x, y, 25 * math.sin(x / 12) * math.cos(y / 12))
                                             for x in range(0, 161, 8)] for y in range(0, 161, 8)])
        wave = cq.Edge.makeSpline([cq.Vector(x, 20 * math.sin(x / 8), 0) for x in range(0, 161, 4)])
        prism = cq.Solid.extrudeLinear(cq.Wire.assembleEdges([wave, cq.Edge.makeLine(wave.endPoint(), wave.startPoint())]),
                                       [], cq.Vector(0, 0, 60))
        panel = cq.Face.makeFromWires(
            cq.Wire.makePolygon([(-120, -120, 0), (120, -120, 0), (120, 120, 0), (-120, 120, 0)], close=True),
            [cq.Wire.makeCircle(4, cq.Vector(x, y, 0), cq.Vector(0, 0, 1))
             for x in range(-100, 101, 20) for y in range(-100, 101, 20)])
        outline = cq.Face.makeFromWires(cq.Wire.makePolygon(
            [(200 * math.cos(step * math.pi / 2000), 200 * math.sin(step * math.pi / 2000), 0) for step in range(4000)],
            close=True))
        shape = cq.Compound.makeCompound([band, trimmed_sphere().translate((150, 0, 0)), tube, plate,
                                          spline.translate((-300, 0, 0)), prism.translate((-300, 200, 0)),
                                          panel.translate((0, 0, 500)), outline.translate((0, 0, 1000))])
        deflection = 0.05
        context = IMeshTools_Context()
        context.SetModelBuilder(BRepMesh.BRepMesh_ModelBuilder())
        context.SetEdgeDiscret(BRepMesh.BRepMesh_EdgeDiscret())
        context.SetShape(shape.wrapped)
        settings = context.ChangeParameters()
        settings.Deflection = settings.DeflectionInterior = deflection
        settings.Angle, settings.AngleInterior, settings.MinSize = 0.15, 0.3, 0.1 * deflection
        self.assertTrue(context.BuildModel() and context.DiscretizeEdges())
        model = context.GetModel()
        faces = [model.GetFace(index) for index in range(model.FacesNb())]
        kinds = [face.GetSurface().GetType() for face in faces]
        nodes = [sum(wire.GetEdge(edge).GetCurve().ParametersNb() - 1 for wire in map(face.GetWire, range(face.WiresNb()))
                     for edge in range(wire.EdgesNb())) for face in faces]
        dense = {kind for kind, count in zip(kinds, nodes) if count >= 400}
        self.assertEqual(dense, {GeomAbs_SurfaceType.GeomAbs_Sphere, GeomAbs_SurfaceType.GeomAbs_Cylinder,
                                 GeomAbs_SurfaceType.GeomAbs_Plane, GeomAbs_SurfaceType.GeomAbs_BSplineSurface,
                                 GeomAbs_SurfaceType.GeomAbs_SurfaceOfExtrusion},
                         "Every excluded kind of face must be large and densely trimmed.")
        slow, slow_planes = worker._preview_watson_slow(faces, deflection)
        planes = [index for index, (kind, count) in enumerate(zip(kinds, nodes))
                  if kind == GeomAbs_SurfaceType.GeomAbs_Plane and count >= 400]
        self.assertEqual((len(planes), slow_planes), (4, {index: nodes[index] for index in planes if nodes[index] >= 1000}))
        self.assertEqual(sorted(faces[index].WiresNb() for index in slow_planes), [1, 13, 13, 122],
                         "The plate's dense faces have a few holes, the panel's many, the outline's none.")
        self.assertEqual([kinds[index] for index in slow], [GeomAbs_SurfaceType.GeomAbs_Sphere])
        self.assertGreaterEqual(nodes[slow[0]], 400)
        self.assertEqual(sum(kind == GeomAbs_SurfaceType.GeomAbs_Sphere for kind in kinds), 2,
                         "The small trimmed sphere is not Watson-slow.")

    def test_only_slow_faces_change_triangulator_in_one_native_model(self):
        def fixture():
            return cq.Compound.makeCompound([trimmed_sphere(), cq.Solid.makeCylinder(2, 5, cq.Vector(10, 0, 0)),
                                             cq.Solid.makeBox(2, 3, 4, cq.Vector(-12, 0, 0))])

        def meshes(shape):
            """Each face's surface kind, nodes and triangles, and each of its edges' polygon nodes."""
            result = []
            for face in worker._shape_entities(shape, "Face"):
                location = TopLoc_Location()
                poly = BRep_Tool.Triangulation_s(face.wrapped, location)
                edges, polygons = TopTools_IndexedMapOfShape(), []
                TopExp.MapShapes_s(face.wrapped, TopAbs_EDGE, edges)
                for index in range(1, edges.Extent() + 1):
                    polygon = BRep_Tool.PolygonOnTriangulation_s(TopoDS.Edge_s(edges.FindKey(index)), poly, location)
                    polygons.append(None if polygon is None else
                                    [polygon.Nodes().Value(node) for node in range(1, polygon.NbNodes() + 1)])
                result.append((face.geomType(), [poly.Node(index).Coord() for index in range(1, poly.NbNodes() + 1)],
                               [poly.Triangle(index).Get() for index in range(1, poly.NbTriangles() + 1)], polygons))
            return result

        parameters = IMeshTools_Parameters()
        parameters.Deflection, parameters.Angle, parameters.InParallel = 0.02, 0.15, True
        expected = {}
        for algorithm in (WATSON, DELABELLA):
            parameters.MeshAlgo, shape = algorithm, fixture()
            status = BRepMesh.BRepMesh_IncrementalMesh(shape.wrapped, parameters).GetStatusFlags()
            expected[algorithm] = meshes(shape)
        mixed = fixture()
        with mock.patch.object(worker, "_preview_watson_slow", spheres_only):
            native = worker._PreviewNativeMesh(mixed.wrapped, parameters)
        self.assertTrue(native.IsDone())
        self.assertEqual(native.GetStatusFlags(), status)
        self.assertEqual([face.geomType() for face in map(cq.Face, native.delabella)], ["SPHERE"])
        self.assertTrue(all(watson[1:3] != delabella[1:3] for watson, delabella in zip(expected[WATSON], expected[DELABELLA])
                            if watson[0] in ("SPHERE", "PLANE")), "The fixture must tell the triangulators apart.")
        for actual, watson, delabella in zip(meshes(mixed), expected[WATSON], expected[DELABELLA]):
            self.assertEqual(actual[:3], tuple(delabella[:3]) if actual[0] == "SPHERE" else tuple(watson[:3]))
            self.assertEqual(actual[3], watson[3], "Every edge keeps one discretization.")

    def test_thousands_of_edges_are_discretized_on_one_thread_into_the_same_meshes(self):
        def fixture(boxes):
            return cq.Compound.makeCompound([cq.Solid.makeBox(1, 1, 1, cq.Vector(2 * index, 0, 0))
                                             for index in range(boxes)] + [cq.Solid.makeCylinder(1, 2, cq.Vector(0, 5, 0))])

        def meshes(shape):
            """Each face's nodes and triangles, and each of its edges' polygon nodes and parameters."""
            result = []
            for face in worker._shape_entities(shape, "Face"):
                location = TopLoc_Location()
                poly = BRep_Tool.Triangulation_s(face.wrapped, location)
                result.append(([poly.Node(index).Coord() for index in range(1, poly.NbNodes() + 1)],
                               [poly.Triangle(index).Get() for index in range(1, poly.NbTriangles() + 1)]))
                for edge in worker._shape_entities(face, "Edge"):
                    polygon = BRep_Tool.PolygonOnTriangulation_s(edge.wrapped, poly, location)
                    result.append([(polygon.Node(index), polygon.Parameter(index))
                                   for index in range(1, polygon.NbNodes() + 1)])
            return result

        phases = []

        class Recording(IMeshTools_Context):
            def DiscretizeEdges(self):
                phases.append(("edges", self.GetParameters().InParallel))
                return super().DiscretizeEdges()

            def HealModel(self):
                phases.append(("heal", self.GetParameters().InParallel))
                return super().HealModel()

            def DiscretizeFaces(self, progress):
                phases.append(("faces", self.GetParameters().InParallel))
                return super().DiscretizeFaces(progress)

        parameters = IMeshTools_Parameters()
        parameters.Deflection, parameters.Angle, parameters.InParallel = 0.02, 0.15, True
        for boxes, edges_in_parallel in ((3, True), (170, False)):
            with self.subTest(edges=12 * boxes + 3):
                phases.clear()
                expected, shape = fixture(boxes), fixture(boxes)
                BRepMesh.BRepMesh_IncrementalMesh(expected.wrapped, parameters)
                with mock.patch("OCP.IMeshTools.IMeshTools_Context", Recording):
                    worker._PreviewNativeMesh(shape.wrapped, parameters)
                self.assertEqual(phases, [("edges", edges_in_parallel), ("heal", True), ("faces", True)])
                self.assertEqual(meshes(shape), meshes(expected),
                                 "An edge's discretization does not depend on the threads computing it.")

    def test_the_first_native_mesh_releases_its_faces_before_their_model(self):
        # A model's faces live in its allocator and hold it, so a face released after the model frees
        # itself while it is destroyed. Freed memory is scribbled in a separate process to make that crash.
        child = textwrap.dedent("""
            import sys
            sys.path.insert(0, sys.argv[1])
            import worker
            from OCP.BRepPrimAPI import BRepPrimAPI_MakeBox
            from OCP.IMeshTools import IMeshTools_Parameters
            parameters = IMeshTools_Parameters()
            parameters.Deflection, parameters.Angle = 0.1, 0.15
            worker._PreviewNativeMesh(BRepPrimAPI_MakeBox(1, 2, 3).Shape(), parameters)
            """)
        result = subprocess.run([sys.executable, "-c", child, str(Path(worker.__file__).parent)],
                                env={**os.environ, "MallocScribble": "1"}, capture_output=True, text=True, timeout=120)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_solids_sharing_native_subshapes_are_grouped(self):
        box = cq.Solid.makeBox(1, 1, 1)
        instances = cq.Compound.makeCompound([box, box.moved(cq.Location((3, 0, 0))),
                                              cq.Solid.makeSphere(1).translate((8, 0, 0))])
        self.assertEqual(worker._preview_solid_groups(worker._shape_entities(instances, "Solid")), [[0, 1], [2]])
        split = cq.Solid.makeBox(2, 1, 1).split(cq.Face.makePlane(4, 4, basePnt=(1, .5, .5), dir=(1, 0, 0)))
        pieces = worker._shape_entities(split, "Solid")
        self.assertEqual(len(pieces), 2)
        self.assertEqual(worker._preview_solid_groups(pieces), [[0, 1]], "Split solids share their cut face.")

    def test_the_first_pass_models_each_native_face_once_with_groups_taking_turns(self):
        def compound(shape):
            solids = worker._shape_entities(shape, "Solid")
            groups = worker._preview_solid_groups(solids)
            faces = [worker._preview_solid_faces(solid) for solid in solids]
            target = worker._preview_native_faces(solids, faces, groups)
            listed = worker._shape_entities(cq.Shape.cast(target), "Face")
            return groups, [next(index for index, group in enumerate(groups) for solid in group
                                 if any(face.wrapped.IsEqual(native) for native, _ in faces[solid]))
                            for face in listed], target

        box = cq.Solid.makeBox(1, 1, 1)
        groups, owners, _ = compound(cq.Compound.makeCompound(
            [box, box.moved(cq.Location((3, 0, 0), (0, 0, 1), 30)), cq.Solid.makeBox(1, 2, 3, cq.Vector(6, 0, 0)),
             cq.Solid.makeBox(3, 2, 1, cq.Vector(9, 0, 0))]))
        self.assertEqual(groups, [[0, 1], [2], [3]])
        self.assertEqual(owners, [0, 1, 2] * 6, "Groups take turns, and a later instance repeats no face.")

        def model(target):
            """Each model face, and each model edge with the faces and orientations of its parameter curves in order."""
            context = IMeshTools_Context()
            context.SetModelBuilder(BRepMesh.BRepMesh_ModelBuilder())
            context.SetShape(target)
            context.ChangeParameters().Deflection = 0.01
            self.assertTrue(context.BuildModel())
            native = context.GetModel()
            edges = {}
            for edge in map(native.GetEdge, range(native.EdgesNb())):
                key = (shapes.Add(edge.GetEdge()), edge.GetEdge().Location().HashCode())
                edges[key] = [(shapes.Add(curve.GetFace().GetFace()), curve.GetOrientation())
                              for curve in map(edge.GetPCurve, range(edge.PCurvesNb()))]
            located = [(shapes.Add(face.GetFace()), face.GetFace().Location().HashCode())
                       for face in map(native.GetFace, range(native.FacesNb()))]
            return sorted(located), edges

        split = cq.Solid.makeCylinder(1, 2).split(cq.Face.makePlane(4, 4, basePnt=(0, 0, 1), dir=(0, 0, 1)))
        shape = cq.Compound.makeCompound(
            [box, box.moved(cq.Location((3, 0, 0), (0, 0, 1), 30)), split.translate((0, 5, 0)),
             cq.Solid.makeBox(1, 2, 3, cq.Vector(6, 0, 0)), cq.Solid.makeSphere(1).cut(box).translate((9, 0, 0)),
             cq.Solid.makeTorus(3, 1).translate((0, -9, 0)), cq.Solid.makeCylinder(1, 3, cq.Vector(12, 0, 0))])
        groups, owners, target = compound(shape)
        self.assertEqual(groups, [[0, 1], [2, 3], [4], [5], [6], [7]])
        self.assertNotEqual(owners, sorted(owners))
        shapes = TopTools_IndexedMapOfShape()
        self.assertEqual(model(target), model(shape.wrapped),
                         "Every native face keeps its first instance, and every edge the face that first holds it.")

    def test_located_instances_of_a_failed_solid_retry_together(self):
        cylinder = cq.Solid.makeCylinder(1, 2)
        shape = cq.Compound.makeCompound([cylinder, cylinder.moved(cq.Location((5, 0, 0))),
                                          cq.Solid.makeBox(1, 1, 1, cq.Vector(10, 0, 0))])
        preview, audited, meshed = self.preview_failing_once(
            shape, lambda face: face.geomType() == "CYLINDER" and face.Center().x < 2)
        self.assertEqual([solids for solids, *_ in meshed], [0, 2],
                         "Both instances share the side's one triangulation, meshed at the first instance, and the "
                         "side shares edges with both caps.")
        self.assertTrue(all(count == 1 for key, count in audited.items() if key[0] > 8))
        self.assertEqual(sorted(set(preview["triangleSolids"])), [0, 1, 2])

    def test_a_patch_remeshes_a_face_shared_by_located_instances_once(self):
        box = cq.Solid.makeBox(1, 1, 1)
        shape = cq.Compound.makeCompound([box, box.moved(cq.Location((3, 0, 0))),
                                          cq.Solid.makeCylinder(1, 2, cq.Vector(10, 0, 0))])
        # The first pass meshes each native face once, at its first instance.
        preview, audited, meshed = self.preview_failing_once(shape, lambda face: abs(face.Center().x - 1) < 1e-6)
        self.assertEqual([attempt[:3] + attempt[4:] for attempt in meshed], [(0, FIRST, 0.15, 9), (0, DELABELLA, 0.16, 6)],
                         "The failed face and the four sharing its edges, beside the opposite face.")
        self.assertTrue(all(count == 1 for key, count in audited.items() if key[0] > 5))
        self.assert_one_discretization_per_edge(cq.Compound.makeCompound([box]))
        self.assertEqual(sorted(set(preview["triangleSolids"])), [0, 1, 2])

    def test_a_face_that_folds_at_every_setting_is_refined_last_and_alone(self):
        # Beside the pole that the cut passes, a few facets fold at every setting.
        ball = cq.Solid.makeSphere(20, angleDegrees1=-90, angleDegrees2=90).cut(
            cq.Solid.makeBox(50, 50, 50, cq.Vector(.1, -25, -25)))
        shape = cq.Compound.makeCompound([ball, ball.moved(cq.Location((50, 0, 0), (0, 0, 1), 30)),
                                          cq.Solid.makeBox(1, 1, 1, cq.Vector(0, 40, 0))])
        refine, refined = worker._preview_refine_face, []

        def record(face, poly, location, points, *arguments):
            before = len(points)
            triangles = refine(face, poly, location, points, *arguments)
            refined.append((cq.Face(face).geomType(), before, len(points)))
            return triangles

        with mock.patch.object(worker, "_preview_refine_face", side_effect=record):
            preview, audited, meshed = self.preview_failing(shape, lambda face, number: False)
        attempts = [attempt[:4] for attempt in meshed]
        self.assertEqual(attempts[-1], (2, FIRST, *attempts[0][2:]), "Both balls are meshed as at first.")
        self.assertEqual([attempt[1] for attempt in attempts].count(FIRST), 2, "Every other setting comes first.")
        self.assertGreater(len(attempts), 6)
        # The second ball shares the first one's repaired mesh.
        (kind, before, after), = refined
        self.assertEqual(kind, "SPHERE")
        self.assertLess(before, after)
        self.assertLess(after, before + 100, "Only the folded facets are refined.")
        solids, faces = np.asarray(preview["triangleSolids"]), np.asarray(preview["triangles"])
        first, second = (faces[solids == index] for index in (0, 1))
        np.testing.assert_array_equal(first - first.min(), second - second.min())
        self.assertEqual(sorted(set(solids.tolist())), [0, 1, 2])
        self.assertTrue(all(count == 1 for key, count in audited.items() if key[1] > 39), "The box keeps its first mesh.")


if __name__ == "__main__":
    unittest.main()
