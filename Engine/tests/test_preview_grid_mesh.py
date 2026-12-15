"""Structured preview meshes of spline faces trimmed by exactly their parameter rectangles."""
import math
from pathlib import Path
import sys
import unittest
from unittest import mock

import cadquery as cq
import numpy as np
import OCP.BRepMesh as BRepMesh
from OCP.BRep import BRep_Tool
from OCP.BRepAdaptor import BRepAdaptor_Surface
from OCP.BRepBuilderAPI import BRepBuilderAPI_NurbsConvert
from OCP.Geom import Geom_BSplineSurface
from OCP.GeomAPI import GeomAPI_ProjectPointOnSurf
from OCP.GeomAbs import GeomAbs_SurfaceType
from OCP.IMeshTools import IMeshTools_Context, IMeshTools_MeshAlgoType, IMeshTools_Parameters
from OCP.Poly import Poly_Triangle
from OCP.TColgp import TColgp_Array2OfPnt
from OCP.TColStd import TColStd_Array1OfInteger, TColStd_Array1OfReal
from OCP.TopAbs import TopAbs_EDGE
from OCP.TopExp import TopExp
from OCP.TopLoc import TopLoc_Location
from OCP.TopTools import TopTools_IndexedMapOfShape
from OCP.TopoDS import TopoDS
from OCP.gp import gp_Pnt, gp_Vec

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker

WATSON = IMeshTools_MeshAlgoType.IMeshTools_MeshAlgoType_Watson
DELABELLA = IMeshTools_MeshAlgoType.IMeshTools_MeshAlgoType_Delabella


def vase():
    """A twisted loft of ellipses, whose four B-spline sides are trimmed by their parameter rectangles."""
    sections = [cq.Wire.makeEllipse(a, b, cq.Vector(0, 0, z), cq.Vector(0, 0, 1),
                                    cq.Vector(math.cos(math.radians(twist)), math.sin(math.radians(twist)), 0))
                for z, a, b, twist in ((0, 20, 12, 0), (15, 14, 22, 30), (30, 24, 10, 60), (45, 12, 16, 90))]
    return cq.Solid.makeLoft(sections, ruled=False)


def surface(poles):
    """A bicubic single-span B-spline surface through a 4x4 grid of pole coordinates."""
    grid = TColgp_Array2OfPnt(1, 4, 1, 4)
    for row in range(4):
        for column in range(4):
            grid.SetValue(row + 1, column + 1, gp_Pnt(*poles(row, column)))
    knots, multiplicities = TColStd_Array1OfReal(1, 2), TColStd_Array1OfInteger(1, 2)
    for index, value in ((1, 0.0), (2, 1.0)):
        knots.SetValue(index, value)
        multiplicities.SetValue(index, 4)
    return Geom_BSplineSurface(grid, knots, knots, multiplicities, multiplicities, 3, 3)


def native_mesh(shape, deflection):
    parameters = IMeshTools_Parameters()
    parameters.Deflection, parameters.Angle, parameters.Relative, parameters.InParallel = deflection, 0.15, False, True
    parameters.ControlSurfaceDeflection = True
    return worker._PreviewNativeMesh(shape.wrapped, parameters)


def edge_polygons(face):
    """Each of a meshed face's edges' polygon nodes as positions, by edge."""
    location = TopLoc_Location()
    poly = BRep_Tool.Triangulation_s(face.wrapped, location)
    edges, result = TopTools_IndexedMapOfShape(), []
    TopExp.MapShapes_s(face.wrapped, TopAbs_EDGE, edges)
    for index in range(1, edges.Extent() + 1):
        edge = TopoDS.Edge_s(edges.FindKey(index))
        for oriented in (edge, TopoDS.Edge_s(edge.Reversed())):
            polygon = BRep_Tool.PolygonOnTriangulation_s(oriented, poly, location)
            if polygon is not None:
                result.append((edge, [poly.Node(polygon.Node(node)).Coord() for node in range(1, polygon.NbNodes() + 1)]))
    return result


