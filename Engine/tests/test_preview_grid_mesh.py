"""Structured preview meshes of spline faces trimmed by exactly their parameter rectangles."""
import math
from pathlib import Path
import sys
import tracemalloc
import unittest
from unittest import mock

import cadquery as cq
import numpy as np
import OCP.BRepMesh as BRepMesh
from OCP.BRep import BRep_Tool
from OCP.BRepAdaptor import BRepAdaptor_Surface
from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeFace, BRepBuilderAPI_NurbsConvert
from OCP.BRepPrimAPI import BRepPrimAPI_MakePrism
from OCP.Geom import Geom_BSplineSurface
from OCP.GeomAPI import GeomAPI_PointsToBSplineSurface, GeomAPI_ProjectPointOnCurve, GeomAPI_ProjectPointOnSurf
from OCP.GeomAbs import GeomAbs_SurfaceType
from OCP.IMeshTools import IMeshTools_Context, IMeshTools_MeshAlgoType, IMeshTools_Parameters
from OCP.Poly import Poly_Triangle
from OCP.TColgp import TColgp_Array2OfPnt
from OCP.TColStd import TColStd_Array1OfInteger, TColStd_Array1OfReal, TColStd_Array2OfReal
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


def helical_band():
    """A band 24 mm tall around a circle of 30 mm radius, whose v lines are helices turning about four
    times: its u and v derivatives are a few degrees apart, and its seam bounds both u sides."""
    points = TColgp_Array2OfPnt(1, 24, 1, 65)
    for row in range(24):
        for column in range(65):
            u, v = 2 * math.pi * row / 24, 16 * column / 64
            points.SetValue(row + 1, column + 1, gp_Pnt(30 * math.cos(u + 1.6 * v), 30 * math.sin(u + 1.6 * v), 1.5 * v))
    interpolation = GeomAPI_PointsToBSplineSurface()
    interpolation.Interpolate(points, True)
    return cq.Face(BRepBuilderAPI_MakeFace(interpolation.Surface(), 1e-6).Face())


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


def ring(uperiodic, vperiodic, rational):
    """A bent tube whose bicubic B-spline surface closes on itself around its
    section, along its bend or both, over the parameters 2 to 5."""
    rows, columns, degree = 14, 26, 3
    poles, weights = TColgp_Array2OfPnt(1, rows, 1, columns), TColStd_Array2OfReal(1, rows, 1, columns)
    for row in range(rows):
        for column in range(columns):
            section, bend = 2 * math.pi * row / rows, 2 * math.pi * column / columns
            size = 9 + math.cos(2 * section)
            radius = 40 + (size + 0.6 * math.sin(3 * bend)) * math.cos(section)
            poles.SetValue(row + 1, column + 1, gp_Pnt(radius * math.cos(bend), radius * math.sin(bend),
                                                       size * math.sin(section)))
            weights.SetValue(row + 1, column + 1, 1 + 0.3 * math.cos(section) * math.sin(bend) if rational else 1.0)

    def knots(count, periodic):
        spans = count if periodic else count - degree
        values, multiplicities = TColStd_Array1OfReal(1, spans + 1), TColStd_Array1OfInteger(1, spans + 1)
        for index in range(spans + 1):
            values.SetValue(index + 1, 2 + 3 * index / spans)
            multiplicities.SetValue(index + 1, 1 if periodic or 0 < index < spans else degree + 1)
        return values, multiplicities
    (uknots, umultiplicities), (vknots, vmultiplicities) = knots(rows, uperiodic), knots(columns, vperiodic)
    return Geom_BSplineSurface(poles, weights, uknots, vknots, umultiplicities, vmultiplicities, degree, degree,
                               uperiodic, vperiodic)


def waved_face(size, width, height, wave, x=0.0):
    """A bicubic B-spline surface of `size` poles a side at the heights `wave`
    gives for positions from 0 to 1 along a `width` by `height` rectangle."""
    poles, knots = TColgp_Array2OfPnt(1, size, 1, size), TColStd_Array1OfReal(1, size - 2)
    multiplicities = TColStd_Array1OfInteger(1, size - 2)
    for row in range(size):
        for column in range(size):
            along, across = row / (size - 1), column / (size - 1)
            poles.SetValue(row + 1, column + 1, gp_Pnt(x + width * along, height * across, wave(along, across)))
    for index in range(size - 2):
        knots.SetValue(index + 1, index)
        multiplicities.SetValue(index + 1, 1 if 0 < index < size - 3 else 4)
    return cq.Face(BRepBuilderAPI_MakeFace(Geom_BSplineSurface(poles, knots, knots, multiplicities, multiplicities, 3, 3),
                                           1e-6).Face())


