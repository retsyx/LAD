"""The sharp edges of a reference mesh and of a CAD result, held against each other.

Distances between surfaces do not notice a small missing chamfer, an extra
groove or a rounded edge. The edges do, so each must have its counterpart:

- A sharp mesh edge lies along a CAD edge whose two faces point where the two
  facets do. Both its ends are within the allowed deviation of that edge.
- Or the CAD is smooth there and both facets are its chords: it turns from one
  to the other as much as they fold, and gradually instead of close to the edge.
  The mesh cannot tell such an edge from a coarsely drawn round surface. How far
  the CAD strays from the facets is left to the continuous comparison.
- A sharp CAD edge lies along mesh edges in the same way, no farther away than
  the allowed deviation, and is about as long.

A facet is a whole flat area, so how finely it is divided plays no part.
"""
from __future__ import annotations

import math

import numpy as np

# How far a CAD face may point away from its facet, and the fold between two
# faces differ, as a part of the larger fold. An edge between two chords of a
# round one has half its fold, and is not that edge.
_FACING, _TURNED = math.cos(math.pi / 8), .4
# Curves are followed at steps of this many radians, far below any allowance.
_STEP = .1
# The last digits of a coordinate, for its size, in files with 32-bit or 6-digit
# numbers. A facet needs a few times that width to have a direction.
_ROUNDING = 4e-6
# The greatest part of the turn between two facets that a round surface takes at
# their edge. An even bend takes none of it there, a rounded edge nearly all.
_ABRUPT = .8
# The least cosine between a facet and a CAD face that may be behind it.
_TOWARD = .1
# How much nearer to the CAD one end of the cut through a facet may be than the
# other, as a part of its length, when it is as good as parallel to it.
_LEVEL = .1
# How far a straight side may stray, for its length.
_STRAIGHT = 1e-3
_MAX_REPORTED = 200
_BLOCK = 1_000_000


class OutOfPairs(Exception):
    """The caller's budget of neighbouring edge pairs is used up."""


def _unit(vectors):
    length = np.linalg.norm(vectors, axis=-1, keepdims=True)
    return np.divide(vectors, length, out=np.zeros_like(vectors), where=length > 0)


def _dot(a, b):
    return np.einsum("...i,...i->...", a, b)


def _agree(a, b, c, d):
    """Whether faces pointing along c and d can be what facets along a and b show."""
    turned = np.linalg.norm((a - b) - (c - d), axis=-1)
    turn = np.maximum(np.linalg.norm(a - b, axis=-1), np.linalg.norm(c - d, axis=-1))
    return (_dot(a, c) >= _FACING) & (_dot(b, d) >= _FACING) & (turned <= _TURNED * turn)


class _Faces:
    """Where the CAD faces are near a point, and where they point."""

    def __init__(self, faces):
        from OCP.BRepGProp import BRepGProp_Face
        from OCP.Bnd import Bnd_Box
        from OCP.BRepBndLib import BRepBndLib
        self.faces, self.normals = faces, [BRepGProp_Face(face.wrapped) for face in faces]
        self.surfaces, self.trims, self.boxes = {}, {}, np.zeros((len(faces), 2, 3))
        for index, face in enumerate(faces):
            box = Bnd_Box()
            BRepBndLib.Add_s(face.wrapped, box, False)
            self.boxes[index] = np.reshape(box.Get(), (2, 3))

    def normal(self, index, u, v):
        """The outward unit normal, or zero where the surface has none."""
        from OCP.gp import gp_Pnt, gp_Vec
        point, normal = gp_Pnt(), gp_Vec()
        self.normals[index].Normal(u, v, point, normal)
        return _unit(np.array(normal.Coord()))

    def project(self, index, point):
        """The nearest point of a face's whole surface: place, normal and parameters."""
        from OCP.BRep import BRep_Tool
        from OCP.ShapeAnalysis import ShapeAnalysis_Surface
        from OCP.gp import gp_Pnt
        if index not in self.surfaces:
            self.surfaces[index] = ShapeAnalysis_Surface(BRep_Tool.Surface_s(self.faces[index].wrapped))
        surface = self.surfaces[index]
        uv = surface.ValueOfUV(gp_Pnt(*map(float, point)), 1e-7)
        return np.array(surface.Value(uv).Coord()), self.normal(index, uv.X(), uv.Y()), uv

    def foot(self, point, reach, toward=None):
        """The nearest point within reach on any face, with its normal; or None.

        `toward` leaves out faces that look elsewhere, such as the end of a
        thin disc beside a facet of its rim.
        """
        import cadquery as cq
        from OCP.BRepExtrema import BRepExtrema_DistShapeShape
        from OCP.BRepTopAdaptor import BRepTopAdaptor_FClass2d
        from OCP.TopAbs import TopAbs_OUT
        best = None
        inside = ((self.boxes[:, 0] <= point + reach) & (self.boxes[:, 1] >= point - reach)).all(axis=1)
        for index in np.flatnonzero(inside).tolist():
            place, normal, uv = self.project(index, point)
            if np.linalg.norm(place - point) > reach or toward is not None and normal @ toward < _TOWARD:
                continue
            if index not in self.trims:
                self.trims[index] = BRepTopAdaptor_FClass2d(self.faces[index].wrapped, 1e-7)
            if self.trims[index].Perform(uv, True) == TopAbs_OUT:
                solver = BRepExtrema_DistShapeShape(cq.Vertex.makeVertex(*map(float, point)).wrapped, self.faces[index].wrapped)
                if not solver.IsDone() or not solver.NbSolution():
                    continue
                place = np.array(solver.PointOnShape2(1).Coord())
            gap = np.linalg.norm(place - point)
            if gap <= reach and (best is None or gap < best[0]):
                best = gap, place, normal
        return best and best[1:]


