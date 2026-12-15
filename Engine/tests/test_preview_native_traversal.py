"""Fast extraction retains the installed CadQuery topology and preview contract."""
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

import cadquery as cq
import numpy as np
from OCP.BRep import BRep_Tool
from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeSolid
from OCP.ShapeAnalysis import ShapeAnalysis
from OCP.TopAbs import TopAbs_EDGE
from OCP.TopExp import TopExp
from OCP.TopoDS import TopoDS, TopoDS_Vertex
from OCP.TopTools import TopTools_IndexedMapOfShape

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker


METHODS = {"Vertex": "Vertices", "Edge": "Edges", "Wire": "Wires", "Face": "Faces",
           "Shell": "Shells", "Solid": "Solids", "CompSolid": "CompSolids", "Compound": "Compounds"}


def plain(preview):
    """A preview with its display arrays as lists, for comparison."""
    return {key: value.tolist() if isinstance(value, np.ndarray) else value for key, value in preview.items()}


class PreviewNativeTraversalTests(unittest.TestCase):
    def assert_native_order(self, shape):
        for kind, method in METHODS.items():
            with self.subTest(kind=kind, shape=shape.ShapeType()):
                expected = getattr(shape, method)()
                actual = worker._shape_entities(shape, kind)
                self.assertEqual(len(actual), len(expected))
                for optimized, installed in zip(actual, expected):
                    self.assertIs(type(optimized), type(installed))
                    self.assertTrue(optimized.isEqual(installed),
                                    "Extraction must preserve native orientation, location and indexed feature order.")

    def test_topology_order_and_locations_match_installed_cadquery_for_nested_instances(self):
        box = cq.Solid.makeBox(2, 3, 4)
        cylinder = cq.Solid.makeCylinder(2, 5)
        located = cylinder.located(cq.Location((12, -7, 4), (0, 1, 0), 37))
        compound = cq.Compound.makeCompound([box, cq.Compound.makeCompound([cylinder, located])])
        for shape in [box, cylinder, located, compound, *compound.Faces()]:
            self.assert_native_order(shape)

    def test_singular_faces_skip_only_the_same_degenerate_edges_and_keep_closed_seams(self):
        for shape in [cq.Solid.makeSphere(3, angleDegrees1=-90, angleDegrees2=90), cq.Solid.makeCone(3, 0, 4)]:
            raw = TopTools_IndexedMapOfShape()
            TopExp.MapShapes_s(shape.wrapped, TopAbs_EDGE, raw)
            edges = worker._shape_entities(shape, "Edge")
            self.assertGreater(raw.Extent(), len(edges), "The fixture must include native degenerate pole edges.")
            self.assertTrue(all(not BRep_Tool.Degenerated_s(edge.wrapped) for edge in edges))
            self.assert_native_order(shape)
            for face in shape.Faces():
                self.assert_native_order(face)
        cylinder_edges = worker._shape_entities(cq.Solid.makeCylinder(2, 3), "Edge")
        self.assertEqual(sum(edge.IsClosed() for edge in cylinder_edges), 2,
                         "Both complete circular rims must survive traversal beside the seam edge.")

    def test_complete_preview_matches_installed_traversal_with_shared_boundaries_and_singularities(self):
        def fresh_shape():
            # Meshing can change CadQuery's subsequent triangulation-based
            # bounding box. Compare equally fresh inputs, as on a cold replay.
            return cq.Compound.makeCompound([
                cq.Solid.makeBox(2, 3, 4),
                cq.Solid.makeCylinder(2, 3).located(cq.Location((12, -7, 4), (0, 1, 0), 37)),
                cq.Solid.makeCone(2, 0, 3).translate((-8, 0, 0)),
                cq.Solid.makeSphere(2, angleDegrees1=-90, angleDegrees2=90).translate((0, 9, 0)),
            ])
        with patch.object(worker, "_shape_entities", side_effect=lambda owner, kind: getattr(owner, METHODS[kind])()):
            installed = worker.make_preview(fresh_shape())
        shape = fresh_shape()
        optimized = worker.make_preview(shape)
        self.assertEqual(plain(optimized), plain(installed),
                         "The extraction optimization must preserve complete mesh, normals, topology, metrics and display mappings.")
        for kind, key in [("Vertex", "vertices"), ("Edge", "edges"), ("Face", "faces")]:
            expected_ids = [worker.feature_id(kind.lower(), owner, index)
                            for owner, solid in enumerate(shape.Solids())
                            for index, _ in enumerate(getattr(solid, METHODS[kind])())]
            self.assertEqual([feature["id"] for feature in optimized["topology"][key]], expected_ids)
        displayed = []
        for index, edge in enumerate(optimized["topology"]["edges"]):
            points = edge["polyline"]
            if edge["closed"]:
                self.assertEqual(points[0], points[-1])
            displayed.extend((start + end, edge["id"]["solidIndex"], index)
                             for start, end in zip(points, points[1:]))
        self.assertEqual(list(zip(optimized["edges"].tolist(), optimized["edgeSolids"].tolist(),
                                  optimized["edgeFeatures"].tolist())), displayed)

    def test_located_instances_describe_their_topology_as_each_solid_alone(self):
        # Two-pole splines take their length from the placed curve, a closed
        # spline is a face's only wire, and the cylinder adds circles, seams
        # and analytic faces. Offsets with long binary fractions round the
        # placed spline lengths differently.
        corners = [cq.Vector(0.1, 0.2, 0), cq.Vector(3.31, 0.37, 0), cq.Vector(2.9, 2.5, 0)]
        outline = cq.Wire.assembleEdges([cq.Edge.makeBezier(corners[:2]), cq.Edge.makeBezier(corners[1:]),
                                         cq.Edge.makeLine(corners[2], corners[0])])
        prism = cq.Solid.extrudeLinear(cq.Face.makeFromWires(outline), cq.Vector(0, 0, 1.3))
        loop = cq.Wire.assembleEdges([cq.Edge.makeSpline(
            [cq.Vector(0, 0, 0), cq.Vector(1.7, 0.3, 0), cq.Vector(1.1, 1.9, 0), cq.Vector(-0.4, 1.2, 0)], periodic=True)])
        blob = cq.Solid.extrudeLinear(cq.Face.makeFromWires(loop), cq.Vector(0, 0, 0.7)).translate((6, 0, 0))
        native = cq.Compound.makeCompound([prism, blob, cq.Solid.makeCylinder(0.8, 1.1).translate((0, 5, 0))])
        offsets = [(1.7, 2.9, 0.3), (-31.37, 12.1, 0.85), (150.3375, -36.4, 1.17)]

        def fresh_shape():
            instances = [native.located(cq.Location(offset)) for offset in offsets]
            instances.append(native.located(cq.Location((7.3, 1.1, 0.2), (0, 0, 1), 90)))
            return cq.Compound.makeCompound(instances)

        shape = fresh_shape()
        solids = worker._shape_entities(shape, "Solid")
        classes = worker._preview_instance_classes(solids)
        self.assertNotIn(None, classes[:9])
        self.assertEqual(classes[:6], classes[3:9], "Translated instances must share their classes.")
        self.assertEqual(classes[9:], [None] * 3, "A lone rotated instance has no class.")
        lengths = {worker.edge_metadata(edge.wrapped, 0, 0, [])["length"]
                   for solid in solids[:9:3] for edge in solid.Edges() if edge.geomType() == "BEZIER"}
        self.assertGreater(len(lengths), 2, "The fixture must round placed spline lengths differently.")
        stats = {}
        worker.validate_shape(shape, preview_stats=stats, exact=False)
        shared = worker.make_preview(shape, preview_stats=stats)
        shape = fresh_shape()
        stats = {}
        worker.validate_shape(shape, preview_stats=stats, exact=False)
        with patch.object(worker, "_preview_instance_classes", side_effect=lambda solids: [None] * len(solids)):
            alone = worker.make_preview(shape, preview_stats=stats)
        self.assertEqual(plain(shared), plain(alone),
                         "Instances must describe every face, edge and vertex as the solid alone would.")

    def test_instances_with_located_subshapes_describe_themselves(self):
        box = cq.Solid.makeBox(1, 2, 3)
        shell = box.Shells()[0].wrapped.Moved(cq.Location((0, 0, 4)).wrapped)
        solid = cq.Solid(BRepBuilderAPI_MakeSolid(TopoDS.Shell_s(shell)).Solid())
        instances = [solid.located(cq.Location((offset, 0, 0))) for offset in (1.0, 5.0)]
        self.assertEqual(worker._preview_instance_classes(instances), [None, None],
                         "Subshapes placed within their solid must not share descriptions.")
        boxes = [box.located(cq.Location((offset, 0, 0))) for offset in (1.0, 5.0)]
        classes = worker._preview_instance_classes(boxes)
        self.assertIsNotNone(classes[0])
        self.assertEqual(classes[0], classes[1])

    def test_positions_and_plane_normals_match_installed_cadquery(self):
        # Rotated placements move every position and derivative; the cone's
        # apex and the sphere's poles bound only seams and degenerate edges;
        # box faces have both orientations.
        placements = [cq.Location((3.7, -1.3, 0.9), (0.3, -0.8, 0.52), 41.7),
                      cq.Location((-6.1, 2.25, 1.5), (1, 1, 0), 113)]
        prism = cq.Workplane("XY").polygon(5, 4.3).extrude(1.7).val()
        parts = [cq.Solid.makeBox(2, 3, 4), prism, cq.Solid.makeCone(2, 0, 3),
                 cq.Solid.makeSphere(2, angleDegrees1=-90, angleDegrees2=90)]
        shape = cq.Compound.makeCompound([part.located(placement) for part in parts for placement in placements])
        preview = worker.make_preview(shape)
        topology, solids = preview["topology"], shape.Solids()
        self.assertEqual([vertex["position"] for vertex in topology["vertices"]],
                         [list(vertex.toTuple()) for solid in solids for vertex in solid.Vertices()])
        start, end = TopoDS_Vertex(), TopoDS_Vertex()
        bounds = []
        for edge in (edge for solid in solids for edge in solid.Edges()):
            ShapeAnalysis.FindBounds_s(edge.wrapped, start, end)
            bounds.append([list(BRep_Tool.Pnt_s(start).Coord()), list(BRep_Tool.Pnt_s(end).Coord())])
        self.assertEqual([[edge["startPoint"], edge["endPoint"]] for edge in topology["edges"]], bounds)
        faces = [face for solid in solids for face in solid.Faces()]
        planes = [(item["normal"], list(face.normalAt().toTuple()))
                  for item, face in zip(topology["faces"], faces) if item["type"] == "PLANE"]
        self.assertGreater(len(planes), 20)
        self.assertEqual([normal for normal, _ in planes], [expected for _, expected in planes])


if __name__ == "__main__":
    unittest.main()
