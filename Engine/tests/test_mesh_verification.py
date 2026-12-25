"""Whole comparisons of every supported surface and outline, with known errors.

Each wrong reference is further than the allowance from the result, or the
result from it, at one place measured by the CAD kernel or by brute force.
"""
import math
from pathlib import Path
import sys
import unittest
from unittest import mock

import cadquery as cq
import numpy as np
from OCP.BRep import BRep_Tool
from OCP.BRepAdaptor import BRepAdaptor_Surface
from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeFace
from OCP.gp import gp_Vec

sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parents[1])]
import mesh_bounds as verification
from mesh_reference import triangle_distances
from test_mesh_charts import chart_of, faces, kind_of, spline_face

ALLOWANCE = .1
DIRECTIONS = ("source_to_result_deviation", "result_to_source_deviation")


def outlined_faces():
    """Plane faces with one outline of each supported kind beside straight ones."""
    ends = [cq.Vector(0, 0, 0), cq.Vector(9, 0, 0)]
    sides = [cq.Edge.makeLine(ends[1], cq.Vector(9, 7, 0)), cq.Edge.makeLine(cq.Vector(9, 7, 0), cq.Vector(0, 7, 0)),
             cq.Edge.makeLine(cq.Vector(0, 7, 0), ends[0])]
    curves = {"spline": cq.Edge.makeSpline([ends[0], cq.Vector(3, 1.5, 0), cq.Vector(6, -1, 0), ends[1]]),
              "bezier": cq.Edge.makeBezier([ends[0], cq.Vector(3, 4, 0), cq.Vector(6, -4, 0), ends[1]]),
              "arc": cq.Edge.makeThreePointArc(ends[0], cq.Vector(4.5, 2, 0), ends[1])}
    result = {f"{name} outline": cq.Face.makeFromWires(cq.Wire.assembleEdges([curve, *sides])) for name, curve in curves.items()}
    result["ellipse outline"] = cq.Face.makeFromWires(cq.Wire.assembleEdges([cq.Edge.makeEllipse(6, 3)]),
                                                      [cq.Wire.assembleEdges([cq.Edge.makeEllipse(2, 1, xdir=cq.Vector(2, 1, 0))])])
    return result


def extended_faces(extra):
    """One face of each supported surface, longer at one end by `extra` at most."""
    ring = cq.Workplane("XZ").center(9, 0).circle(2.5).revolve(200 + math.degrees(extra / 11.5), (-9, 0), (-9, 1))
    result = {"plane": cq.Workplane().box(9 + extra, 7, 1, centered=False).faces("<Z").val(),
              "cylinder": kind_of(cq.Solid.makeCylinder(4, 9 + extra), "CYLINDER"),
              "cone": kind_of(cq.Solid.makeCone(5, 5 - (3 + extra * .6), 4 + extra * .8), "CONE"),
              "sphere": kind_of(cq.Solid.makeSphere(6, angleDegrees1=-90, angleDegrees2=60 + math.degrees(extra / 6)), "SPHERE"),
              "torus": kind_of(ring.val(), "TORUS")}
    surface = BRep_Tool.Surface_s(spline_face().wrapped)
    end, tangent = surface.Value(1.2, .5), gp_Vec()
    surface.D1(1.2, .5, end, tangent, gp_Vec())
    result["spline"] = cq.Face(BRepBuilderAPI_MakeFace(surface, 0, 1.2 + extra / tangent.Magnitude(), -1, 2, 1e-9).Face())
    return result


def mesh_of(shape, linear=.01, angular=.1):
    vertices, triangles = shape.tessellate(linear, angular)
    return np.array([vertex.toTuple() for vertex in vertices]), np.array(triangles)


def grid_mesh_of(face):
    """Points of an untrimmed spline face in rows, one of them along its crease."""
    surface = BRepAdaptor_Surface(face.wrapped)
    u = np.linspace(surface.FirstUParameter(), surface.LastUParameter(), 29)
    v = np.linspace(surface.FirstVParameter(), surface.LastVParameter(), 25)
    vertices = np.array([surface.Value(a, b).Coord() for a in u for b in v])
    corners = np.arange(len(vertices)).reshape(29, 25)
    a, b, c, d = (part.ravel() for part in (corners[:-1, :-1], corners[1:, :-1], corners[1:, 1:], corners[:-1, 1:]))
    return vertices, np.concatenate((np.column_stack((a, b, c)), np.column_stack((a, c, d))))


