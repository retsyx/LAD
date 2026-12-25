"""A face's surface and outline, for whole arrays of points at once.

A chart triangle is a triangle of surface parameters whose corners stand for
three points of the source mesh. Between them the surface departs from the flat
source triangle by at most the largest corner distance plus the surface's
departure from its own chords, so one bound covers both triangles entirely.

Projections, distances to trims and the places chosen for the corners are
rounded guesses. Every bound and every containment is proven afterwards for the
parameters actually used, which are exact numbers however they were chosen.
"""
from __future__ import annotations

import math

import numpy as np

from mesh_intervals import Intervals, Outline, boundary, intervals, norm_upper, sincos, up, upper

_BLOCK = 16384
# How far corners move across a trim, as fractions of the allowance.
CLEARANCES = (1e-7, 1e-3, .03, .1, .25, .5, .75)
_TURN = 2 * math.pi


def _constant(value):
    return Intervals(value.lo, None if value.lo == value.hi else value.hi)


class Triangles:
    """Chart triangles: parameters of each corner, and what each one stands for.

    Triangles from `real` on only close the gaps at a pole. They stand for a
    side of their owner, which is as much part of the source as its interior.
    """

    def __init__(self, uv, vertex, corners, owner, real):
        self.uv, self.vertex, self.corners, self.owner, self.real = uv, vertex, corners, owner, real


class Surface:
    """The unbounded surface of a face, whose outline need not be known yet."""

    def __init__(self, face):
        self.face, self.kind, self.spline = face, face.kind, face.spline
        self.center = [_constant(value) for value in face.c]
        self.axes = [[_constant(value) for value in axis] for axis in (face.x, face.y, face.z)]
        self.sa, self.ca = _constant(face.sa), _constant(face.ca)

    def evaluate(self, uv):
        """Enclose the surface at the exact parameters uv (n,2)."""
        u, v = uv[:, 0], uv[:, 1]
        if self.spline is not None:
            return self.spline.evaluate_many(u, v)
        if self.kind == "plane":
            along = (Intervals(u), Intervals(v))
        else:
            su, cu = sincos(u)
            if self.kind == "cylinder":
                along = (cu * self.face.r, su * self.face.r, Intervals(v))
            elif self.kind == "cone":
                radius = self.face.r + Intervals(v) * self.sa
                along = (cu * radius, su * radius, Intervals(v) * self.ca)
            else:
                sv, cv = sincos(v)
                radius = cv * self.face.r
                if self.kind == "torus":
                    radius = radius + self.face.major
                along = (cu * radius, su * radius, sv * self.face.r)
        result = []
        for i in range(3):
            total = along[0] * self.axes[0][i]
            for value, axis in zip(along[1:], self.axes[1:]):
                total = total + value * axis[i]
            result.append(self.center[i] + total)
        return result


