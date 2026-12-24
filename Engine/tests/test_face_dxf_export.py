"""A selected planar face exports as an exact 2D DXF seen from outside."""
import json
import math
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker


def plate():
    """A 60 x 40 x 5 plate with a hole, a slot, an edge notch and a spline cutout."""
    import cadquery as cq

    def prism(edges):
        face = cq.Face.makeFromWires(cq.Wire.assembleEdges(edges))
        return cq.Solid.extrudeLinear(face, cq.Vector(0, 0, 20)).translate((0, 0, -5))

    slot = cq.Workplane('XY').center(32, 12).slot2D(16, 6, 0).extrude(20).translate((0, 0, -5)).val()
    spline = prism([cq.Edge.makeSpline([cq.Vector(5, 5, 0), cq.Vector(10, 9, 0), cq.Vector(15, 5, 0)]),
                    cq.Edge.makeLine(cq.Vector(15, 5, 0), cq.Vector(5, 5, 0))])
    return (cq.Solid.makeBox(60, 40, 5)
            .cut(cq.Solid.makeCylinder(4, 20, cq.Vector(12, 20, -5)))
            .cut(slot)
            .cut(cq.Solid.makeCylinder(6, 20, cq.Vector(30, 40, -5)))
            .cut(spline))


def ring(count, radius, center=(0, 0)):
    """Uneven points around a center, for a closed periodic spline."""
    return [(center[0] + radius * (1 + 0.25 * math.sin(5 * index + count)) * math.cos(2 * math.pi * index / count),
             center[1] + radius * (1 + 0.25 * math.cos(3 * index + count)) * math.sin(2 * math.pi * index / count))
            for index in range(count)]


def face_index(solid, normal):
    import cadquery as cq
    for index, face in enumerate(worker._shape_entities(solid, 'Face')):
        if face.geomType() == 'PLANE' and (face.normalAt() - cq.Vector(*normal)).Length < 1e-9:
            return index
    raise AssertionError(f'No planar face with normal {normal}')


def sampled(curves):
    """Exported curves as dense points, with each point's fraction along its curve."""
    import numpy as np
    fractions = np.linspace(0, 1, 2001)
    result = []
    for curve in curves:
        spline = curve.construction_tool()
        points = np.array([tuple(point) for point in spline.points(fractions * spline.max_t)])
        assert abs(points[:, 2]).max() < 1e-9, 'A drawing is flat'
        result.append(points[:, :2])
    return result


def length(points):
    import numpy as np
    return np.linalg.norm(np.diff(points, axis=0), axis=1).sum()


def integral(function, low, high):
    """Gauss-Legendre over short pieces, exact to rounding for these outlines."""
    import numpy as np
    nodes, weights = np.polynomial.legendre.leggauss(20)
    edges = np.linspace(low, high, 65)
    half = np.diff(edges)[:, None] / 2
    return float((function(edges[:-1, None] + half * (nodes + 1)) * weights * half).sum())


