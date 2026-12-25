"""Optional bounded regional recognition on original mesh evidence.

The numerical recognizers originate in LAD's steppa branch. They return local
surface/profile explanations, never a solid or reconstruction acceptance.
No construction schema or execution pipeline is retained here.
"""
from __future__ import annotations

import copy
import math
import numpy as np
from scipy.optimize import least_squares
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components as graph_components

from mesh_files import MIN_ROUNDED_DECIMALS, MIN_ROUNDED_DIGITS
from mesh_reference import angular_interval, canonical_digest, connected_components

VERSION = "regional-recognition-1"
FAMILIES = {"plane", "sphere", "cylinder", "torus", "helical_sweep",
            "rounded_rectangle_extrusion", "concentric_spherical_shell"}


def _canonical_direction(vector):
    vector = np.asarray(vector, float)
    vector = vector / np.linalg.norm(vector)
    return -vector if vector[int(np.argmax(np.abs(vector)))] < 0 else vector


def _frame(axis):
    axis = _canonical_direction(axis)
    reference = np.eye(3)[int(np.argmin(np.abs(axis)))]
    x = np.cross(reference, axis); x /= np.linalg.norm(x)
    return x, np.cross(axis, x), axis


def _rounding(context, analysis):
    """How far rounding may have moved each coordinate of a mesh, at most, as its numbers tell.

    Most programs keep a mesh in single precision, and so do binary STL files.
    Text may have fewer digits. Only numbers that need all the digits of double
    precision are taken as they are.
    """
    original = context.get("original_vertices")
    values = np.abs(np.asarray(analysis["welded_vertices"] if original is None else original,float)).ravel()
    values = values[values > 0]
    if not len(values):
        return 0.
    largest = float(values.max())
    unit = 1. if original is None else float(np.abs(analysis["vertices"]).max())/largest
    single = math.ldexp(1.,math.frexp(largest)[1]-25)
    exponents = np.floor(np.log10(values))
    def written(decimals):
        """Whether the values have no more than these decimals."""
        power = 10.**np.abs(decimals)
        rounded = np.where(decimals >= 0,np.rint(values*power)/power,np.rint(values/power)*power)
        return bool(np.all(np.abs(rounded-values) <= 1e-15*values))
    def fewest(limit, decimals):
        """The fewest digits up to a limit that hold all values, or None."""
        found = None
        while limit >= 0 and written(decimals(limit)):
            found,limit = limit,limit-1
        return found
    if np.array_equal(values.astype(np.float32),values):
        return single*unit
    digits = fewest(9,lambda count:count-1-exponents)
    decimals = fewest(9,lambda count:np.full(len(values),float(count)))
    if digits is None and decimals is None:
        return 0.
    step = 0.
    if digits is not None and digits >= MIN_ROUNDED_DIGITS:
        step = 10.**(math.floor(math.log10(largest))+1-digits)
    if decimals is not None and decimals >= MIN_ROUNDED_DECIMALS:
        step = max(step,10.**-decimals)
    return (step/2+single)*unit


def _circle(points):
    points = np.asarray(points, float)
    center = points.mean(axis=0); q = points-center
    matrix = np.column_stack((2*q, np.ones(len(q))))
    if len(points) < 3 or np.linalg.matrix_rank(matrix) < 3: return None
    answer = np.linalg.lstsq(matrix, np.sum(q*q, axis=1), rcond=None)[0]
    radius2 = float(answer[-1] + answer[:-1]@answer[:-1])
    if radius2 <= 0: return None
    origin, radius = center+answer[:-1], math.sqrt(radius2)
    return origin, radius, float(np.abs(np.linalg.norm(points-origin, axis=1)-radius).max())


def _span(angles):
    """The part of a turn that angles cover, without the widest gap between them."""
    ordered = np.sort(angles,axis=None)
    return 2*math.pi-float(np.max(np.diff(np.r_[ordered,ordered[0]+2*math.pi])))


def _facet_turns(angles):
    """Angle each facet spans about a circle's center, from its corners' angles."""
    ordered = np.sort(angles,axis=1)
    return 2*math.pi-np.max(np.diff(np.c_[ordered,ordered[:,0]+2*math.pi],axis=1),axis=1)


def _typical_turn(turns, areas):
    order = np.argsort(turns)
    covered = np.cumsum(areas[order])
    return float(turns[order][np.searchsorted(covered,covered[-1]/2)])


# A square's or a hexagon's corners lie on a circle too. Facets that typically
# span more than this, fewer than seven a turn, describe the polygon instead.
ROUND_TURN = math.radians(55)


def _cylindrical_groups(candidates, tri, areas, adjacency, model, tolerance, minimum):
    """Connected facets that belong to the cylinder their corners lie on."""
    x,y,axis = _frame(np.asarray(model["axis"]))
    result = []
    for group in connected_components(candidates,adjacency):
        if len(group) < minimum:
            continue
        relative = tri[group]-np.asarray(model["origin"])
        angles = np.arctan2(relative@y,relative@x)
        turns = _facet_turns(angles)
        # Any two edges of a flat face lie on many cylinders.
        span = _span(angles)
        if span < 1.05*turns.max():
            continue
        # Nor does a face that rounding may have bent.
        if model["radius"]*(1-math.cos(min(math.pi,span/2))) <= 2*tolerance:
            continue
        typical = _typical_turn(turns,areas[group])
        # Chamfering a regular polygon leaves its corners on one circle, but they
        # alternate wide and narrow steps around every rim. A tessellated rim has
        # even steps, with narrower ones only where something else ends it.
        levels = relative@axis
        following = np.roll(levels,-1,axis=1)
        rim = np.abs(levels-following) <= tolerance
        steps = np.abs((np.roll(angles,-1,axis=1)-angles+math.pi)%(2*math.pi)-math.pi)[rim]
        order = np.argsort(levels[rim])
        rims = np.split(steps[order],np.flatnonzero(np.diff(levels[rim][order]) > tolerance)+1) if len(steps) else []
        step = _typical_turn(steps,steps) if len(steps) else typical
        narrow = [np.count_nonzero(row < .8*_typical_turn(row,row)) for row in rims]
        if typical > ROUND_TURN or rims and all(count > 2 and count*3 > len(row) for count,row in zip(narrow,rims)):
            # The wide facets are flats. Arcs may remain between them.
            arcs = [tid for tid,turn in zip(group,turns) if turn < .8*max(typical,step)]
            result.extend(_cylindrical_groups(arcs,tri,areas,adjacency,model,tolerance,minimum))
            continue
        # A flat cut into the cylinder has its corners on it as well. Steps of
        # one tessellated cylinder differ by up to a factor of two between faces.
        arcs = [tid for tid,turn in zip(group,turns) if turn <= 2.2*step] if rims else group
        parts = connected_components(arcs,adjacency)
        result.extend(parts if parts and all(len(part) >= minimum for part in parts) else [group])
    return result


def _over_seams(parts, triangles, points, model, tolerance):
    """Join parts of a cylinder that only a seam or crack in the mesh separates.

    The mesh ends there on both sides, along the same line on the cylinder.
    """
    if len(parts) < 2:
        return parts
    edges = np.sort(np.concatenate([triangles[:,[first,(first+1)%3]] for first in range(3)]),axis=1)
    _,number,uses = np.unique(edges,axis=0,return_inverse=True,return_counts=True)
    owner = np.full(len(triangles),-1)
    for index,part in enumerate(parts):
        owner[part] = index
    owner = np.tile(owner,3)
    own = np.flatnonzero((uses[number.reshape(-1)] == 1) & (owner >= 0))
    owner = owner[own]
    if len(np.unique(owner)) < 2:
        return parts
    x,y,axis = _frame(np.asarray(model["axis"]))
    relative = points[edges[own]]-np.asarray(model["origin"])
    angle,height = np.arctan2(relative@y,relative@x),relative@axis
    def apart(angles,heights):
        """Differences in position on the unrolled cylinder."""
        return np.stack((((angles+math.pi)%(2*math.pi)-math.pi)*model["radius"],heights),axis=-1)
    step = apart(angle[:,1]-angle[:,0],height[:,1]-height[:,0])
    links = []
    for index in range(len(own)):
        to_middle = apart(angle[index,0]-angle[:,0],height[index,0]-height[:,0])+step[index]/2
        along = np.clip(np.sum(to_middle*step,axis=1)/np.maximum(np.sum(step*step,axis=1),1e-300),0,1)
        near = np.linalg.norm(to_middle-along[:,None]*step,axis=1) <= tolerance
        links.extend((owner[index],other) for other in np.unique(owner[near]))
    first,second = np.asarray(links,int).reshape(-1,2).T
    return [sorted(tid for index in joined for tid in parts[index]) for joined in _members(_labels(len(parts),first,second))]


