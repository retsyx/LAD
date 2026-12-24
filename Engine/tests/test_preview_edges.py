"""Rendered edge polylines must coincide with the native face triangulation."""
import math
from pathlib import Path
import sys
import unittest
from unittest import mock

import cadquery as cq
from OCP.BRep import BRep_Tool

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker
from worker import _preview_edge_polyline, make_preview


class PreviewEdgeTests(unittest.TestCase):
    def cylinder_with_distant_part(self, angle=360, located=False):
        cylinder = cq.Solid.makeCylinder(2.2, 3, angleDegrees=angle)
        if located:
            cylinder = cylinder.located(cq.Location((12, -7, 4), (0, 1, 0), 37))
        # Overall design bounds previously reduced these small circles to
        # about 24 analytic samples while their faces retained 84 mesh nodes.
        return cq.Compound.makeCompound([cylinder, cq.Solid.makeBox(1, 1, 1).translate((60, 40, 10))])

    def test_closed_boss_rims_share_every_native_face_boundary_point_and_have_no_seam(self):
        preview = make_preview(self.cylinder_with_distant_part())
        circles = [edge for edge in preview["topology"]["edges"] if edge["type"] == "CIRCLE"]
        self.assertEqual(len(circles), 2)
        mesh_points = self.owner_mesh_points(preview, 0)
        for edge in circles:
            with self.subTest(edge=edge["id"]):
                points = edge["polyline"]
                self.assertTrue(edge["closed"])
                self.assertEqual(points[0], points[-1], "Closed circles must include their final-to-first segment.")
                center, axis, radius = edge["center"], edge["axis"], edge["radius"]
                boundary = set()
                for point in mesh_points:
                    delta = [point[i] - center[i] for i in range(3)]
                    axial = sum(delta[i] * axis[i] for i in range(3))
                    radial = math.sqrt(sum((delta[i] - axial * axis[i]) ** 2 for i in range(3)))
                    if abs(axial) < 1e-7 and abs(radial - radius) < 1e-7:
                        boundary.add(self.key(point))
                self.assertGreater(len(boundary), 40, "The fixture must expose the old coarse-curve/fine-face mismatch.")
                self.assertEqual(set(map(self.key, points)), boundary,
                                 "A rim must follow every native polygon vertex, rather than cutting through finer cylinder faces.")
        self.assert_display_mapping(preview)

    def test_trimmed_arcs_keep_their_actual_open_endpoints_without_an_extra_closing_edge(self):
        shape = self.cylinder_with_distant_part(angle=120)
        preview = make_preview(shape)
        native = shape.Solids()[0].Edges()
        arcs = [edge for edge in preview["topology"]["edges"] if edge["type"] == "CIRCLE"]
        self.assertEqual(len(arcs), 2)
        for edge in arcs:
            points = edge["polyline"]
            source = native[edge["id"]["localIndex"]]
            self.assertFalse(edge["closed"])
            self.assertNotEqual(points[0], points[-1])
            actual = {self.key(points[0]), self.key(points[-1])}
            expected = {self.key(source.startPoint().toTuple()), self.key(source.endPoint().toTuple())}
            self.assertEqual(actual, expected, "Mesher orientation may reverse a polyline, but must retain the native trimmed endpoints.")
        self.assert_display_mapping(preview)

    def test_located_rotated_owner_uses_world_coordinates_and_retains_native_part_and_edge_order(self):
        shape = self.cylinder_with_distant_part(located=True)
        preview = make_preview(shape)
        expected_ids = [{"kind": "edge", "solidIndex": owner, "localIndex": index}
                        for owner, solid in enumerate(shape.Solids()) for index, _ in enumerate(solid.Edges())]
        self.assertEqual([edge["id"] for edge in preview["topology"]["edges"]], expected_ids)
        for edge in preview["topology"]["edges"]:
            mesh_points = self.owner_mesh_points(preview, edge["id"]["solidIndex"])
            native_points = set(map(self.key, mesh_points))
            self.assertTrue(set(map(self.key, edge["polyline"])) <= native_points,
                            "Located edge polygons must use the same world transform as their owner's mesh.")
        self.assert_display_mapping(preview)

    def test_missing_polygon_fallback_closes_only_native_closed_curves(self):
        closed = cq.Edge.makeCircle(2.2)
        opened = cq.Edge.makeCircle(2.2, angle1=15, angle2=135)
        closed_points = _preview_edge_polyline(closed.wrapped, 0.075)
        open_points = _preview_edge_polyline(opened.wrapped, 0.075)
        self.assertEqual(closed_points[0], closed_points[-1])
        self.assertNotEqual(open_points[0], open_points[-1])
        self.assertAlmostEqual(math.dist(open_points[0], opened.startPoint().toTuple()), 0, places=9)
        self.assertAlmostEqual(math.dist(open_points[-1], opened.endPoint().toTuple()), 0, places=9)

    def test_sampled_polylines_interleave_with_mesh_polylines_in_edge_order(self):
        # Edges without a polygon on their faces' meshes are sampled; display
        # segments follow topology order across mesh and sampled polylines.
        shape = cq.Compound.makeCompound([self.cylinder_with_distant_part(), cq.Solid.makeSphere(2).translate((0, 20, 0))])
        native = [solid.Edges() for solid in shape.Solids()]
        dropped = [edge.wrapped for edges in native for edge in edges[1::2]]
        polygon, accept = worker._PreviewFace.polygon, worker._preview_accept_faces

        def missing(edge):
            return any(edge.IsSame(other) for other in dropped)

        def sparse(chunk, position):
            return None if missing(chunk.edges[position]) else polygon(chunk, position)

        def sparse_reads(*args):
            read = accept(*args)
            for chunk in read.values():
                chunk.polygons = [None if missing(edge) else nodes for edge, nodes in zip(chunk.edges, chunk.polygons)]
            return read
        with (mock.patch.object(worker._PreviewFace, "polygon", sparse),
              mock.patch.object(worker, "_preview_accept_faces", sparse_reads)):
            preview = make_preview(shape)
        bounds = preview["bounds"]
        tolerance = max(0.005, min(0.25, math.sqrt(sum((bounds[axis + 3] - bounds[axis]) ** 2 for axis in range(3))) / 1000))
        sampled = 0
        for edge in preview["topology"]["edges"]:
            source = native[edge["id"]["solidIndex"]][edge["id"]["localIndex"]]
            if edge["id"]["localIndex"] % 2 and not edge.get("seam"):
                sampled += 1
                self.assertEqual(edge["polyline"], _preview_edge_polyline(source.wrapped, tolerance))
        self.assertGreater(sampled, 2)
        self.assert_display_mapping(preview)

    def test_shared_and_instanced_edges_each_draw_their_own_polygon(self):
        # Every edge bounds two faces, and the instance repeats each native
        # edge at another placement; neither may borrow another's polygon.
        body = cq.Workplane("XY").box(4, 3, 2).edges("|Z").fillet(0.5).val()
        shape = cq.Compound.makeCompound([body, body.located(cq.Location((10, 0, 0), (0, 0, 1), 30))])
        preview = make_preview(shape)
        native = [solid.Edges() for solid in shape.Solids()]
        self.assertEqual(len(preview["topology"]["edges"]), sum(map(len, native)))
        for edge in preview["topology"]["edges"]:
            with self.subTest(edge=edge["id"]):
                source = native[edge["id"]["solidIndex"]][edge["id"]["localIndex"]]
                points = edge["polyline"]
                self.assertEqual({self.key(points[0]), self.key(points[-1])},
                                 {self.key(source.startPoint().toTuple()), self.key(source.endPoint().toTuple())})
                self.assertTrue(all(source.distance(cq.Vertex.makeVertex(*point)) < 1e-6 for point in points))
        self.assert_display_mapping(preview)

    def test_seams_and_seam_only_vertices_keep_identity_but_are_not_drawn_or_picked(self):
        sphere = cq.Solid.makeSphere(3, angleDegrees1=-90, angleDegrees2=90)
        cases = {
            # (shape, expected seam edge count, expected seam-only vertex count)
            "sphere": (sphere, 1, 2),
            "cylinder": (cq.Solid.makeCylinder(2, 3), 1, 0),
            "cone apex": (cq.Solid.makeCone(3, 0, 4), 1, 1),
            "torus": (cq.Solid.makeTorus(5, 1), 2, 1),
            "trimmed sphere": (sphere.translate((0, 0, 2.5)).fuse(cq.Solid.makeBox(6, 6, 2, pnt=cq.Vector(-3, -3, -1))).clean(), 1, 1),
            "box": (cq.Solid.makeBox(1, 2, 3), 0, 0),
        }
        for name, (shape, seam_count, vertex_count) in cases.items():
            with self.subTest(shape=name):
                preview = make_preview(shape)
                topology = preview["topology"]
                native = shape.Solids()[0]
                self.assertEqual([edge["id"]["localIndex"] for edge in topology["edges"]], list(range(len(native.Edges()))),
                                 "Hiding a seam must not shift native edge identities.")
                self.assertEqual(len(topology["vertices"]), len(native.Vertices()))
                seams = [edge for edge in topology["edges"] if edge.get("seam")]
                self.assertEqual(len(seams), seam_count)
                for edge in seams:
                    self.assertEqual(edge["polyline"], [])
                    self.assertGreater(edge["length"], 0, "A seam keeps its exact measurements.")
                    self.assertNotIn(topology["edges"].index(edge), preview["edgeFeatures"])
                self.assertTrue(all(edge["polyline"] for edge in topology["edges"] if not edge.get("seam")))
                hidden = [vertex for vertex in topology["vertices"] if vertex.get("seam")]
                self.assertEqual(len(hidden), vertex_count)
                def bounds(vertex, seam):
                    return any(math.dist(vertex["position"], point) < 1e-6 for edge in topology["edges"]
                               if bool(edge.get("seam")) == seam for point in (edge["startPoint"], edge["endPoint"]))
                for vertex in topology["vertices"]:
                    self.assertEqual(bool(vertex.get("seam")), bounds(vertex, True) and not bounds(vertex, False),
                                     "Only vertices bounding nothing but seams are hidden.")
                self.assert_display_mapping(preview)

    @staticmethod
    def closed_spline(points, tangents=None, periodic=False, z=0, scale=1):
        """One edge through points of the XY plane and back to the first."""
        vectors = [cq.Vector(x * scale, y * scale, z) for x, y in points]
        return cq.Wire.assembleEdges([cq.Edge.makeSpline(
            vectors if periodic else [*vectors, vectors[0]], periodic=periodic,
            tangents=None if tangents is None else [cq.Vector(*tangent) for tangent in tangents])])

    def assert_closing_edge(self, shape, kinds, on_edge=None):
        """Whether each closed face of the given types shows the edge where
        its two sides meet: `on_edge` holds for that edge's points, or is None
        where it must stay hidden. Every other seam stays hidden."""
        preview = make_preview(shape)
        topology, native = preview["topology"], shape.Solids()[0]
        faces = [face for face in native.Faces() if face.geomType() in kinds]
        self.assertTrue(faces, [face.geomType() for face in native.Faces()])
        closing = {index for index, edge in enumerate(native.Edges())
                   for face in faces if any(edge.isSame(other) for other in face.Edges())
                   and BRep_Tool.IsClosed_s(edge.wrapped, face.wrapped)}
        self.assertTrue(closing)
        creases = [index for index in closing if not topology["edges"][index].get("seam")]
        self.assertEqual(len(creases), 0 if on_edge is None else 1)
        for index, edge in enumerate(topology["edges"]):
            drawn = not edge.get("seam")
            self.assertEqual(drawn, bool(edge["polyline"]))
            self.assertEqual(drawn, index in preview["edgeFeatures"])
            if index in creases:
                for point in edge["polyline"]:
                    self.assertTrue(on_edge(*point), point)
                length = sum(map(math.dist, edge["polyline"], edge["polyline"][1:]))
                self.assertAlmostEqual(length, edge["length"], delta=edge["length"] * 0.01)
                ends = [vertex for vertex in topology["vertices"] if vertex["position"] in (edge["startPoint"], edge["endPoint"])]
                self.assertTrue(ends and not any(vertex.get("seam") for vertex in ends), "Its ends can be selected.")
        self.assert_display_mapping(preview)
        return preview

    # Teardrops with their point at the origin, closing at 60 and at 0 degrees.
    DROP = [(0, 0), (-8, 3), (-12, 0), (-8, -3)]
    POINT = [(-math.cos(math.pi / 6), math.sin(math.pi / 6)), (math.cos(math.pi / 6), math.sin(math.pi / 6))]
    CUSP = [(-1, 0), (1, 0)]

    def test_the_sharp_closing_of_a_single_spline_is_an_edge(self):
        profile = self.closed_spline(self.DROP, self.POINT)
        small = self.closed_spline(self.DROP, self.POINT, z=20, scale=0.5)
        ellipse = cq.Wire.assembleEdges([cq.Edge.makeEllipse(6, 3, cq.Vector(-6, 0, 20))])

        def turned(angle):
            return cq.Workplane().add(profile).toPending().revolve(angle, (0, 15, 0), (1, 15, 0)).val()

        def upright(x, y, z):
            return abs(x) < 1e-7 and abs(y) < 1e-7

        def around(x, y, z):
            return abs(x) < 1e-7 and abs(math.hypot(y - 15, z) - 15) < 1e-7
        for name, shape, kind, on_edge in (
                ("extruded", cq.Solid.extrudeLinear(profile, [], cq.Vector(0, 0, 9)), "EXTRUSION", upright),
                ("slanted", cq.Solid.extrudeLinear(profile, [], cq.Vector(9, 0, 9)), "EXTRUSION",
                 lambda x, y, z: abs(x - z) < 1e-7 and abs(y) < 1e-7),
                ("cusp", cq.Solid.extrudeLinear(self.closed_spline(self.DROP, self.CUSP), [], cq.Vector(0, 0, 9)),
                 "EXTRUSION", upright),
                ("lofted", cq.Solid.makeLoft([profile, small]), "BSPLINE", upright),
                ("lofted to an ellipse", cq.Solid.makeLoft([profile, ellipse]), "BSPLINE", upright),
                ("twisted", cq.Workplane().add(self.closed_spline([(x + 3, y) for x, y in self.DROP], self.POINT)).toPending()
                 .twistExtrude(10, 90).val(), "BSPLINE",
                 lambda x, y, z: math.dist((x, y), (3 * math.cos(z * math.pi / 20), 3 * math.sin(z * math.pi / 20))) < 1e-3),
                ("revolved", turned(120), "REVOLUTION", around),
                ("ring", turned(360), "REVOLUTION", around)):
            with self.subTest(shape=name):
                self.assert_closing_edge(shape, {kind}, on_edge)

    def test_a_loft_that_is_sharp_at_one_section_shows_its_whole_edge(self):
        def ellipse(z):
            return cq.Wire.assembleEdges([cq.Edge.makeEllipse(6, 3, cq.Vector(-6, 0, z))])
        shape = cq.Solid.makeLoft([ellipse(0), self.closed_spline(self.DROP, self.POINT, z=10), ellipse(20)])
        preview = self.assert_closing_edge(shape, {"BSPLINE"}, lambda x, y, z: abs(x) < 1e-6 and abs(y) < 1e-6)
        heights = [point[2] for edge in preview["topology"]["edges"] if not edge["closed"] for point in edge["polyline"]]
        self.assertEqual((min(heights), max(heights)), (0, 20))

    def test_spline_ends_without_a_direction_of_their_own_still_close_sharply(self):
        # The two poles at each end coincide, so the curve's derivative vanishes there.
        def prism(poles):
            curve = cq.Edge.makeBezier([cq.Vector(*pole) for pole in poles])
            return cq.Solid.extrudeLinear(cq.Wire.assembleEdges([curve]), [], cq.Vector(0, 0, 5))
        self.assert_closing_edge(prism([(0, 0), (0, 0), (-8, 6), (-8, -6), (0, 0), (0, 0)]), {"EXTRUSION"},
                                 lambda x, y, z: x == y == 0)
        self.assert_closing_edge(prism([(0, 0), (0, 0), (0, 6), (-8, 6), (-8, -6), (0, -6), (0, 0), (0, 0)]), {"EXTRUSION"})

    def test_a_closed_surface_shows_an_edge_only_where_it_bends_by_more_than_a_degree(self):
        # The spline's end directions set the angle at which the surface meets itself.
        for degrees, bends in ((0, False), (0.5, False), (0.95, False), (1.05, True), (-1.05, True), (5, True)):
            angle = math.radians(90 + degrees)
            profile = self.closed_spline([(0, 0), (-7, 6), (-19, 2), (-14, -7)], [(0, 1), (math.cos(angle), math.sin(angle))])
            for name, shape, kind in (
                    ("extruded", cq.Solid.extrudeLinear(profile, [], cq.Vector(0, 0, 9)), "EXTRUSION"),
                    ("ring", cq.Workplane().add(profile).toPending().revolve(360, (0, 30, 0), (1, 30, 0)).val(), "REVOLUTION")):
                with self.subTest(degrees=degrees, shape=name):
                    self.assert_closing_edge(shape, {kind}, (lambda x, y, z: abs(x) < 1e-7) if bends else None)

    def test_smoothly_closed_surfaces_show_no_edge(self):
        blob = [(10, 0), (3, 8), (-9, 2), (-4, -7)]
        loop = self.closed_spline(blob, periodic=True)
        loft = cq.Solid.makeLoft([loop, self.closed_spline(blob, periodic=True, z=10, scale=0.6),
                                  self.closed_spline(blob, periodic=True, z=25, scale=1.2)])
        spine = cq.Workplane().spline([(0, 0), (3, 10), (0, 20), (8, 30)])
        for name, shape, kinds in (
                ("ellipse", cq.Workplane().ellipse(20, 8).extrude(10).val(), {"EXTRUSION"}),
                ("spline", cq.Solid.extrudeLinear(loop, [], cq.Vector(0, 0, 8)), {"EXTRUSION"}),
                ("spline ring", cq.Workplane().add(loop).toPending().revolve(360, (0, 30, 0), (1, 30, 0)).val(), {"REVOLUTION"}),
                ("loft", loft, {"BSPLINE"}),
                ("twist", cq.Workplane().ellipse(20, 8).twistExtrude(30, 200).val(), {"BSPLINE"}),
                ("sweep", cq.Workplane("XZ").ellipse(2, 1).sweep(spine).val(), {"BSPLINE"}),
                ("shell", cq.Workplane().ellipse(20, 8).extrude(10).faces(">Z").shell(1.5).val(), {"OFFSET", "EXTRUSION", "BSPLINE"}),
                ("fillet", cq.Workplane().ellipse(20, 8).extrude(10).edges(">Z").fillet(2).val(), {"BSPLINE"}),
                ("converted cylinder", cq.Solid.makeCylinder(5, 8).toNURBS(), {"BSPLINE"}),
                ("converted sphere", cq.Solid.makeSphere(5, angleDegrees1=-90, angleDegrees2=90).toNURBS(), {"BSPLINE"}),
                ("converted torus", cq.Solid.makeTorus(10, 3).toNURBS(), {"BSPLINE"})):
            with self.subTest(shape=name):
                self.assert_closing_edge(shape, kinds)

    def test_instances_of_a_solid_each_show_its_sharp_closing(self):
        wing = cq.Solid.extrudeLinear(self.closed_spline(self.DROP, self.POINT), [], cq.Vector(0, 0, 9))
        preview = make_preview(cq.Compound.makeCompound([wing, wing.moved(cq.Location((40, 0, 0))),
                                                         wing.moved(cq.Location((0, 40, 0), (1, 2, 3), 50))]))
        for solid, place in enumerate((cq.Location(), cq.Location((40, 0, 0)), cq.Location((0, 40, 0), (1, 2, 3), 50))):
            lines = [edge for edge in preview["topology"]["edges"] if edge["id"]["solidIndex"] == solid and edge["type"] == "LINE"]
            self.assertEqual([edge.get("seam") for edge in lines], [None])
            tips = {self.key(cq.Vertex.makeVertex(0, 0, z).moved(place).toTuple()) for z in (0, 9)}
            self.assertEqual({self.key(point) for point in lines[0]["polyline"]}, tips)
        self.assert_display_mapping(preview)

    def assert_display_mapping(self, preview):
        self.assertEqual(len(preview["edges"]), len(preview["edgeSolids"]))
        self.assertEqual(len(preview["edges"]), len(preview["edgeFeatures"]))
        expected = []
        for index, edge in enumerate(preview["topology"]["edges"]):
            pairs = list(zip(edge["polyline"], edge["polyline"][1:]))
            expected.extend((start + end, edge["id"]["solidIndex"], index) for start, end in pairs)
        self.assertEqual(list(zip(preview["edges"].tolist(), preview["edgeSolids"].tolist(),
                                  preview["edgeFeatures"].tolist())), expected)

    @staticmethod
    def key(point):
        return tuple(round(value, 7) for value in point)

    @staticmethod
    def owner_mesh_points(preview, owner):
        indices = {index for triangle, solid in zip(preview["triangles"], preview["triangleSolids"])
                   if solid == owner for index in triangle}
        return [preview["vertices"][index] for index in indices]


if __name__ == "__main__":
    unittest.main()