class FaceDXFExportTests(unittest.TestCase):
    def export(self, folder, solids, feature, **fields):
        import cadquery as cq
        from OCP import BRepMesh
        worker.write_brep(cq.Compound.makeCompound(solids), folder / 'source.brep')
        original = (folder / 'source.brep').read_bytes()
        request = folder / 'request.json'
        request.write_text(json.dumps({'operation': 'dxf', 'brepAsset': 'source.brep', 'feature': feature, **fields}))
        with (mock.patch.object(worker, 'build_shape', side_effect=AssertionError('No replay')),
              mock.patch.object(worker, 'make_preview', side_effect=AssertionError('No preview')),
              mock.patch.object(worker, 'write_step', side_effect=AssertionError('No STEP')),
              mock.patch.object(BRepMesh, 'BRepMesh_IncrementalMesh', side_effect=AssertionError('No tessellation'))):
            report = worker.run(request, folder, 2)
        self.assertEqual(original, (folder / 'source.brep').read_bytes())
        self.assertNotIn('stepPath', report)
        self.assertFalse((folder / 'model.step').exists())
        return report

    def drawing(self, solids, solid_index, local_index, **fields):
        import ezdxf
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            feature = {'kind': 'face', 'solidIndex': solid_index, 'localIndex': local_index}
            report = self.export(folder, solids, feature, **fields)
            document = ezdxf.readfile(folder / 'face.dxf')
        self.assertEqual(report['entities'], len(document.modelspace()))
        self.assertEqual(document.header['$INSUNITS'], 4, 'LAD designs are in millimeters')
        return list(document.modelspace())

    def assert_closed_outline(self, entities):
        """Every open curve must meet another at both ends, so arc angles are right."""
        ends = []
        for entity in entities:
            self.assertIn(entity.dxftype(), ('LINE', 'ARC', 'CIRCLE', 'SPLINE'))
            if entity.dxftype() == 'LINE':
                ends += [entity.dxf.start, entity.dxf.end]
            elif entity.dxftype() == 'ARC':
                ends += [entity.start_point, entity.end_point]
            elif entity.dxftype() == 'SPLINE':
                curve = entity.construction_tool()
                ends += [curve.point(0), curve.point(curve.max_t)]
        for index, point in enumerate(ends):
            self.assertAlmostEqual(abs(point.z), 0, places=9)
            self.assertTrue(any(other != index and (point - match).magnitude < 1e-6
                                for other, match in enumerate(ends)), f'Open end at {point}')

    def assert_bounds(self, entities, minimum, maximum):
        from ezdxf import bbox
        extents = bbox.extents(entities)
        for actual, expected in zip(list(extents.extmin)[:2] + list(extents.extmax)[:2], minimum + maximum):
            self.assertAlmostEqual(actual, expected, places=6)

    def test_top_face_is_centered_on_its_centroid_with_analytic_curves(self):
        solid = plate()
        index = face_index(solid, (0, 0, 1))
        _, (cx, cy, _) = worker._shape_measurements(worker._shape_entities(solid, 'Face')[index])
        self.assertGreater(abs(cx - 30) + abs(cy - 20), 0.1, 'The cutouts move the area centroid off the bounding-box center')
        entities = self.drawing([solid], 0, index)
        self.assertEqual({entity.dxftype() for entity in entities}, {'LINE', 'ARC', 'CIRCLE', 'SPLINE'})
        self.assert_closed_outline(entities)
        self.assert_bounds(entities, [-cx, -cy], [60 - cx, 40 - cy])
        circle = next(entity for entity in entities if entity.dxftype() == 'CIRCLE')
        self.assertAlmostEqual((circle.dxf.center - (12 - cx, 20 - cy, 0)).magnitude, 0, places=9)
        self.assertAlmostEqual(circle.dxf.radius, 4, places=9)
        notch = next(entity for entity in entities if entity.dxftype() == 'ARC' and abs(entity.dxf.radius - 6) < 1e-9)
        self.assertAlmostEqual((notch.dxf.center - (30 - cx, 40 - cy, 0)).magnitude, 0, places=9)
        # The notch is cut into the plate below the top boundary.
        self.assertLess(min(point.y for point in notch.flattening(0.01)), 40 - 6 - cy + 1e-6)

    def test_other_faces_are_drawn_from_outside_without_mirroring(self):
        solid = plate()
        index = face_index(solid, (0, 0, -1))
        _, (cx, cy, _) = worker._shape_measurements(worker._shape_entities(solid, 'Face')[index])
        bottom = self.drawing([solid], 0, index)
        self.assert_closed_outline(bottom)
        # Seen from below with +X to the right, world +Y points down the page.
        self.assert_bounds(bottom, [-cx, cy - 40], [60 - cx, cy])
        circle = next(entity for entity in bottom if entity.dxftype() == 'CIRCLE')
        self.assertAlmostEqual((circle.dxf.center - (12 - cx, cy - 20, 0)).magnitude, 0, places=9)
        # Side faces stand upright: world +Z is the drawing's +Y.
        front = self.drawing([solid], 0, face_index(solid, (0, -1, 0)))
        self.assert_bounds(front, [-30, -2.5], [30, 2.5])
        right = self.drawing([solid], 0, face_index(solid, (1, 0, 0)))
        self.assert_bounds(right, [-20, -2.5], [20, 2.5])

    def test_oblique_and_posed_faces_keep_their_true_shape(self):
        import cadquery as cq
        box = cq.Solid.makeBox(10, 20, 3).rotate((0, 0, 0), (1, 2, 3), 37).translate((5, 6, 7))
        index = next(i for i, face in enumerate(worker._shape_entities(box, 'Face'))
                     if abs(face.Area() - 200) < 1e-6)
        entities = self.drawing([box], 0, index)
        self.assert_closed_outline(entities)
        lengths = sorted((entity.dxf.end - entity.dxf.start).magnitude for entity in entities)
        for actual, expected in zip(lengths, [10, 10, 20, 20]):
            self.assertAlmostEqual(actual, expected, places=9)
        from ezdxf.math import Vec3
        corners = [point for entity in entities for point in (entity.dxf.start, entity.dxf.end)]
        self.assertAlmostEqual(Vec3.sum(corners).magnitude / len(corners), 0, places=9,
                               msg='A rectangle is centered on its middle')

        solids = [cq.Solid.makeBox(1, 1, 1), plate()]
        top = face_index(solids[1], (0, 0, 1))
        _, (cx, cy, _) = worker._shape_measurements(worker._shape_entities(solids[1], 'Face')[top])
        # A quarter turn about Z, then a translation, at the current assembly pose.
        pose = {'solid': 1, 'matrix': [0, -1, 0, 100, 1, 0, 0, -50, 0, 0, 1, 7, 0, 0, 0, 1]}
        posed = self.drawing(solids, 1, top, solidTransforms=[pose])
        self.assert_bounds(posed, [cy - 40, -cx], [cy, 60 - cx])
        circle = next(entity for entity in posed if entity.dxftype() == 'CIRCLE')
        self.assertAlmostEqual((circle.dxf.center - (cy - 20, 12 - cx, 0)).magnitude, 0, places=9)

    def assert_follows_face(self, entities, face, tolerance=1e-6):
        """The drawn curves lie on the face's edges and are as long."""
        import cadquery as cq
        import numpy as np
        edges, plane = cq.Compound.makeCompound(face.Edges()), worker.face_drawing_plane(face, cq)
        length = 0
        for entity in entities:
            kind = entity.dxftype()
            if kind == 'LINE':
                points = [entity.dxf.start, entity.dxf.end]
            elif kind == 'SPLINE':
                points = list(entity.construction_tool().approximate(400))
            elif kind == 'ELLIPSE':
                start, end = entity.dxf.start_param, entity.dxf.end_param
                points = list(entity.vertices(np.linspace(start, end if end > start else end + math.tau, 401)))
            else:
                start, end = (0, 360) if kind == 'CIRCLE' else (entity.dxf.start_angle, entity.dxf.end_angle)
                points = list(entity.vertices(np.linspace(start, end if end > start else end + 360, 401)))
            length += sum((b - a).magnitude for a, b in zip(points, points[1:]))
            for point in points[::20]:
                vertex = cq.Vertex.makeVertex(*plane.toWorldCoords(tuple(point)).toTuple())
                self.assertLess(vertex.distance(edges), tolerance, kind)
        self.assertAlmostEqual(length / sum(edge.Length() for edge in face.Edges()), 1, delta=5e-3)

    def assert_flat_faces_are_followed(self, solid, tolerance=1e-6, **fields):
        import cadquery as cq
        with tempfile.TemporaryDirectory() as directory:
            worker.write_brep(cq.Compound.makeCompound([solid]), Path(directory) / 'source.brep')
            saved = worker.read_brep({'brepAsset': 'source.brep'}, Path(directory), cq, 2)
        saved = worker.posed_solids(saved.Solids(), fields.get('solidTransforms', []), cq)[0]
        drawn = []
        for index, face in enumerate(worker._shape_entities(saved, 'Face')):
            if face.geomType() == 'PLANE':
                entities = self.drawing([solid], 0, index, **fields)
                self.assert_follows_face(entities, face, tolerance)
                drawn += [entity.dxftype() for entity in entities]
        return drawn

    def test_periodic_spline_outlines_follow_the_faces_of_a_saved_solid(self):
        import cadquery as cq
        pose = {'solid': 0, 'matrix': [0, -1, 0, 100, 1, 0, 0, -50, 0, 0, 1, 7, 0, 0, 0, 1]}
        for count in (5, 7, 8, 10):
            tilted = cq.Workplane(cq.Plane((7, -3, 12), (1, 0.2, 0.4), (count - 7, 2, 3)))
            blank = tilted.spline(ring(count, 20), periodic=True).close().extrude(5)
            hole = ring(count + 1, 5, (2, 1))
            shapes = {
                'outer': blank,
                'drawn hole': tilted.rect(60, 50).spline(hole, periodic=True).close().extrude(5),
                'cut hole': blank.cut(tilted.spline(hole, periodic=True).close().extrude(20, both=True)),
                'horizontal': cq.Workplane().spline(ring(count, 20), periodic=True).close().extrude(5),
            }
            for name, shape in shapes.items():
                solid = shape.val()
                located = solid.moved(cq.Location(cq.Vector(30, -8, 4), cq.Vector(1, 2, 3), 25 * count))
                with self.subTest(name=name, points=count):
                    self.assertEqual(set(self.assert_flat_faces_are_followed(solid)) - {'LINE'}, {'SPLINE'})
                    self.assert_flat_faces_are_followed(located, solidTransforms=[pose])

    def test_every_other_outline_passes_the_check_from_both_sides(self):
        import cadquery as cq
        tilted = cq.Workplane(cq.Plane((7, -3, 12), (1, 0.2, 0.4), (-1, 2, 3)))
        shapes = [
            (tilted.ellipse(20, 9).ellipse(8, 3, rotation_angle=30).extrude(4), {'ELLIPSE'}),
            (tilted.ellipseArc(20, 12, 20, 250, 15, startAtCurrent=False).close().extrude(4), {'ELLIPSE', 'LINE'}),
            (tilted.circle(20).slot2D(16, 6, 25).extrude(4), {'CIRCLE', 'ARC', 'LINE'}),
            (tilted.moveTo(20, 0).radiusArc((-3, 19), 22).close().extrude(4), {'ARC', 'LINE'}),
            (tilted.moveTo(*ring(6, 20)[0]).spline(ring(6, 20)[1:], includeCurrent=True).close().extrude(4),
             {'SPLINE', 'LINE'}),
        ]
        for shape, kinds in shapes:
            for solid in (shape.val(), shape.val().mirror('XY')):
                with self.subTest(kinds=kinds):
                    self.assertEqual(set(self.assert_flat_faces_are_followed(solid)), kinds)

    def test_ellipses_are_read_as_drawn_from_both_sides_wherever_their_edges_start(self):
        import cadquery as cq
        import ezdxf
        import numpy as np
        from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeEdge
        from OCP.gp import gp_Ax2, gp_Dir, gp_Elips, gp_Pnt
        a, turn = 20, 0.4
        ranges = [(0, math.tau), (1.2, 1.2 + math.tau), (math.pi, 3 * math.pi), (-1, 1), (5.5, 7.5),
                  (math.pi, math.tau), (0, 2), (0.2, 4)]
        for (first, last), b, normal in [(span, b, normal) for span in ranges for b in (9, 0.02) for normal in (1, -1)]:
            axes = gp_Ax2(gp_Pnt(3, -5, 0), gp_Dir(0, 0, 1), gp_Dir(math.cos(turn), math.sin(turn), 0))
            edges = [cq.Edge(BRepBuilderAPI_MakeEdge(gp_Elips(axes, a, b), first, last).Edge())]
            full = edges[0].IsClosed()
            if not full:
                edges.append(cq.Edge.makeLine(edges[0].endPoint(), edges[0].startPoint()))
            solid = cq.Solid.extrudeLinear(cq.Face.makeFromWires(cq.Wire.assembleEdges(edges)), cq.Vector(0, 0, 4))
            index = face_index(solid, (0, 0, normal))
            with self.subTest(range=(first, last), b=b, normal=normal), tempfile.TemporaryDirectory() as directory:
                self.export(Path(directory), [solid], {'kind': 'face', 'solidIndex': 0, 'localIndex': index})
                document = ezdxf.readfile(Path(directory) / 'face.dxf')
                [ellipse] = document.modelspace().query('ELLIPSE')
                if full:
                    self.assertEqual([ellipse.dxf.start_param, ellipse.dxf.end_param], [0, math.tau])
                self.assertLessEqual(ellipse.dxf.ratio, 1)
                # As ezdxf reads the file, back in the ellipse's own frame. The
                # drawing starts at the centroid of the face, seen from outside.
                drawn = np.array([(point.x, point.y) for point in ellipse.flattening(1e-5, 64)])
                _, middle = worker._shape_measurements(worker._shape_entities(solid, 'Face')[index])
                x, y = drawn[:, 0] + middle[0] - 3, normal * drawn[:, 1] + middle[1] + 5
                u, v = x * math.cos(turn) + y * math.sin(turn), y * math.cos(turn) - x * math.sin(turn)
                self.assertLess(abs(np.hypot(u / a, v / b) - 1).max(), 1e-6)
                around = np.unwrap(np.arctan2(v / b, u / a))
                self.assertAlmostEqual(np.ptp(around), last - first, places=6)
                halfway = math.pi if full else (first + last) / 2
                self.assertAlmostEqual(math.cos(around[[0, -1]].mean() - halfway), 1, places=6)
                # The view a program opens the drawing with.
                [view] = document.viewports.get('*Active')
                away = abs(drawn - tuple(view.dxf.center)[:2]).max(axis=0)
                self.assertLessEqual(max(away[0] / 2, away[1]), view.dxf.height / 2 + 1e-6)
                self.assertLess(view.dxf.height, 3 * a)

    def test_an_oblique_cut_through_a_cylinder_is_a_whole_ellipse(self):
        import cadquery as cq
        import numpy as np
        # The ellipse starts at the cylinder's seam, away from its own axes.
        direction = cq.Vector(math.cos(0.7), math.sin(0.7), 2).normalized()
        cut = cq.Workplane(cq.Plane((0, 0, 20), (-math.sin(0.7), math.cos(0.7), 0), direction)).rect(99, 99).extrude(60)
        solid = cq.Solid.makeCylinder(8, 40).cut(cut.val())
        [ellipse] = self.drawing([solid], 0, face_index(solid, direction.toTuple()))
        points = np.array([(point.x, point.y) for point in ellipse.flattening(1e-5)])
        self.assertAlmostEqual(abs(ellipse.dxf.major_axis), 8 / direction.z, places=9)
        self.assertAlmostEqual(ellipse.dxf.ratio, direction.z, places=9)
        area = (points[:-1, 0] * points[1:, 1] - points[1:, 0] * points[:-1, 1]).sum() / 2
        self.assertAlmostEqual(area / (math.pi * 64 / direction.z), 1, places=5)

    def test_a_flat_cut_through_a_cone_draws_its_hyperbola(self):
        import cadquery as cq
        import numpy as np
        # Radius 10 at z = 0 and the tip at z = 20, cut at x = 3: z = 20 - 2 sqrt(9 + y^2).
        cone = cq.Solid.makeCone(10, 0, 20).cut(cq.Solid.makeBox(20, 40, 30, cq.Vector(3, -20, -5)))
        height, end = lambda y: 20 - 2 * np.sqrt(9 + y * y), math.sqrt(91)
        middle = integral(lambda y: height(y) ** 2 / 2, -end, end) / integral(height, -end, end)
        entities = self.drawing([cone], 0, face_index(cone, (1, 0, 0)))
        self.assertEqual({entity.dxftype() for entity in entities}, {'LINE', 'SPLINE'})
        self.assert_closed_outline(entities)
        # The cone's seam may divide the hyperbola.
        curves = sampled(entity for entity in entities if entity.dxftype() == 'SPLINE')
        points = np.concatenate(curves)
        # The face is seen from outside, with world Y to the right and Z up.
        self.assertLess(abs(points[:, 1] + middle - height(points[:, 0])).max(), 1.1e-5)
        self.assertAlmostEqual(points[:, 0].min(), -end, places=6)
        self.assertAlmostEqual(points[:, 0].max(), end, places=6)
        self.assertAlmostEqual(sum(map(length, curves)), integral(
            lambda y: np.sqrt(1 + 4 * y * y / (9 + y * y)), -end, end), places=4)
        line = next(entity for entity in entities if entity.dxftype() == 'LINE')
        self.assertAlmostEqual(line.dxf.start.y, -middle, places=6)
        self.assertAlmostEqual((line.dxf.end - line.dxf.start).magnitude, 2 * end, places=6)

    def test_a_cut_parallel_to_a_cones_side_draws_its_parabola(self):
        import cadquery as cq
        import numpy as np
        # The plane through (3, 0, 0) along the side from (10, 0, 0) to (0, 0, 20). At a distance s
        # up that slope, s = sqrt(5) t with y^2 = 91 - 14 t.
        slope = cq.Plane((3, 0, 0), (0, 1, 0), (2, 0, 1))
        cone = cq.Solid.makeCone(10, 0, 20).cut(cq.Workplane(slope).rect(80, 80).extrude(40).val())
        entities = self.drawing([cone], 0, face_index(cone, (2 / math.sqrt(5), 0, 1 / math.sqrt(5))))
        self.assertEqual(sorted(entity.dxftype() for entity in entities), ['LINE', 'SPLINE'])
        self.assert_closed_outline(entities)
        [points] = sampled(entity for entity in entities if entity.dxftype() == 'SPLINE')
        # The centroid of a parabolic segment is at 2/5 of its height.
        rise = math.sqrt(5) / 14
        self.assertLess(abs(points[:, 1] + 0.4 * 91 * rise - rise * (91 - points[:, 0] ** 2)).max(), 1e-6)
        self.assertAlmostEqual(np.ptp(points[:, 0]), 2 * math.sqrt(91), places=6)

    def test_offset_ellipses_are_drawn_at_their_distance_around_a_hole(self):
        import cadquery as cq
        import numpy as np
        a, b, gap = 20, 9, 2
        outer, hole = (cq.Workplane().ellipse(a, b).offset2D(distance).extrude(4) for distance in (gap, -gap))
        frame = outer.cut(hole).val()
        around = integral(lambda angle: np.hypot(a * np.sin(angle), b * np.cos(angle)), 0, math.tau)
        for normal in ((0, 0, 1), (0, 0, -1)):
            entities = self.drawing([frame], 0, face_index(frame, normal))
            self.assertEqual({entity.dxftype() for entity in entities}, {'SPLINE'})
            self.assert_closed_outline(entities)
            outlines = {gap: 0, -gap: 0}
            for points in sampled(entities):
                # The nearest point of the ellipse x = a cos t, y = b sin t, by Newton's method.
                x, y = points.T
                t = np.arctan2(y * a, x * b)
                for _ in range(20):
                    dx, dy = x - a * np.cos(t), y - b * np.sin(t)
                    slope = dx * a * np.sin(t) - dy * b * np.cos(t)
                    t -= slope / (a * a * np.sin(t) ** 2 + b * b * np.cos(t) ** 2
                                  + dx * a * np.cos(t) + dy * b * np.sin(t))
                distance = np.hypot(x - a * np.cos(t), y - b * np.sin(t))
                side = gap if np.hypot(x[0] / a, y[0] / b) > 1 else -gap
                self.assertLess(abs(distance - gap).max(), 1.1e-5)
                outlines[side] += length(points)
            # A parallel curve is longer or shorter than a convex outline by 2 pi times its distance.
            for side, total in outlines.items():
                self.assertAlmostEqual(total, around + math.tau * side, places=3)

    def test_a_spline_of_a_degree_dxf_cannot_hold_keeps_its_shape(self):
        import cadquery as cq
        import numpy as np
        heights = [0, 9, 14, 6, 18, 11, 7, 16, 12, 5, 13, 8, 0]
        poles = [(40 * index / 12, height) for index, height in enumerate(heights)]
        curve = cq.Edge.makeBezier([cq.Vector(*pole) for pole in poles])
        plate = cq.Solid.extrudeLinear(cq.Face.makeFromWires(cq.Wire.assembleEdges(
            [curve, cq.Edge.makeLine(cq.Vector(40, 0), cq.Vector(0, 0))])), cq.Vector(0, 0, 3))
        entities = self.drawing([plate], 0, face_index(plate, (0, 0, 1)))
        self.assertEqual(sorted(entity.dxftype() for entity in entities), ['LINE', 'SPLINE'])
        self.assert_closed_outline(entities)
        spline = next(entity for entity in entities if entity.dxftype() == 'SPLINE')
        self.assertLessEqual(spline.dxf.degree, 10)
        line = next(entity for entity in entities if entity.dxftype() == 'LINE')
        left = min((line.dxf.start, line.dxf.end), key=lambda point: point.x)
        [points] = sampled([spline])
        points = (points if points[0, 0] < points[-1, 0] else points[::-1]) - (left.x, left.y)
        # Its evenly spaced poles make x = 40 t, so y is the Bernstein polynomial of the heights.
        t = points[:, 0] / 40
        expected = sum(math.comb(12, index) * t ** index * (1 - t) ** (12 - index) * height
                       for index, height in enumerate(heights))
        self.assertLess(abs(points[:, 1] - expected).max(), 5e-5)

    def test_every_other_curve_follows_its_face_from_both_sides(self):
        import cadquery as cq
        tilted = cq.Workplane(cq.Plane((7, -3, 12), (1, 0.2, 0.4), (-1, 2, 3)))
        profile = cq.Workplane('XZ').polyline([(0, 0), (0, 8), (8.4, 8), (12, 5.9), (12, 0)]).close()
        ellipse = tilted.ellipse(20, 9).extrude(4)
        shapes = {
            'chamfered nut': cq.Workplane().polygon(6, 20).extrude(8).intersect(profile.revolve()),
            'countersink through a wall': cq.Workplane().box(20, 20, 10).faces('>Z').workplane().center(6, 0).cskHole(4, 12, 82),
            'offset spline': tilted.spline(ring(7, 20), periodic=True).close().offset2D(1).extrude(4),
            'filleted ellipse': ellipse.faces(cq.selectors.DirectionMinMaxSelector(tilted.plane.zDir)).edges().fillet(1),
        }
        pose = {'solid': 0, 'matrix': [0, -1, 0, 100, 1, 0, 0, -50, 0, 0, 1, 7, 0, 0, 0, 1]}
        for name, shape in shapes.items():
            for solid in (shape.val(), shape.val().mirror('XY')):
                with self.subTest(name=name):
                    self.assertIn('SPLINE', self.assert_flat_faces_are_followed(
                        solid, tolerance=1.1e-5, solidTransforms=[pose]))

    def test_a_curve_that_cannot_be_drawn_is_named_in_plain_words(self):
        from OCP.Standard import Standard_Failure
        solid = plate()
        with (tempfile.TemporaryDirectory() as directory,
              mock.patch.object(worker, '_dxf_edge', side_effect=Standard_Failure('No such curve'))):
            folder = Path(directory)
            with self.assertRaises(worker.ModelError) as failure:
                self.export(folder, [solid], {'kind': 'face', 'solidIndex': 0, 'localIndex': face_index(solid, (0, 0, 1))})
            self.assertEqual(str(failure.exception), 'An edge of the selected face has a curve that cannot be drawn as DXF.')
            self.assertFalse((folder / 'face.dxf').exists())

    def test_a_drawing_that_leaves_the_edges_is_refused(self):
        from cadquery.occ_impl.exporters.dxf import DxfDocument
        original = DxfDocument._dxf_spline.__func__

        def moved(cls, edge, plane):
            kind, attributes = original(cls, edge, plane)
            x, y, z = attributes['control_points'][1]
            attributes['control_points'][1] = (x + 0.01, y, z)
            return kind, attributes

        solid = plate()
        index = face_index(solid, (0, 0, 1))
        with (tempfile.TemporaryDirectory() as directory,
              mock.patch.object(DxfDocument, '_dxf_spline', classmethod(moved))):
            folder = Path(directory)
            with self.assertRaisesRegex(worker.ModelError, 'does not follow the edges'):
                self.export(folder, [solid], {'kind': 'face', 'solidIndex': 0, 'localIndex': index})
            self.assertFalse((folder / 'face.dxf').exists())

    def test_curved_and_invalid_faces_fail_without_writing_a_drawing(self):
        import cadquery as cq
        solids = [cq.Solid.makeCylinder(5, 10)]
        curved = next(i for i, face in enumerate(worker._shape_entities(solids[0], 'Face')) if face.geomType() != 'PLANE')
        invalid = [({'kind': 'face', 'solidIndex': 0, 'localIndex': curved}, {}),
                   ({'kind': 'edge', 'solidIndex': 0, 'localIndex': 0}, {}),
                   ({'kind': 'face', 'solidIndex': 1, 'localIndex': 0}, {}),
                   ({'kind': 'face', 'solidIndex': 0, 'localIndex': 99}, {}),
                   ({'kind': 'face', 'solidIndex': -1, 'localIndex': 0}, {}),
                   ({'kind': 'face', 'solidIndex': True, 'localIndex': 0}, {}),
                   ({'kind': 'face', 'solidIndex': 0, 'localIndex': '0'}, {}),
                   ({'kind': 'face', 'solidIndex': 0}, {}),
                   (None, {}),
                   ({'kind': 'face', 'solidIndex': 0, 'localIndex': 0}, {'solidIndices': [0]})]
        for feature, fields in invalid:
            with self.subTest(feature=feature, fields=fields), tempfile.TemporaryDirectory() as directory:
                folder = Path(directory)
                with self.assertRaises(worker.ModelError):
                    self.export(folder, solids, feature, **fields)
                self.assertFalse((folder / 'face.dxf').exists())


if __name__ == '__main__':
    unittest.main()
