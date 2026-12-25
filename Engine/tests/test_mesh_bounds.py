"""The reconstruction verifier must prove real successes and fail closed.

These fixtures are independently tessellated test references.  A requested
meshing deflection is never passed to the verifier as a certificate.
"""
from pathlib import Path
import math
import sys
import unittest
from unittest import mock

import cadquery as cq
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import mesh_bounds as verification


def triangles(shape, linear=0.03, angular=0.35):
    vertices, indices = shape.tessellate(linear, angular)
    return np.array([[vertices[i].toTuple() for i in tri] for tri in indices])


def cylinder_reference(radius=1.0, height=2.0, count=24):
    # Closed inscribed polygonal prism.  Its exact radial deficit at each
    # side's chord midpoint is r*(1-cos(pi/count)), independently of OCCT's
    # tessellator or its requested deflection.
    ring = np.array([(radius * math.cos(2 * math.pi * i / count),
                      radius * math.sin(2 * math.pi * i / count), 0.0)
                     for i in range(count)])
    out = []
    top_center, bottom_center = np.array([0, 0, height]), np.zeros(3)
    for i in range(count):
        a, b = ring[i], ring[(i + 1) % count]
        c, d = a + (0, 0, height), b + (0, 0, height)
        out.extend([(a, b, d), (a, d, c), (bottom_center, b, a),
                    (top_center, c, d)])
    return np.array(out)


def block_reference(xs, ys, zs, solid):
    """Closed surface of the grid blocks whose centres solid() accepts."""
    axes = [np.array(values, dtype=float) for values in (xs, ys, zs)]
    filled = {index for index in np.ndindex(*(len(values) - 1 for values in axes))
              if solid(*((values[i] + values[i + 1]) / 2 for values, i in zip(axes, index)))}
    out = []
    for index in filled:
        for axis in range(3):
            for side in (0, 1):
                beside = list(index)
                beside[axis] += 2 * side - 1
                if tuple(beside) in filled:
                    continue
                corners = []
                for step in ((0, 0), (1, 0), (1, 1), (0, 1)):
                    at = list(index)
                    at[axis] += side
                    at[(axis + 1) % 3] += step[0]
                    at[(axis + 2) % 3] += step[1]
                    corners.append([values[i] for values, i in zip(axes, at)])
                if not side:
                    corners.reverse()
                out.extend([corners[:3], [corners[0], corners[2], corners[3]]])
    return np.array(out)


def trimmed_face(surface, wires):
    """A face from closed outlines drawn in the surface's parameters: lists of
    corners, or a circle as (centre, radius), reversed when it is a hole."""
    from OCP.BRepBuilderAPI import (BRepBuilderAPI_MakeEdge, BRepBuilderAPI_MakeFace,
                                    BRepBuilderAPI_MakeWire)
    from OCP.BRepLib import BRepLib
    from OCP.GCE2d import GCE2d_MakeSegment
    from OCP.Geom2d import Geom2d_Circle
    from OCP.gp import gp_Ax2d, gp_Dir2d, gp_Pnt2d
    built = []
    for outline in wires:
        wire = BRepBuilderAPI_MakeWire()
        if isinstance(outline, list):
            curves = [GCE2d_MakeSegment(gp_Pnt2d(*a), gp_Pnt2d(*b)).Value()
                      for a, b in zip(outline, outline[1:] + outline[:1])]
        else:
            curves = [Geom2d_Circle(gp_Ax2d(gp_Pnt2d(*outline[0]), gp_Dir2d(1, 0)), outline[1])]
            if built:
                curves[0].Reverse()
        for curve in curves:
            wire.Add(BRepBuilderAPI_MakeEdge(curve, surface).Edge())
        built.append(wire.Wire())
    maker = BRepBuilderAPI_MakeFace(surface, built[0], True)
    for hole in built[1:]:
        maker.Add(hole)
    face = maker.Face()
    BRepLib.BuildCurves3d_s(face)
    return cq.Face(face)


