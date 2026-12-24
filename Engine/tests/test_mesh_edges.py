"""Sharp edges decide whether a reconstruction has the features of its mesh."""
import hashlib
import math
from pathlib import Path
import sys
import unittest

import cadquery as cq
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import mesh_compare
from mesh_compare import compare
from worker import _shape_measurements

# The meshes below are written out from their own mathematics, not made from CAD.


def circle(radius, z, count, phase=0.):
    angles = phase + 2 * np.pi * np.arange(count) / count
    return [(radius * math.cos(a), radius * math.sin(a), z) for a in angles]


def sagitta(radius, count):
    """How far a chord of a circle drawn with `count` of them strays from it."""
    return radius * (1 - math.cos(math.pi / count))


def flipped(triangles):
    return [t[::-1] for t in triangles]


def cap(loop):
    return [(loop[0], loop[i], loop[i + 1]) for i in range(1, len(loop) - 1)]


def wall(lower, upper):
    """The outward side of a prism between two equal loops."""
    rows = zip(lower, lower[1:] + lower[:1], upper[1:] + upper[:1], upper)
    return [t for a, b, c, d in rows for t in ((a, b, c), (a, c, d))]


def ring(outer, inner):
    """The upward area between two loops around the origin."""
    def angle(p):
        return round(math.atan2(p[1], p[0]) % (2 * math.pi), 9)
    outer, inner = sorted(outer, key=angle), sorted(inner, key=angle)

    def at(loop, i):
        return angle(loop[i % len(loop)]) + 2 * math.pi * (i // len(loop))
    triangles, i, j = [], 0, 0
    while i < len(outer) or j < len(inner):
        if j >= len(inner) or i < len(outer) and at(outer, i) + at(outer, i + 1) <= at(inner, j) + at(inner, j + 1):
            triangles.append((outer[i % len(outer)], outer[(i + 1) % len(outer)], inner[j % len(inner)]))
            i += 1
        else:
            triangles.append((outer[i % len(outer)], inner[(j + 1) % len(inner)], inner[j % len(inner)]))
            j += 1
    return triangles


def square(z):
    return [(10, 8, z), (-10, 8, z), (-10, -8, z), (10, -8, z)]


def plate(profile, count):
    """A 20 x 16 x 5 plate with a hole whose (radius, z) profile runs upward."""
    loops = [circle(r, z, count) for r, z in profile]
    triangles = ring(square(5), loops[-1]) + flipped(ring(square(0), loops[0])) + wall(square(0), square(5))
    return triangles + [t for a, b in zip(loops, loops[1:]) for t in flipped(wall(a, b))]


def boss(radius, count, height=9):
    """The same plate with a round boss up to a height."""
    low, high = circle(radius, 5, count), circle(radius, height, count)
    return ring(square(5), low) + flipped(cap(square(0))) + wall(square(0), square(5)) + wall(low, high) + cap(high)


def lathe(profile, count):
    """A solid turned from (radius, z) points that run up its outside."""
    triangles = []
    for (r0, z0), (r1, z1) in zip(profile, profile[1:]):
        low, high = circle(r0, z0, count), circle(r1, z1, count)
        if r0 == 0:
            triangles += [(b, a, (0, 0, z0)) for a, b in zip(high, high[1:] + high[:1])]
        elif r1 == 0:
            triangles += [(a, b, (0, 0, z1)) for a, b in zip(low, low[1:] + low[:1])]
        else:
            triangles += wall(low, high)
    return triangles


def ball(radius, count, rows):
    inner = [(radius * math.sin(math.pi * i / rows), -radius * math.cos(math.pi * i / rows)) for i in range(1, rows)]
    return lathe([(0, -radius), *inner, (0, radius)], count)


def ring_torus(large, small, count, rows):
    loops = [circle(large + small * math.cos(2 * math.pi * i / rows), small * math.sin(2 * math.pi * i / rows), count) for i in range(rows)]
    return [t for a, b in zip(loops, loops[1:] + loops[:1]) for t in wall(a, b)]


def prism(points, height):
    """An extruded simple polygon, counterclockwise."""
    def cross(a, b, c):
        return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])
    left, ears = list(points), []
    while len(left) > 3:
        for i in range(len(left)):
            a, b, c = left[i - 1], left[i], left[(i + 1) % len(left)]
            inside = [p for p in left if p not in (a, b, c) and min(cross(a, b, p), cross(b, c, p), cross(c, a, p)) >= 0]
            if cross(a, b, c) > 0 and not inside:
                ears.append((a, b, c))
                left.pop(i)
                break
    ears.append(tuple(left))
    low, high = [(*p, 0) for p in points], [(*p, height) for p in points]
    return [tuple((*p, height) for p in t) for t in ears] + [tuple((*p, 0) for p in t[::-1]) for t in ears] + wall(low, high)