def scanned_tile(size, x=0.0):
    """A gently waved square of 100 mm with `size` poles a side."""
    return waved_face(size, 100, 100, lambda along, across: 5 * math.sin(5 * along + 1) * math.cos(4 * across + 1), x)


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

    def test_faces_across_the_seams_of_periodic_surfaces_lie_on_them(self):
        # Parameter ranges inside the period 2 to 5, ending or starting on its
        # seam, across it, one period from elsewhere and periods away.
        ranges = [(2.3, 3.8), (3.5, 5), (5, 6.5), (4.2, 5.9), (2.9, 5.9), (-8.3, -6.2), (13.1, 15)]
        for uperiodic, vperiodic, rational in ((True, False, False), (False, True, True), (True, True, False),
                                               (True, True, True)):
            native = ring(uperiodic, vperiodic, rational)
            boxes = ([(*span, 2.4, 4.1) for span in ranges] if not vperiodic
                     else [(2.4, 4.1, *span) for span in ranges] if not uperiodic
                     else [(*span, *other) for span, other in zip(ranges, ranges[3:] + ranges[:3])])
            for box in boxes:
                with self.subTest(periodic=(uperiodic, vperiodic), rational=rational, box=box):
                    face = cq.Face(BRepBuilderAPI_MakeFace(native, *box, 1e-6).Face())
                    with mock.patch.multiple(worker, PREVIEW_GRID_MIN_NODES=0, PREVIEW_GRID_MIN_BOUNDARY_NODES=0):
                        self.assertEqual(len(native_mesh(face, 0.1).structured), 1)
                    poly = BRep_Tool.Triangulation_s(face.wrapped, TopLoc_Location())
                    uv = np.array([poly.UVNode(index).Coord() for index in range(1, poly.NbNodes() + 1)])
                    xyz = np.array([poly.Node(index).Coord() for index in range(1, poly.NbNodes() + 1)])
                    cells = np.array([poly.Triangle(index).Get() for index in range(1, poly.NbTriangles() + 1)]) - 1
                    exact = BRepAdaptor_Surface(face.wrapped)
                    np.testing.assert_allclose(xyz[::7], [exact.Value(*node).Coord() for node in uv[::7].tolist()],
                                               atol=1e-9)
                    point, along_u, along_v = gp_Pnt(), gp_Vec(), gp_Vec()
                    for cell in cells[::29]:
                        exact.D1(*uv[cell].mean(axis=0).tolist(), point, along_u, along_v)
                        normal = np.cross(along_u.Coord(), along_v.Coord())
                        a, b, c = xyz[cell]
                        self.assertLessEqual(np.linalg.norm(xyz[cell].mean(axis=0) - point.Coord()), 0.1)
                        facet = np.cross(b - a, c - a)
                        self.assertGreater(facet @ normal, 0.9 * np.linalg.norm(facet) * np.linalg.norm(normal))

    def test_half_a_bent_rod_cut_along_its_seam_side_is_lit_as_round(self):
        # The circle's seam lies in the middle of the kept half.
        path = cq.Workplane("YZ").spline([(54 * (1 - math.cos(z / 114)), z) for z in np.linspace(0, 228 * math.pi, 17)])
        rod = cq.Workplane("XY").circle(48).sweep(path)
        half = rod.intersect(cq.Workplane("XY").box(200, 400, 1600, centered=(False, True, True))).val()
        preview = worker.make_preview(half)
        faces = [index for index, face in enumerate(half.Faces()) if face.geomType() == "BSPLINE"]
        self.assertEqual(len(faces), 1)
        nodes = np.unique(preview["triangles"][np.asarray(preview["triangleFaces"]) == faces[0]])
        self.assertGreater(len(nodes), 1000)
        # The rod's surface faces away from the nearest point of its path.
        nodes = nodes[np.abs(preview["vertices"][nodes, 2] - 114 * math.pi) < 350]
        curve, centre = BRep_Tool.Curve_s(path.val().wrapped, 0.0, 1.0), GeomAPI_ProjectPointOnCurve()
        centre.Init(curve, curve.FirstParameter(), curve.LastParameter())
        for position, normal in zip(preview["vertices"][nodes[::7]], preview["normals"][nodes[::7]]):
            centre.Perform(gp_Pnt(*map(float, position)))
            outward = position - centre.NearestPoint().Coord()
            self.assertAlmostEqual(np.linalg.norm(outward), 48, delta=0.01)
            self.assertGreater(normal @ outward / np.linalg.norm(outward), math.cos(math.radians(0.5)))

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

    def test_a_wavy_plate_with_a_long_straight_side_is_left_to_watson_at_once(self):
        # The waves die out along three sides, whose straight edges hold only their ends as nodes.
        face = waved_face(40, 240, 160, lambda along, across: 8 * math.sin(5 * math.pi * along)
                          * math.sin(3.5 * math.pi * across))
        plate = cq.Shape.cast(BRepPrimAPI_MakePrism(face.wrapped, gp_Vec(0, 0, -8)).Shape())
        meshed = []
        first = worker._PreviewNativeMesh

        def capture(*arguments, **options):
            meshed.append(first(*arguments, **options))
            return meshed[-1]
        with (mock.patch.object(worker, "_PreviewNativeMesh", side_effect=capture),
              mock.patch.object(BRepMesh, "BRepMesh_IncrementalMesh", side_effect=AssertionError("No face needs a retry."))):
            preview = worker.make_preview(plate)
        self.assertEqual(len(meshed), 1)
        self.assertLess(len(preview["triangles"]), 19_000)

    def test_structured_meshes_never_fold_beside_a_straight_side(self):
        structured = 0
        for amplitude, waves in ((3, 7), (4, 9), (6, 5), (12, 7)):
            face = waved_face(40, 240, 160, lambda along, across: amplitude * math.sin(waves * math.pi * along)
                              * math.sin(3.5 * math.pi * across))
            with self.subTest(amplitude=amplitude, waves=waves):
                if not native_mesh(face, 0.25).structured:
                    continue
                structured += 1
                poly, exact = BRep_Tool.Triangulation_s(face.wrapped, TopLoc_Location()), BRepAdaptor_Surface(face.wrapped)
                point, along_u, along_v, normals = gp_Pnt(), gp_Vec(), gp_Vec(), []
                for index in range(1, poly.NbNodes() + 1):
                    exact.D1(*poly.UVNode(index).Coord(), point, along_u, along_v)
                    normals.append(along_u.Crossed(along_v).Normalized().Coord())
                xyz, normals = np.array([poly.Node(index).Coord() for index in range(1, poly.NbNodes() + 1)]), np.array(normals)
                cells = np.array([poly.Triangle(index).Get() for index in range(1, poly.NbTriangles() + 1)]) - 1
                facets = np.cross(xyz[cells[:, 1]] - xyz[cells[:, 0]], xyz[cells[:, 2]] - xyz[cells[:, 0]])
                self.assertGreater(np.einsum("ni,ni->n", facets, normals[cells].sum(axis=1)).min(), 0)
        self.assertGreaterEqual(structured, 3)

    def test_a_ring_that_thinning_brings_no_closer_ends_the_grid(self):
        # The sides' own nodes are too far apart for the waves between them.
        face = waved_face(40, 240, 160, lambda along, across: 8 * math.sin(9 * math.pi * along + 1.2)
                          * math.cos(4 * math.pi * across))
        with mock.patch.object(worker, "_preview_grid_zipper", side_effect=worker._preview_grid_zipper) as zipped:
            self.assertEqual(native_mesh(face, 0.25).structured, [])
        self.assertLess(zipped.call_count, 6 * 4)

    def test_planning_grids_takes_memory_for_one_face_at_a_time(self):
        def peak(tiles):
            shape = cq.Compound.makeCompound([scanned_tile(60, 120.0 * index) for index in range(tiles)])
            grids, peaks = worker._preview_grid_meshes, []

            def measured(*arguments):
                tracemalloc.start()
                try:
                    return grids(*arguments)
                finally:
                    peaks.append(tracemalloc.get_traced_memory()[1])
                    tracemalloc.stop()
            with (mock.patch.object(worker, "_preview_grid_meshes", measured),
                  mock.patch.multiple(worker, PREVIEW_GRID_MIN_NODES=0, PREVIEW_GRID_MIN_BOUNDARY_NODES=0)):
                self.assertEqual(len(native_mesh(shape, 0.1).structured), tiles)
            return peaks[0]
        self.assertLess(peak(6), 1.5 * peak(1))

    def test_many_points_on_a_surface_of_many_poles_are_checked_in_blocks(self):
        native = BRepAdaptor_Surface(scanned_tile(120).wrapped)
        spline = worker._PreviewSpline(native.BSpline())
        u, v = np.random.default_rng(4).uniform(0, 117, (2, 30_000))
        tracemalloc.start()
        try:
            derivatives = spline.checked(u, v, 1)
            peak = tracemalloc.get_traced_memory()[1]
        finally:
            tracemalloc.stop()
        self.assertLess(peak, 120e6)  # All points at once take 300 MB.
        point, along_u, along_v = gp_Pnt(), gp_Vec(), gp_Vec()
        for index in range(0, len(u), 997):
            native.D1(u[index], v[index], point, along_u, along_v)
            for key, value in (((0, 0), point), ((1, 0), along_u), ((0, 1), along_v)):
                np.testing.assert_allclose(derivatives[key][index], value.Coord(), rtol=1e-9, atol=1e-9)
        np.testing.assert_allclose(spline.checked(u, v), derivatives[0, 0], rtol=1e-12, atol=1e-12)

    def test_a_surface_of_very_many_spans_is_planned_from_fewer_samples_of_each(self):
        face = scanned_tile(60)
        spline, bounds = worker._PreviewSpline(BRepAdaptor_Surface(face.wrapped).BSpline()), (0.0, 57.0, 0.0, 57.0)
        us, vs, _ = worker._preview_grid_samples(spline, bounds)
        self.assertEqual((len(us), len(vs)), (4 * 57 + 1, 4 * 57 + 1))
        for limit, each in ((30_000, 3), (20_000, 2), (4_000, 1), (100, 1)):
            with mock.patch.object(worker, "MAX_PREVIEW_GRID_SAMPLES", limit):
                us, vs, samples = worker._preview_grid_samples(spline, bounds)
                self.assertEqual((len(us), len(vs)), (each * 57 + 1, each * 57 + 1))
                self.assertEqual(samples[0, 0].shape, (len(us), len(vs), 3))
                np.testing.assert_array_equal(us[::each], np.arange(58))
                with mock.patch.multiple(worker, PREVIEW_GRID_MIN_NODES=0, PREVIEW_GRID_MIN_BOUNDARY_NODES=0):
                    self.assertEqual(len(native_mesh(face.copy(), 0.1).structured), 1)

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

    def test_sheared_charts_are_told_apart(self):
        bounds = (0.0, 1.0, 0.0, 1.0)
        upright = worker._PreviewSpline(surface(lambda row, column: (10 * row, 10 * column,
                                                                     3 * math.sin(row) * math.cos(column))))
        self.assertFalse(worker._preview_grid_sheared(worker._preview_grid_samples(upright, bounds)))
        # Derivatives about six degrees apart everywhere.
        sheared = worker._PreviewSpline(surface(lambda row, column: (10 * row + 9.9 * column, 1.0 * column,
                                                                     3 * math.sin(row) * math.cos(column))))
        self.assertTrue(worker._preview_grid_sheared(worker._preview_grid_samples(sheared, bounds)))

    def test_a_sheared_seamed_face_is_meshed_in_strips_along_its_rows(self):
        band = helical_band()
        self.check_strips(band)
        # The seam's two polygons, at both u sides, share its discretization node for node.
        seams = [nodes for edge, nodes in edge_polygons(band) if BRep_Tool.IsClosed_s(edge, band.wrapped)]
        self.assertEqual(len(seams), 2)
        self.assertEqual(seams[0], seams[1])

    def test_strips_cross_the_seam_of_the_surface_they_follow(self):
        surface = BRepAdaptor_Surface(helical_band().wrapped).BSpline()
        self.assertTrue(surface.IsUPeriodic())
        u0, u1, v0, v1 = surface.Bounds()
        moved = 0.37 * (u1 - u0)
        self.check_strips(cq.Face(BRepBuilderAPI_MakeFace(surface, u0 + moved, u1 + moved, v0, v1, 1e-6).Face()))

    def check_strips(self, band):
        deflection = 0.1
        self.assertAlmostEqual(band.Area(), 2 * math.pi * 30 * 24, delta=5)
        native = native_mesh(band, deflection)
        self.assertEqual(len(native.structured), 1)
        location = TopLoc_Location()
        poly = BRep_Tool.Triangulation_s(band.wrapped, location)
        uv = np.array([poly.UVNode(index).Coord() for index in range(1, poly.NbNodes() + 1)])
        xyz = np.array([poly.Node(index).Coord() for index in range(1, poly.NbNodes() + 1)])
        cells = np.array([poly.Triangle(index).Get() for index in range(1, poly.NbTriangles() + 1)]) - 1
        first, second = uv[cells[:, 1]] - uv[cells[:, 0]], uv[cells[:, 2]] - uv[cells[:, 0]]
        self.assertTrue((first[:, 0] * second[:, 1] - first[:, 1] * second[:, 0] > 0).all())
        # Triangles are not slivers along the sheared chart: none is far longer than the strip rows allow.
        lengths = np.linalg.norm(xyz[cells] - xyz[cells[:, [1, 2, 0]]], axis=-1)
        self.assertLess(np.percentile(lengths.max(axis=1), 99), 10)
        # Nodes lie on the surface at their parameters, and triangles near the band's cylinder.
        exact = BRepAdaptor_Surface(band.wrapped)
        np.testing.assert_allclose(xyz[::11], [exact.Value(*node).Coord() for node in uv[::11].tolist()], atol=1e-9)
        self.assertLessEqual(np.abs(np.linalg.norm(xyz[cells].mean(axis=1)[:, :2], axis=1) - 30).max(), deflection)


if __name__ == "__main__":
    unittest.main()