class ConservativeMeshVerificationTests(unittest.TestCase):
    def assert_bounded_success(self, mesh, shape, tolerance, max_cells=30000):
        result = verification.verify(mesh, shape, tolerance, max_cells=max_cells)
        self.assertTrue(result['accepted'], result)
        self.assertEqual(result['issues'], [])
        for key in ('source_to_result_deviation', 'result_to_source_deviation'):
            deviation = result['report'][key]
            self.assertTrue(deviation['complete'])
            self.assertEqual(deviation['verification'], 'bounded')
            self.assertGreaterEqual(deviation['lower_bound'], 0)
            self.assertLessEqual(deviation['upper_bound'], tolerance)
        return result

    def test_box_success_is_a_bound_over_faces_not_a_sampling_result(self):
        box = cq.Solid.makeBox(2, 3, 4)
        result = self.assert_bounded_success(triangles(box), box, 1e-5)
        self.assertLess(result['report']['result_to_source_deviation']['upper_bound'], 1e-10)
        method = result['report']['error_verification_method']
        self.assertFalse(method['topology_and_material_verified'])
        self.assertIn('Taylor', method['arithmetic'])

    def test_located_and_rotated_box_keeps_coordinate_scale_and_placement(self):
        box = cq.Solid.makeBox(2, 3, 4).located(cq.Location(cq.Vector(20, -30, 40),
                                                        cq.Vector(1, 2, 3), 37))
        self.assert_bounded_success(triangles(box), box, 0.001)
        self.assert_bounded_success(triangles(box.scale(100)), box.scale(100), 0.1)

    def test_cylinder_positive_and_known_nonzero_chord_error(self):
        mesh = cylinder_reference()
        cylinder = cq.Solid.makeCylinder(1, 2)
        result = self.assert_bounded_success(mesh, cylinder, 0.12)
        sagitta = 1 - math.cos(math.pi / 24)
        for key in ('source_to_result_deviation', 'result_to_source_deviation'):
            self.assertGreaterEqual(result['report'][key]['upper_bound'], sagitta - 1e-14)
        # A much smaller allowance cannot certify this smooth cylinder
        # against the actual faceted reference, even if mesh vertices fit.
        result = verification.verify(mesh, cylinder, sagitta * 0.4, max_cells=1000)
        self.assertFalse(result['accepted'])
        self.assertTrue(result['issues'])

    def test_ten_mm_cylinder_at_thirty_microns_has_a_practical_trim_budget(self):
        cylinder = cq.Solid.makeCylinder(5, 10)
        faces = [verification._Face(face, 0.03) for face in cylinder.Faces()]
        caps = [face for face in faces if face.kind == 'plane']
        self.assertEqual(len(caps), 2)
        for cap in caps:
            self.assertLess(len(cap.boxes), 1000)
            # A capsule must cover the actual circular arc bulge, not just
            # the segment endpoints.  Check an independent sagitta value.
            for a, b, radius in cap.capsules:
                chord = math.hypot(b[0] - a[0], b[1] - a[1])
                if chord > 1e-4:
                    sagitta = 5 - math.sqrt(25 - (chord / 2) ** 2)
                    self.assertGreaterEqual(radius, sagitta)

    def test_drilled_plate_preserves_trimmed_holes_in_both_directions(self):
        plate = cq.Workplane('XY').box(3, 3, 1).faces('>Z').workplane().hole(1).val()
        self.assert_bounded_success(triangles(plate), plate, 0.2)
        # Filling the bore introduces unsupported boundary/material.  This
        # geometric check must not silently certify the changed solid.
        filled = cq.Workplane('XY').box(3, 3, 1).val()
        result = verification.verify(triangles(plate), filled, 0.04, max_cells=600)
        self.assertFalse(result['accepted'])

    def test_thin_rims_and_legs_pass_only_where_the_reconstruction_is_right(self):
        size, wall, height = 9, .3, 2
        steps = [0, wall, size - wall, size]
        box = block_reference(steps, steps, [0, wall, height],
                              lambda x, y, z: z < wall or not (wall < x < size - wall and wall < y < size - wall))
        angle = block_reference([0, wall, size], [0, wall, size], [0, height],
                                lambda x, y, z: x < wall or y < wall)

        def open_box(moved=0, lowered=0):
            return cq.Workplane().box(size, size, height - lowered, centered=False).cut(
                cq.Workplane().box(size - 2 * wall - moved, size - 2 * wall, height, centered=False)
                .translate((wall + moved, wall, wall))).val()

        def section(leg=wall):
            return cq.Workplane().polyline([(0, 0), (size, 0), (size, leg), (wall, leg), (wall, size),
                                            (0, size)]).close().extrude(height).val()
        allowance, off = .2, .22
        for name, mesh, right, wrong in (('box', box, open_box(), (open_box(moved=off), open_box(lowered=off))),
                                         ('angle', angle, section(), (section(wall + off),))):
            with self.subTest(shape=name):
                report = self.assert_bounded_success(mesh, right, allowance)['report']
                cells = sum(report[key]['processed_cells'] for key in
                            ('source_to_result_deviation', 'result_to_source_deviation'))
                for changed in wrong:
                    self.assertFalse(verification.verify(mesh, changed, allowance, max_cells=cells)['accepted'])

    def test_a_point_is_found_inside_faces_of_any_kind_and_thinness(self):
        from fractions import Fraction as F
        from OCP.Geom import (Geom_BezierSurface, Geom_ConicalSurface, Geom_CylindricalSurface, Geom_Plane,
                              Geom_SphericalSurface, Geom_ToroidalSurface)
        from OCP.TColgp import TColgp_Array2OfPnt
        from OCP.gp import gp_Ax3, gp_Dir, gp_Pnt
        place = gp_Ax3(gp_Pnt(3, -2, 1), gp_Dir(1, 2, 3))
        poles = TColgp_Array2OfPnt(1, 3, 1, 3)
        for i in range(3):
            for j in range(3):
                poles.SetValue(i + 1, j + 1, gp_Pnt(20 * i, 20 * j, 5 * (i * j % 3)))
        # The part of each surface's parameters to fill. Some cross the seam
        # or touch the pole, and a radius of 1e5 makes one parameter's step
        # 100000 times the other's.
        surfaces = {'plane': (Geom_Plane(place), (-50, 50, 0, 60)),
                    'narrow plane': (Geom_Plane(place), (0, 100, 0, .1)),
                    'cylinder': (Geom_CylindricalSurface(place, 30), (1, 3, 0, 60)),
                    'cylinder over its seam': (Geom_CylindricalSurface(place, 30), (6, 8, 0, 60)),
                    'large cylinder': (Geom_CylindricalSurface(place, 1e5), (1, 1.001, 0, 100)),
                    'cone': (Geom_ConicalSurface(place, .3, 20), (1, 3, -60, 0)),
                    'sphere to its pole': (Geom_SphericalSurface(place, 20), (1, 3, .3, math.pi / 2)),
                    'torus': (Geom_ToroidalSurface(place, 30, 4), (5, 7, 5, 7)),
                    'spline': (Geom_BezierSurface(poles), (0, 1, 0, 1))}
        for name, (surface, (u0, u1, v0, v1)) in surfaces.items():
            for thickness in (.05, .01, 1e-4):
                du, dv = (u1 - u0) * thickness, (v1 - v0) * thickness
                for hollow in (False, True):
                    a, b, c, d = u0 + du, u1 - du, v0 + dv, v1 - dv
                    if hollow:
                        wires = [[(u0, v0), (u1, v0), (u1, v1), (u0, v1)], [(a, c), (a, d), (b, d), (b, c)]]
                    else:
                        wires = [[(u0, v0), (u1, v0), (u1, c), (a, c), (a, v1), (u0, v1)]]
                    face = trimmed_face(surface, wires)
                    for oriented in (face, cq.Face(face.wrapped.Reversed())):
                        with self.subTest(surface=name, thickness=thickness, hollow=hollow):
                            u, v = map(F, verification._Face(oriented, .1).seed)
                            self.assertTrue(F(u0) < u < F(u1) and F(v0) < v < F(v1))
                            self.assertTrue(u < F(a) or v < F(c) or hollow and (u > F(b) or v > F(d)))

    def test_a_point_is_found_in_a_ring_narrower_than_its_outline_is_drawn(self):
        from fractions import Fraction as F
        from OCP.Geom import Geom_Plane
        from OCP.gp import gp_Ax3
        for width in (.2, .001, .0001):
            for offset in (0, width / 2):
                with self.subTest(width=width, offset=offset):
                    face = trimmed_face(Geom_Plane(gp_Ax3()), [((0, 0), 5), ((offset, 0), 5 - width)])
                    u, v = map(F, verification._Face(face, .1).seed)
                    self.assertLess(u ** 2 + v ** 2, 25)
                    self.assertGreater((u - F(offset)) ** 2 + v ** 2, F(5 - width) ** 2)

    def test_gaps_in_an_outline_come_off_the_allowance(self):
        from OCP.BRep import BRep_Builder, BRep_Tool
        from OCP.gp import gp_Vec2d
        mesh, allowance = triangles(cq.Solid.makeBox(2, 3, 4)), .05
        for across in (False, True):
            for gap in (1e-9, 1e-5, 1e-3, .015, .02, .03, .06):
                with self.subTest(across=across, gap=gap):
                    # One edge's curve moves on its face, along itself or
                    # sideways. That opens the outline by the gap at both of
                    # its corners, and sideways also moves the face's side.
                    box = cq.Solid.makeBox(2, 3, 4)
                    face = box.Faces()[0]
                    edge = face.Edges()[0]
                    curve = BRep_Tool.CurveOnSurface_s(edge.wrapped, face.wrapped, 0., 0.)
                    start, end = curve.Value(0.), curve.Value(1.)
                    du, dv = (end.X() - start.X()) * gap, (end.Y() - start.Y()) * gap
                    moved = curve.Translated(gp_Vec2d(-dv, du) if across else gp_Vec2d(du, dv))
                    BRep_Builder().UpdateEdge(edge.wrapped, moved, face.wrapped, gap * 1.01)
                    for vertex in edge.Vertices():
                        BRep_Builder().UpdateVertex(vertex.wrapped, gap * 1.01)
                    result = verification.verify(mesh, box, allowance, max_cells=2000)
                    # The nominal faces are off by the gap, and where the
                    # outline runs within the gap is unknown.
                    self.assertEqual(result['accepted'], 3 * gap < allowance, result)
                    if result['accepted']:
                        report = result['report']
                        self.assertGreaterEqual(
                            report['error_verification_method']['trim_endpoint_physical_padding'], gap)
                        self.assertGreaterEqual(report['result_to_source_deviation']['upper_bound'], 2 * gap)

    def test_a_gap_as_wide_as_the_kernels_tolerance_for_it_is_no_open_outline(self):
        from OCP.BRep import BRep_Tool
        from OCP.BRepAdaptor import BRepAdaptor_Curve2d
        for size, height, taper in (((30.092, 50.045), 20.008, 14.955), ((29.938, 50.06), 19.938, 14.916), ((29.955, 49.901), 20.029, 15.044)):
            shape = cq.Workplane().rect(*size).extrude(height, taper=taper).val()
            equal = 0
            for face in shape.Faces():
                surface = BRep_Tool.Surface_s(face.wrapped)
                for edge in face.Edges():
                    curve = BRepAdaptor_Curve2d(edge.wrapped, face.wrapped)
                    for vertex in edge.Vertices():
                        ends = (curve.Value(bound) for bound in (curve.FirstParameter(), curve.LastParameter()))
                        gap = min((cq.Vector(*surface.Value(end.X(), end.Y()).Coord()) - cq.Vector(*vertex.toTuple())).Length for end in ends)
                        equal += abs(gap / BRep_Tool.Tolerance_s(vertex.wrapped) - 1) < 1e-12
            with self.subTest(size=size, taper=taper):
                self.assertGreater(equal, 0, "The kernel gives other tolerances")
                self.assert_bounded_success(triangles(shape), shape, .05)

    def test_an_open_or_misordered_outline_is_refused(self):
        from OCP.BRep import BRep_Builder, BRep_Tool
        from OCP.TopoDS import TopoDS_Wire
        from OCP.gp import gp_Vec2d

        def outlined(face, wires):
            copy = cq.Shape.cast(face.wrapped.EmptyCopied())
            for edges in wires:
                wire = TopoDS_Wire()
                BRep_Builder().MakeWire(wire)
                for edge in edges:
                    BRep_Builder().Add(wire, edge)
                BRep_Builder().Add(copy.wrapped, wire)
            return copy
        side = cq.Solid.makeBox(2, 3, 4).Faces()[0]
        a, b, c, d = [edge.wrapped for edge in side.Edges()]
        verification._Face(outlined(side, [[c, a, d, b]]), .05)
        tube = next(face for face in cq.Solid.makeCylinder(5, 4).Faces() if face.geomType() == 'CYLINDER')
        circles = [[edge.wrapped] for edge in tube.Edges() if edge.geomType() == 'CIRCLE']
        broken = {'side missing': outlined(side, [[a, b, c]]), 'side reversed': outlined(side, [[a.Reversed(), b, c, d]]),
                  'side twice': outlined(side, [[a, b, c, d, a]]),
                  # Each circle ends where it starts, but a whole turn away in
                  # the parameters: the outline lacks its seam.
                  'no seam': outlined(tube, circles)}
        edge = side.Edges()[0]
        curve = BRep_Tool.CurveOnSurface_s(edge.wrapped, side.wrapped, 0., 0.)
        BRep_Builder().UpdateEdge(edge.wrapped, curve.Translated(gp_Vec2d(1e-5, 0)), side.wrapped, 1e-7)
        broken['gap beyond the tolerance'] = side
        for name, face in broken.items():
            # Not even an allowance far above the part's size admits it.
            for allowance in (.05, 1000):
                with self.subTest(outline=name, allowance=allowance):
                    with self.assertRaisesRegex(verification._Unsupported, 'outline of a .* face is open'):
                        verification._Face(face, allowance)

    def test_outlines_read_back_from_step_are_closed(self):
        import tempfile
        block = cq.Workplane().box(40, 30, 20)
        cone = cq.Workplane(cq.Solid.makeCone(12, 5, 25))
        turned = {'slanted': cq.Workplane().polyline([(0, 0), (41.3, 3.7), (37.1, 22.9), (-5.3, 17.7)]).close().extrude(11),
                  'filleted': block.edges().fillet(3), 'chamfered': block.edges().chamfer(2), 'cone': cone,
                  'cut cone': cone.cut(cq.Workplane().box(40, 40, 10).translate((0, 0, 25)).rotate((0, 0, 0), (1, 0, 0), 12)),
                  'torus': cq.Workplane(cq.Solid.makeTorus(20, 5)).intersect(cq.Workplane().box(80, 80, 5))}
        with tempfile.TemporaryDirectory() as folder:
            for name, part in turned.items():
                for position, distance in (('near', 0), ('far', 9000)):
                    with self.subTest(part=name, position=position):
                        part = part.rotate((0, 0, 0), (1, 2, 3), 37).translate((distance, 0, distance))
                        path = str(Path(folder) / f'{name}-{position}.step')
                        cq.exporters.export(part, path)
                        for face in cq.importers.importStep(path).val().Faces():
                            self.assertLess(verification._Face(face, .03).trim_padding, 1e-6)

    def test_periodic_sphere_torus_and_cone_have_real_successes(self):
        shapes = [cq.Solid.makeSphere(1, angleDegrees1=-90, angleDegrees2=90),
                  cq.Solid.makeTorus(2, 0.5), cq.Solid.makeCone(1, 0.4, 2)]
        for shape in shapes:
            with self.subTest(shape=shape.Faces()[0].geomType()):
                self.assert_bounded_success(triangles(shape), shape, 0.2)

    def test_isolated_degenerate_outlier_remains_reference_evidence(self):
        box = cq.Solid.makeBox(2, 3, 4)
        mesh = np.concatenate((triangles(box), np.full((1, 3, 3), 100.0)))
        result = verification.verify(mesh, box, 0.03, max_cells=200)
        self.assertFalse(result['accepted'])
        self.assertFalse(result['report']['source_to_result_deviation']['complete'])

    def test_source_and_result_directions_catch_missing_and_added_boundary(self):
        box = cq.Solid.makeBox(2, 3, 4)
        mesh = triangles(box)
        for reference, result_shape in ((mesh, box.translate((0.3, 0, 0))),
                                         (mesh[:2], box)):
            with self.subTest(triangles=len(reference)):
                result = verification.verify(reference, result_shape, 0.02, max_cells=200)
                self.assertFalse(result['accepted'])
                self.assertEqual(result['issues'][0]['code'], 'INSUFFICIENT_VERIFICATION')

    def test_unsupported_parametric_surface_fails_without_a_faceted_or_sampled_fallback(self):
        from OCP.BRepAdaptor import BRepAdaptor_Curve
        from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeFace
        from OCP.Geom import Geom_SurfaceOfLinearExtrusion
        from OCP.gp import gp_Dir
        edge = cq.Edge.makeSpline([cq.Vector(0, 0, 0), cq.Vector(1, 0, .5), cq.Vector(2, 0, 0)])
        curve = BRepAdaptor_Curve(edge.wrapped).BSpline()
        support = Geom_SurfaceOfLinearExtrusion(curve, gp_Dir(0, 1, 0))
        surface = cq.Face(BRepBuilderAPI_MakeFace(support, curve.FirstParameter(), curve.LastParameter(), 0, 2, 1e-9).Face())
        result = verification.verify(triangles(surface), surface, 0.1)
        self.assertFalse(result['accepted'])
        self.assertIn('Surface', result['issues'][0]['explanation'])
        self.assertIsNone(result['report']['result_to_source_deviation']['upper_bound'])

    def test_resource_limit_and_zero_deviation_are_explicit_incomplete_results(self):
        box = cq.Solid.makeBox(2, 3, 4)
        for allowance, budget in ((0.03, 1), (0.0, 1000)):
            result = verification.verify(triangles(box), box, allowance, max_cells=budget)
            self.assertFalse(result['accepted'])
            self.assertEqual(result['issues'][0]['code'], 'INSUFFICIENT_VERIFICATION')
        result = verification.verify(triangles(box), box, 0.001, arithmetic_margin=0.002)
        self.assertFalse(result['accepted'])

    def test_face_domain_cover_does_not_trust_a_truncated_uvbounds_estimate(self):
        from OCP.BRepTools import BRepTools
        box = cq.Solid.makeBox(2, 3, 4)
        mesh = triangles(box)
        with mock.patch.object(BRepTools, 'UVBounds_s', return_value=(0.1, 0.2, 0.1, 0.2)):
            self.assert_bounded_success(mesh, box, 1e-5)

    def test_outward_operations_enclose_exact_binary_rational_arithmetic(self):
        from fractions import Fraction as F
        values = [0.0, -0.0, 0.1, -0.3, 1.0, math.nextafter(1, 2),
                  1e-200, -1e-200, 1e100, -1e100,
                  float.fromhex('0x0.0000000000001p-1022')]
        for a in values:
            for b in values:
                operations = [(verification._I(a) + b, F(a) + F(b)),
                              (verification._I(a) * b, F(a) * F(b))]
                if b:
                    operations.append((verification._I(a) / b, F(a) / F(b)))
                for interval, exact in operations:
                    if math.isfinite(interval.lo):
                        self.assertLessEqual(F(interval.lo), exact)
                    if math.isfinite(interval.hi):
                        self.assertGreaterEqual(F(interval.hi), exact)
        for coordinates in ((0, 0, 0), (1, 1, 1), (1e-200, -1e-200, 1e-200),
                            (0.1, -0.3, math.nextafter(1, 2))):
            upper = verification._norm_upper(coordinates)
            self.assertGreaterEqual(F(upper) ** 2, sum((F(x) ** 2 for x in coordinates), F(0)))

    def test_trigonometric_enclosures_include_independent_libm_values(self):
        # This regression checks the implemented polynomial/remainder and
        # range reduction across quadrants.  The enclosure's justification
        # is the Taylor inequality, rather than assuming libm is exact.
        for t in np.linspace(-100, 100, 129):
            s, c = verification._sincos(float(t))
            self.assertLessEqual(s.lo, math.sin(t))
            self.assertGreaterEqual(s.hi, math.sin(t))
            self.assertLessEqual(c.lo, math.cos(t))
            self.assertGreaterEqual(c.hi, math.cos(t))


if __name__ == '__main__':
    unittest.main()