def refined(triangles, times):
    for _ in range(times):
        quarters = []
        for a, b, c in np.asarray(triangles, float):
            ab, bc, ca = (a + b) / 2, (b + c) / 2, (c + a) / 2
            quarters += [(a, ab, ca), (ab, b, bc), (ca, bc, c), (ab, bc, ca)]
        triangles = quarters
    return triangles


def cad_box(x, y, height):
    return cq.Solid.makeBox(2 * x, 2 * y, height, cq.Vector(-x, -y, 0))


def cad_turned(outline):
    return cq.Workplane("XZ").polyline(outline).close().revolve(360, (0, 0, 0), (0, 1, 0)).val()


def cad_plate(profile):
    turned = cq.Workplane("XZ").polyline([(0, profile[0][1]), *profile, (0, profile[-1][1])]).close().revolve(360, (0, 0, 0), (0, 1, 0))
    return cad_box(10, 8, 5).cut(turned.val())


def cad_boss(radius, height=9):
    return cad_box(10, 8, 5).fuse(cq.Solid.makeCylinder(radius, height - 1, cq.Vector(0, 0, 1))).clean()


def cad_prism(points, height):
    return cq.Workplane().polyline(points).close().extrude(height).val()


PLAIN, TURNED, FAR = None, ((1, 2, 3), 37., (31.7, -12.3, 55.1)), ((2, -1, .5), 101., (-412., 833., 97.))


def reference(triangles, allowance, pose=TURNED, scale=1., policy=None):
    """What a mesh file with 32-bit coordinates holds of the part, turned and shifted."""
    points = np.asarray(triangles, float).reshape(-1, 3) * scale
    if pose:
        axis, degrees, shift = np.array(pose[0]) / np.linalg.norm(pose[0]), math.radians(pose[1]), np.array(pose[2])
        points = (points * math.cos(degrees) + np.cross(axis, points) * math.sin(degrees)
                  + np.outer(points @ axis, axis) * (1 - math.cos(degrees)) + shift)
    points = points.astype(np.float32).astype(float)
    digest = hashlib.sha256(points.tobytes()).hexdigest()
    return {"id": "context-" + digest[:16], "source_hash": digest, "units": "mm", "vertices": points,
            "triangles": np.arange(len(points)).reshape(-1, 3), "max_deviation": allowance * scale, "measure_shape": _shape_measurements,
            "policy": {"reference_interpretation": {"material": "oriented_closed_boundary", "nesting": "single_component"},
                       "compare_policy": policy or {}}}


def placed(shape, pose=TURNED, scale=1.):
    shape = shape.scale(scale) if scale != 1 else shape
    return shape.rotate(cq.Vector(), cq.Vector(*pose[0]), pose[1]).translate(cq.Vector(*pose[2])) if pose else shape


def edges(triangles, shape, allowance, pose=TURNED, scale=1., policy=None, deadline=None):
    """The check of sharp edges alone."""
    context = reference(triangles, allowance, pose, scale, policy)
    _, source, _ = mesh_compare._original_analysis(context, mesh_compare._reference(context))
    return mesh_compare._protected_checks(source, placed(shape, pose, scale), context, deadline)