class Chart(Surface):
    def __init__(self, face, box, working, clock):
        super().__init__(face)
        self.box, self.working, self.clock = box, working, clock
        self.outline = face.outline
        ends = np.asarray([capsule[:2] for capsule in face.capsules], dtype=np.float64)
        aligned = (ends[:, 0] == self.outline.a).all(axis=1) & (ends[:, 1] == self.outline.b).all(axis=1)
        reversed_ = (ends[:, 0] == self.outline.b).all(axis=1) & (ends[:, 1] == self.outline.a).all(axis=1)
        if not (aligned | reversed_).all():
            raise ArithmeticError("Trim outline and enclosures disagree")
        self.metric = face.metric
        self.periodic = (self.kind in ("cylinder", "cone", "sphere", "torus"), self.kind == "torus")
        # Which side of a trim is inside, for moving points across it.
        sense = 1 if self.outline.winding(np.asarray([face.seed]))[0] > 0 else -1
        start, end = self.outline.a * self.metric, self.outline.b * self.metric
        edge = end - start
        length = np.hypot(edge[:, 0], edge[:, 1])
        # The gaps closed between trims have no direction of their own.
        length[length <= max(1e-9 * working, 1024 * np.finfo(float).eps * np.abs(start).max())] = 0
        with np.errstate(invalid="ignore", divide="ignore"):
            self.outward = sense * np.column_stack((edge[:, 1], -edge[:, 0])) / length[:, None]
        self.start, self.length = start, length

    # Proven values

    def curvature(self, low, high):
        """Bound how far the surface departs from its chords in rectangles low-high (n,2).

        Taylor's theorem about a triangle's barycentric mean; Popoviciu bounds
        the variance of a coordinate by a quarter of its squared range.
        """
        if self.kind == "plane":
            return np.where(np.isfinite(low).all(axis=1) & np.isfinite(high).all(axis=1), 0.0, np.inf)
        if self.spline is not None:
            uu, uv, vv = map(Intervals, self.spline.derivative_bounds(low, high, 2 * self.working / self.metric)[2:])
        else:
            r, flat, space = intervals(self.face.r), _constant(self.face.flat), _constant(self.face.space)
            uv = vv = Intervals(0.0)
            if self.kind == "cylinder":
                uu = r * flat
            elif self.kind == "cone":
                radius = r + Intervals(low[:, 1], high[:, 1]) * self.sa
                uu, uv = Intervals(radius.magnitude()) * flat, Intervals(self.sa.magnitude()) * flat
            elif self.kind == "sphere":
                middle = low[:, 1] * 0.5 + high[:, 1] * 0.5
                reach = up(np.maximum(up(np.abs(high[:, 1] - middle)), up(np.abs(low[:, 1] - middle))))
                # A cosine changes no faster than its argument.
                uu = r * flat * Intervals(np.minimum(1.0, up(sincos(middle)[1].magnitude() + reach)))
                uv, vv = r * flat, r * space
            else:
                uu, uv, vv = (self.face.major + r) * flat, r * flat, r * space
        du, dv = Intervals(high[:, 0]) - low[:, 0], Intervals(high[:, 1]) - low[:, 1]
        total = uu * du.square() / 8 + uv * du * dv / 4 + vv * dv.square() / 8
        return upper(np.maximum(total.hi, 0))

    def slip(self, corners, halvings):
        """Bound how far rounding moves points while triangles of parameters (n,3,2)
        of an analytic surface are halved again and again: the parameters, and
        the surface over them.

        The middle of a side is rounded, so two halves may miss points of the
        whole. Each lies no farther from one of them than the middle has moved.
        """
        low, high = corners.min(axis=(0, 1)), corners.max(axis=(0, 1))
        moved = up(halvings * np.spacing(np.maximum(np.abs(low), np.abs(high))))
        # The first derivatives of all but a cone are bounded everywhere alike.
        across = self.face.lu
        if self.kind == "cone":
            across = (float((self.face.r + Intervals(low[1], high[1]) * self.sa).magnitude()) * self.face.flat).hi
        return norm_upper(moved), (Intervals(moved[0]) * across + Intervals(moved[1]) * self.face.lv).hi

    def distances(self, points, triangles, index, uv):
        """Upper bounds of the distance between the flat source triangles of the
        chart triangles `index` and the surface over them, in either direction,
        with their corners at uv."""
        used = np.zeros(len(uv), dtype=bool)
        used[triangles.corners[index]] = True
        used = np.flatnonzero(used)
        corner = np.full(len(uv), np.inf)
        for first in range(0, len(used), _BLOCK):
            self.clock()
            block = used[first:first + _BLOCK]
            place = [axis[triangles.vertex[block]] for axis in points]
            corner[block] = upper(norm_upper([a - b for a, b in zip(place, self.evaluate(uv[block]))]))
        result = np.empty(len(index))
        for first in range(0, len(result), _BLOCK):
            self.clock()
            corners = triangles.corners[index[first:first + _BLOCK]]
            hull = uv[corners]
            result[first:first + _BLOCK] = up(corner[corners].max(axis=1) +
                                              self.curvature(hull.min(axis=1), hull.max(axis=1)))
        return upper(result)

    def covers(self, walks, uv):
        """Whether closed walks over parameters uv surround the whole face.

        Every point has some number of chart triangles over it, odd wherever
        their joint boundary winds around it oddly. That boundary meets neither
        the trims' enclosures nor, being outside at one point of each edge, the
        face. The winding is therefore the same throughout each part of the
        face as on its trims, where it is odd: every point is covered.
        """
        if not walks:
            return False
        around = Outline([uv[walk] for walk in walks])
        segments = np.stack((around.a, around.b), axis=1)
        return bool(not self.outline.touches(segments).any() and
                    (self.outline.winding(around.a) == 0).all() and
                    (around.winding(self.outline.a) % 2 == 1).all())

    def bound_source(self, points, triangles, count):
        """Upper bounds of the distance from each of `count` flat source triangles
        to the face, infinite where none of its chart triangles lies on it."""
        best = np.full(count, np.inf)
        index = np.arange(triangles.real)
        trims = self.trims_near(triangles.uv, self.working)
        for fraction in CLEARANCES:
            if not len(index):
                break
            uv = self.move(triangles.uv, trims, self.clearance(fraction), -1)
            bounds = self.distances(points, triangles, index, uv)
            close = bounds <= self.working
            index, bounds = index[close], bounds[close]
            on = self.outline.inside(uv[triangles.corners[index]])
            np.minimum.at(best, triangles.owner[index[on]], bounds[on])
            index = index[~on]
        return best

    def witnesses(self, points):
        """A parameter pair near each point, and whether it is proven to lie on the face."""
        uv, _ = self.project(points)
        for axis in (0, 1):
            if self.periodic[axis]:
                middle = self.face.bounds[2 * axis] * 0.5 + self.face.bounds[2 * axis + 1] * 0.5
                uv[:, axis] += _TURN * np.rint((middle - uv[:, axis]) / _TURN)
        proven = self.outline.inside(uv[:, None])
        for fraction in CLEARANCES[1:]:
            index = np.flatnonzero(~proven)
            if not len(index):
                break
            moved = self.move(uv[index], self.trims_near(uv[index], self.working), self.clearance(fraction), -1)
            on = self.outline.inside(moved[:, None])
            uv[index[on]] = moved[on]
            proven[index[on]] = True
        return uv, proven

    def nearest(self, points):
        """The same for points at any distance, at whose nearest trims it may take the place."""
        uv, proven = self.witnesses(points)
        index = np.flatnonzero(~proven)
        if len(index):
            beside, clearance = self.feet(uv[index])[2], self.clearance(1e-3)
            uv[index] = self.move(beside, self.trims_near(beside, 4 * clearance), clearance, -1)
            proven[index] = self.outline.inside(uv[index][:, None])
        return uv, proven

    # Rounded guesses

    def clearance(self, fraction):
        """A physical distance beyond a trim, never below what rounding blurs."""
        size = np.abs(self.outline.a * self.metric).max()
        return max(fraction * self.working, 4096 * np.finfo(float).eps * size)

    def facing(self, points, triangles):
        """Chart triangles that run along the surface, on the side most of them do."""
        nominal = np.stack([axis.lo for axis in points], axis=1)[triangles.vertex[triangles.corners[:triangles.real]]]
        across = np.cross(nominal[:, 1] - nominal[:, 0], nominal[:, 2] - nominal[:, 0])
        size = np.linalg.norm(across, axis=1)
        middle = triangles.uv[triangles.corners[:triangles.real]].mean(axis=1)
        along = (across * self.normals(middle)).sum(axis=1)
        side = 1 if along.sum() >= 0 else -1
        return np.concatenate((side * along > 0.2 * size, np.ones(len(triangles.corners) - triangles.real, dtype=bool)))

    def project(self, points):
        """Nearest parameters, one turn at most, and whether u is arbitrary there."""
        face = self.face
        local = (points - face.cn) @ face.inverse_frame.T
        if self.spline is not None:
            return self.spline.locate(points, 1e-3 * self.working), np.zeros(len(points), dtype=bool)
        if self.kind == "plane":
            return local[:, :2].copy(), np.zeros(len(points), dtype=bool)
        u = np.arctan2(local[:, 1], local[:, 0])
        radial = np.hypot(local[:, 0], local[:, 1])
        v = local[:, 2]
        if self.kind == "cone":
            v = v * face.ca.mid() + (radial - face.r) * face.sa.mid()
        elif self.kind == "sphere":
            v = np.arctan2(v, radial)
        elif self.kind == "torus":
            v = np.arctan2(v, radial - face.major)
        pole = radial <= 0.01 * self.working if self.kind in ("cone", "sphere") else np.zeros(len(points), dtype=bool)
        return np.column_stack((u, v)), pole

    def normals(self, uv):
        """Unit normals on one side of the surface throughout."""
        if self.spline is not None:
            return self.spline.normals(uv)
        x, y, z = self.face.frame
        if self.kind == "plane":
            return np.broadcast_to(z, (len(uv), 3))
        radial = np.cos(uv[:, :1]) * x + np.sin(uv[:, :1]) * y
        if self.kind == "cylinder":
            return radial
        if self.kind == "cone":
            return radial * self.face.ca.mid() - z * self.face.sa.mid()
        return radial * np.cos(uv[:, 1:]) + z * np.sin(uv[:, 1:])

    def place(self, base, pole, corners):
        """Chart triangles over the face for triangles (n,3) of projected points.

        On a closed surface a triangle is repeated at every turn at which it
        meets the outline's parameter range, so that both sides of the seam are
        covered. Corners at a pole get their own middle direction.
        """
        number = np.arange(len(corners))
        if not any(self.periodic):
            return Triangles(base, np.arange(len(base)), corners, number, len(corners))
        turns = np.zeros((*corners.shape, 2), dtype=np.int64)
        values = base[corners]
        poles = pole[corners]
        first = np.argmin(poles, axis=1)
        for axis in (0, 1):
            if not self.periodic[axis]:
                continue
            reference = values[number, first, axis]
            turns[..., axis] = np.rint((reference[:, None] - values[..., axis]) / _TURN)
            values[..., axis] += _TURN * turns[..., axis]
        ordinary = (~poles).sum(axis=1)
        middle = np.where(poles, 0, values[..., 0]).sum(axis=1) / np.maximum(ordinary, 1)
        values[..., 0] = np.where(poles, middle[:, None], values[..., 0])
        for axis in (0, 1):
            if not self.periodic[axis]:
                continue
            low, high = self.face.bounds[2 * axis:2 * axis + 2]
            margin = min(1.0, self.working / self.metric[axis])
            begin = np.ceil((low - margin - values[..., axis].max(axis=1)) / _TURN).astype(np.int64)
            count = np.maximum(np.floor((high + margin - values[..., axis].min(axis=1)) / _TURN).astype(np.int64) - begin + 1, 0)
            repeat = np.repeat(np.arange(len(number)), count)
            step = begin[repeat] + np.arange(len(repeat)) - np.repeat(np.cumsum(count) - count, count)
            number, values, turns, poles = number[repeat], values[repeat], turns[repeat], poles[repeat]
            values[..., axis] += _TURN * step[:, None]
            turns[..., axis] += step[:, None]
        corners = corners[number]
        # One parameter for every (point, turn), whichever triangle asks, so
        # that neighbouring triangles share their edge exactly.
        shift = turns - turns.min(axis=(0, 1)) if len(turns) else turns
        span = shift.max(axis=(0, 1)) + 1 if len(turns) else np.ones(2, dtype=np.int64)
        keys = (corners * span[0] + shift[..., 0]) * span[1] + shift[..., 1]
        ordinary = ~poles
        _, representative, inverse = np.unique(keys[ordinary], return_index=True, return_inverse=True)
        vertex = corners[ordinary][representative]
        uv = base[vertex] + np.where(self.periodic, _TURN * turns[ordinary][representative], 0.0)
        numbered = np.empty(corners.shape, dtype=np.int64)
        numbered[ordinary] = inverse
        numbered[poles] = len(uv) + np.arange(np.count_nonzero(poles))
        uv = np.concatenate((uv, values[poles]))
        vertex = np.concatenate((vertex, corners[poles]))
        single = np.flatnonzero(poles.sum(axis=1) == 1)
        if len(single):
            # Beside each side that ends at a pole, a chart triangle from the
            # middle direction to the side's own, where its neighbour's meets it.
            at = np.argmax(poles[single], axis=1)
            sides = [((at + step) % 3) for step in (1, 2)]
            pole_at = np.tile(numbered[single, at], 2)
            other = np.concatenate([numbered[single, side] for side in sides])
            ends, meeting = np.unique(np.column_stack((vertex[pole_at], other)), axis=0, return_inverse=True)
            fill = np.column_stack((pole_at, other, len(uv) + meeting.ravel()))
            # A pole has one height, whichever triangle reaches it.
            height = np.empty(len(ends))
            height[meeting.ravel()] = uv[pole_at, 1]
            uv = np.concatenate((uv, np.column_stack((uv[ends[:, 1], 0], height))))
            vertex = np.concatenate((vertex, ends[:, 0]))
            numbered = np.concatenate((numbered, fill))
            owner = np.concatenate((number, np.tile(number[single], 2)))
            return Triangles(uv, vertex, numbered, owner, len(number))
        return Triangles(uv, vertex, numbered, number, len(number))

    def steps(self, uv):
        """How far unit steps of the parameters lead at uv. The metric has their
        greatest lengths, which a surface may be far from, as a sphere near its poles."""
        lengths = np.tile(self.metric, (len(uv), 1))
        if self.spline is not None:
            lengths = np.stack([np.linalg.norm(tangent, axis=1) for tangent in self.spline.tangents(uv)], axis=1)
        elif self.kind == "cone":
            radius = np.abs(self.face.r + np.append(uv[:, 1], self.face.bounds[2:]) * self.face.sa.mid())
            lengths[:, 0] *= radius[:-2] / radius[-2:].max()
        elif self.kind == "sphere":
            lengths[:, 0] *= np.cos(uv[:, 1])
        elif self.kind == "torus":
            lengths[:, 0] *= (self.face.major + self.face.r * np.cos(uv[:, 1])) / (self.face.major + self.face.r)
        return np.clip(lengths, 1e-3 * self.metric, self.metric)

    def trims_near(self, uv, reach):
        """Rows (point, trim, distance) for trims within reach, by point."""
        found = []
        steps = self.steps(uv)
        for point, edge in self.outline.near(uv - reach / steps, uv + reach / steps):
            keep = self.length[edge] > 0
            point, edge = point[keep], edge[keep]
            offset = (uv[point] - self.outline.a[edge]) * steps[point]
            along = (self.outline.b[edge] - self.outline.a[edge]) * steps[point]
            t = np.clip((offset * along).sum(axis=1) / (along * along).sum(axis=1), 0, 1)
            offset -= t[:, None] * along
            distance = np.hypot(offset[:, 0], offset[:, 1])
            keep = distance <= reach
            found.append((point[keep], edge[keep], distance[keep]))
        point, edge, distance = (np.concatenate(part) for part in zip(*found)) if found else (
            np.empty(0, dtype=np.int64), np.empty(0, dtype=np.int64), np.empty(0))
        order = np.argsort(point, kind="stable")
        return point[order], edge[order], distance[order]

    def move(self, uv, trims, clearance, side):
        """Bring points near a trim to at least `clearance` outside (side 1) or inside (-1)."""
        point, edge, distance = trims
        moved = uv.copy()
        if not len(point):
            return moved
        starts = np.flatnonzero(np.r_[True, point[1:] != point[:-1]])
        nearest = np.repeat(np.minimum.reduceat(distance, starts), np.diff(np.append(starts, len(point))))
        keep = distance <= nearest + 2 * clearance
        point, edge = point[keep], edge[keep]
        starts = np.flatnonzero(np.r_[True, point[1:] != point[:-1]])
        sizes = np.diff(np.append(starts, len(point)))
        places = uv[point[starts]] * self.metric
        normal, start = self.outward[edge], self.start[edge]
        width = self.outline.radius[edge] * np.hypot(normal[:, 0] * self.metric[0], normal[:, 1] * self.metric[1])
        target = clearance + width + 16 * np.finfo(float).eps * (np.abs(start).max(axis=1) + np.abs(places).max())
        before = np.full(len(starts), -1)
        for _ in range(8):
            height = ((np.repeat(places, sizes, axis=0) - start) * normal).sum(axis=1)
            lack = target - side * height
            worst = np.maximum.reduceat(lack, starts)
            wanting = worst > 1e-3 * clearance
            if not wanting.any():
                break
            choice = np.flatnonzero((lack == np.repeat(worst, sizes)) & np.repeat(wanting, sizes))
            row = np.repeat(np.arange(len(starts)), sizes)[choice]
            row, unique = np.unique(row, return_index=True)
            choice, last = choice[unique], before[row]
            step = side * worst[row, None] * normal[choice]
            # Across the second side of a corner, a step away from it would lead
            # back over the first. The sharper the corner, the more such steps
            # it would take to reach where both are far enough.
            turn = np.where(last >= 0, normal[choice, 0] * normal[last, 1] - normal[choice, 1] * normal[last, 0], 0)
            other = side * lack[last] - (step * normal[last]).sum(axis=1)
            corner = (np.abs(turn) > 1e-6) & (side * other > 0)
            along = np.column_stack((-normal[choice, 1], normal[choice, 0])) * (other / np.where(corner, turn, 1))[:, None]
            corner &= np.abs(along).max(axis=1) <= 4 * self.working
            step[corner] += along[corner]
            places[row] += step
            before[row] = choice
        moved[point[starts]] = places / self.metric
        return moved

    def feet(self, places):
        """The trim nearest each place, how far along it that is, and the parameters there."""
        a, edge = self.outline.a * self.metric, (self.outline.b - self.outline.a) * self.metric
        extent = np.maximum(self.length, 1e-300)
        trim, along = np.empty(len(places), dtype=np.int64), np.empty(len(places))
        step = max(1, 1_000_000 // len(a))
        for first in range(0, len(places), step):
            offset = (places[first:first + step] * self.metric)[:, None] - a
            t = np.clip((offset * edge).sum(axis=2) / (extent * extent), 0, 1)
            offset -= t[..., None] * edge
            near = np.argmin(np.where(self.length > 0, (offset * offset).sum(axis=2), np.inf), axis=1)
            trim[first:first + step], along[first:first + step] = near, t[np.arange(len(near)), near]
        return trim, along, self.outline.a[trim] + along[:, None] * (self.outline.b - self.outline.a)[trim]

    def around(self, places, start, end):
        """Paths just beyond the trims, for sides start-end of closed walks over places.

        Returns the parameters there, and for each side the numbers of those
        from the one nearest its start to the one nearest its end, past the
        corners of the outline between the two.
        """
        trim, along, beside = self.feet(places)
        beside = np.concatenate((beside, self.outline.a))
        clearance = self.clearance(1e-3)
        beyond = self.move(beside, self.trims_near(beside, 4 * clearance), clearance, 1)
        # Each loop's trims are numbered in a row, so distances along it add up.
        sizes = np.array([len(loop) - 1 for loop in self.face.loops])
        loop = np.repeat(np.arange(len(sizes)), sizes)
        origin = (np.cumsum(sizes) - sizes)[loop[trim]]
        sums = np.concatenate(([0], np.cumsum(self.length)))
        position = sums[trim] - sums[origin] + along * self.length[trim]
        around = np.bincount(loop, self.length)[loop[trim]]
        paths = []
        for i, j in zip(start.tolist(), end.tolist()):
            between = np.empty(0, dtype=np.int64)
            if loop[trim[i]] == loop[trim[j]]:
                count = sizes[loop[trim[i]]]
                ahead, back = (trim[j] - trim[i]) % count, (trim[i] - trim[j]) % count
                part = (position[j] - position[i]) % around[i] / around[i]
                # On either side of a corner, rounding tells nothing.
                forward = ahead <= back if min(part, 1 - part) < 1e-9 else part <= .5
                between = trim[i] + 1 + np.arange(ahead) if forward else trim[i] - np.arange(back)
                between = len(places) + origin[i] + (between - origin[i]) % count
            paths.append(np.concatenate(([i], between, [j])))
        return beyond, paths


def outline_of(corners):
    """The joint boundary of chart triangles as closed walks over their corners."""
    return boundary(np.concatenate((corners[:, :2], corners[:, 1:], corners[:, ::2])))