class _Curve:
    """A CAD edge as points along it, with the normals of the faces on both sides.

    `left` is the face on which the edge runs along the curve's direction.
    """

    def __init__(self, edge, sides, faces):
        from OCP.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Curve2d
        from OCP.GCPnts import GCPnts_TangentialDeflection
        from OCP.GeomAbs import GeomAbs_Line
        from OCP.TopAbs import TopAbs_FORWARD
        from OCP.gp import gp_Pnt, gp_Vec
        curve = BRepAdaptor_Curve(edge)
        first, last = curve.FirstParameter(), curve.LastParameter()
        parameters = np.linspace(first, last, 9)
        if curve.GetType() != GeomAbs_Line:
            steps = GCPnts_TangentialDeflection(curve, _STEP, 1e9, 9)
            if steps.NbPoints() > 9:
                parameters = np.array([steps.Parameter(i + 1) for i in range(steps.NbPoints())])
        if sides[0][1].Orientation() != TopAbs_FORWARD:
            sides = sides[::-1]
        self.faces = tuple(index for index, _ in sides)
        trims = [BRepAdaptor_Curve2d(side, faces.faces[index].wrapped) for index, side in sides]
        points, slopes, normals = [], [], []
        for parameter in parameters.tolist():
            point, slope = gp_Pnt(), gp_Vec()
            curve.D1(parameter, point, slope)
            points.append(point.Coord())
            slopes.append(slope.Coord())
            places = [trim.Value(parameter) for trim in trims]
            normals.append([faces.normal(index, place.X(), place.Y()) for index, place in zip(self.faces, places)])
        self.points, slopes = np.array(points), np.array(slopes)
        self.steps = np.diff(parameters)[:, None] * np.stack([slopes[:-1], slopes[1:]])
        self.normals = np.array(normals)
        # A cone's tip has no normal of its own.
        for side in range(2):
            known = np.flatnonzero(self.normals[:, side].any(axis=1))
            if len(known):
                nearest = known[np.abs(np.arange(len(points))[:, None] - known).argmin(axis=1)]
                self.normals[:, side] = self.normals[nearest, side]
        self.turns = np.linalg.norm(self.normals[:, 0] - self.normals[:, 1], axis=1)
        lengths = np.linalg.norm(np.diff(self.points, axis=0), axis=1)
        self.lengths = (np.append(lengths, 0) + np.append(0, lengths)) / 2
        self.box = self.points.min(axis=0), self.points.max(axis=0)
        self.bend = float(np.arccos(np.clip(_dot(_unit(slopes[:-1]), _unit(slopes[1:])), -1, 1)).sum())

    def feet(self, points):
        """The nearest point of the edge to each point: place, direction and normals."""
        index, along = np.zeros(len(points), dtype=int), np.zeros(len(points))
        starts, spans = self.points[:-1], np.diff(self.points, axis=0)
        squares = np.maximum(_dot(spans, spans), 1e-300)
        block = max(1, _BLOCK // len(spans))
        for first in range(0, len(points), block):
            offsets = points[first:first + block, None] - starts
            t = np.clip(_dot(offsets, spans) / squares, 0, 1)
            gaps = offsets - t[..., None] * spans
            index[first:first + block] = best = _dot(gaps, gaps).argmin(axis=1)
            along[first:first + block] = t[np.arange(len(best)), best]
        # Between two points the edge follows the cubic with its own slopes.
        a, b = self.points[index], self.points[index + 1]
        da, db = self.steps[0][index], self.steps[1][index]
        for _ in range(3):
            t = along[:, None]
            place = a * (1 + 2 * t) * (1 - t) ** 2 + da * t * (1 - t) ** 2 + b * t * t * (3 - 2 * t) - db * t * t * (1 - t)
            slope = (b - a) * 6 * t * (1 - t) + da * (1 - t) * (1 - 3 * t) + db * t * (3 * t - 2)
            step = _dot(points - place, slope) / np.maximum(_dot(slope, slope), 1e-300)
            along = np.clip(along + step, 0, 1)
        t = along[:, None]
        normals = _unit(self.normals[index] * (1 - t[..., None]) + self.normals[index + 1] * t[..., None])
        return place, _unit(slope), normals


def _curves(shape, faces, clock):
    """The CAD edges between two faces, or where a closed face meets itself."""
    from OCP.BRep import BRep_Tool
    from OCP.TopAbs import TopAbs_EDGE, TopAbs_FORWARD, TopAbs_REVERSED
    from OCP.TopExp import TopExp_Explorer
    from OCP.TopTools import TopTools_IndexedMapOfShape
    from OCP.TopoDS import TopoDS
    known, sides = TopTools_IndexedMapOfShape(), {}
    for index, face in enumerate(faces.faces):
        explorer = TopExp_Explorer(face.wrapped, TopAbs_EDGE)
        while explorer.More():
            edge = TopoDS.Edge(explorer.Current())
            if edge.Orientation() in (TopAbs_FORWARD, TopAbs_REVERSED) and not BRep_Tool.Degenerated_s(edge):
                sides.setdefault(known.Add(edge), []).append((index, edge))
            explorer.Next()
    curves = []
    for number, uses in sides.items():
        clock()
        if len(uses) == 2 and uses[0][1].Orientation() != uses[1][1].Orientation():
            curves.append(_Curve(TopoDS.Edge(known.FindKey(number)), uses, faces))
    return curves


def _normals(source, blur):
    """The normals of the facets.

    Rounded coordinates turn a facet that is no wider than their last digits any
    way. It lies along another facet, whose normal it gets.
    """
    normals, longest = source.normals.copy(), np.linalg.norm(source.faces - np.roll(source.faces, -1, axis=1), axis=2)
    thin = (source.areas > 0) & (2 * source.areas < blur * longest.max(axis=1))
    for triangle in np.flatnonzero(thin).tolist():
        passed, current = {triangle}, triangle
        while current is not None and thin[current]:
            corners, sides, current = source.indexed[current].tolist(), longest[current], None
            for side in np.argsort(-sides).tolist():
                a, b = corners[side], corners[(side + 1) % 3]
                others = [use[0] for use in source.edges[min(a, b), max(a, b)] if use[0] not in passed]
                if len(others) == 1:
                    current = others[0]
                    passed.add(current)
                    break
        if current is not None:
            normals[triangle] = source.normals[current]
    return normals


class _MeshEdges:
    """The mesh edges between two facets that fold by at least half the sharp angle."""

    def __init__(self, source, normals, outward, angle):
        rows = np.array([(*edge, uses[0][0], uses[1][0], uses[0][1]) for edge, uses in source.edges.items()
                         if len(uses) == 2], dtype=np.int64).reshape(-1, 5)
        normals = normals * outward[:, None]
        turns = np.linalg.norm(normals[rows[:, 2]] - normals[rows[:, 3]], axis=1)
        self.sharp_turn = 2 * math.sin(angle / 2)
        rows, turns = rows[turns >= self.sharp_turn / 2], turns[turns >= self.sharp_turn / 2]
        self.vertices, self.triangles = rows[:, :2], rows[:, 2:4]
        self.normals, self.turns = normals[self.triangles], turns
        self.folds = 2 * np.arcsin(np.minimum(turns / 2, 1))
        self.sharp = turns >= self.sharp_turn * (1 - 1e-12)
        self.ends = source.unique[self.vertices]
        spans = self.ends[:, 1] - self.ends[:, 0]
        self.lengths = np.linalg.norm(spans, axis=1)
        # The direction in which the first facet runs along the edge.
        self.along = _unit(spans) * (rows[:, 4] * outward[rows[:, 2]])[:, None]

    def __len__(self):
        return len(self.turns)


def _parting(fold, allowance):
    """How far two surfaces that each move by the allowance can move their common edge."""
    return allowance / np.maximum(np.minimum(np.sin(fold / 2), np.cos(fold / 2)), .25)


class _Flat:
    """A flat area of the mesh, by the sides of its outline."""

    def __init__(self, source, triangles, blur):
        self.points, self.blur = source.unique, blur
        corners = source.indexed[np.array(triangles)]
        sides = np.stack([corners, np.roll(corners, -1, axis=1)], axis=2).reshape(-1, 2)
        _, first, counts = np.unique(np.sort(sides, axis=1), axis=0, return_index=True, return_counts=True)
        self.sides = sides[first[counts == 1]]
        self.numbers, self.before, self.after, self.whole = {}, {}, {}, {}
        for number, (start, end) in enumerate(self.sides.tolist()):
            self.numbers[min(start, end), max(start, end)] = number
            self.after.setdefault(start, []).append(number)
            self.before.setdefault(end, []).append(number)

    def side(self, number):
        """The straight line that a side is part of: the corners at both ends, and its sides."""
        if number not in self.whole:
            ends, line = self.sides[number].tolist(), [number]
            origin = self.points[ends[0]]
            along = _unit(self.points[ends[1]] - origin)
            for end, following, onward in ((1, self.after, along), (0, self.before, -along)):
                while len(following.get(ends[end], ())) == 1:
                    passed = following[ends[end]][0]
                    vertex = int(self.sides[passed, end])
                    offset = self.points[vertex] - origin
                    strayed = np.linalg.norm(offset - (offset @ along) * along)
                    if (self.points[vertex] - self.points[ends[end]]) @ onward <= 0 or strayed > _STRAIGHT * abs(offset @ along) + self.blur:
                        break
                    ends[end] = vertex
                    line.append(passed)
            self.whole[number] = ends, line
        return self.whole[number]

    def across(self, own, start, along, inward):
        """The side that lies opposite a point on the line of one's own side, and how far away it is."""
        offsets = self.points[self.sides] - start
        x, y = offsets @ along, offsets @ inward
        crossing = (x[:, 0] < 0) != (x[:, 1] < 0)
        heights = y[:, 0] - x[:, 0] * np.divide(y[:, 1] - y[:, 0], x[:, 1] - x[:, 0], out=np.zeros(len(x)), where=crossing)
        heights = np.where(crossing & (heights > 0), heights, np.inf)
        heights[self.side(own)[1]] = np.inf
        number = int(np.argmin(heights))
        return (number, float(heights[number])) if np.isfinite(heights[number]) else None


class _Matching:
    def __init__(self, source, outward, shape, allowance, angle, budget, clock):
        self.source, self.outward, self.allowance = source, outward, allowance
        self.budget, self.clock = budget, clock
        self.slack = allowance * 1e-6 + source.span * 1e-8
        self.blur = min(_ROUNDING * max(np.abs(source.low).max(), np.abs(source.high).max()), allowance / 10)
        self.normals = _normals(source, self.blur)
        self.edges = _MeshEdges(source, self.normals, outward, angle)
        self.faces = _Faces(shape.Faces())
        self.curves = _curves(shape, self.faces, clock)
        self.flats, self.feet, self.seen = {}, {}, {}
        self._place_rows()
        self._match()

    def _place_rows(self):
        """Points along each mesh edge: its ends, and more within it where it is long."""
        edges = self.edges
        counts = np.clip(edges.lengths / max(8 * self.allowance, 1e-300), 3, 31).astype(int)
        owners = np.repeat(np.arange(len(edges)), counts)
        within = (np.arange(len(owners)) - np.repeat(np.cumsum(counts) - counts, counts) + 1) / (counts[owners] + 1)
        self.owners = np.concatenate([np.repeat(np.arange(len(edges)), 2), owners])
        self.inner = np.arange(len(self.owners)) >= 2 * len(edges)
        fraction = np.concatenate([np.tile([0., 1.], len(edges)), within])[:, None]
        self.points = edges.ends[self.owners, 0] * (1 - fraction) + edges.ends[self.owners, 1] * fraction
        # A chord strays from its curve between its ends, by less than a quarter
        # of its length if it spans a quarter of a turn or less.
        parting = _parting(edges.folds, self.allowance)
        self.reach = parting[self.owners] + self.inner * edges.lengths[self.owners] / 4 + self.slack
        # A corner moves as far as any of the edges that meet there.
        corners = np.zeros(len(self.source.unique))
        np.maximum.at(corners, edges.vertices.ravel(), np.repeat(parting, 2))
        self.corners = corners[edges.vertices] + self.slack
        self.reach[:2 * len(edges)] = self.corners.ravel()
        self.gaps = np.full(len(self.owners), np.inf)
        self.shifts, self.turns = np.zeros((2, len(self.owners)))
        self.nearest = np.full(len(self.owners), -1)

    def _match(self):
        """Lay every CAD edge along the mesh edges whose facets face as its faces do."""
        edges, widest = self.edges, self.reach.max(initial=0)
        axis = int(np.argmax(np.ptp(self.points, axis=0))) if len(self.points) else 0
        order = np.argsort(self.points[:, axis], kind="stable")
        sorted_axis = self.points[order, axis]
        self.partners = [np.empty(0, dtype=int)] * len(self.curves)
        for number, curve in enumerate(self.curves):
            if curve.turns.max() < edges.sharp_turn / 2:
                continue
            self.clock()
            low, high = curve.box
            rows = order[np.searchsorted(sorted_axis, low[axis] - widest):np.searchsorted(sorted_axis, high[axis] + widest, "right")]
            reach = self.reach[rows, None]
            rows = rows[((self.points[rows] >= low - reach) & (self.points[rows] <= high + reach)).all(axis=1)]
            if not len(rows):
                continue
            owners = self.owners[rows]
            self.budget -= len(np.unique(owners))
            if self.budget < 0:
                raise OutOfPairs
            places, directions, normals = curve.feet(self.points[rows])
            offsets = places - self.points[rows]
            gaps = np.linalg.norm(offsets, axis=1)
            along = _dot(edges.along[owners], directions)
            forward = along > 0
            close = gaps <= self.reach[rows]
            aligned = close & (np.abs(along) > .3)
            facing = np.where(forward[:, None, None], normals, normals[:, ::-1])
            agree = aligned & _agree(edges.normals[owners, 0], edges.normals[owners, 1], facing[:, 0], facing[:, 1])
            partners = np.unique(owners[agree])
            undecided = np.setdiff1d(owners[aligned], partners)
            if len(undecided):
                chosen = np.flatnonzero(aligned)
                chosen = chosen[np.argsort(gaps[chosen], kind="stable")]
                firsts = {}
                for row in chosen.tolist():
                    firsts.setdefault(int(owners[row]), bool(forward[row]))
                more = [edge for edge in undecided.tolist() if self._curved_faces_agree(edge, curve.faces if firsts[edge] else curve.faces[::-1])]
                partners = np.union1d(partners, np.array(more, dtype=int))
            self.partners[number] = partners
            # The foot of a point within an edge lies beside it, not beyond the CAD edge's end.
            beside = ~self.inner[rows] | (np.abs(_dot(offsets, edges.along[owners])) <= self.allowance + edges.lengths[owners] / 10)
            better = close & beside & np.isin(owners, partners) & (gaps < self.gaps[rows])
            self.gaps[rows[better]] = gaps[better]
            self.shifts[rows[better]] = np.abs(np.einsum("ij,ikj->ik", offsets[better], normals[better])).max(axis=1)
            self.turns[rows[better]] = np.linalg.norm(normals[better, 0] - normals[better, 1], axis=1)
            self.nearest[rows[better]] = number

    def _flat(self, triangle):
        """The flat area around a triangle."""
        if triangle not in self.flats:
            self.clock()
            normals, level = self.normals, math.cos(math.radians(1))
            found, waiting = {triangle}, [triangle]
            while waiting:
                for other in self.source.adjacency[waiting.pop()]:
                    if other not in found and other not in self.flats and normals[other] @ normals[triangle] >= level:
                        found.add(other)
                        waiting.append(other)
            flat = _Flat(self.source, list(found), self.blur)
            self.flats.update(dict.fromkeys(found, flat))
        return self.flats[triangle]

    def _middle(self, edge):
        """Both flat areas of an edge, its number in each, and the middle of the line along which they meet.

        So the pieces of a divided edge are all judged at the same place.
        """
        start, along = self.edges.ends[edge, 0], self.edges.along[edge]
        flats = [self._flat(triangle) for triangle in self.edges.triangles[edge].tolist()]
        numbers = [flat.numbers.get(tuple(sorted(self.edges.vertices[edge].tolist()))) for flat in flats]
        if None in numbers:
            return None
        ends = np.array([(self.source.unique[flat.side(number)[0]] - start) @ along for flat, number in zip(flats, numbers)])
        low, high = ends.min(axis=1).max(), ends.max(axis=1).min()
        # Near the middle, but not opposite a corner.
        return flats, numbers, start + (low * .51 + high * .49) * along

    def _section(self, edge, side, place, project):
        """A facet's cut straight across the middle of its edge, and what the CAD has there.

        The corners beside the cut are moved onto the CAD. Returns where the cut
        starts and leads, where it leads then, and the way the facet faces when
        drawn through those places; or None if nothing is left of it. An inner
        outline counts as much as the outer one, so the wall of a shallow step
        does not pass for the wide disc that it surrounds.
        """
        flats, numbers, start = place
        flat, own, sign, along = flats[side], numbers[side], 1 - 2 * side, self.edges.along[edge]
        inward = np.cross(self.edges.normals[edge, side], along) * sign
        opposite = flat.across(own, start, along, inward)
        if not opposite:
            return None
        cut, moved, directions = inward * opposite[1], [], []
        for number, point in ((own, start), (opposite[0], start + cut)):
            corners = flat.side(number)[0]
            places = [project(corner) for corner in corners]
            if any(place is None for place in places):
                return None
            (a, b), span = self.source.unique[corners], places[1] - places[0]
            moved.append(places[0] + span * np.clip((point - a) @ (b - a) / ((b - a) @ (b - a)), 0, 1))
            directions.append(_unit(span) * np.sign((b - a) @ along))
        across, direction = moved[1] - moved[0], directions[0]
        if np.linalg.norm(across - (across @ direction) * direction) < opposite[1] / 2:
            return None
        return start, cut, across, _unit(np.cross(direction, across)) * sign

    def _chords(self, edge, projects, normals):
        """The cuts through both facets beside an edge if they are chords of the CAD, or None.

        The CAD must turn between their middles as they do. Meshes of round
        surfaces have thin facets that tilt, however. Such a facet counts by
        itself if both ends of its cut are equally far from the CAD, along the
        CAD's normal. Those of a step or a groove differ by its depth.
        """
        place = self._middle(edge)
        cuts = [place and self._section(edge, side, place, project) for side, project in enumerate(projects)]
        if None in cuts or not _agree(*self.edges.normals[edge], cuts[0][3], cuts[1][3]):
            return None
        facing = []
        for (start, cut, across, drawn), normal in zip(cuts, normals):
            middle = normal(start + cut / 2)
            if middle is None:
                return None
            level = drawn @ middle > 0 and abs((across - cut) @ middle) <= _LEVEL * np.linalg.norm(cut)
            facing.append((middle, drawn) if level else (middle,))
        return cuts if any(_agree(*self.edges.normals[edge], a, b) for a in facing[0] for b in facing[1]) else None

    def _curved_faces_agree(self, edge, faces):
        """Compare facets with curved faces, which are parallel to them only somewhere inside."""
        self.clock()

        def onto(face):
            def place(vertex):
                if (vertex, face) not in self.seen:
                    point = self.source.unique[vertex]
                    found = self.faces.project(face, point)[0]
                    self.seen[vertex, face] = found if np.linalg.norm(found - point) <= 4 * self.allowance + self.slack else None
                return self.seen[vertex, face]
            return place, lambda point: self.faces.project(face, point)[1]
        return self._chords(edge, *zip(*map(onto, faces))) is not None

    def _foot(self, point, toward=None):
        return self.faces.foot(point, 3 * self.allowance + self.slack, toward) or (None, None)

    def _smooth(self, edge):
        """Why the facets beside a mesh edge are not chords of the CAD there; None if they are."""
        self.clock()

        def place(vertex):
            if vertex not in self.feet:
                self.feet[vertex] = self._foot(self.source.unique[vertex])[0]
            return self.feet[vertex]
        facing = [lambda point, facet=facet: self._foot(point, facet)[1] for facet in self.edges.normals[edge]]
        cuts = self._chords(edge, (place, place), facing)
        if cuts is None:
            return "the result does not turn there"
        near, far = ([normal(start + cut * part) for (start, cut, *_), normal in zip(cuts, facing)] for part in (.375, .5))
        if any(normal is None for normal in (*near, *far)):
            return "the result is farther away than allowed"
        near, far = (math.acos(np.clip(first @ second, -1, 1)) for first, second in (near, far))
        if 4 * near - 3 * far > _ABRUPT * near:
            return "the result is rounded there"
        return None

    def missing(self):
        """The sharp mesh edges without a counterpart, and how many the CAD draws smooth."""
        complete = np.ones(len(self.edges), dtype=bool)
        complete[self.owners[np.isinf(self.gaps)]] = False
        self.matched, found, smooth = complete, [], 0
        for edge in np.flatnonzero(self.edges.sharp & ~complete).tolist():
            self.clock()
            reason = self._smooth(edge)
            if reason is None:
                smooth += 1
                continue
            found.append({"source_edge_vertices": self.edges.vertices[edge].tolist(), "triangle_ids": self.edges.triangles[edge].tolist(),
                          "location": self.edges.ends[edge].mean(axis=0).tolist(),
                          "fold_degrees": math.degrees(self.edges.folds[edge]), "reason": reason})
            if len(found) == _MAX_REPORTED:
                break
        return found, smooth

    def displaced(self):
        """The sharp edges whose counterpart is farther away than the allowance.

        Its faces need not be: where they meet at a wide angle, a small move of
        one moves their edge farther. `unexpected` finds those of the CAD.
        """
        count = 2 * len(self.edges)
        ends, shifts = (np.where(np.isinf(self.gaps), 0, values)[:count].reshape(-1, 2).max(axis=1, initial=0)
                        for values in (self.gaps, self.shifts))
        far = np.flatnonzero(self.edges.sharp & self.matched & (ends > self.allowance + self.slack))
        far = far[np.lexsort((-ends[far], -shifts[far]))][:_MAX_REPORTED]
        return [{"source_edge_vertices": self.edges.vertices[edge].tolist(), "triangle_ids": self.edges.triangles[edge].tolist(),
                 "location": self.edges.ends[edge].mean(axis=0).tolist(), "distance": float(ends[edge]),
                 "face_distance": float(shifts[edge])} for edge in far.tolist()] + self.strayed

    def unexpected(self):
        """The sharp CAD edges that no mesh edges run along.

        Those that lie beside mesh edges, but too far away, go to `strayed`.
        """
        strayed = np.zeros(len(self.edges))
        inner = self.inner & np.isfinite(self.gaps)
        np.maximum.at(strayed, self.owners[inner], self.gaps[inner])
        found, self.strayed = [], []
        for number, curve in enumerate(self.curves):
            claims = np.flatnonzero(curve.turns >= self.edges.sharp_turn)
            if not len(claims):
                continue
            self.clock()
            partners, open_ = self.partners[number], np.ones(len(claims), dtype=bool)
            nearest = np.full(len(claims), np.inf)
            # Only a CAD edge about as long can have the mesh edge for its chord.
            sagitta = np.where(self.edges.lengths[partners] <= 2 * curve.lengths.sum(), strayed[partners], 0)
            reach = _parting(2 * np.arcsin(np.minimum(curve.turns[claims] / 2, 1)), self.allowance) + self.slack
            starts, spans, corners = self.edges.ends[partners, 0], np.diff(self.edges.ends[partners], axis=1)[:, 0], self.corners[partners]
            for first in range(0, len(partners), max(1, _BLOCK // len(claims))):
                block = slice(first, first + max(1, _BLOCK // len(claims)))
                offsets = curve.points[claims][:, None] - starts[block]
                t = np.clip(_dot(offsets, spans[block]) / _dot(spans[block], spans[block]), 0, 1)
                gaps = np.linalg.norm(offsets - t[..., None] * spans[block], axis=2)
                beyond = np.where(t == 0, corners[block, 0], np.where(t == 1, corners[block, 1], 0))
                open_ &= ~(gaps <= np.maximum(reach[:, None], beyond) + sagitta[block]).any(axis=1)
                nearest = np.minimum(nearest, (gaps - sagitta[block]).min(axis=1))
            if open_.any():
                node = claims[open_][np.argmax(curve.lengths[claims[open_]])]
                found.append({"cad_edge_index": number + 1, "location": curve.points[node].tolist(),
                              "fold_degrees": math.degrees(2 * math.asin(min(1., curve.turns[node] / 2)))})
                if len(found) == _MAX_REPORTED:
                    break
            elif nearest.max() > self.allowance + self.slack:
                node = int(np.argmax(nearest))
                self.strayed.append({"cad_edge_index": number + 1, "location": curve.points[claims[node]].tolist(),
                                     "distance": float(nearest[node])})
        return found

    def uneven(self):
        """CAD edges much longer or shorter than the mesh edges nearest to them.

        Two thin features beside each other can each lie within the allowance
        of the same edges, but not without doubling their length.
        """
        turn, edges = self.edges.sharp_turn, self.edges
        counts = np.bincount(self.owners[self.inner], minlength=len(edges))
        rows = np.flatnonzero(self.inner & (self.nearest >= 0) & self.matched[self.owners])
        weights, nearest = (edges.lengths / np.maximum(counts, 1))[self.owners[rows]], self.nearest[rows]
        def total(chosen):
            return np.bincount(nearest, weights * chosen, minlength=len(self.curves))
        drawn, sharp = total(self.turns[rows] >= turn), total(edges.sharp[self.owners[rows]])
        found = []
        for number, curve in enumerate(self.curves):
            partners = self.partners[number]
            if not len(partners):
                continue
            claimed, available = (float(curve.lengths[curve.turns >= least].sum()) for least in (turn, turn / 2))
            # Moving a curve sideways changes its length by the distance times
            # its bend. Where a sharp part of it ends is known to half a step.
            step = float((edges.lengths[partners] / counts[partners]).max())
            ends = 1 + np.count_nonzero(np.diff(curve.turns >= turn))
            spare = self.allowance * (2 + curve.bend) + step * ends
            if claimed > 1.25 * drawn[number] + spare or sharp[number] > 1.25 * available + spare:
                found.append({"cad_edge_index": number + 1, "location": curve.points[len(curve.points) // 2].tolist(),
                              "cad_length": claimed, "reference_length": float(max(drawn[number], sharp[number]))})
        return found


def _at(row):
    return "(" + ", ".join(f"{value:.6g}" for value in row["location"]) + ")"


def match_edges(source, outward, shape, *, allowance, angle, budget, clock):
    """Compare the sharp edges of a mesh with those of a CAD shape.

    `outward` is 1 or -1 for each triangle, by which its normal leaves the
    material. An edge is sharp when its sides fold by `angle` or more. `clock`
    may raise to stop, and more than `budget` neighbouring pairs of a mesh edge
    and a CAD edge raise OutOfPairs.
    """
    matching = _Matching(source, outward, shape, allowance, angle, budget, clock)
    missing, smooth = matching.missing()
    unexpected, displaced, uneven = matching.unexpected(), matching.displaced(), matching.uneven()
    status, reason = "pass", None
    if missing:
        first = missing[0]
        status, reason = "fail", (f"The reference has a sharp edge at {_at(first)}, folded by {first['fold_degrees']:.0f} degrees, "
                                  f"that the result lacks: {first['reason']}")
    elif unexpected:
        first = unexpected[0]
        status, reason = "fail", (f"The result has a sharp edge at {_at(first)}, folded by {first['fold_degrees']:.0f} degrees, "
                                  "that the reference lacks")
    elif uneven:
        first = uneven[0]
        status, reason = "fail", (f"Near {_at(first)} the result has {first['cad_length']:.4g} mm of a sharp edge and "
                                  f"the reference {first['reference_length']:.4g} mm: one of them has the feature twice")
    elif displaced:
        first = displaced[0]
        status = "fail" if first.get("face_distance", 0) > allowance + matching.slack else "inconclusive"
        reason = (f"The result's sharp edge is {first['distance']:.4g} mm from the reference's at {_at(first)}, "
                  f"farther than the allowed {allowance:.4g} mm")
    return {"status": status, "reason": reason,
            "source_edge_count": int(matching.edges.sharp.sum()),
            "native_edge_count": sum(bool(curve.turns.max() >= matching.edges.sharp_turn) for curve in matching.curves),
            "source_edges_drawn_smooth": smooth, "unmatched_features": missing,
            "unexpected_features": unexpected, "repeated_features": uneven, "displaced_features": displaced}