def _axes(points, normals, areas):
    candidates = []
    # Cap/large planar normals are stronger evidence than density-biased PCA.
    bins = {}
    for normal, area in zip(normals, areas):
        if area <= 0:
            continue
        direction = _canonical_direction(normal)
        key = tuple(np.round(direction, 5))
        old = bins.get(key, (0, direction))
        bins[key] = (old[0] + area, direction)
    candidates.extend(direction for _, direction in sorted(bins.values(), key=lambda item: -item[0])[:9])
    if len(points) > 3:
        sample = points[::max(1, len(points) // 4000)]
        _, vectors = np.linalg.eigh(np.cov((sample - sample.mean(axis=0)).T))
        candidates.extend(vectors.T)
    candidates.extend(np.eye(3))
    result = []
    for axis in candidates:
        axis = _canonical_direction(axis)
        if not any(abs(float(np.dot(axis, old))) > 1 - 1e-8 for old in result):
            result.append(axis)
    return result[:15]


def _determines_sphere(tri, areas, radius, tolerance):
    """Whether facets with their corners on a sphere, relative to its center, single it out.

    Two rings of vertices, such as the ends of a chamfer or a bore, lie on a
    sphere, but on a cone or cylinder too. So does a ring around a single tip.
    The four rings of a chamfered pin as long as it is wide lie on a sphere
    alone, but facets that are long one way only do not tessellate one. A band
    that bends across by no more than the rounding lies on a cone as well.
    """
    longest = np.linalg.norm(tri-np.roll(tri,-1,axis=1),axis=2).max(axis=1)
    slender = (longest > .5*radius) & (longest**2 > 6*areas)
    if 2*areas[slender].sum() > areas.sum():
        return False
    vertices = np.unique(tri.reshape(-1,3),axis=0)
    relative = vertices-vertices.mean(axis=0)
    if len(relative) < 9:
        return False
    _,sizes,axes = np.linalg.svd(relative,full_matrices=False)
    sizes = sizes/math.sqrt(len(relative))
    if sizes[2] <= tolerance:
        return False
    along = vertices@axes[1:].T/radius
    middle,half = (along.max(axis=0)+along.min(axis=0))/2,np.ptp(along,axis=0)/2
    if np.any(radius*half**2 <= 20*tolerance*(1-middle**2)):
        return False
    x,y,z = (relative@axes.T/sizes).T
    terms = np.column_stack((x*x,y*y,z*z,x*y,y*z,z*x,x,y,z,np.ones(len(x))))
    # The smallest of the ten singular values belongs to the sphere itself.
    second = np.linalg.svd(terms,compute_uv=False)[8]/math.sqrt(len(relative))
    return second*sizes[2] > 10*tolerance


def _sphere_evidence(points, triangles, normals, areas, scale, grain, adjacency):
    """Deterministic, bounded multi-sphere RANSAC on original vertex evidence."""
    unique = np.unique(points[triangles].reshape(-1,3),axis=0)
    if len(unique) < 12:
        return []
    origin = (unique.min(axis=0)+unique.max(axis=0))/2
    normalized = (unique-origin)/scale
    sample = normalized[np.linspace(0,len(normalized)-1,min(6000,len(normalized)),dtype=int)]
    all_tri = (points[triangles]-origin)/scale
    centroids = all_tri.mean(axis=1)
    tolerance = 3e-7*grain/scale
    rng = np.random.default_rng(0x4C4144)
    available = np.arange(len(sample))
    result = []
    for _ in range(4):
        if len(available) < 12:
            break
        best = None
        for _trial in range(320):
            chosen = sample[rng.choice(available,4,replace=False)]
            matrix = 2*(chosen[1:]-chosen[0])
            if abs(float(np.linalg.det(matrix))) < 1e-8:
                continue
            center = np.linalg.solve(matrix,np.sum(chosen[1:]**2,axis=1)-np.sum(chosen[0]**2))
            radius = float(np.linalg.norm(chosen[0]-center))
            if not .002 < radius < 2 or np.linalg.norm(center) > 3:
                continue
            residual = np.abs(np.linalg.norm(sample-center,axis=1)-radius)
            ids = available[residual[available] <= tolerance]
            if best is None or len(ids) > len(best[0]):
                best = ids,center,radius
        if best is None or len(best[0]) < max(12,int(.008*len(sample))):
            break
        seed = sample[best[0]]
        fit = least_squares(lambda v: np.linalg.norm(seed-v[:3],axis=1)-v[3],
                            np.r_[best[1],best[2]],max_nfev=30)
        center,radius = fit.x[:3],float(fit.x[3])
        residual = np.abs(np.linalg.norm(sample-center,axis=1)-radius)
        available = available[residual[available] > tolerance]
        vertex_error = np.abs(np.linalg.norm(all_tri-center,axis=2)-radius)
        direction = centroids-center
        direction /= np.maximum(np.linalg.norm(direction,axis=1)[:,None],1e-30)
        normal_dot = np.sum(direction*normals,axis=1)
        support = np.flatnonzero((np.max(vertex_error,axis=1) <= tolerance) & (np.abs(normal_dot) >= math.cos(math.radians(12))))
        if len(support) < 12:
            continue
        if not any(_determines_sphere(all_tri[group]-center,areas[group]/scale**2,radius,tolerance) for group in connected_components(support,adjacency)):
            continue
        result.append({"model":{"kind":"sphere","center":(origin+center*scale).tolist(),"radius":radius*scale},"triangle_ids":support.tolist()})
    return result


def _circle_consensus(points, tolerance, *, maximum=5, seed=0, trials=160):
    """Several compact circles in a normalized 2D point set, without hulls.

    Also tells how many trials the points left over had, or None if too few
    are left for a circle.
    """
    if len(points) < 8:
        return [],None
    values = np.unique(points,axis=0)
    values = values[np.linspace(0,len(values)-1,min(len(values),4000),dtype=int)]
    available = np.arange(len(values))
    rng = np.random.default_rng(seed)
    result = []
    for _ in range(maximum):
        best = None
        if len(available) < 8:
            return result,None
        for _trial in range(trials):
            chosen = values[rng.choice(available,3,replace=False)]
            matrix = 2*(chosen[1:]-chosen[0])
            if abs(float(np.linalg.det(matrix))) < 1e-9:
                continue
            center = np.linalg.solve(matrix,np.sum(chosen[1:]**2,axis=1)-np.sum(chosen[0]**2))
            radius = float(np.linalg.norm(chosen[0]-center))
            if not .0001 < radius < 2 or np.linalg.norm(center) > 3:
                continue
            residual = np.abs(np.linalg.norm(values-center,axis=1)-radius)
            ids = available[residual[available] <= tolerance]
            if best is None or len(ids) > len(best[0]):
                best = ids,center,radius
        if best is None or len(best[0]) < max(8,int(.015*len(values))):
            return result,trials
        fit = _circle(values[best[0]])
        if fit is None:
            return result,trials
        center,radius,_error = fit
        result.append((center,radius))
        available = available[np.abs(np.linalg.norm(values[available]-center,axis=1)-radius) > tolerance]
    return result,0 if len(available) >= 8 else None


def _pairs(adjacency, usable):
    """Adjacent usable triangles, each pair once."""
    pairs = [(first,second) for first in np.flatnonzero(usable).tolist() for second in adjacency[first] if first < second and usable[second]]
    return np.asarray(pairs,int).reshape(-1,2).T


def _labels(count, first, second):
    """Number each of `count` things by the group its links join it to."""
    return graph_components(coo_matrix((np.ones(len(first)),(first,second)),shape=(count,count)),directed=False)[1]


def _members(labels, count=0):
    """What carries each label, for at least `count` labels."""
    return np.split(np.argsort(labels,kind="stable"),np.cumsum(np.bincount(labels,minlength=count))[:-1])


def _peak(labels, values):
    """The index of the greatest value with each label."""
    order = np.argsort(values,kind="stable")
    result = np.zeros(labels.max()+1,int)
    result[labels[order]] = order
    return result


def _bends(points, triangles, normals, pairs, grain):
    """The flat strips a surface consists of, and the bends between them.

    Returns each triangle's strip and, for each bend, its two strips, its ends
    and how far the surface turns there.
    """
    tri = points[triangles]
    first,second = pairs
    shared = triangles[first][:,:,None] == triangles[second][:,None,:]
    apex,opposite = np.argmin(shared.any(axis=2),axis=1),np.argmin(shared.any(axis=1),axis=1)
    start,end = tri[first,(apex+1)%3],tri[first,(apex+2)%3]
    depth = np.maximum(np.abs(np.sum((tri[second,opposite]-start)*normals[first],axis=1)),
                       np.abs(np.sum((tri[first,apex]-start)*normals[second],axis=1)))
    cosine = np.sum(normals[first]*normals[second],axis=1)
    flat = (cosine > 0) & (depth <= grain*3e-7)
    strip = _labels(len(triangles),first[flat],second[flat])
    bent = ~flat & (cosine > math.cos(ROUND_TURN))
    return strip,strip[pairs[:,bent]],start[bent],end[bent],np.arccos(np.minimum(cosine[bent],1))


def _arcs(points, triangles, normals, areas, pairs, grain):
    """Tessellated arcs of cylinders, each as (axis, triangles, corners).

    Such an arc is a row of flat strips between parallel bends, and any four
    bends in a row lie on one circle. Each arc is found from its own strips,
    whatever adjoins it and however many others there are. Also returns those
    that turn out to be part of a surface curved twice, a test for that, and the
    triangles of rows that are long enough to tell that they hold no arc.
    """
    nothing = [],[],lambda tids,along:False,[np.zeros(0,int)]
    if not pairs.shape[1]:
        return nothing
    strip,sides,start,end,turn = _bends(points,triangles,normals,pairs,grain)
    count = len(turn)
    if not count:
        return nothing
    normal = normals[_peak(strip,areas)]
    middle,direction = (start+end)/2,end-start
    length = np.linalg.norm(direction,axis=1)
    direction = direction/length[:,None]
    # Each bend as either strip sees it, in order of its angle within the strip.
    # Angles start an eighth of a turn before the longest bend, so that those
    # parallel to it do not fall on both ends of the range.
    bend,side = np.tile(np.arange(count),2),sides.ravel()
    along = direction[bend[_peak(side,length[bend])]][side]
    across = np.cross(normal[side],along)
    angle = (np.arctan2(np.sum(direction[bend]*across,axis=1),np.sum(direction[bend]*along,axis=1))+math.pi/4)%math.pi
    order = np.lexsort((angle,side))
    bend,side,angle = bend[order],side[order],angle[order]
    family = np.cumsum(np.r_[0,(np.diff(side) != 0) | (np.diff(angle) > .002)])
    # Parallel bends at one position across the strip are one line.
    longest = bend[_peak(family,length[bend])]
    position = np.sum((middle[bend]-middle[longest[family]])*np.cross(normal[side],direction[longest[family]]),axis=1)
    order = np.lexsort((position,family))
    bend,side,angle,family,position = bend[order],side[order],angle[order],family[order],position[order]
    place = np.cumsum(np.r_[0,(np.diff(family) != 0) | (np.diff(position) > grain*2e-6)])
    begin = np.r_[0,np.flatnonzero(np.diff(family))+1]
    last = np.r_[begin[1:],len(family)]-1
    # A face with edges in many directions has no parallel ones to speak of.
    parallel = np.maximum.reduceat(angle,begin)-np.minimum.reduceat(angle,begin) < .004
    kept = parallel[family]
    line = np.unique(_labels(count+len(place),bend[kept],count+place[kept])[:count],return_inverse=True)[1]
    lines,longest_bend = _members(line),_peak(line,length)
    # A strip between exactly two lines is a chord.
    chosen = np.flatnonzero(parallel & (place[last]-place[begin] == 1))
    if not len(chosen):
        return nothing
    own_strip,axis,width = side[begin[chosen]],direction[longest[chosen]],(position[last]-position[begin])[chosen]
    ends = line[np.stack((bend[begin[chosen]],bend[last[chosen]]))]
    use = np.argsort(ends.ravel(),kind="stable")%len(chosen)
    uses = np.bincount(ends.ravel(),minlength=len(lines))
    offset = np.cumsum(uses)-uses
    # Follow the chords over each line that joins two of them, as long as the
    # line beyond is on the circle through the last three.
    inner = np.flatnonzero((uses[ends] == 2).all(axis=0))
    near,far = ends[:,inner]
    def beyond(own):
        other = use[offset[own]]+use[offset[own]+1]-inner
        return middle[longest_bend[ends[0,other]+ends[1,other]-own]]
    def seen(other):
        relative = other-middle[longest_bend[near]]
        return relative-np.sum(relative*axis[inner],axis=1)[:,None]*axis[inner]
    a,b,c = seen(beyond(near)),seen(middle[longest_bend[far]]),seen(beyond(far))
    square = lambda vectors:np.sum(vectors*vectors,axis=1)[:,None]
    cross = np.cross(a,b)
    with np.errstate(divide="ignore",invalid="ignore"):
        center = np.cross(square(a)*b-square(b)*a,cross)/(2*square(cross))
        error = np.abs(np.linalg.norm(c-center,axis=1)-np.linalg.norm(center,axis=1))
        # Rounding of the other three moves their circle this much more here.
        x,y = np.linalg.norm(a,axis=1),np.linalg.norm(b,axis=1)
        z = y+np.linalg.norm(c-b,axis=1)
        spread = 1+z*(z-y)/(x*(x+y))+(z+x)*(z-y)/(x*y)+z*(z+x)/(y*(x+y))
        circular = error <= grain*3e-7*spread
    arc = _labels(len(lines),near[circular],far[circular])
    # A strip between two of the same width always has its bends on a circle
    # with theirs. Three strips count as an arc if all are as wide, and may
    # otherwise belong to one that goes on elsewhere.
    size,uneven = np.bincount(arc),np.zeros(len(lines),bool)
    chords = np.stack((np.linalg.norm(a,axis=1),np.linalg.norm(b,axis=1),np.linalg.norm(c-b,axis=1)))
    uneven[arc[near[circular & (chords.max(axis=0) > 1.02*chords.min(axis=0))]]] = True
    uneven &= np.pad(size,(0,len(lines)-len(size))) == 2
    owner = arc[ends]
    owner[(size[owner] < 2) | uneven[owner]] = -1
    row = _labels(len(lines),*ends)[ends[0]]
    searched = (np.bincount(row)[row] >= 4) & ~uneven[arc[ends]].any(axis=0)
    tri,strips = points[triangles],_members(strip)
    bounds = [bend[entries] for entries in _members(side,len(strips))]
    def width(index, edge):
        return np.ptp(tri[strips[index]].reshape(-1,3)@np.cross(normal[index],direction[edge]))
    def continues(index, along):
        """Whether the surface is as curved across the arc, from a strip to the next two.

        None if the strips there do not tell.
        """
        result = None
        for edge in bounds[index]:
            if turn[edge] > math.radians(25) or abs(float(direction[edge]@along)) > .5:
                continue
            second = sides[0,edge]+sides[1,edge]-index
            for beyond in bounds[second]:
                if line[beyond] == line[edge] or abs(float(direction[beyond]@direction[edge])) < .9:
                    continue
                third = sides[0,beyond]+sides[1,beyond]-second
                here = turn[edge]/(width(index,edge)+width(second,edge))
                there = turn[beyond]/(width(second,edge)+width(third,beyond))
                if max(here,there) < 1.25*min(here,there):
                    return True
                result = False
        return result
    def curved_twice(tids, along):
        # A bent tube is a row of short cylinders, each turned a little from the
        # next, and a torus has a narrow one around its axis as well.
        votes = [continues(index,along) for index in np.unique(strip[tids])]
        return votes.count(True) > max(votes.count(False),len(votes)/4)
    result,twice = [],[]
    for label in np.unique(owner[owner >= 0]).tolist():
        own = np.flatnonzero((owner == label).any(axis=0))
        bends = np.concatenate([lines[index] for index in np.unique(ends[:,own])])
        vectors = direction[bends]*length[bends,None]
        vectors[vectors@vectors[np.argmax(length[bends])] < 0] *= -1
        along = _canonical_direction(vectors.sum(axis=0))
        tids = np.concatenate([strips[index] for index in own_strip[own]])
        curved = curved_twice(tids,along)
        searched[own] = searched[own] & curved
        (twice if curved else result).append((along,tids,np.r_[start[bends],end[bends]]))
    return result,twice,curved_twice,[np.flatnonzero(np.isin(strip,own_strip[searched]))]


def _refitted(corners, center, axis, radius):
    """The cylinder closest to corners that lie near one, and their greatest distance from it."""
    for _ in range(4):
        x,y,axis = _frame(axis)
        relative = corners-center
        along,across = relative@axis,np.column_stack((relative@x,relative@y))
        length = np.linalg.norm(across,axis=1)
        toward = across/np.maximum(length,1e-30)[:,None]
        # How a shift, a tilt and a larger radius change each distance.
        reach = max(float(np.abs(along).max()),radius)
        change = np.linalg.lstsq(np.column_stack((toward,toward*(along/reach)[:,None],np.ones(len(along)))),length-radius,rcond=None)[0]
        center = center+x*change[0]+y*change[1]
        axis = axis+(x*change[2]+y*change[3])/reach
        axis = axis/np.linalg.norm(axis)
        radius += float(change[4])
    relative = corners-center
    return center,axis,radius,float(np.abs(np.linalg.norm(relative-(relative@axis)[:,None]*axis,axis=1)-radius).max())


def _whole_cylinder(support, center, axis, radius, tri, normals, adjacency, free, grain):
    """Extend a cylinder over the triangles around it that lie on it as well.

    Where its two rims are divided differently, triangles between them are not
    parallel to the axis. A few strips also give the axis less exactly than all.
    """
    def extended(tolerance):
        whole = fresh = support
        while fresh:
            near = np.asarray(sorted({other for tid in fresh for other in adjacency[tid] if free[other]}-whole),int)
            relative = tri[near]-center
            radial = relative-(relative@axis)[...,None]*axis
            middle = radial.mean(axis=1)
            joins = ((np.abs(np.linalg.norm(radial,axis=2)-radius).max(axis=1,initial=0) <= tolerance)
                     & (np.abs(np.sum(middle*normals[near],axis=1)) > math.cos(math.radians(25))*np.linalg.norm(middle,axis=1)))
            fresh = set(near[joins].tolist())
            whole = whole|fresh
        return whole
    while len(whole := extended(grain*3e-6)) > len(support):
        *fit,error = _refitted(np.unique(tri[sorted(whole)].reshape(-1,3),axis=0),center,axis,radius)
        if error > grain*7e-7:
            support = extended(grain*6e-7)
            break
        support,(center,axis,radius) = whole,fit
    return np.asarray(sorted(support)),center,_canonical_direction(axis),radius


def _cylinder_evidence(points, triangles, normals, areas, axes, scale, grain, excluded, adjacency):
    """Cylinders among the triangles, and where the search for more was cut short.

    Each arc of flat strips is examined by itself, and then each smooth patch.
    What those do not explain is searched along each axis for a few circles, at
    random. Also returns the narrow bands around the axes of tori, which tell
    where those are.
    """
    result, unsearched, bands = [], [], []
    tri,tolerance = points[triangles],6e-7*grain/scale
    origin = (points.min(axis=0)+points.max(axis=0))/2
    free = (areas > 0) & ~excluded

    def projected(axis, refine=True):
        """The free triangles parallel to an axis, as seen along it."""
        ids = np.flatnonzero((np.abs(normals@axis) < .002) & free)
        if len(ids) and refine:
            # Average many native facet planes to remove float32 normal jitter.
            covariance = (normals[ids]*areas[ids,None]).T@normals[ids]
            refined = _canonical_direction(np.linalg.eigh(covariance)[1][:,0])
            if abs(float(refined@axis)) > .9999:
                axis = refined
        x,y,axis = _frame(axis)
        relative = tri[ids]-origin
        return ids,np.stack((relative@x,relative@y),axis=-1)/scale,(x,y,axis)

    def on_circle(view, circle, radius):
        return np.max(np.abs(np.linalg.norm(view[1]-circle,axis=-1)-radius),axis=1) <= tolerance

    def fitted(view, arc):
        """The arc's circle as seen along the view's axis, or None if that is not its axis."""
        x,y,axis = view[2]
        if abs(float(axis@arc[0])) < 1-2e-6:
            return
        relative = (arc[2]-origin)/scale
        fit = _circle(np.column_stack((relative@x,relative@y)))
        return fit[:2] if fit is not None and fit[2] <= tolerance else None

    def accept(tids, center, axis, radius):
        """Keep the cylinder that triangles lie on, unless they say too little for it."""
        x,y,axis = _frame(axis)
        relative = tri[tids]-center
        # A tiny arc is retained as uncertainty, not a full-circle claim.
        if (len(tids) < 16 or np.ptp(relative@axis) < max(scale*.001,grain*3e-6) or _span(np.arctan2(relative@y,relative@x)) < math.radians(20)
                or curved_twice(tids,axis)):
            return tids[:0]
        support,center,axis,radius = _whole_cylinder(set(tids.tolist()),center,axis,radius,tri,normals,adjacency,free,grain)
        result.append({"model":{"kind":"cylinder","origin":center.tolist(),"axis":axis.tolist(),"radius":radius},"triangle_ids":support.tolist()})
        return support

    def add(view, circle, radius):
        x,y,axis = view[2]
        return accept(view[0][on_circle(view,circle,radius)],origin+scale*(x*circle[0]+y*circle[1]),axis,float(radius*scale))

    pairs = _pairs(adjacency,free)
    waiting,twice,curved_twice,settled = _arcs(points,triangles,normals,areas,pairs,grain)
    for axis,tids,corners in twice:
        free[tids] = False
        x,y,axis = _frame(axis)
        relative = (corners-origin)/scale
        fit,levels = _circle(np.column_stack((relative@x,relative@y))),relative@axis
        if fit is not None and fit[2] <= tolerance and np.minimum(levels-levels.min(),levels.max()-levels).max() <= 5*tolerance:
            bands.append({**_region(np.sort(tids).tolist(),tri,areas,"frame_hint"),
                          "analytic_model":{"kind":"torus","center":(origin+scale*(x*fit[0][0]+y*fit[0][1])).tolist(),"axis":axis.tolist()}})
    # A cylinder ground onto a torus closes the arcs around its tube.
    for _,tids,_ in waiting:
        free[tids] = True
    waiting.sort(key=lambda arc:-float(areas[arc[1]].sum()))
    found = []
    while waiting:
        for refine in (True,False):
            view = projected(waiting[0][0],refine)
            if fitted(view,waiting[0]) is not None:
                break
        following = []
        for arc in waiting:
            circle = fitted(view,arc)
            if circle is None:
                following.append(arc)
                continue
            settled.append(arc[1])
            if free[arc[1]].any():
                # The other arcs of the same cylinder make its circle more exact.
                own = view[1][on_circle(view,*circle)].reshape(-1,2)
                refit = _circle(own) if len(own) else None
                free[add(view,*(circle if refit is None else refit[:2]))] = False
        if len(following) == len(waiting):
            following = following[1:]
        else:
            found.append(view[2][2])
        waiting = following
    first,second = pairs[:,free[pairs].all(axis=0)]
    smooth = np.sum(normals[first]*normals[second],axis=1) > math.cos(math.radians(25))
    patches = [tids for tids in _members(_labels(len(triangles),first[smooth],second[smooth])) if len(tids) >= 12]
    patches.sort(key=lambda tids:-float(areas[tids].sum()))
    for index,tids in enumerate(patches):
        field = normals[tids]
        values,vectors = np.linalg.eigh((field*areas[tids,None]).T@field)
        if index < 24 and values[1] > 0 and values[0] < values[1]*1e-5 and values[1] > values[2]*.05:
            found.append(_canonical_direction(vectors[:,0]))
        # Between rims on curved faces no triangle need be parallel to the axis,
        # but a wall by itself still tells its cylinder.
        if len(tids) < 16 or values[0] > values[1]*.1:
            continue
        x,y,axis = _frame(vectors[:,0])
        corners = np.unique(tri[tids].reshape(-1,3),axis=0)
        center = corners.mean(axis=0)
        fit = _circle(np.column_stack(((corners-center)@x,(corners-center)@y)))
        if fit is None or len(corners) < 12:
            continue
        *model,error = _refitted(corners,center+x*fit[0][0]+y*fit[0][1],axis,fit[1])
        if error <= grain*6e-7:
            free[accept(tids,*model)] = False
            settled.append(tids)
    axes,settled = list(axes),np.concatenate(settled)
    for axis in found[:24]:
        if not any(abs(float(axis@old)) > 1-1e-8 for old in axes):
            axes.insert(0,axis)
    for axis_index,axis in enumerate(axes):
        view = projected(axis)
        if len(view[0]) < 16:
            continue
        circles,trials = _circle_consensus(view[1].reshape(-1,2),4e-7*grain/scale,maximum=5,seed=axis_index+91)
        explained = np.concatenate([view[0][:0]]+[add(view,*circle) for circle in circles])
        if trials is not None:
            unsearched.append((np.setdiff1d(view[0],np.union1d(explained,settled)),trials))
    return result,unsearched,bands


def _possibly_missed(regions, unsearched, normals):
    """Triangles of unresolved walls that a search at random may have missed."""
    missed = set()
    for region in regions:
        if region["surface_kind"] != "unresolved_curved":
            continue
        for ids,trials in unsearched:
            own = np.intersect1d(region["triangle_ids"],ids)
            if len(own) < 16 or 2*len(own) < len(region["triangle_ids"]) or np.abs(normals[own]@normals[own[0]]).min() > math.cos(math.radians(.06)):
                continue
            # A trial draws three points. All must be this wall's to find it.
            if (1-(len(own)/len(ids))**3)**trials > .01:
                missed.update(own.tolist())
    return sorted(missed)


def _region(tids, tri, areas, kind, plane=None):
    values = tri[tids].reshape(-1,3)
    return {"id":"region-"+canonical_digest(tids)[:20],"triangle_ids":tids,"area":float(areas[tids].sum()),"normal":plane["normal"] if plane else None,
            "plane":plane,"provisional":True,"surface_kind":kind,"bounds":{"min":values.min(axis=0).tolist(),"max":values.max(axis=0).tolist()}}


def _surface_region(tids, model, tri, normals, areas):
    """A region on a sphere, cylinder or torus, measured on its own triangles.

    Other triangles, and other regions, may lie on the same surface.
    """
    kind,model = model["kind"],dict(model)
    axis = np.asarray(model.get("axis",(0.,0.,0.)))
    def outward(positions):
        """Vectors to positions from the surface's center, axis or ring, and its radius."""
        relative = positions-np.asarray(model.get("center",model.get("origin")))
        if kind == "sphere":
            return relative,model["radius"]
        radial = relative-(relative@axis)[:,None]*axis
        if kind == "cylinder":
            return radial,model["radius"]
        return relative-model["major_radius"]*radial/np.maximum(np.linalg.norm(radial,axis=1)[:,None],1e-30),model["minor_radius"]
    region = _region(tids,tri,areas,kind)
    corners,middle = tri[tids].reshape(-1,3),tri[tids].mean(axis=1)
    vectors,radius = outward(corners)
    deviation = np.abs(np.linalg.norm(vectors,axis=1)-radius)
    inner,_ = outward(middle)
    region.update(orientation_agreement=int(np.sign(np.median(np.sum(inner*normals[tids],axis=1)))),
                  fit_error={"source_vertex_maximum":float(deviation.max()),
                             "triangle_centroid_maximum":float(np.abs(np.linalg.norm(inner,axis=1)-radius).max()),"estimated":True})
    if kind == "cylinder":
        x,y,_ = _frame(axis)
        along = (corners-np.asarray(model["origin"]))@axis
        model.update(origin=(np.asarray(model["origin"])+axis*along.min()).tolist(),height=float(np.ptp(along)))
        start,end,_ = angular_interval(np.arctan2(vectors@y,vectors@x).reshape(-1,3))
        region["angular_span"] = end-start
    region["analytic_model"] = model
    return region


def _coherent_regions(points, triangles, normals, areas, adjacency, axes, scale, grain):
    """Partition original triangles into compact analytic or unresolved patches."""
    tri = points[triangles]
    # This recognition threshold covers the rounding of coordinates. It is
    # independent of acceptance and never welds or alters source geometry.
    distance_tolerance = grain*3e-7
    # As much as that tilts a narrow triangle.
    longest = np.linalg.norm(tri-np.roll(tri,-1,axis=1),axis=2).max(axis=1)
    tilt = np.arcsin(np.minimum(distance_tolerance*longest/np.maximum(areas,1e-300),1))
    angular_cosine = np.cos(np.maximum(tilt,math.radians(.06)))
    remaining = set(range(len(triangles)))
    plane_groups = []
    for seed in np.argsort(-areas,kind="stable").tolist():
        if seed not in remaining:
            continue
        remaining.remove(seed)
        normal, anchor = normals[seed],tri[seed,0]
        stack, group = [seed],[seed]
        while stack:
            current = stack.pop()
            for neighbor in adjacency[current]:
                if neighbor not in remaining:
                    continue
                if abs(float(normals[neighbor]@normal)) < angular_cosine[neighbor] or np.max(np.abs((tri[neighbor]-anchor)@normal)) > distance_tolerance:
                    continue
                remaining.remove(neighbor)
                stack.append(neighbor)
                group.append(neighbor)
        if float(areas[group].sum()) < scale*grain*1e-5:
            # In a small patch of a curved surface the triangles tilt no more either.
            group = [tid for tid in group if abs(float(normals[tid]@normal)) >= math.cos(math.radians(.06))]
        plane_groups.append(sorted(group))
    evidence = _sphere_evidence(points,triangles,normals,areas,scale,grain,adjacency) if len(triangles)>=24 else []
    excluded = np.zeros(len(triangles),dtype=bool)
    for item in evidence:
        excluded[item["triangle_ids"]] = True
    cylinders,unsearched,bands = _cylinder_evidence(points,triangles,normals,areas,axes,scale,grain,excluded,adjacency) if len(triangles)>=32 else ([],[],[])
    evidence.extend(cylinders)
    evidence.sort(key=lambda item:-float(areas[item["triangle_ids"]].sum()))
    assigned = np.zeros(len(triangles),dtype=bool)
    regions = []
    for item in evidence:
        tids = np.asarray(item["triangle_ids"],int)
        tids = tids[~assigned[tids]]
        if len(tids) < 12:
            continue
        if item["model"]["kind"] == "cylinder":
            connections = _cylindrical_groups(tids,tri,areas,adjacency,item["model"],grain*3e-6,8)
            connections = _over_seams(connections,triangles,points,item["model"],grain*3e-6)
        else:
            connections = [connected for connected in connected_components(tids,adjacency) if len(connected) >= 8]
        for connected in connections:
            assigned[connected] = True
            regions.append(_surface_region(connected,item["model"],tri,normals,areas))
    for tids in plane_groups:
        # Substantial planar evidence becomes one region; isolated curved facets
        # are deferred to connected unresolved patches rather than thousands of
        # one-triangle pseudo-regions.
        area = float(areas[tids].sum())
        if len(tids) < 2 or area < scale*scale*1e-5 or len(tids) == 2 and area < scale*scale*.001:
            continue
        for connected in connected_components([t for t in tids if not assigned[t]],adjacency):
            if not connected:
                continue
            assigned[connected] = True
            sample = tri[connected].reshape(-1,3)
            center = sample.mean(axis=0)
            _,_,vectors = np.linalg.svd((sample-center)[::max(1,len(sample)//2000)],full_matrices=False)
            normal = _canonical_direction(vectors[-1])
            regions.append(_region(connected,tri,areas,"plane",{"normal":normal.tolist(),"offset":float(normal@center)}))
    residual_adjacency = [set() for _ in triangles]
    for current,neighbors in enumerate(adjacency):
        if assigned[current]:
            continue
        for neighbor in neighbors:
            if not assigned[neighbor] and abs(float(normals[current]@normals[neighbor])) > math.cos(math.radians(25)):
                residual_adjacency[current].add(neighbor)
    for tids in connected_components(np.flatnonzero(~assigned),residual_adjacency):
        regions.append(_region(tids,tri,areas,"unresolved_curved"))
    regions.sort(key=lambda entry:(-entry["area"],entry["id"]))
    return regions,unsearched,bands


def _plane_directions(regions):
    planes=[]
    for region in sorted(regions,key=lambda r:-r.get("area",0.)):
        if not region.get("plane"):continue
        axis=_canonical_direction(region["plane"]["normal"])
        if not any(abs(float(axis@old))>1-1e-8 for old in planes):planes.append(axis)
        if len(planes)>=24:break
    return planes


def _frames(regions,around,planes=None):
    """Bound axis search before plane-pair enumeration, including facet grids."""
    result=[]
    if planes is None:planes=_plane_directions(regions)
    def append(axis,origin,maximum=18):
        axis=_canonical_direction(axis);origin=np.asarray(origin,float)
        origin=origin-axis*float(origin@axis)
        if len(result)<maximum and not any(abs(float(axis@old))>1-1e-8 and np.linalg.norm(origin-point)<1e-6 for old,point in result):
            result.append((axis,origin))
    def gap(region):
        low,high=region["bounds"]["min"],region["bounds"]["max"]
        return min((float(np.linalg.norm(np.maximum(0,np.maximum(np.subtract(low,other["bounds"]["max"]),np.subtract(other["bounds"]["min"],high))))) for other in around),default=0.)
    # Recognized cylinder axes are strongest, those nearest to the regions in
    # question first. PCA/original-edge source hints must precede a forest of
    # normals from planar torus tessellation strips.
    for region in sorted((region for region in regions if region.get("analytic_model",{}).get("kind") in ("cylinder","cone","torus")),key=gap):
        model=region["analytic_model"]
        axis=_canonical_direction(model["axis"])
        for plane in planes:
            if abs(float(plane@axis))>1-1e-8:axis=plane;break
        append(axis,model.get("origin",model.get("center")),10)
    for region in regions:
        if region.get("axis_hint"):append(region["axis_hint"],region["axis_origin"])
    for normal in planes:append(normal,np.zeros(3))
    for i,a in enumerate(planes):
        for b in planes[i+1:]:
            if len(result)>=18:return result
            axis=np.cross(a,b)
            if np.linalg.norm(axis)>=.2:append(axis,np.zeros(3))
    return result


def _determines_torus(angles,around,areas,minor_radius,tolerance):
    """Whether facets with their corners on a torus single out that torus.

    `angles` are the corners' angles around its tube and `around` those around
    its axis. The corners lie on rings around the axis. Two rings, such as the
    ends of a bore or a cone, lie on infinitely many tori, any three on exactly
    one, and so do the four of a symmetric profile. Up to there only the even
    steps of a tessellated arc tell a torus from a chain of cones. A single step
    around the axis says nothing either: it may be a straight round edge. Nor
    does a strip so narrow that it hardly bends, such as one of a sphere.
    """
    ordered=np.sort(around,axis=None);span=2*math.pi-np.diff(np.r_[ordered,ordered[0]+2*math.pi]).max()
    if span<1.5*_typical_turn(_facet_turns(around),areas):return False
    turns=_facet_turns(angles)
    ordered=np.sort(angles,axis=None);gaps=np.diff(np.r_[ordered,ordered[0]+2*math.pi])
    bulge=minor_radius*(1-math.cos(min(math.pi,2*math.pi-gaps.max())/2))
    if bulge<=10*tolerance or _typical_turn(turns,areas)>ROUND_TURN:return False
    # How far a shift, a tilt and larger radii move the torus at each corner.
    # No mixture of them as large as the tube may go unnoticed.
    a,b=angles.ravel(),around.ravel();out,up=np.cos(a),np.sin(a);x,y=np.cos(b),np.sin(b)
    moves=np.column_stack((out*x,out*y,up,up*x,up*y,out,np.ones(len(a))))
    if np.linalg.svd(moves,compute_uv=False)[-1]/math.sqrt(len(a))*minor_radius<=tolerance:return False
    rings=np.count_nonzero(gaps*minor_radius>4*tolerance)
    steps=turns[turns*minor_radius>4*tolerance]
    return rings>=5 or rings>=3 and len(steps)>0 and steps.max()<=1.1*steps.min()


def _torus_groups(candidates,tri,areas,adjacency,model,free,known,tolerance):
    """Connected facets on a torus that is known already or that some of them determine."""
    own=candidates[free[candidates]]
    if not len(own):return []
    x,y,axis=_frame(np.asarray(model["axis"]));relative=tri[candidates]-np.asarray(model["center"]);height=relative@axis
    angles=np.zeros((len(tri),3));around=np.zeros((len(tri),3))
    around[candidates]=np.arctan2(relative@y,relative@x)
    angles[candidates]=np.arctan2(height,np.linalg.norm(relative-height[...,None]*axis,axis=-1)-model["major_radius"])
    turns=_facet_turns(angles)
    # A cylinder ground onto a torus has its rims on that torus, but is wider
    # than the facets around it.
    joining=free[candidates]|(turns[candidates]<=1.25*_typical_turn(turns[own],areas[own]))
    groups=[group for group in connected_components(candidates[joining].tolist(),adjacency) if len(group)>=12]
    if not any(abs(float(axis@other["axis"]))>1-1e-8 and max(np.linalg.norm(np.subtract(model["center"],other["center"])),abs(model["major_radius"]-other["major_radius"]),
                                                             abs(model["minor_radius"]-other["minor_radius"]))<=20*tolerance for other in known):
        evidence=[[tid for tid in group if free[tid]] for group in groups]
        if not any(len(group)>=12 and _determines_torus(angles[group],around[group],areas[group],model["minor_radius"],tolerance) for group in evidence):return []
        known.append(model)
    return groups


def _on_torus(torus,candidates,tri,normals,tolerance):
    """The candidates among the triangles that lie on a torus and face along it."""
    center,axis,major,minor=torus
    def tube(points):
        """Vectors to points from the circle in the middle of the tube."""
        relative=points-center;radial=relative-(relative@axis)[...,None]*axis
        return relative-major*radial/np.maximum(np.linalg.norm(radial,axis=-1)[...,None],1e-30)
    ids=candidates[np.abs(np.linalg.norm(tube(tri[candidates]),axis=2)-minor).max(axis=1,initial=0)<tolerance]
    direction=tube(tri[ids].mean(axis=1))
    return ids[np.abs(np.sum(direction*normals[ids],axis=1))>.97*np.linalg.norm(direction,axis=1)]


def _closer_torus(corners,center,axis,major,minor):
    """The torus closest to corners that lie near one."""
    for _ in range(4):
        x,y,axis=_frame(axis);relative=corners-center;height=relative@axis
        outward=relative-height[:,None]*axis;distance=np.linalg.norm(outward,axis=1);outward/=np.maximum(distance,1e-30)[:,None]
        direction=outward*(distance-major)[:,None]+height[:,None]*axis;length=np.linalg.norm(direction,axis=1);direction/=np.maximum(length,1e-30)[:,None]
        # How a shift, a tilt and larger radii change each distance.
        turning=np.cross(relative,direction)/major
        change=np.linalg.lstsq(np.column_stack((direction@x,direction@y,direction@axis,turning@y,-turning@x,np.sum(direction*outward,axis=1),np.ones(len(corners)))),length-minor,rcond=None)[0]
        center=center+x*change[0]+y*change[1]+axis*change[2]
        axis=axis+(x*change[3]+y*change[4])/major;axis/=np.linalg.norm(axis)
        major,minor=major+float(change[5]),minor+float(change[6])
    return center,axis,major,minor


def refine_torus_regions(points,triangles,normals,areas,adjacency,regions,scale,grain,frame_regions=None,cylindrical=(),toroidal=True):
    """Split unresolved regions into the tori, if wanted, and cylinders they contain.

    `cylindrical` triangles already belong to a recognized cylinder. They join
    a torus that the other triangles determine, and never establish one. The
    band of facets along a torus's equator looks like a short cylinder.
    """
    tri = points[triangles]
    output = []
    frame_regions = regions if frame_regions is None else frame_regions
    planes = _plane_directions(frame_regions)
    free = np.ones(len(triangles),dtype=bool)
    free[list(cylindrical)] = False
    tori = []
    for region in regions:
        if region.get("surface_kind") != "unresolved_curved" or len(region["triangle_ids"])<24:
            output.append(region)
            continue
        original = np.asarray(region["triangle_ids"],int)
        remaining = set(original.tolist())
        proposals = []
        for index,(axis,origin) in enumerate(_frames(frame_regions,[region],planes)):
            vertices = np.unique(tri[original].reshape(-1,3),axis=0)-origin
            axial = vertices@axis
            # Beside the region, however far that is from the origin.
            middle = (axial.min()+axial.max())/2
            origin,vertices,axial = origin+axis*middle,vertices-axis*middle,axial-middle
            radial = np.linalg.norm(vertices-axial[:,None]*axis,axis=1)
            x,y,axis=_frame(axis)
            cylinder_circle=_circle(np.column_stack((vertices@x,vertices@y)))
            if cylinder_circle is not None and cylinder_circle[2]<grain*7e-7 and np.ptp(axial)>max(scale*.001,grain*3e-6):
                center2,radius,_error=cylinder_circle
                centerline=origin+x*center2[0]+y*center2[1]
                low,high=float(axial.min()),float(axial.max())
                model={"kind":"cylinder","origin":(centerline+axis*low).tolist(),"axis":axis.tolist(),"radius":radius,"height":high-low}
                proposals.append((float(areas[original].sum()),original,model))
            q = np.column_stack((radial,axial))/scale
            for center,radius in _circle_consensus(q,4e-7*grain/scale,maximum=6,seed=index+611)[0] if toroidal else ():
                if not .0001<radius<.5 or center[0]<=radius*1.01 or center[0]>2:
                    continue
                torus = origin+axis*center[1]*scale,axis,float(center[0]*scale),float(radius*scale)
                ids = _on_torus(torus,original,tri,normals,grain*7e-7)
                # An axis that is slightly off meets only a part of the torus.
                for _ in range(8 if len(ids)>=16 else 0):
                    closer = _closer_torus(np.unique(tri[ids].reshape(-1,3),axis=0),*torus)
                    wider = _on_torus(closer,original,tri,normals,grain*7e-7)
                    # On a sphere the ring shrinks to its center.
                    if len(wider)<=len(ids) or closer[2]<=closer[3]*1.01:break
                    torus,ids = closer,wider
                if len(ids)<16:
                    continue
                model = {"kind":"torus","center":torus[0].tolist(),"axis":torus[1].tolist(),"major_radius":torus[2],"minor_radius":torus[3]}
                proposals.append((float(areas[ids].sum()),ids,model))
        for _,ids,model in sorted(proposals,key=lambda item:-item[0]):
            available = sorted(set(ids.tolist())&remaining)
            if model["kind"]=="torus":
                groups = _torus_groups(np.asarray(available,int),tri,areas,adjacency,model,free,tori,grain*7e-7)
            else:
                groups = _cylindrical_groups(available,tri,areas,adjacency,model,grain*3e-6,12)
            for connected in groups:
                remaining.difference_update(connected)
                output.append(_surface_region(connected,model,tri,normals,areas))
        output.extend(_region(connected,tri,areas,"unresolved_curved") for connected in connected_components(remaining,adjacency))
    output.sort(key=lambda item:(-item["area"],item["id"]))
    return output


def helical_profile_evidence(points,triangles,normals,regions,scale,grain):
    tri=points[triangles];middle=tri.mean(axis=1)
    flanks=[]
    unresolved=[region for region in regions if region.get("surface_kind")=="unresolved_curved" and len(region["triangle_ids"])>=40]
    center=(points.min(axis=0)+points.max(axis=0))/2
    for axis,origin in _frames(regions,unresolved):
        # Beside the mesh, however far that is from the origin.
        x,y,axis=_frame(axis);origin=origin+axis*float((center-origin)@axis)
        for region in unresolved:
            tids=np.asarray(region["triangle_ids"],int);normal=normals[tids]
            relative=middle[tids]-origin;denominator=normal@axis
            numerator=np.sum(normal*np.cross(axis,relative),axis=1)
            good=np.abs(denominator)>.15
            if good.sum()<20:
                continue
            pitch_values=-2*math.pi*numerator[good]/denominator[good]
            pitch=float(np.median(pitch_values));mad=float(np.median(np.abs(pitch_values-pitch)))
            if not scale*1e-4<abs(pitch)<scale*.5 or mad>abs(pitch)*.5:
                continue
            vertices=np.unique(tri[tids].reshape(-1,3),axis=0)-origin
            axial=vertices@axis;radial_vector=vertices-axial[:,None]*axis
            radial=np.linalg.norm(radial_vector,axis=1);angle=np.arctan2(radial_vector@y,radial_vector@x)
            if np.ptp(radial)<scale*1e-4 or np.ptp(axial)<abs(pitch)*.8:
                continue
            cycles=axial/pitch-angle/(2*math.pi)
            anchor=float(np.angle(np.mean(np.exp(cycles*2j*math.pi)))/(2*math.pi))
            def phase(p):return (axial/p-angle/(2*math.pi)-anchor+.5)%1-.5
            slope,intercept=np.linalg.lstsq(np.column_stack((phase(pitch),np.ones(len(radial)))),radial,rcond=None)[0]
            initial=[pitch,slope,intercept]
            bounds=([pitch*.85,-scale*4,-scale*4],[pitch*1.15,scale*4,scale*4]) if pitch>0 else ([pitch*1.15,-scale*4,-scale*4],[pitch*.85,scale*4,scale*4])
            fit=least_squares(lambda value:(radial-(value[1]*phase(value[0])+value[2]))/scale,initial,bounds=bounds,max_nfev=80,ftol=1e-12,xtol=1e-12,gtol=1e-12)
            error=np.abs(fit.fun)*scale
            if not fit.success or error.max()>grain*8e-7:
                continue
            pitch=float(fit.x[0]);phase_value=pitch*(phase(pitch)+anchor)
            phase_value-=math.floor(float(phase_value.min())/abs(pitch))*abs(pitch)
            if np.ptp(phase_value)>abs(pitch)*.8:
                continue
            flanks.append({"region_ids":[region["id"]],"triangle_ids":region["triangle_ids"],"axis":axis.tolist(),"axis_origin":origin.tolist(),
                           "x_direction":x.tolist(),"pitch":abs(pitch),"handedness":"right" if pitch>0 else "left",
                           "phase_interval":[float(phase_value.min()),float(phase_value.max())],"radial_interval":[float(radial.min()),float(radial.max())],
                           "axial_interval":[float(axial.min()),float(axial.max())],"radial_slope":float(fit.x[1]/pitch),
                           "fit_error":{"source_vertex_maximum":float(error.max()),"source_vertex_rms":float(np.sqrt(np.mean(error**2))),"estimated":True}})
    features=[];used=set();apart=max(scale*1e-5,grain*8e-7)
    for first in flanks:
        for second in flanks:
            if first is second or first["radial_slope"]*second["radial_slope"]>=0 or first["handedness"]!=second["handedness"]:
                continue
            if abs(first["pitch"]-second["pitch"])>apart or np.linalg.norm(np.asarray(first["axis"])-second["axis"])>1e-4 or np.linalg.norm(np.asarray(first["axis_origin"])-second["axis_origin"])>apart:
                continue
            if np.max(np.abs(np.asarray(first["radial_interval"])-second["radial_interval"]))>apart:
                continue
            a,b=(first,second) if first["radial_slope"]>0 else (second,first)
            pitch=(a["pitch"]+b["pitch"])/2
            b=copy.deepcopy(b)
            shift=math.ceil((a["phase_interval"][1]-b["phase_interval"][0])/pitch)*pitch
            b["phase_interval"]=[value+shift for value in b["phase_interval"]]
            if a["phase_interval"][1]>=b["phase_interval"][0] or b["phase_interval"][1]>a["phase_interval"][0]+pitch:
                continue
            identities=sorted(a["region_ids"]+b["region_ids"])
            identity="helical-profile-"+canonical_digest(identities)[:20]
            if identity in used:continue
            used.add(identity)
            r0=(a["radial_interval"][0]+b["radial_interval"][0])/2;r1=(a["radial_interval"][1]+b["radial_interval"][1])/2
            low=min(a["axial_interval"][0],b["axial_interval"][0]);high=max(a["axial_interval"][1],b["axial_interval"][1]);pitch=(a["pitch"]+b["pitch"])/2
            # Phase is in the world-axis coordinate convention. Account for
            # translating the constructor's origin to the observed lower end.
            shift=low%pitch
            profile=[[r0,a["phase_interval"][0]-shift],[r1,a["phase_interval"][1]-shift],
                     [r1,b["phase_interval"][0]-shift],[r0,b["phase_interval"][1]-shift]]
            model={"kind":"helical_sweep","origin":(np.asarray(a["axis_origin"])+np.asarray(a["axis"])*low).tolist(),
                   "axis":a["axis"],"x_direction":a["x_direction"],"pitch":pitch,"height":high-low,"handedness":a["handedness"],
                   "phase_degrees":0.,"profile":{"outer":profile,"holes":[]}}
            features.append({"id":identity,"kind":"helical_radial_profile","region_ids":identities,"model":model,"flanks":[a,b],
                             "baseline_radius":r0,"radial_range":[r0,r1],"axial_interval":[low,high],
                             "construction_role":"boundary evidence; groove tool needs a separately constructed core and material-side interpretation",
                             "fit_error":{"source_vertex_maximum":max(a["fit_error"]["source_vertex_maximum"],b["fit_error"]["source_vertex_maximum"]),"estimated":True}})
    return features


def _section_loops(points,triangles,axis,level,x,y):
    """Join only identical original-edge intersection events, never near gaps."""
    unique,reverse=np.unique(points,axis=0,return_inverse=True)
    welded=reverse[triangles];values=unique@axis-level
    events={};segments=set()
    for face in welded:
        signs=values[face]
        if np.min(signs)>0 or np.max(signs)<0:continue
        if np.count_nonzero(signs==0)>1:return []
        keys=[]
        for first,second in zip(face,np.roll(face,-1)):
            a,b=values[first],values[second]
            if a==0:
                key=("v",int(first));position=unique[first]
            elif a*b<0:
                key=("e",int(min(first,second)),int(max(first,second)))
                position=unique[first]+a/(a-b)*(unique[second]-unique[first])
            else:continue
            events[key]=np.array([position@x,position@y]);keys.append(key)
        keys=list(dict.fromkeys(keys))
        if len(keys)==2:segments.add(tuple(sorted(keys)))
    neighbors={}
    for a,b in segments:neighbors.setdefault(a,set()).add(b);neighbors.setdefault(b,set()).add(a)
    if not neighbors or any(len(value)!=2 for value in neighbors.values()):return []
    remaining=set(neighbors);loops=[]
    while remaining:
        first=min(remaining);current=first;previous=None;loop=[]
        while current in remaining:
            remaining.remove(current);loop.append(events[current]);following=sorted(neighbors[current]-({previous} if previous else set()))
            previous,current=current,following[0]
        if current!=first:return []
        if len(loop)>=8:loops.append(np.asarray(loop))
    return loops


def _rounded_rectangle(loop,scale,grain):
    # The box around the loop is smallest along its sides. The directions in which
    # the loop is longest and shortest say nothing about those of a square.
    center=loop.mean(axis=0);angles=np.arange(90)*math.pi/90
    sizes=[float(np.ptp(loop@np.array([math.cos(angle),math.sin(angle)]))) for angle in angles]
    # The long side comes first.
    angle=angles[min(range(90),key=lambda i:(sizes[i]*sizes[i-45],-sizes[i]))]
    rotation=np.array([[math.cos(angle),-math.sin(angle)],[math.sin(angle),math.cos(angle)]])
    local=(loop-center)@rotation;low,high=local.min(axis=0),local.max(axis=0)
    center+=rotation@((low+high)/2);width,height=high-low
    if min(width,height)<scale*1e-4:return None
    minimum=min(width,height)
    def residual(v):
        c=v[:2];w,h,r=v[2:5];a=v[5];rot=np.array([[math.cos(a),-math.sin(a)],[math.sin(a),math.cos(a)]])
        q=np.abs((loop-c)@rot)-np.array([w/2-r,h/2-r])
        return (np.linalg.norm(np.maximum(q,0),axis=1)+np.minimum(np.maximum(q[:,0],q[:,1]),0)-r)/scale
    initial=np.r_[center,width,height,minimum/4,angle]
    fit=least_squares(residual,initial,bounds=(np.r_[center-scale,width*.7,height*.7,minimum*.02,angle-.4],
                                             np.r_[center+scale,width*1.3,height*1.3,minimum*.4999,angle+.4]),max_nfev=100,ftol=1e-11,xtol=1e-11,gtol=1e-11)
    error=np.abs(fit.fun)*scale;c=fit.x[:2];w,h,r,a=fit.x[2:]
    if not fit.success or error.max()>max(scale*2e-5,grain*7e-7) or r>=min(w,h)*.49 or min(w-2*r,h-2*r)<scale*.001:
        return None
    return {"center":c.tolist(),"width":float(w),"height":float(h),"corner_radius":float(r),"angle_radians":float(a),
            "sampled_maximum":float(error.max()),"sampled_rms":float(np.sqrt(np.mean(error**2))),"sample_count":len(loop)}


def _rounded_profile(rectangle):
    c=np.asarray(rectangle["center"]);w,h,r=rectangle["width"],rectangle["height"],rectangle["corner_radius"];a=rectangle["angle_radians"]
    rot=np.array([[math.cos(a),-math.sin(a)],[math.sin(a),math.cos(a)]])
    corners=[np.array([w/2-r,-h/2+r]),np.array([w/2-r,h/2-r]),np.array([-w/2+r,h/2-r]),np.array([-w/2+r,-h/2+r])]
    starts=[-math.pi/2,0,math.pi/2,math.pi];arcs=[]
    transform=lambda p:(c+rot@p).tolist()
    for corner,start in zip(corners,starts):
        positions=[transform(corner+r*np.array([math.cos(v),math.sin(v)])) for v in (start,start+math.pi/4,start+math.pi/2)]
        arcs.append({"kind":"arc","start":positions[0],"mid":positions[1],"end":positions[2]})
    segments=[]
    for i,arc in enumerate(arcs):
        segments.append(arc);segments.append({"kind":"line","start":arc["end"],"end":arcs[(i+1)%4]["start"]})
    return {"outer":{"segments":segments},"holes":[]}


def _directions_between_faces(regions,local,scale):
    """The directions of the edges in which the flat faces around some points meet."""
    nearby=[]
    for plane in regions:
        if not plane.get("plane"):continue
        bounds=plane.get("bounds",{});lo=np.asarray(bounds.get("min",[-np.inf]*3));hi=np.asarray(bounds.get("max",[np.inf]*3))
        if np.any(hi<local.min(axis=0)-scale*.01) or np.any(lo>local.max(axis=0)+scale*.01):continue
        normal=np.asarray(plane["plane"]["normal"])
        if not any(abs(float(normal@old))>1-1e-8 for old in nearby):nearby.append(normal)
    candidates=[]
    for first in nearby:
        for second in nearby:
            axis=np.cross(first,second);length=np.linalg.norm(axis)
            if length<.2:continue
            axis/=length
            if not any(abs(float(axis@old))>1-1e-8 for old in candidates):candidates.append(axis)
    return candidates


def rounded_extrusion_evidence(points,triangles,regions,adjacency,scale,grain):
    same=max(scale*5e-5,grain*7e-7);tri=points[triangles];features=[];seen=set();centers=tri.mean(axis=1)
    vectors=np.cross(tri[:,1]-tri[:,0],tri[:,2]-tri[:,0]);vectors/=np.maximum(np.linalg.norm(vectors,axis=1)[:,None],1e-30)
    def parallel(axis,local):
        """The side facets around some points, wherever they lie along the axis."""
        return np.flatnonzero((np.abs(vectors@axis)<.003)&np.all(centers>=local.min(axis=0)-scale*.002,axis=1)&np.all(centers<=local.max(axis=0)+scale*.002,axis=1))
    def pooled(axis,local,owned):
        """Record the profile of side facets that show all four of its corners."""
        x,y,axis=_frame(axis);levels=local@axis;low,high=float(levels.min()),float(levels.max())
        if high-low<scale*.005 or len(owned)<16:return False
        samples=np.unique(tri[owned].reshape(-1,3),axis=0)
        projected=np.column_stack((samples@x,samples@y))
        fit=_rounded_rectangle(projected,scale,grain)
        if fit is None:return False
        a=fit["angle_radians"];rot=np.array([[math.cos(a),-math.sin(a)],[math.sin(a),math.cos(a)]])
        q=(projected-fit["center"])@rot
        corner=(np.abs(q[:,0])>fit["width"]/2-fit["corner_radius"]*.9)&(np.abs(q[:,1])>fit["height"]/2-fit["corner_radius"]*.9)
        if len({tuple(np.sign(row)) for row in q[corner]})!=4 or corner.sum()<12:return False
        key=tuple(np.round(np.r_[axis,fit["center"],fit["width"],fit["height"],fit["corner_radius"]],4))
        if key in seen:return True
        seen.add(key);identity="rounded-extrusion-"+canonical_digest(list(key))[:20];members=set(owned.tolist())
        features.append({"id":identity,"kind":"rounded_rectangle_extrusion","region_ids":[entry["id"] for entry in regions if members&set(entry["triangle_ids"])],
                         "axis":axis.tolist(),"x_direction":x.tolist(),
                         "profile":_rounded_profile(fit),"dimensions":{k:fit[k] for k in ("center","width","height","corner_radius","angle_radians")},
                         "parallel_side_triangle_ids":owned.tolist(),"observed_axial_interval":[low,high],
                         "fit_error":{"source_profile_maximum":fit["sampled_maximum"],"estimated":True},
                         "evidence_method":"axis-parallel bounded side facets across multiple axial positions; all four rounded corners observed",
                         "construction_role":"localized subtractive profile; shell intersections bound visible wall extents and adjacent blends remain separate"})
        return True
    corner_groups=[]
    for region in regions:
        model=region.get("analytic_model",{})
        if model.get("kind")!="cylinder" or model["radius"]>scale*.05:continue
        axis,radius=_canonical_direction(model["axis"]),model["radius"]
        for other,size,values in corner_groups:
            if abs(float(axis@other))>1-5e-9 and abs(radius-size)<max(scale*1e-4,same):
                values.append(region);break
        else:corner_groups.append((axis,radius,[region]))
    # Four equal corners along one direction tell the direction of a profile by
    # themselves. When other facets are among those near them, the profile is in
    # the wall that joins the corners.
    for axis,_,corners in corner_groups:
        if len(corners)<4:continue
        owner={tid:index for index,region in enumerate(corners) for tid in region["triangle_ids"]}
        local=tri[list(owner)].reshape(-1,3)
        if len(corners)<=12 and np.linalg.norm(np.ptp(local,axis=0))<scale*.35 and pooled(axis,local,parallel(axis,local)):continue
        free=set(np.flatnonzero(np.abs(vectors@axis)<.003).tolist())|set(owner)
        for region in corners:
            front=[region["triangle_ids"][0]];wall=set()
            while front:
                current=front.pop()
                if current in free:free.remove(current);wall.add(current);front.extend(adjacency[current])
            if len({owner[tid] for tid in wall if tid in owner})<4:continue
            local=tri[[tid for tid in wall if tid in owner]].reshape(-1,3)
            if np.linalg.norm(np.ptp(local,axis=0))<scale*.35:pooled(axis,local,np.array(sorted(wall)))
    # Localized unresolved components are where a rounded cut can hide among
    # sphere intersections and blend surfaces; large body sections are not a
    # substitute for matching its repeated local profiles.
    for region in regions:
        if region.get("surface_kind")!="unresolved_curved" or len(region["triangle_ids"])<100:continue
        local=tri[region["triangle_ids"]].reshape(-1,3)
        if np.linalg.norm(np.ptp(local,axis=0))>scale*.35:continue
        for axis in _directions_between_faces(regions,local,scale)[:4]:
            # An opening cut into a curved shell need not have one unoccluded
            # section containing its complete profile. Pool only native side
            # facets parallel to the extrusion axis, retaining their 3D scope.
            if pooled(axis,local,parallel(axis,local)):continue
            x,y,axis=_frame(axis);levels=local@axis;low,high=float(levels.min()),float(levels.max())
            if high-low<scale*.005:continue
            found=[]
            for fraction in (.25,.375,.5,.625,.75):
                level=low+(high-low)*fraction+scale*1.234e-7
                for loop in _section_loops(points,triangles,axis,level,x,y):
                    center_world=x*np.mean(loop[:,0])+y*np.mean(loop[:,1])+axis*level
                    if np.any(center_world<local.min(axis=0)-scale*.01) or np.any(center_world>local.max(axis=0)+scale*.01):continue
                    fit=_rounded_rectangle(loop,scale,grain)
                    if fit is not None:found.append((level,fit))
            for level,fit in found:
                matches=[(z,other) for z,other in found if abs(z-level)>scale*1e-4 and np.linalg.norm(np.asarray(other["center"])-fit["center"])<same
                         and np.max(np.abs(np.asarray([other["width"],other["height"],other["corner_radius"]])-[fit["width"],fit["height"],fit["corner_radius"]]))<same]
                if not matches:continue
                key=tuple(np.round(np.r_[axis,fit["center"],fit["width"],fit["height"],fit["corner_radius"]],4))
                if key in seen:continue
                seen.add(key)
                identity="rounded-extrusion-"+canonical_digest(list(key))[:20]
                measured=[(level,fit)]+matches
                profile=_rounded_profile(fit)
                features.append({"id":identity,"kind":"rounded_rectangle_extrusion","region_ids":[region["id"]],"axis":axis.tolist(),"x_direction":x.tolist(),
                                 "profile":profile,"dimensions":{k:fit[k] for k in ("center","width","height","corner_radius","angle_radians")},
                                 "matching_sections":[{"axis_coordinate":z,**item} for z,item in measured],
                                 "observed_axial_interval":[low,high],"fit_error":{"section_maximum":max(item["sampled_maximum"] for _,item in measured),"estimated":True},
                                 "construction_role":"repeated profile of a localized opening; extend a subtractive tool only to independently verified exterior/cavity bounds; adjacent blends remain separate"})
                break
    return features


def recognize(context, analysis, selection, families="auto", *, triangle_budget=100000):
    """Recognize compact regions without extending clipped/source scope.

    Work uses complete original triangles only. Barycentric clips and unvisited
    triangles remain explicit unknowns rather than being widened into support.
    """
    from mesh_inspect import EvidenceError, diagnostic
    requested = set(FAMILIES) if families == "auto" else {families} if isinstance(families,str) else set(families)
    if not requested or not all(isinstance(name,str) for name in requested):
        raise EvidenceError("INVALID_QUERY", "Recognition families must be names or auto")
    if type(triangle_budget) is not int or not 1 <= triangle_budget <= 1000000:
        raise EvidenceError("INVALID_QUERY", "recognition_triangle_budget must be from 1 to 1000000")
    diagnostics = [diagnostic("UNSUPPORTED_RECOGNITION_FAMILY", f"No regional recognizer for {name}") for name in sorted(requested-FAMILIES)]
    requested &= FAMILIES
    identity = np.eye(3)
    eligible, clipped, degenerate = [], [], []
    for tid, polygons in sorted(selection.items()):
        if analysis["areas"][tid]<=0:
            degenerate.append(tid)
            continue
        complete = len(polygons)==1 and np.asarray(polygons[0]).shape==(3,3) and np.array_equal(np.asarray(polygons[0]),identity)
        (eligible if complete else clipped).append(tid)
    selected = eligible[:triangle_budget]
    unknown = set(clipped) | set(degenerate) | set(eligible[triangle_budget:])
    if degenerate:
        diagnostics.append(diagnostic("DEGENERATE_RECOGNITION_SCOPE", "Zero-area source triangles remain unresolved and are not used to fit regional surfaces", triangle_ids=degenerate))
    if clipped:
        diagnostics.append(diagnostic("CLIPPED_RECOGNITION_SCOPE", "Regional recognition leaves clipped triangle portions unresolved; select complete original triangles to recognize them", triangle_ids=clipped))
    if len(eligible)>triangle_budget:
        diagnostics.append(diagnostic("BUDGET_EXHAUSTED", "Regional recognition reached its triangle work budget; untouched source remains unknown", processed_triangles=len(selected), unprocessed_triangles=len(eligible)-len(selected)))
    if not selected or not requested:
        return {"recognition_records":[], "recognized_regions":[], "recognition_unknown_triangle_ids":sorted(set(selection)), "recognition_diagnostics":diagnostics,
                "recognition_work":{"processed_triangle_count":0,"triangle_budget":triangle_budget,"algorithm_version":VERSION}}
    tids=np.asarray(selected,int); faces=analysis["faces"][tids]
    points,inverse=np.unique(faces.reshape(-1,3),axis=0,return_inverse=True)
    triangles=inverse.reshape(-1,3);normals=analysis["normals"][tids];areas=analysis["areas"][tids]
    mapping={tid:index for index,tid in enumerate(selected)}
    adjacency=[{mapping[neighbor] for neighbor in analysis["adjacency"][tid] if neighbor in mapping} for tid in selected]
    scale=analysis["scale"]
    # Single-precision numbers up to this size are as coarse as those of the mesh.
    # What allows for rounding goes by it, and what a shape has to be by the scale.
    grain=max(scale,_rounding(context,analysis)*2**24)
    axes=_axes(points,normals,areas)
    regions,unsearched,bands=_coherent_regions(points,triangles,normals,areas,adjacency,axes,scale,grain)
    center=(points.min(axis=0)+points.max(axis=0))/2
    hints=[{"id":"axis-hint-"+str(i),"axis_hint":axis.tolist(),"axis_origin":center.tolist(),"surface_kind":"frame_hint","triangle_ids":[],"area":0.} for i,axis in enumerate(axes)]+bands
    if requested&{"torus","cylinder"}:
        regions=refine_torus_regions(points,triangles,normals,areas,adjacency,regions+hints,scale,grain,toroidal="torus" in requested)
        regions=[region for region in regions if region["surface_kind"]!="frame_hint"]
        if "torus" in requested and not any(region["surface_kind"]=="torus" for region in regions):
            # A regular torus grid can consist entirely of planar quad pairs.
            # Treat their union as an alternative search scope, not evidence
            # that each facet is an intentional planar design feature.
            pooled={"id":"pooled-torus-search","surface_kind":"unresolved_curved","triangle_ids":list(range(len(triangles))),"area":float(areas.sum()),"bounds":{"min":points.min(axis=0).tolist(),"max":points.max(axis=0).tolist()}}
            cylindrical=[tid for region in regions if region["surface_kind"]=="cylinder" for tid in region["triangle_ids"]]
            found=refine_torus_regions(points,triangles,normals,areas,adjacency,[pooled],scale,grain,frame_regions=regions+hints,cylindrical=cylindrical)
            tori=[region for region in found if region["surface_kind"]=="torus"]
            covered={tid for region in tori for tid in region["triangle_ids"]}
            if covered:
                remaining=[]
                for region in regions:
                    for group in connected_components(set(region["triangle_ids"])-covered,adjacency):
                        remaining.append(_surface_region(group,region["analytic_model"],points[triangles],normals,areas) if "analytic_model" in region
                                         else _region(group,points[triangles],areas,region["surface_kind"],region["plane"]))
                regions=remaining+tori
    helices=helical_profile_evidence(points,triangles,normals,regions+hints,scale,grain) if "helical_sweep" in requested else []
    rounded=rounded_extrusion_evidence(points,triangles,regions+hints,adjacency,scale,grain) if "rounded_rectangle_extrusion" in requested else []
    records=[]
    def add(family,geometry,local_ids,error,interior=None,**details):
        local_ids=sorted(set(int(i) for i in local_ids))
        if not local_ids:return
        original=[selected[i] for i in local_ids];values=faces[local_ids].reshape(-1,3)
        bounds={"min":values.min(axis=0).tolist(),"max":values.max(axis=0).tolist()}
        record={"family":family,"geometry":geometry,"triangle_ids":original,"bounds":bounds,
                "area":float(areas[local_ids].sum()),"fit_report":{"source_vertex_maximum":float(error),**({} if interior is None else {"triangle_centroid_maximum":float(interior)}),"guarantee":"sampled_local_fit_only","final_acceptance":"not_evaluated"},
                "observed_extent":{"bounds":bounds,"triangle_ids":original,"classification":"observed_surface_support_only","terminal_faces_observed":False},
                "material_role":"unknown","unresolved_decisions":["material_side","finite_construction_extent","unobserved_trims_and_neighboring_features"],**details}
        record["id"]="recognition-"+canonical_digest([context["source_hash"],record])[:24]
        records.append(record)
        return record
    for region in regions:
        family=region["surface_kind"]
        if family not in requested or family not in {"plane","sphere","cylinder","torus"}:continue
        geometry=copy.deepcopy(region.get("analytic_model"))
        if family=="plane":
            normal=np.asarray(region["plane"]["normal"]);x,_y,_axis=_frame(normal)
            geometry={"kind":"plane","normal":normal.tolist(),"origin":(normal*region["plane"]["offset"]).tolist(),"x_direction":x.tolist()}
        if not geometry:continue
        if family=="plane":
            offsets=(faces[region["triangle_ids"]]-geometry["origin"])@np.asarray(geometry["normal"])
            error,interior=np.abs(offsets).max(),np.abs(offsets.mean(axis=1)).max()
        else:error,interior=region["fit_error"]["source_vertex_maximum"],region["fit_error"]["triangle_centroid_maximum"]
        if family=="cylinder":
            height=geometry.pop("height");interval=[0.,height]
            record=add(family,geometry,region["triangle_ids"],error,interior,orientation_agreement=region.get("orientation_agreement"))
            if record:record["observed_extent"].update(axial_interval=interval,angular_span=region["angular_span"])
        else:
            add(family,geometry,region["triangle_ids"],error,interior,orientation_agreement=region.get("orientation_agreement"))
    for feature in helices:
        geometry=copy.deepcopy(feature["model"]);height=geometry.pop("height")
        geometry["profile"]={"origin":[0,0,0],"normal":[0,0,1],"x_direction":[1,0,0],"loops":[{"closed":True,"points":geometry["profile"]["outer"]}]}
        owned=[tid for flank in feature["flanks"] for tid in flank["triangle_ids"]]
        record=add("helical_sweep",geometry,owned,feature["fit_error"]["source_vertex_maximum"],radial_range=feature["radial_range"])
        if record:
            record["observed_extent"]["axial_interval"]=[0.,height]
            record["unresolved_decisions"].append("profile_closure_between_observed_flanks")
    for feature in rounded:
        axis=np.asarray(feature["axis"]);low,high=feature["observed_axial_interval"]
        profile={"origin":(axis*low).tolist(),"normal":axis.tolist(),"x_direction":feature["x_direction"],"loops":[{"closed":True,"role":"outer","segments":feature["profile"]["outer"]["segments"]}]}
        owned=feature.get("parallel_side_triangle_ids")
        if owned is None:
            source_ids={tid for region in regions if region["id"] in feature["region_ids"] for tid in region["triangle_ids"]}
            x=np.asarray(feature["x_direction"]);y=np.cross(axis,x);d=feature["dimensions"];angle=d["angle_radians"]
            rotation=np.array([[math.cos(angle),-math.sin(angle)],[math.sin(angle),math.cos(angle)]])
            q=np.abs((np.stack((points[triangles]@x,points[triangles]@y),axis=-1).reshape(-1,2)-d["center"])@rotation)-np.array([d["width"]/2-d["corner_radius"],d["height"]/2-d["corner_radius"]])
            residual=(np.linalg.norm(np.maximum(q,0),axis=1)+np.minimum(np.maximum(q[:,0],q[:,1]),0)-d["corner_radius"]).reshape(-1,3)
            owned=[tid for tid in source_ids if abs(float(normals[tid]@axis))<.003 and np.max(np.abs(residual[tid]))<=max(scale*3e-5,grain*7e-7)]
        geometry={"kind":"rounded_rectangle_extrusion","profile":profile,"direction":axis.tolist(),"observed_interval":[0.,high-low],"dimensions":feature["dimensions"]}
        error=max(feature["fit_error"].get("source_profile_maximum",0.),feature["fit_error"].get("section_maximum",0.))
        record=add("rounded_rectangle_extrusion",geometry,owned,error)
        if record:record["observed_extent"]["axial_interval"]=[0.,high-low]
    if "concentric_spherical_shell" in requested:
        spheres=[region for region in regions if region["surface_kind"]=="sphere"]
        for outer in spheres:
            for inner in spheres:
                a,b=outer["analytic_model"],inner["analytic_model"]
                if outer.get("orientation_agreement",0)<=0 or inner.get("orientation_agreement",0)>=0 or a["radius"]<=b["radius"]:continue
                if np.linalg.norm(np.asarray(a["center"])-b["center"])>max(scale*1e-5,grain*7e-7):continue
                common=(np.asarray(a["center"])+b["center"])/2;owned=outer["triangle_ids"]+inner["triangle_ids"]
                error=max(float(np.abs(np.linalg.norm(points[triangles[region["triangle_ids"]]]-common,axis=2)-model["radius"]).max()) for region,model in ((outer,a),(inner,b)))
                add("concentric_spherical_shell",{"kind":"concentric_spherical_shell","center":common.tolist(),"outer_radius":a["radius"],"inner_radius":b["radius"]},owned,error,max(region["fit_error"]["triangle_centroid_maximum"] for region in (outer,inner)),
                    surface_members=[{"role":"outer","triangle_ids":[selected[i] for i in outer["triangle_ids"]]},{"role":"inner","triangle_ids":[selected[i] for i in inner["triangle_ids"]]}])
    # Recompute IDs after support extents were added; record files and handles
    # remain content addressed and independent of the current CAD revision.
    for record in records:record["id"]="recognition-"+canonical_digest([context["source_hash"],{k:v for k,v in record.items() if k!="id"}])[:24]
    records.sort(key=lambda record:(-record["area"],record["family"],record["id"]))
    covered={tid for record in records for tid in record["triangle_ids"]}
    unknown.update(set(selected)-covered)
    summaries=[]
    for region in regions:
        original=[selected[i] for i in region["triangle_ids"]]
        summaries.append({"id":"recognized-region-"+canonical_digest([context["source_hash"],original])[:24],"triangle_ids":original,"surface_kind":region["surface_kind"],"area":region["area"],"bounds":region["bounds"],"provisional":True})
    missed=_possibly_missed(regions,unsearched,normals) if "cylinder" in requested else []
    if missed:diagnostics.append(diagnostic("BUDGET_EXHAUSTED","The search for cylinders stopped at its limit and may have missed some among these triangles; select one connected wall at a time and fit a cylinder to it",triangle_ids=[selected[i] for i in missed]))
    if unknown:diagnostics.append(diagnostic("UNRESOLVED_RECOGNITION_SCOPE","Requested recognizers leave source triangles without a geometric explanation",triangle_count=len(unknown)))
    return {"recognition_records":records,"recognized_regions":summaries,"recognition_unknown_triangle_ids":sorted(unknown),"recognition_diagnostics":diagnostics,
            "recognition_work":{"processed_triangle_count":len(selected),"triangle_budget":triangle_budget,"algorithm_version":VERSION,"bounded_sphere_passes":4,"sphere_trials_per_pass":320}}