class PreviewGridMeshTests(unittest.TestCase):
    def test_spline_evaluation_matches_native_derivatives(self):
        # A sphere converted to NURBS is rational and periodic in u.
        sphere = cq.Shape.cast(BRepBuilderAPI_NurbsConvert(cq.Solid.makeSphere(7).wrapped).Shape())
        surfaces = [BRepAdaptor_Surface(face.wrapped).BSpline() for face in sphere.Faces() + vase().Faces()
                    if BRepAdaptor_Surface(face.wrapped).GetType() == GeomAbs_SurfaceType.GeomAbs_BSplineSurface]
        self.assertTrue(any(native.IsUPeriodic() and native.IsURational() for native in surfaces))
        random = np.random.default_rng(3)
        for native in surfaces:
            spline = worker._PreviewSpline(native)
            u0, u1, v0, v1 = native.Bounds()
            us, vs = np.sort(random.uniform(u0, u1, 7)), np.sort(random.uniform(v0, v1, 5))
            grid = spline.grid(spline.ubasis(us, 2), spline.vbasis(vs, 2))
            point, du, dv, duu, dvv, duv = gp_Pnt(), gp_Vec(), gp_Vec(), gp_Vec(), gp_Vec(), gp_Vec()
            for i, u in enumerate(us):
                for j, v in enumerate(vs):
                    native.D2(u, v, point, du, dv, duu, dvv, duv)
                    for key, value in (((0, 0), point), ((1, 0), du), ((0, 1), dv), ((2, 0), duu), ((1, 1), duv),
                                       ((0, 2), dvv)):
                        np.testing.assert_allclose(grid[key][i, j], value.Coord(), rtol=1e-9,
                                                   atol=1e-9 * max(1.0, np.abs(value.Coord()).max()))
            np.testing.assert_allclose(spline.points(us[:5], vs), grid[0, 0][range(5), range(5)], rtol=1e-12,
                                       atol=1e-12)

    def test_structured_faces_keep_every_edge_discretization_and_the_deflection(self):
        shape, deflection = vase(), 0.08
        with mock.patch.object(worker, "PREVIEW_GRID_MIN_NODES", 0):
            native = native_mesh(shape, deflection)
        structured = [cq.Face(face) for face in native.structured]
        self.assertEqual(len(structured), 4, "Every side of the loft suits a grid.")
        self.assertFalse(native.GetStatusFlags())
        polygons = [(edge, nodes) for face in shape.Faces() for edge, nodes in edge_polygons(face)]
        for face in structured:
            location = TopLoc_Location()
            poly = BRep_Tool.Triangulation_s(face.wrapped, location)
            self.assertTrue(poly.HasUVNodes())
            uv = np.array([poly.UVNode(index).Coord() for index in range(1, poly.NbNodes() + 1)])
            xyz = np.array([poly.Node(index).Coord() for index in range(1, poly.NbNodes() + 1)])
            cells = np.array([poly.Triangle(index).Get() for index in range(1, poly.NbTriangles() + 1)]) - 1
            first, second = uv[cells[:, 1]] - uv[cells[:, 0]], uv[cells[:, 2]] - uv[cells[:, 0]]
            self.assertTrue((first[:, 0] * second[:, 1] - first[:, 1] * second[:, 0] > 0).all(),
                            "Native triangulations run counterclockwise in UV.")
            # Every edge's polygon on this face matches its polygon on each other face node for node.
            for edge, nodes in edge_polygons(face):
                others = [other for other_edge, other in polygons if other_edge.IsSame(edge)]
                self.assertGreaterEqual(len(others), 2)
                for other in others:
                    self.assertEqual(other, nodes)
            # Triangle centroids lie within the deflection of the exact surface.
            projector = GeomAPI_ProjectPointOnSurf()
            projector.Init(BRep_Tool.Surface_s(face.wrapped), *BRep_Tool.Surface_s(face.wrapped).Bounds())
            for centroid in xyz[cells[::7]].mean(axis=1):
                projector.Perform(gp_Pnt(*centroid))
                self.assertLessEqual(projector.LowerDistance(), deflection)

    def test_structured_preview_passes_the_first_acceptance(self):
        shape = vase()
        meshed = []
        retry = BRepMesh.BRepMesh_IncrementalMesh

        def count(*arguments):
            meshed.append(arguments)
            return retry(*arguments)
        natives = []
        first = worker._PreviewNativeMesh

        def capture(*arguments):
            natives.append(first(*arguments))
            return natives[-1]
        with (mock.patch.object(worker, "PREVIEW_GRID_MIN_NODES", 0),
              mock.patch.object(BRepMesh, "BRepMesh_IncrementalMesh", side_effect=count),
              mock.patch.object(worker, "_PreviewNativeMesh", side_effect=capture)):
            preview = worker.make_preview(shape)
        self.assertEqual(len(natives[0].structured), 4)
        self.assertEqual(meshed, [], "No face needs a retry.")
        self.assertEqual(len(preview["topology"]["faces"]), 6)

    def test_a_solid_first_meshed_with_grids_retries_watson_at_the_first_angle(self):
        shape = cq.Compound.makeCompound([vase(), cq.Solid.makeCylinder(2, 5, cq.Vector(60, 0, 0))])
        meshed, structured = [], []

        def capture(mesher, first):
            def mesh(native, parameters):
                result = mesher(native, parameters)
                meshed.append(("first" if first else parameters.MeshAlgo, round(parameters.Angle, 2)))
                structured.extend(result.structured if first else [])
                if len(meshed) <= 2:
                    # Reversed winding faces the exact normals: every attempt so far fails.
                    for face in cq.Shape.cast(native).Faces():
                        if any(face.wrapped.IsPartner(other) for other in structured):
                            poly = BRep_Tool.Triangulation_s(face.wrapped, TopLoc_Location())
                            for index in range(1, poly.NbTriangles() + 1):
                                a, b, c = poly.Triangle(index).Get()
                                poly.SetTriangle(index, Poly_Triangle(a, c, b))
                return result
            return mesh
        with (mock.patch.object(worker, "PREVIEW_GRID_MIN_NODES", 0),
              mock.patch.object(BRepMesh, "BRepMesh_IncrementalMesh",
                                side_effect=capture(BRepMesh.BRepMesh_IncrementalMesh, False)),
              mock.patch.object(worker, "_PreviewNativeMesh", side_effect=capture(worker._PreviewNativeMesh, True))):
            worker.make_preview(shape)
        self.assertTrue(structured)
        self.assertEqual(meshed, [("first", 0.15), (DELABELLA, 0.16), (WATSON, 0.15)],
                         "Watson at the first angle differs from the grids' first mesh.")

    def test_faces_trimmed_off_their_parameter_rectangles_are_left_to_watson(self):
        # An inclined cut trims every side by a general curve.
        cutter = cq.Solid.makeBox(100, 100, 100, cq.Vector(-50, -50, 0)).rotate((0, 0, 0), (1, 0, 0), 20)
        shape = vase().cut(cutter.translate((0, 0, 25)))
        context = IMeshTools_Context()
        context.SetModelBuilder(BRepMesh.BRepMesh_ModelBuilder())
        context.SetEdgeDiscret(BRepMesh.BRepMesh_EdgeDiscret())
        context.SetShape(shape.wrapped)
        settings = context.ChangeParameters()
        settings.Deflection = settings.DeflectionInterior = 0.08
        settings.Angle, settings.AngleInterior, settings.MinSize = 0.15, 0.3, 0.008
        self.assertTrue(context.BuildModel() and context.DiscretizeEdges())
        model = context.GetModel()
        faces = [model.GetFace(index) for index in range(model.FacesNb())]
        splines = [face for face in faces if face.GetSurface().GetType() == GeomAbs_SurfaceType.GeomAbs_BSplineSurface]
        self.assertEqual(len(splines), 4)
        self.assertEqual([worker._preview_grid_boundary(face) for face in splines], [None] * 4)
        with mock.patch.object(worker, "PREVIEW_GRID_MIN_NODES", 0):
            self.assertEqual(worker._preview_grid_meshes(faces, 0.3), [])

    def test_sheared_charts_are_left_to_watson(self):
        def wavy(row, column, shear):
            return 10 * row + shear * column, 10 * column, 3 * math.sin(row) * math.cos(column)
        bounds, deflection = (0.0, 1.0, 0.0, 1.0), 0.01
        upright = worker._PreviewSpline(surface(lambda row, column: wavy(row, column, 0)))
        self.assertIsNotNone(worker._preview_grid_plan(upright, bounds, deflection, 0.2, math.radians(1)))
        # Derivatives about six degrees apart everywhere.
        sheared = worker._PreviewSpline(surface(lambda row, column: (10 * row + 9.9 * column, 1.0 * column,
                                                                     3 * math.sin(row) * math.cos(column))))
        self.assertIsNone(worker._preview_grid_plan(sheared, bounds, deflection, 0.2, math.radians(1)))


if __name__ == "__main__":
    unittest.main()