def final(triangles, shape, allowance, pose=TURNED, scale=1.):
    context = reference(triangles, allowance, pose, scale)
    return compare(context, {"id": "revision-1", "shape": placed(shape, pose, scale), "representation": {
        "status": "reconstructed_brep", "method": "typed_cad_construction", "source_hash": context["source_hash"],
        "operations": []}}, quality="final")


class SharpEdgeTests(unittest.TestCase):
    def assertAccepted(self, *arguments, **values):
        result = final(*arguments, **values)
        self.assertEqual(result["acceptance"], "pass", [row for row in result["validity_checks"] if row["status"] != "pass"] or result["geometry"])

    def assertRefused(self, *arguments, **values):
        """The edges alone refuse it, whatever the distances say."""
        check = edges(*arguments, **values)
        self.assertEqual(check["status"], "fail", check)
        self.assertTrue(check["reason"])
        return check

    # Results that are right

    def test_exact_round_holes_and_bosses_pass_however_coarse_the_mesh(self):
        for count in (6, 8, 12, 48):
            for radius, pose, scale in ((3, TURNED, 1), (3, FAR, 1), (.1, PLAIN, 1), (3, TURNED, .01), (3, TURNED, 200)):
                with self.subTest(count=count, radius=radius, scale=scale, shift=pose and pose[2]):
                    self.assertAccepted(plate([(radius, 0), (radius, 5)], count), cad_plate([(radius, 0), (radius, 5)]),
                                        1.3 * sagitta(radius, count), pose, scale)
            with self.subTest(boss=count):
                self.assertAccepted(boss(3, count), cad_boss(3), 1.3 * sagitta(3, count))

    def test_exact_thin_discs_and_washers_pass_however_coarse_the_mesh(self):
        """The middle of a facet is nearer to the ends of the disc than to its round side."""
        for count in (6, 12, 24):
            error = sagitta(5, count)
            for height in (.3 * error, 1.5 * error):
                low, high, inner, top = circle(5, 0, count), circle(5, height, count), circle(2, 0, count), circle(2, height, count)
                disc = cap(high) + flipped(cap(low)) + wall(low, high)
                washer = ring(high, top) + flipped(ring(low, inner)) + wall(low, high) + flipped(wall(inner, top))
                with self.subTest(count=count, height=height):
                    self.assertAccepted(disc, cq.Solid.makeCylinder(5, height), 1.2 * error)
                    self.assertAccepted(refined(disc, 2), cq.Solid.makeCylinder(5 + .7 * error, height), 1.9 * error)
                    self.assertAccepted(washer, cq.Workplane().circle(5).circle(2).extrude(height).val(), 1.2 * error)

    def test_exact_balls_cones_and_rings_pass_however_coarse_the_mesh(self):
        for count, rows in ((8, 4), (12, 6)):
            error = sagitta(5, rows) + sagitta(5, count)
            self.assertAccepted(ball(5, count, rows), cq.Workplane().sphere(5).val(), error)
            self.assertAccepted(ring_torus(6, 2, count, rows), cq.Solid.makeTorus(6, 2), 1.3 * (sagitta(8, count) + sagitta(2, rows)))
        for count in (6, 12):
            self.assertAccepted(lathe([(0, 0), (4, 0), (0, 6)], count), cq.Solid.makeCone(4, 0, 6), 1.3 * sagitta(4, count))
            self.assertAccepted(lathe([(0, 0), (4, 0), (2, 6), (0, 6)], count), cq.Solid.makeCone(4, 2, 6), 1.3 * sagitta(4, count))

    def test_a_coarse_hole_with_a_chamfered_rim_passes_and_keeps_its_chamfer(self):
        rim = [(3, 0), (3, 4), (4, 5)]
        for count in (6, 8, 24):
            with self.subTest(count=count):
                self.assertAccepted(plate(rim, count), cad_plate(rim), 1.3 * sagitta(4, count))
                self.assertRefused(plate(rim, count), cad_plate([(3, 0), (3, 5)]), 1.3 * sagitta(4, count))
                small = [(3, 0), (3, 4.9), (3.1, 5)]
                self.assertRefused(plate(small, count), cad_plate([(3, 0), (3, 5)]), max(.15, 1.3 * sagitta(4, count)))

    def test_a_circle_of_several_arcs_is_one_circle(self):
        for arcs in (2, 3, 7):
            for count in (6, 10, 24):
                allowance = 2.5 * sagitta(3, count)
                radius, stops = 3 - .9 * allowance, .3 + np.pi * np.arange(2 * arcs + 1) / arcs
                points = [(radius * math.cos(a), radius * math.sin(a)) for a in stops]
                outline = cq.Workplane().moveTo(*points[0])
                for middle, end in zip(points[1::2], points[2::2]):
                    outline = outline.threePointArc(middle, end)
                with self.subTest(arcs=arcs, count=count):
                    check = edges(plate([(3, 0), (3, 5)], count), cad_box(10, 8, 5).cut(outline.close().extrude(5).val()), allowance)
                    self.assertEqual(check["status"], "pass", check.get("reason"))

    def test_thin_triangles_and_seams_of_turned_parts_are_followed(self):
        """Meshes of the kind that exporters write, with their own slivers."""
        outline = [(5, 0), (15, 0), (12, 10), (8, 14), (8, 25), (5, 25)]
        turned = cq.Workplane("XZ").polyline(outline).close().revolve(360).edges("%CIRCLE").fillet(.8).val()
        halved = cq.Workplane("XZ").polyline([(0, 0), (8, 0), (0, 12)]).close().revolve(180).val()
        tee = cq.Workplane().circle(10).extrude(40, both=True).union(cq.Workplane("XZ").circle(9.7).extrude(40)).val()
        for name, shape, chord, angle, allowance in (("filleted", turned, .6, .9, .43), ("halved cone", halved, .1, .5, .15), ("tee", tee, .1, .5, .15)):
            points, triangles = shape.copy(mesh=False).tessellate(chord, angle)
            with self.subTest(name):
                check = edges(np.array([p.toTuple() for p in points])[np.array(triangles)], shape, allowance)
                self.assertEqual(check["status"], "pass", check.get("reason"))

    # The allowance

    def test_a_hole_may_differ_by_the_allowance_and_no_more(self):
        for count in (6, 12, 24):
            allowance = 2.5 * sagitta(3, count)
            mesh = plate([(3, 0), (3, 5)], count)
            for share, accepted in ((.95, True), (1.1, False)):
                radius = 3 - share * allowance
                with self.subTest(count=count, share=share):
                    result = final(mesh, cad_plate([(radius, 0), (radius, 5)]), allowance)
                    self.assertEqual(result["acceptance"] == "pass", accepted, result["validity_checks"])

    def test_the_verdict_does_not_depend_on_how_finely_the_mesh_is_divided(self):
        for times in (0, 2, 4):
            mesh = refined(wall(square(0), square(5)) + cap(square(5)) + flipped(cap(square(0))), times)
            with self.subTest(times=times):
                self.assertAccepted(mesh, cad_box(10.03, 8.03, 5), .05)
                self.assertRefused(mesh, cad_box(10.06, 8, 5), .05)
        for count in (24, 96, 384):
            mesh = plate([(3, 0), (3, 5)], count)
            with self.subTest(count=count):
                self.assertEqual(edges(mesh, cad_plate([(2.955, 0), (2.955, 5)]), .05)["status"], "pass")
                self.assertRefused(mesh, cad_plate([(2.945, 0), (2.945, 5)]), .05)
        for times in (0, 1, 3):
            mesh, error = refined(plate([(3, 0), (3, 5)], 6), times), sagitta(3, 6)
            for radius, allowance, status in ((3, 1.2, "pass"), (3 - 1.9 * error, 2, "pass"), (3 - 2.1 * error, 2, "fail")):
                with self.subTest(coarse=times, radius=radius):
                    self.assertEqual(edges(mesh, cad_plate([(radius, 0), (radius, 5)]), allowance * error)["status"], status)

    def test_a_hexagonal_pocket_is_round_only_within_the_allowance(self):
        mesh, error = plate([(5, 0), (5, 5)], 6), sagitta(5, 6)
        pocket = cq.Workplane().polygon(6, 10).extrude(5).val()
        self.assertAccepted(mesh, cad_box(10, 8, 5).cut(pocket), .05)
        for share, accepted in ((.5, False), (.95, False), (1.1, True)):
            with self.subTest(share=share):
                result = final(mesh, cad_plate([(5, 0), (5, 5)]), share * error)
                self.assertEqual(result["acceptance"] == "pass", accepted)

    def test_an_edge_that_moved_farther_than_its_faces_stays_undecided(self):
        slope = math.tan(math.radians(35))
        mesh = prism([(-5, 0), (5, 0), (5, 3 - 4 * slope), (1, 3), (-5, 3)], 8)
        moved = [(-5, 0), (5, 0), (5, 3 - 4 * slope + .03), (1.08, 3), (-5, 3)]  # The slope moves by .025 to .046.
        check = edges(mesh, cad_prism(moved, 8), .05)
        self.assertEqual(check["status"], "inconclusive", check)
        self.assertAlmostEqual(check["displaced_features"][0]["distance"], .08, delta=.002)
        self.assertLess(check["displaced_features"][0]["face_distance"], .05)

    def test_a_part_of_an_edge_that_moved_farther_than_its_faces_stays_undecided(self):
        mesh = flipped(cap(square(0))) + cap(square(5)) + wall(square(0), square(5))
        for depth, status in ((.03, "pass"), (.045, "inconclusive")):
            # Two faces sink over 4 mm, and the edge between them by 1.41 times as much.
            sides = [[(-10, low), (-5, low), (-2, low + depth), (2, low + depth), (5, low), (10, low), (10, high), (-10, high)]
                     for low, high in ((-8, 8), (0, 5))]
            dented = cad_prism(sides[0], 5).intersect(cq.Workplane("XZ", (0, 8, 0)).polyline(sides[1]).close().extrude(16).val())
            check = edges(mesh, dented, .05)
            self.assertEqual(check["status"], status, check)
            if status == "inconclusive":
                self.assertAlmostEqual(check["displaced_features"][0]["distance"], depth * math.sqrt(2), delta=1e-4)

    # Results that lack an edge, or have one too many

    def test_an_edge_that_the_result_rounds_or_cuts_is_missing(self):
        body = cad_box(10, 8, 5)
        for times in (0, 3):
            mesh = refined(wall(square(0), square(5)) + cap(square(5)) + flipped(cap(square(0))), times)
            for name, shape in (("one rounded", cq.Workplane(body).edges(">X and >Y").fillet(.1).val()),
                                ("all rounded", cq.Workplane(body).edges().fillet(.08).val()),
                                ("chamfered", cq.Workplane(body).edges(">X and >Y").chamfer(.05).val())):
                for pose in (TURNED, FAR):
                    with self.subTest(name, times=times, shift=pose[2]):
                        self.assertRefused(mesh, shape, .05, pose)

    def test_a_rounded_rim_is_missing_on_coarse_round_parts_too(self):
        for count in (6, 12, 24):
            for radius in (.1, .5):
                shape = cq.Workplane(cad_boss(3)).faces(">Z").edges().fillet(radius).val()
                with self.subTest(count=count, radius=radius):
                    self.assertRefused(boss(3, count), shape, max(1.1 * sagitta(3, count), .42 * radius))
        for width, radius, allowance in ((.5, .1, .05), (.3, .11, .05), (2., .7, .3)):
            outline = [(-5, 0), (5, 0), (5, 2), (width / 2, 2), (width / 2, 5), (-width / 2, 5), (-width / 2, 2), (-5, 2)]
            rib = cad_prism(outline, 10)
            with self.subTest(width=width, radius=radius):
                self.assertEqual(edges(prism(outline, 10), rib, allowance)["status"], "pass")
                rounded = cq.Workplane(rib).edges(cq.selectors.BoxSelector((-width, 4.9, -1), (width, 5.1, 11))).edges("|Z").fillet(radius).val()
                self.assertRefused(prism(outline, 10), rounded, allowance)

    def test_small_features_of_the_mesh_may_not_be_left_out(self):
        rise = .1 * math.tan(math.radians(20))
        for name, outline in (("chamfer", [(10, -8), (10, 7.95), (9.95, 8), (-10, 8), (-10, -8)]),
                              ("step", [(10, -8), (10, 8), (0, 8), (0, 7.96), (-10, 7.96), (-10, -8)]),
                              ("ridge", [(10, -8), (10, 8), (.1, 8), (0, 8 + rise), (-.1, 8), (-10, 8), (-10, -8)])):
            for pose, scale in ((TURNED, 1), (FAR, 1), (PLAIN, .01), (TURNED, 200)):
                with self.subTest(name, scale=scale, shift=pose and pose[2]):
                    self.assertRefused(prism(outline, 5), cad_box(10, 8, 5), .05, pose, scale)
                    self.assertEqual(edges(prism(outline, 5), cad_prism(outline, 5), .05, pose, scale)["status"], "pass")

    def test_small_features_that_only_the_result_has_are_extra(self):
        body = cad_box(10, 8, 5)
        for times in (0, 3, 4):
            mesh = refined(wall(square(0), square(5)) + cap(square(5)) + flipped(cap(square(0))), times)
            for name, shape in (("step", body.cut(cq.Solid.makeBox(20, 20, 1, cq.Vector(3, -10, 4.96)))),
                                ("groove", body.cut(cq.Solid.makeBox(.04, 20, 1, cq.Vector(0, -10, 4.96)))),
                                ("rib", body.fuse(cq.Solid.makeBox(.04, 16, .04, cq.Vector(0, -8, 5))))):
                with self.subTest(name, times=times):
                    self.assertRefused(mesh, shape, .05)

    def assertFeatureCounts(self, mesh, with_it, without, allowance, pose):
        """The mesh has a feature: the CAD must have it too, wherever the part lies."""
        self.assertRefused(mesh, without, allowance, pose)
        if with_it is not None:
            check = edges(mesh, with_it, allowance, pose)
            self.assertEqual(check["status"], "pass", check.get("reason"))

    def test_a_shallow_ring_around_a_round_part_may_not_be_left_out(self):
        """The wall of a ring is a flat area as wide as the part, but only as deep as the ring."""
        def slope(z):
            return 6 - .3 * z
        for count in (12, 48, 160):
            allowance = max(.05, 1.3 * sagitta(6, count))
            for share in (.35, .8):
                deep = share * allowance
                for name, outline, plain in (
                        ("step", [(6, 0), (6, 5), (6 - deep, 5), (6 - deep, 12)], cq.Solid.makeCylinder(6, 12)),
                        ("groove", [(6, 0), (6, 5), (6 - deep, 5), (6 - deep, 5.05), (6, 5.05), (6, 12)], cq.Solid.makeCylinder(6, 12)),
                        ("wide groove", [(6, 0), (6, 5), (6 - deep, 5), (6 - deep, 7), (6, 7), (6, 12)], cq.Solid.makeCylinder(6, 12)),
                        ("rib", [(6, 0), (6, 5), (6 + deep, 5), (6 + deep, 5.05), (6, 5.05), (6, 12)], cq.Solid.makeCylinder(6, 12)),
                        ("groove on a cone", [(6, 0), (slope(5), 5), (slope(5) - deep, 5), (slope(6) - deep, 6), (slope(6), 6), (slope(10), 10)],
                         cq.Solid.makeCone(6, 3, 10)),
                        ("step on a cone", [(6, 0), (slope(5), 5), (slope(5) - deep, 5), (slope(10) - deep, 10)], cq.Solid.makeCone(6, 3, 10))):
                    outline = [(0, 0), *outline, (0, outline[-1][1])]
                    with self.subTest(name, count=count, share=share):
                        # A rib much thinner than the mesh is exact is refused even where the CAD has it.
                        self.assertFeatureCounts(lathe(outline, count), None if name == "rib" and count == 12 else cad_turned(outline),
                                                 plain, allowance, TURNED if share < .5 else FAR)

    def test_a_shallow_ring_in_a_hole_may_not_be_left_out(self):
        for count in (12, 48):
            allowance = max(.05, 1.3 * sagitta(3, count))
            deep = .8 * allowance
            for name, rim in (("step", [(3, 0), (3, 3), (3 + deep, 3), (3 + deep, 5)]),
                              ("groove", [(3, 0), (3, 2), (3 + deep, 2), (3 + deep, 3), (3, 3), (3, 5)]),
                              ("rib", [(3, 0), (3, 2), (3 - deep, 2), (3 - deep, 2.05), (3, 2.05), (3, 5)])):
                with self.subTest(name, count=count):
                    self.assertFeatureCounts(plate(rim, count), cad_plate(rim), cad_plate([(3, 0), (3, 5)]), allowance, TURNED)

    def test_a_shallow_ring_around_a_ball_or_a_torus_may_not_be_left_out(self):
        for rows in (12, 36):
            allowance = 1.3 * (sagitta(6, 2 * rows) + sagitta(6, rows))
            deep = .8 * allowance
            quarter = [(6 * math.cos(a), 6 * math.sin(a)) for a in np.linspace(0, math.pi / 2, rows // 2 + 1)[1:-1]]
            low = [(r, -z) for r, z in quarter[::-1]]
            for name, belt in (("belt", [(6, -.2), (6 + deep, -.2), (6 + deep, .2), (6, .2)]), ("groove", [(6, -.2), (6 - deep, -.2), (6 - deep, .2), (6, .2)])):
                with self.subTest(name, rows=rows):
                    self.assertRefused(lathe([(0, -6), *low, *belt, *quarter, (0, 6)], 2 * rows), cq.Workplane().sphere(6).val(), allowance)
            tube = [(8 + 2 * math.cos(a), 2 * math.sin(a)) for a in np.linspace(0, 2 * math.pi, rows + 1)[1:-1]]
            allowance = 1.3 * (sagitta(10, 4 * rows) + sagitta(2, rows))
            deep = .8 * allowance
            section = [*tube, (10, -.1), (10 + deep, -.1), (10 + deep, .1), (10, .1)]
            loops = [circle(r, z, 4 * rows) for r, z in section]
            with self.subTest("torus", rows=rows):
                self.assertRefused([t for a, b in zip(loops, loops[1:] + loops[:1]) for t in wall(a, b)], cq.Solid.makeTorus(8, 2), allowance)

    def test_a_tilted_ring_and_a_part_of_a_ring_may_not_be_left_out(self):
        for count in (12, 48, 160):
            allowance = max(.05, 1.3 * sagitta(6, count))
            deep = .8 * allowance

            def tilted(radius, z):
                return [(x, y, z + .4 * y) for x, y, _ in circle(radius, 0, count)]
            loops = [circle(6, 0, count), tilted(6, 5), tilted(6 - deep, 5), tilted(6 - deep, 5.3), tilted(6, 5.3), circle(6, 12, count)]
            mesh = cap(loops[-1]) + flipped(cap(loops[0])) + [t for a, b in zip(loops, loops[1:]) for t in wall(a, b)]
            with self.subTest("tilted", count=count):
                self.assertRefused(mesh, cq.Solid.makeCylinder(6, 12), allowance)
            for part in (count // 2, count // 4, 3 * count // 4):
                full, inner = circle(6, 0, count), circle(6 - deep, 0, count)
                cut = [*inner[:part + 1], *full[part:], full[0]]  # The section where a part of the rim is cut back.
                levels = [[(x, y, z) for x, y, _ in loop] for loop, z in ((full, 0), (full, 5), (cut, 5), (cut, 5.3), (full, 5.3), (full, 12))]

                def ledge(z):
                    a, b = [(x, y, z) for x, y, _ in full], [(x, y, z) for x, y, _ in inner]
                    return [t for i in range(part) for t in ((a[i], a[i + 1], b[i + 1]), (a[i], b[i + 1], b[i]))]
                mesh = (flipped(cap(levels[0])) + wall(levels[0], levels[1]) + ledge(5) + wall(levels[2], levels[3]) + flipped(ledge(5.3))
                        + wall(levels[4], levels[5]) + cap(levels[5]))
                with self.subTest("part", count=count, part=part):
                    self.assertRefused(mesh, cq.Solid.makeCylinder(6, 12), allowance)

    def test_two_thin_ribs_are_not_one(self):
        def ribs(*places):
            points = [(-5, 0), (5, 0), (5, 3)]
            for x in places:
                points += [(x + .006, 3), (x + .006, 3.04), (x - .006, 3.04), (x - .006, 3)]
            return points + [(-5, 3)]
        one, two = ribs(0), ribs(.012, -.012)
        self.assertRefused(prism(one, 8), cad_prism(two, 8), .05)
        self.assertRefused(prism(two, 8), cad_prism(one, 8), .05)
        self.assertEqual(edges(prism(two, 8), cad_prism(two, 8), .05)["status"], "pass")

    def test_a_polygon_is_neither_a_circle_nor_another_polygon(self):
        def polygon(count, phase=0.):
            return [p[:2] for p in circle(3, 0, count, phase)]
        self.assertRefused(prism(polygon(48), 5), cad_prism(polygon(12), 5), .15)
        self.assertRefused(prism(polygon(12), 5), cad_prism(polygon(12, math.pi / 12), 5), .15)

    def test_an_edge_between_the_chords_of_a_rounded_one_is_not_that_edge(self):
        """A fillet drawn with a few chords must not become the sharp corner."""
        for chords in (1, 2, 3):
            arc = [(3 + math.cos(a), 2 + math.sin(a)) for a in np.linspace(0, math.pi / 2, chords + 1)]
            mesh = prism([*arc, (-4, 3), (-4, -3), (4, -3)], 5)
            corner = cq.Workplane().box(8, 6, 5, centered=(True, True, False))
            with self.subTest(chords=chords):
                self.assertAccepted(mesh, corner.edges(">X and >Y").fillet(1).val(), 1.2 * sagitta(1, 4 * chords))
                self.assertRefused(mesh, corner.val(), .45)

    # Work that is not finished

    def test_an_exhausted_budget_or_time_decides_nothing_and_says_so(self):
        mesh, shape = plate([(3, 0), (3, 5)], 48), cad_plate([(3, 0), (3, 5)])
        check = edges(mesh, shape, .05, policy={"feature_pair_budget": 5})
        self.assertEqual(check["status"], "inconclusive")
        self.assertIn("feature_pair_budget", check["reason"])
        self.assertEqual(edges(mesh, shape, .05, deadline=0)["status"], "inconclusive")
        for degrees in (0, 180):
            with self.assertRaisesRegex(ValueError, "between 0 and 180"):
                edges(mesh, shape, .05, policy={"sharp_feature_degrees": degrees})

    def test_many_holes_fit_the_budget(self):
        """Edges far from each other cost nothing."""
        points = np.array([(x, y) for x in range(9) for y in range(9)]) * 25.
        mesh = [t for x, y in points for t in np.asarray(plate([(3, 0), (3, 5)], 24)) + (x, y, 0)]
        plates = cq.Compound.makeCompound([cad_plate([(3, 0), (3, 5)]).translate(cq.Vector(x, y, 0)) for x, y in points])
        check = edges(mesh, plates, .05, PLAIN, policy={"feature_pair_budget": 40_000})
        self.assertEqual(check["status"], "pass", check.get("reason"))


if __name__ == "__main__":
    unittest.main()
