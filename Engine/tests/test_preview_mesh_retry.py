"""The first native mesh uses Watson except on faces it would take long on, and a failed display
candidate remeshes only the solids that share its native meshes."""
from collections import Counter
import math
from pathlib import Path
import sys
import unittest
from unittest import mock

import cadquery as cq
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
FIRST = "first native mesh"  # _PreviewNativeMesh: Watson, and Delabella where Watson is slow.


def spheres_only(faces, deflection):
    """A stand-in for _preview_watson_slow that picks every sphere."""
    return [index for index, face in enumerate(faces)
            if face.GetSurface().GetType() == GeomAbs_SurfaceType.GeomAbs_Sphere]


def trimmed_sphere(radius=5):
    return cq.Solid.makeSphere(radius, angleDegrees1=-90, angleDegrees2=90).cut(
        cq.Solid.makeBox(4 * radius, 4 * radius, 4 * radius, cq.Vector(-2 * radius, -2 * radius, 0.4 * radius)))


class PreviewMeshRetryTests(unittest.TestCase):
    def preview_failing_once(self, shape, fails, passes=1):
        """Turn the first `passes` native meshes of faces selected by `fails` inward;
        record meshing and each face's candidate reads (one per meshing pass)."""
        read = worker._preview_face_normals
        audited, meshed = Counter(), []

        def candidate(face, poly, location, *triangulation):
            audited[tuple(round(value, 6) for value in cq.Face(face).Center().toTuple())] += 1
            return read(face, poly, location, *triangulation)

        def capture(mesher, algorithm=None):
            def mesh(native, parameters):
                meshed.append((len(worker._shape_entities(cq.Shape.cast(native), "Solid")),
                               algorithm or parameters.MeshAlgo, parameters.Angle, parameters.Deflection))
                result = mesher(native, parameters)
                if len(meshed) <= passes:
                    # Reversed winding faces the exact surface normals: a genuinely
                    # inward candidate for both batch acceptance and per-face audit.
                    for face in worker._shape_entities(cq.Shape.cast(native), "Face"):
                        if fails(face):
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
        (first_solids, first_algorithm, first_angle, deflection), retry = meshed
        self.assertEqual((first_solids, first_algorithm, first_angle), (2, FIRST, 0.15))
        self.assertEqual(retry, (1, DELABELLA, 0.16, deflection),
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
        self.assertEqual([attempt[:3] for attempt in meshed], [(2, FIRST, 0.15), (1, DELABELLA, 0.16), (1, WATSON, 0.07)],
                         "Watson at the first angle would mesh the cylinder exactly as it failed.")
        reads = {key[2]: count for key, count in audited.items() if key[0] > 5}
        self.assertEqual((reads[0], reads[5]), (2, 2), "The second candidate fails on the side before the caps are read.")
        self.assertEqual(reads[2.5], 4, "Each retry checks the side first; the passing audit reuses that check.")
        self.assertEqual(sorted(set(preview["triangleSolids"])), [0, 1])

    def test_a_solid_first_meshed_with_delabella_retries_watson_at_the_first_angle(self):
        shape = cq.Compound.makeCompound([trimmed_sphere(), cq.Solid.makeCylinder(2, 5, cq.Vector(10, 0, 0))])
        with mock.patch.object(worker, "_preview_watson_slow", side_effect=spheres_only):
            preview, audited, meshed = self.preview_failing_once(shape, lambda face: face.Center().x < 5, passes=2)
        self.assertEqual([attempt[:3] for attempt in meshed], [(2, FIRST, 0.15), (1, DELABELLA, 0.16), (1, WATSON, 0.15)])
        self.assertEqual(sorted(set(preview["triangleSolids"])), [0, 1])

    def test_only_large_densely_trimmed_surfaces_of_revolution_count_as_slow_for_watson(self):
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
        shape = cq.Compound.makeCompound([band, trimmed_sphere().translate((150, 0, 0)), tube, plate,
                                          spline.translate((-300, 0, 0)), prism.translate((-300, 200, 0))])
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
        slow = worker._preview_watson_slow(faces, deflection)
        self.assertEqual(len(slow), 1)
        self.assertEqual(kinds[slow[0]], GeomAbs_SurfaceType.GeomAbs_Sphere)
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
        with mock.patch.object(worker, "_preview_watson_slow", side_effect=spheres_only):
            native = worker._PreviewNativeMesh(mixed.wrapped, parameters)
        self.assertTrue(native.IsDone())
        self.assertEqual(native.GetStatusFlags(), status)
        self.assertEqual([face.geomType() for face in map(cq.Face, native.delabella)], ["SPHERE"])
        self.assertTrue(all(watson[1:3] != delabella[1:3] for watson, delabella in zip(expected[WATSON], expected[DELABELLA])
                            if watson[0] in ("SPHERE", "PLANE")), "The fixture must tell the triangulators apart.")
        for actual, watson, delabella in zip(meshes(mixed), expected[WATSON], expected[DELABELLA]):
            self.assertEqual(actual[:3], tuple(delabella[:3]) if actual[0] == "SPHERE" else tuple(watson[:3]))
            self.assertEqual(actual[3], watson[3], "Every edge keeps one discretization.")

    def test_solids_sharing_native_subshapes_are_grouped(self):
        box = cq.Solid.makeBox(1, 1, 1)
        instances = cq.Compound.makeCompound([box, box.moved(cq.Location((3, 0, 0))),
                                              cq.Solid.makeSphere(1).translate((8, 0, 0))])
        self.assertEqual(worker._preview_solid_groups(worker._shape_entities(instances, "Solid")), [[0, 1], [2]])
        split = cq.Solid.makeBox(2, 1, 1).split(cq.Face.makePlane(4, 4, basePnt=(1, .5, .5), dir=(1, 0, 0)))
        pieces = worker._shape_entities(split, "Solid")
        self.assertEqual(len(pieces), 2)
        self.assertEqual(worker._preview_solid_groups(pieces), [[0, 1]], "Split solids share their cut face.")

    def test_located_instances_of_a_failed_solid_retry_together(self):
        box = cq.Solid.makeBox(1, 1, 1)
        shape = cq.Compound.makeCompound([box, box.moved(cq.Location((3, 0, 0))),
                                          cq.Solid.makeCylinder(1, 2, cq.Vector(10, 0, 0))])
        preview, audited, meshed = self.preview_failing_once(shape, lambda face: 2 < face.Center().x < 5)
        self.assertEqual([solids for solids, *_ in meshed], [3, 2],
                         "Both instances share one triangulation, so both are remeshed.")
        self.assertTrue(all(count == 1 for key, count in audited.items() if key[0] > 5))
        self.assertEqual(sorted(set(preview["triangleSolids"])), [0, 1, 2])


if __name__ == "__main__":
    unittest.main()