def surface_points(chart, rng, count):
    """Points of a face: inside, and as near its outline as can be told apart."""
    u0, u1, v0, v1 = chart.face.bounds
    uv = rng.uniform((u0, v0), (u1, v1), (20 * count, 2))
    uv = uv[chart.outline.inside(uv[:, None])][:count]
    edge = rng.integers(0, len(chart.outline.a), count)
    middle = chart.outline.a[edge] * .5 + chart.outline.b[edge] * .5
    near = middle + (uv[rng.integers(0, len(uv), count)] - middle) * 1e-3
    uv = np.concatenate((uv, near[chart.outline.inside(near[:, None])]))
    return np.stack([axis.mid() for axis in chart.evaluate(uv)], axis=1)


def measured(vertices, triangles, points, shape, rng):
    """Distances found at some points, which no bound may be below."""
    boundary = cq.Compound.makeCompound(shape.Faces())
    picked = vertices[triangles[rng.integers(0, len(triangles), 12)]]
    samples = np.einsum("ni,nij->nj", rng.dirichlet(np.ones(3), 12), picked)
    return (max(boundary.distance(cq.Vertex.makeVertex(*point)) for point in samples),
            math.sqrt(max(triangle_distances(point, vertices[triangles], witnesses=False).min() for point in points)))


class KnownDeviationTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(np.errstate(all="ignore"))

    def verify(self, vertices, triangles, shape, allowance=ALLOWANCE):
        return verification.verify(vertices[triangles], shape, allowance)

    def assert_accepted(self, result, distances):
        self.assertTrue(result["accepted"], result["issues"])
        for key, distance in zip(DIRECTIONS, distances):
            self.assertGreaterEqual(result["report"][key]["upper_bound"], distance - 1e-9)

    def test_references_pass_only_within_the_allowance_everywhere(self):
        rng = np.random.default_rng(96)
        surfaces = {name: face for name, face in faces().items() if not name.startswith("moved") or name == "moved cone with tip"}
        for name, face in {**surfaces, **outlined_faces()}.items():
            with self.subTest(name):
                spline = face.geomType() in ("BEZIER", "BSPLINE")
                vertices, triangles = grid_mesh_of(face) if spline else mesh_of(face)
                chart = chart_of(face)
                points = surface_points(chart, rng, 25)
                self.assert_accepted(self.verify(vertices, triangles, face), measured(vertices, triangles, points, face, rng))
                uv, _ = chart.project(vertices)
                normals = chart.normals(uv)
                for index in rng.choice(np.unique(triangles), 1 if spline else 3, replace=False):
                    moved = vertices.copy()
                    moved[index] += 1.01 * ALLOWANCE * normals[index]
                    # At a cone's tip and beyond an edge the nearest point is another one.
                    if face.distance(cq.Vertex.makeVertex(*moved[index])) > 1.005 * ALLOWANCE:
                        self.assertFalse(self.verify(moved, triangles, face)["accepted"], index)
                    moved[index] = vertices[index] + (.7 if spline else .85) * ALLOWANCE * normals[index]
                    self.assert_accepted(self.verify(moved, triangles, face), measured(moved, triangles, points, face, rng))
                for point in points[[0, -1] if spline else [0, 1, -1, -2]]:
                    distance = np.sqrt(triangle_distances(point, vertices[triangles], witnesses=False))
                    kept = distance > 1.005 * ALLOWANCE
                    self.assertFalse(self.verify(vertices, triangles[kept], face)["accepted"], point)

    def test_neither_side_may_reach_beyond_the_other_by_more_than_the_allowance(self):
        plain = extended_faces(0)
        for part, right in ((.7, True), (1.3, False)):
            longer = extended_faces(part * ALLOWANCE)
            for name in plain:
                for reference, shape in ((longer[name], plain[name]), (plain[name], longer[name])):
                    with self.subTest(name, part=part, longer="reference" if shape is plain[name] else "result"):
                        vertices, triangles = grid_mesh_of(reference) if name == "spline" else mesh_of(reference)
                        self.assertEqual(self.verify(vertices, triangles, shape)["accepted"], right)

    def test_a_flat_region_needs_no_cell_for_each_of_its_triangles(self):
        plate = cq.Workplane().box(30, 20, 5).faces(">Z").workplane().rect(16, 8, forConstruction=True).vertices().hole(4).val()
        vertices, triangles = mesh_of(plate, .02, .15)
        faceted = vertices[triangles]
        counts = []
        for _ in range(3):
            result = verification.verify(faceted, plate, ALLOWANCE)
            self.assertTrue(result["accepted"], result["issues"])
            counts.append([result["report"][key]["processed_cells"] for key in DIRECTIONS])
            middle = (faceted + faceted[:, (1, 2, 0)]) * .5
            faceted = np.concatenate([np.stack(part, axis=1) for part in
                                      [(faceted[:, i], middle[:, i], middle[:, i - 1]) for i in range(3)] + [(middle[:, 0], middle[:, 1], middle[:, 2])]])
        self.assertEqual([count[1] for count in counts], [len(plate.Faces())] * 3)
        self.assertEqual([count[0] for count in counts], [len(triangles) * 4 ** i for i in range(3)])

    def test_a_reference_met_twice_or_not_edge_to_edge_is_still_compared(self):
        box = cq.Workplane().box(9, 6, 3).edges("|Z").fillet(1).val()
        vertices, triangles = mesh_of(box)
        self.assertTrue(self.verify(vertices, np.concatenate((triangles, triangles[:40])), box)["accepted"])
        # One triangle split on one side only, which leaves its neighbour's edge whole.
        a, b, c = vertices[triangles[0]]
        split = np.concatenate((vertices[triangles[1:]], [[a, (a + b) / 2, c], [(a + b) / 2, b, c]]))
        self.assertTrue(verification.verify(split, box, ALLOWANCE)["accepted"])
        hole = np.sqrt(triangle_distances(np.array([0, 0, 1.5]), vertices[triangles], witnesses=False)) > .2
        self.assertFalse(self.verify(vertices, triangles[hole], box)["accepted"])

    def test_a_result_plainly_too_far_is_refused_at_once(self):
        box = cq.Solid.makeBox(60, 40, 30)
        vertices, triangles = mesh_of(box)
        for changed, kept, place in ((cq.Solid.makeBox(60, 40, 30.12), triangles, "reference is about 0.12"),
                                     (cq.Solid.makeBox(60, 40, 29.88), triangles, "reference is about 0.12"), (box, triangles[1:], "result is about")):
            result = self.verify(vertices, kept, changed, .115)
            self.assertFalse(result["accepted"])
            self.assertRegex(result["issues"][0]["explanation"], rf"At \(.*\) the {place}.* mm from the")
            self.assertLess(sum(result["report"][key]["processed_cells"] for key in DIRECTIONS), 20000)

    def test_time_running_out_anywhere_leaves_an_unaccepted_report_with_true_bounds(self):
        # Its tip takes cells in both directions.
        cone = cq.Solid.makeCone(5, 0, 7)
        vertices, triangles = mesh_of(cone, .05, .25)
        rng = np.random.default_rng(95)
        distances = measured(vertices, triangles, surface_points(chart_of(kind_of(cone, "CONE")), rng, 25), cone, rng)
        self.assertGreater(min(distances), .005)
        stopped = {0: 0, 1: 0, 2: 0}
        for limit in [1, 2, 3, 5, 8, 12, *range(16, 1000, 16)]:
            # Each look at the clock takes a second.
            seconds = iter(range(10 ** 9))
            with mock.patch.object(verification.time, "monotonic", lambda: float(next(seconds))):
                result = verification.verify(vertices[triangles], cone, .1, deadline=float(limit))
            if result["accepted"]:
                break
            self.assertEqual(result["issues"][0]["code"], "TIME_LIMIT")
            self.assertRegex(result["issues"][0]["explanation"], "^Time ran out after [0-9,]+ cells")
            report = [result["report"][key] for key in DIRECTIONS]
            self.assertFalse(all(direction["complete"] for direction in report))
            for direction, distance in zip(report, distances):
                self.assertTrue(direction["upper_bound"] is None or direction["upper_bound"] >= distance)
            stopped[sum(direction["upper_bound"] is not None for direction in report)] += 1
        else:
            self.fail("The comparison never finished")
        self.assertTrue(all(stopped.values()), stopped)


if __name__ == "__main__":
    unittest.main()
