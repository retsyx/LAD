"""Immutable, topology-aware evidence queries for iterative reconstruction.

No query edits the reference or CAD revision. Numerical measurements and sample
distances are observations, not a reconstruction acceptance certificate.
"""
from __future__ import annotations

import copy
import heapq
import math
from fractions import Fraction

import numpy as np
from mesh_reference import canonical_digest, connected_components, expand_ranges, reference, triangle_distances, triangle_ranges

VERSION = "iterative-inspect-1"
_FULL = [[1.,0.,0.],[0.,1.,0.],[0.,0.,1.]]
# The most that rounding moves the corners of clipped triangles, in barycentric
# coordinates. One clip adds a few units in the last place; this allows for many.
_ROUNDING = 64*np.finfo(float).eps
# Everything that can name a region, and what else each kind of query takes.
_NESTED = {"selection","scope","predicate","evidence_ref","evidence_id","evidenceID","source_selection"}
_SELECTORS = _NESTED|{"triangle_ids","source_triangles","source_triangle","source_members","box","bounds","normal","ray","point","radius","region_ids"}
_FORMS = ('"all", an evidence ID, or an object with evidence_ref, region_ids of that evidence, triangle_ids, box {min, max, mode}, normal {direction, angle, oriented}, '
          'ray {origin, direction}, or point with radius')
_OPTIONS = {"select":{"cad_entities"},"grow":{"seed","distance","max_geodesic_distance","barriers","sharp_angle","coherence"},
            "shrink":{"seed","distance","max_geodesic_distance","barriers","sharp_angle","coherence"},"combine":{"selections","evidence_refs","operation"},
            "partition":{"separator"},"section":{"plane","planes","source"},"measure":{"source"},
            "discrepancies":{"minimum_residual"},"recognize":{"families","recognition_triangle_budget"}}


class EvidenceError(ValueError):
    def __init__(self,code,message):
        super().__init__(message); self.code=code


def diagnostic(code,message,*,severity="warning",recoverable=True,**extra):
    return {"code":code,"severity":severity,"message":message,"related_entity_refs":[],"evidence_refs":[],
            "recoverable":recoverable,"suggested_actions":[],**extra}


def _finite(value,name,nonnegative=False):
    try:number=math.nan if isinstance(value,bool) or not isinstance(value,(int,float)) else float(value)
    except OverflowError:number=math.inf
    if not math.isfinite(number) or nonnegative and number<0:raise EvidenceError("INVALID_QUERY",f"{name} must be a finite {'nonnegative ' if nonnegative else ''}number")
    return number


def _vector(value,name,unit=False):
    if not isinstance(value,(list,tuple)) or len(value)!=3:raise EvidenceError("INVALID_QUERY",f"{name} requires xyz coordinates")
    result=np.asarray([_finite(x,name) for x in value])
    if unit:
        length=np.linalg.norm(result)
        if length<1e-15:raise EvidenceError("INVALID_QUERY",f"{name} must be nonzero")
        result/=length
    return result


def _plane(value,name):
    """A plane's origin, and its normal as given and with length 1. One copied from a fit has more fields."""
    if not isinstance(value,dict):raise EvidenceError("INVALID_QUERY",f"{name} must be an object with origin and normal")
    return _vector(value.get("origin"),f"{name} origin"),_vector(value.get("normal"),f"{name} normal"),_vector(value.get("normal"),f"{name} normal",True)


def _frame(normal,x_direction=None):
    normal=np.asarray(normal,float);normal/=np.linalg.norm(normal)
    x=np.eye(3)[int(np.argmin(np.abs(normal)))] if x_direction is None else np.asarray(x_direction,float)
    x=x-normal*float(x@normal)
    if np.linalg.norm(x)<1e-12:raise EvidenceError("INVALID_QUERY","Plane x direction must be independent of its normal")
    x/=np.linalg.norm(x)
    return x,np.cross(normal,x),normal


def _policy_fields(policy,name,limits,others=()):
    """A policy's settings: whole numbers with these limits, and others that the caller checks."""
    _fields(policy,name,(*limits,*others),"INVALID_POLICY")
    for key,(low,high) in limits.items():
        if key in policy and (type(policy[key]) is not int or not low<=policy[key]<=high):raise EvidenceError("INVALID_POLICY",f"{name}.{key} must be an integer from {low} to {high}")
    return policy


def _query_policy(context):
    limits={"max_triangles":(1,1_000_000),"max_growth_visits":(1,1_000_000),"max_planes":(1,64)}
    policy=_policy_fields(context.get("query_policy",context.get("policy",{}).get("query_policy",{})),"query_policy",limits)
    return {key:policy.get(key,high) for key,(_,high) in limits.items()}


def _analysis(context):
    """Return cached read-only derived arrays; original IDs and coordinates stay fixed."""
    if not isinstance(context,dict) or not isinstance(context.get("id"),str) or not isinstance(context.get("source_hash"),str):
        raise EvidenceError("INVALID_CONTEXT","A context requires id and source_hash")
    vertices=np.asarray(context.get("vertices"),float);raw=np.asarray(context.get("triangles"))
    if vertices.ndim!=2 or vertices.shape[1:]!=(3,) or len(vertices)<3 or not np.isfinite(vertices).all():
        raise EvidenceError("INVALID_CONTEXT","Reference vertices must be finite xyz coordinates")
    if raw.ndim!=2 or raw.shape[1:]!=(3,) or len(raw)==0 or raw.dtype.kind not in "iu" or raw.min()<0 or raw.max()>=len(vertices):
        raise EvidenceError("INVALID_CONTEXT","Reference triangles require three valid integer indices")
    if len(raw)>1_000_000:raise EvidenceError("RESOURCE_LIMIT","Reference triangle count exceeds one million")
    triangles=raw.astype(np.int64)
    shared=reference(vertices,triangles)
    if shared.inspection is not None:return shared.inspection
    vertices,triangles=shared.vertices,shared.triangles
    low,high,scale=shared.low,shared.high,shared.scale
    if not math.isfinite(scale) or scale<=0:raise EvidenceError("INVALID_CONTEXT","Reference has no finite spatial extent")
    normalized=(vertices-low)/scale;faces=shared.faces
    cross=np.cross(normalized[triangles[:,1]]-normalized[triangles[:,0]],normalized[triangles[:,2]]-normalized[triangles[:,0]])
    length=np.linalg.norm(cross,axis=1)
    normals=np.divide(cross,length[:,None],out=np.zeros_like(cross),where=length[:,None]>0)
    areas=length*scale*scale/2
    unique,representative,_=shared.welding
    incidence=shared.incidence(areas)
    edges,adjacency=incidence.edges,incidence.manifold
    components=connected_components(range(len(triangles)),adjacency)
    result={"vertices":vertices,"triangles":triangles,"faces":faces,"normals":normals,"areas":areas,"centroids":shared.centroids,
            "adjacency":adjacency,"components":components,"edges":edges,"triangle_edges":incidence.triangle_edges,"welded_vertices":unique,
            "welded_triangles":shared.indexed,"representative_vertices":representative,"geometry_hash":shared.digest,"scale":scale,
            "bounds":{"min":low.tolist(),"max":high.tolist()},"degenerate_triangles":np.flatnonzero(areas==0).tolist()}
    result["rulers"]=_rulers(unique,shared.indexed,areas)
    for value in result.values():
        if isinstance(value,np.ndarray):value.setflags(write=False)
    shared.inspection=result
    return result


def _rulers(vertices,triangles,areas):
    """The places along a line of the vertices that triangles without area join, for each side of these triangles.

    Such a triangle has all its corners on one line, or as near to it as rounding
    leaves them. It joins a long side of one neighbour to the shorter sides of
    others, which cover the same line.
    """
    faces=vertices[triangles];lengths=np.linalg.norm(faces-np.roll(faces,-1,axis=1),axis=2);rounding=_ROUNDING*float(np.abs(vertices).max())
    # Two corners that nearly coincide do not tell the direction of a line.
    thin=(2*areas<=rounding*lengths.max(axis=1))&(lengths.min(axis=1)>1e6*rounding);sides={}
    flat=[tid for tid in np.flatnonzero((areas==0)|thin).tolist() if len(set(triangles[tid].tolist()))==3]
    for tid in flat:
        a,b,c=sorted(triangles[tid].tolist())
        for side in ((a,b),(b,c),(a,c)):sides.setdefault(side,[]).append(tid)
    joined={tid:set() for tid in flat}
    for tids in sides.values():
        for tid in tids:joined[tid].update(tids)
    rulers={}
    for group in connected_components(flat,joined):
        ids=np.unique(triangles[group]);points=vertices[ids];far=lambda origin:int(np.linalg.norm(points-origin,axis=1).argmax())
        first=far(points[0]);way=points[far(points[first])]-points[first];places=(points-points[first])@way/(way@way)
        ruler={int(ids[i]):float(places[i]) for i in np.argsort(places,kind="stable")}
        for tid in group:
            a,b,c=sorted(triangles[tid].tolist());rulers.update(dict.fromkeys(((a,b),(b,c),(a,c)),ruler))
    return rulers


def _indices(values,count):
    if not isinstance(values,(list,tuple)) or any(type(x) is not int or not 0<=x<count for x in values):
        raise EvidenceError("INVALID_SELECTION",f"Triangle IDs are whole numbers from 0 to {count-1}")
    return sorted(set(values))


def _whole(ids):
    """Complete triangles as a selection. Polygons are never changed in place, so they share one."""
    return {int(i):[_FULL] for i in ids}


def _selection(record,context,resolve,regions=None):
    """The triangles an evidence record selects, or some of its regions, given the record or its ID."""
    if isinstance(record,str):
        if resolve is None:raise EvidenceError("STALE_REFERENCE","Evidence cannot be looked up here. A region is "+_FORMS)
        try:found=resolve(record)
        except KeyError:found=None
        if not isinstance(found,dict):
            raise EvidenceError("UNKNOWN_EVIDENCE",f'This task has no evidence "{record[:80]}" of this reference. Select it with lad_mesh_inspect and use the evidenceID that returns. A region is '+_FORMS)
        record=found.get("payload",found)
    if not isinstance(record,dict):raise EvidenceError("INVALID_SELECTION","Expected an evidence record or reference")
    if record.get("source_hash",context["source_hash"])!=context["source_hash"] or record.get("context_ref",context["id"])!=context["id"]:
        raise EvidenceError("STALE_REFERENCE","Evidence belongs to a different immutable source context")
    if regions is not None:
        known={region["region_id"]:region["source_members"] for region in record.get("regions",[])}
        missing=next((region for region in regions if region not in known),None)
        if missing is not None:raise EvidenceError("INVALID_SELECTION",f'This evidence has no region "{missing[:80]}"; it has '+(", ".join(list(known)[:32]) or "none"))
        return _members([member for region in dict.fromkeys(regions) for member in known[region]],len(context["triangles"]))
    selected,listed=(record.get(key,{}) for key in ("selection","source_selection"))
    if not isinstance(selected,dict) or not isinstance(listed,dict):raise EvidenceError("INVALID_SELECTION","The selection and source_selection of an evidence record are objects. Name the evidence by its ID instead of a copy")
    members=selected.get("source_members")
    if not members and selected.get("cad_members"):raise EvidenceError("INVALID_SELECTION","This evidence selects CAD entities and no triangles of the reference")
    if members is None:
        ids=record.get("triangle_ids",record.get("source_triangles",listed.get("triangle_ids")))
        if ids is None:raise EvidenceError("INVALID_SELECTION","The evidence record names no triangles")
        return _whole(_indices(ids,len(context["triangles"])))
    return _members(members,len(context["triangles"]))


def _members(members,count):
    if not isinstance(members,list) or not all(isinstance(member,dict) for member in members):raise EvidenceError("INVALID_SELECTION","source_members must be a list of the members of an evidence record")
    result={}
    for member in members:
        tid=member.get("triangle_id");_indices([tid],count)
        if not {"barycentric_polygons","barycentric_polygon"}&set(member):result.setdefault(tid,[]).append(_FULL);continue
        polygons=member.get("barycentric_polygons",[member.get("barycentric_polygon")])
        if not isinstance(polygons,list) or not polygons:raise EvidenceError("INVALID_SELECTION","barycentric_polygons must be a list of the polygons that are selected of a triangle")
        for polygon in polygons:
            try:array=np.asarray(polygon)
            except ValueError:array=np.zeros(0)  # Rows of unequal length.
            if array.dtype.kind not in "iuf" or array.ndim!=2 or array.shape[1:]!=(3,) or len(array)<3 or not np.isfinite(array).all() or array.min()<-1e-10 or np.max(np.abs(array.sum(axis=1)-1))>1e-9:
                raise EvidenceError("INVALID_SELECTION","A barycentric polygon must be a list of three or more corners, each with three nonnegative weights that add up to 1")
        result.setdefault(tid,[]).extend(copy.deepcopy(polygons))
    return result


def _clip(polygon,distance,inside=True):
    result=[];previous=polygon[-1];a=distance(previous)
    if not inside:a=-a
    for current in polygon:
        b=distance(current)
        if not inside:b=-b
        if (a>=0)!=(b>=0):
            t=a/(a-b);result.append((np.asarray(previous)+t*(np.asarray(current)-previous)).tolist())
        if b>=0:result.append(list(current))
        previous,a=current,b
    # Only suppress duplicate representations of the same clipping event.
    cleaned=[]
    for point in result:
        if not cleaned or not np.array_equal(point,cleaned[-1]):cleaned.append(point)
    if len(cleaned)>1 and np.array_equal(cleaned[0],cleaned[-1]):cleaned.pop()
    return cleaned if len(cleaned)>=3 else []


def _offsets(offsets):
    """The corners' distances from a plane, to clip a triangle by. Corners within rounding are on the plane.

    Subtracting the plane before weighting the corners keeps the accuracy of
    parts far from the origin: every clip by a plane then has the same line.
    """
    return np.where(np.abs(offsets)>_ROUNDING*np.ptp(offsets),offsets,0.)


def _double_area(polygon):
    """Twice a barycentric polygon's area; a whole triangle has 1. Negative when it runs backward."""
    return sum(a[1]*b[2]-a[2]*b[1] for a,b in zip(polygon,polygon[1:]+polygon[:1]))


def _divide(polygon,clipper):
    """The part of a polygon within a clipping polygon, and its parts beyond.

    Two selections cut by the same plane repeat its line with corners a few
    units in the last place apart. A corner no farther from a side than rounding
    explains is on it: otherwise a strip without area remains there, and adds
    the whole length of the side to the bounds of the result. The parts always
    make up the whole polygon, so no area is lost however often it is divided.
    """
    if clipper==_FULL:return polygon,[]
    size=_double_area(clipper);sign=1 if size>=0 else -1;beyond=[]
    for (_,x,y),(_,to_x,to_y) in zip(clipper,clipper[1:]+clipper[:1]):
        dx,dy=to_x-x,to_y-y;length=math.hypot(dx,dy)
        def distance(point):
            # Twice the triangle of the side and the point, and the most that
            # _ROUNDING in the coordinates of all three corners changes it.
            u,v=point[1]-x,point[2]-y;value=sign*(dx*v-dy*u)
            return value if abs(value)>2*_ROUNDING*(length+math.hypot(u,v)) else 0.
        values=[distance(point) for point in polygon]
        inside=_clip(polygon,distance) if max(values)>0 else []
        outside=_clip(polygon,distance,False) if min(values)<0 else []
        if not outside:continue
        if not inside:return [],beyond+[polygon]
        beyond.append(outside);polygon=inside
    # Where a selection only touches a triangle, rounding can leave a clipper too
    # small for its sides to have a direction. It holds no more than its own area.
    if abs(_double_area(polygon))>abs(size)+8*len(clipper)*_ROUNDING:return [],beyond+[polygon]
    return polygon,beyond


def _set_operation(first,second,operation):
    result={}
    for tid in sorted(set(first)|set(second)):
        a,b=first.get(tid,[]),second.get(tid,[])
        def difference(parts,cutters):
            parts=copy.deepcopy(parts)
            for cutter in cutters:parts=[fragment for part in parts for fragment in _divide(part,cutter)[1]]
            return parts
        if operation=="intersection":parts=[p for x in a for y in b if (p:=_divide(x,y)[0])]
        elif operation=="difference":parts=difference(a,b)
        elif operation=="union":parts=copy.deepcopy(a)+difference(b,a)
        elif operation=="symmetric_difference":parts=difference(a,b)+difference(b,a)
        else:raise EvidenceError("INVALID_QUERY","Unknown selection set operation")
        if parts:result[tid]=parts
    return result


def _closest_triangle(point,face):
    a,b,c=face;ab=b-a;ac=c-a;ap=point-a
    matrix=np.array([[ab@ab,ab@ac],[ab@ac,ac@ac]])
    candidates=[]
    if abs(float(np.linalg.det(matrix)))>1e-30:
        u,v=np.linalg.solve(matrix,[ap@ab,ap@ac])
        if u>=0 and v>=0 and u+v<=1:candidates.append(np.array([1-u-v,u,v]))
    for i,j in ((0,1),(1,2),(2,0)):
        edge=face[j]-face[i];length=float(edge@edge);t=float(np.clip((point-face[i])@edge/length,0,1)) if length>0 else 0.
        bary=np.zeros(3);bary[i]=1-t;bary[j]=t;candidates.append(bary)
    return min(candidates,key=lambda bary:float(np.linalg.norm(point-bary@face)))


def _fields(value,name,allowed,code="INVALID_SELECTION"):
    """An object's fields. An unknown one is an error: ignored, it would change the answer unnoticed."""
    if not isinstance(value,dict):raise EvidenceError(code,f"{name} must be an object with "+", ".join(allowed))
    unknown=next((key for key in value if key not in allowed),None)
    if unknown is not None:raise EvidenceError(code,f'{name} has no "{unknown}"; it takes '+", ".join(allowed))
    return value


def _region(value,context,analysis,resolve,hits):
    """The triangles, whole or clipped, that a query or a comparison names as its region.

    Every kind of query reads its region here, so that a form means the same
    wherever it is written. Selectors given together select what they have in
    common. Whatever is not understood is an error: ignored, the answer would
    be for another region and look right. Rays and points add what they hit.
    """
    if value=="all":return _whole(range(len(analysis["triangles"])))
    if isinstance(value,list) or type(value) is int:value={"triangle_ids":value}
    if isinstance(value,str) or isinstance(value,dict) and ("source_hash" in value or "context_ref" in value):return _selection(value,context,resolve)
    if not isinstance(value,dict):raise EvidenceError("INVALID_SELECTION","A region is "+_FORMS)
    if "kind" in value:  # A nested select query, or a predicate that names its selector.
        kind=str(value["kind"]);value={key:item for key,item in value.items() if key!="kind"}
        if kind!="select" and kind not in value:value={kind:value}
    # A copied evidence selection has these lists too.
    value={key:item for key,item in value.items() if item or key not in ("cad_members","construction_members")}
    unknown=next((key for key in value if key not in _SELECTORS),None)
    if unknown is not None:raise EvidenceError("INVALID_SELECTION",f'"{unknown}" does not name a region. A region is '+_FORMS)
    if "radius" in value and "point" not in value:raise EvidenceError("INVALID_SELECTION","radius belongs to a point")
    named="region_ids" in value;regions=value.pop("region_ids",None);owner=value.get("evidence_ref")
    if named and not (isinstance(regions,list) and regions and all(isinstance(region,str) for region in regions) and isinstance(owner,str) and owner!="all"):
        raise EvidenceError("INVALID_SELECTION","region_ids is a list of regions of the evidence whose ID is in evidence_ref beside it")
    if not value:raise EvidenceError("INVALID_SELECTION","The region names nothing. A region is "+_FORMS)
    value={key:item for key,item in value.items() if item!="all"}
    if not value:return _region("all",context,analysis,resolve,hits)
    result=None
    for key,item in value.items():
        if key=="radius":continue
        if key=="evidence_ref" and named:selected=_selection(item,context,resolve,regions)
        elif key in _NESTED:selected=_region(item,context,analysis,resolve,hits)
        elif key in ("triangle_ids","source_triangles","source_triangle"):selected=_whole(_indices(item if isinstance(item,list) else [item],len(analysis["triangles"])))
        elif key=="source_members":selected=_members(item,len(analysis["triangles"]))
        elif key in ("box","bounds"):selected=_in_box(analysis,item,key)
        elif key=="normal":selected=_facing(analysis,item)
        else:selected=_nearest(analysis,item,hits) if key=="ray" else _closest(analysis,item,value.get("radius"),hits)
        result=selected if result is None else _set_operation(result,selected,"intersection")
    return result


def _in_box(analysis,box,name):
    box=_fields(box,name,("min","max","mode"));low=_vector(box.get("min"),"box minimum");high=_vector(box.get("max"),"box maximum")
    if np.any(low>high):raise EvidenceError("INVALID_QUERY","Box limits are reversed")
    mode=box.get("mode","intersects")
    if mode not in ("inside","intersects","clip"):raise EvidenceError("INVALID_QUERY","Box mode must be inside, intersects or clip")
    faces=analysis["faces"];possible=np.flatnonzero(np.all(faces.max(axis=1)>=low,axis=1)&np.all(faces.min(axis=1)<=high,axis=1));result={}
    for tid in possible.tolist():
        face=faces[tid];polygon=_FULL
        if mode=="inside":
            if np.all(face>=low) and np.all(face<=high):result[tid]=[polygon]
            continue
        for axis in range(3):
            for bound,sign in ((low[axis],1),(high[axis],-1)):
                offsets=_offsets(sign*(face[:,axis]-bound))
                if polygon:polygon=_clip(polygon,lambda bary:float(np.dot(bary,offsets)))
        if polygon:result[tid]=[polygon if mode=="clip" else _FULL]
    return result


def _facing(analysis,normal):
    if isinstance(normal,list):normal={"direction":normal}
    normal=_fields(normal,"normal",("direction","angle","oriented"))
    direction=_vector(normal.get("direction"),"normal direction",True);angle=_finite(normal.get("angle",.1),"normal angle",True)
    if angle>math.pi:raise EvidenceError("INVALID_QUERY","The normal angle is in radians, at most pi")
    oriented=normal.get("oriented",False)
    if not isinstance(oriented,bool):raise EvidenceError("INVALID_QUERY","oriented must be true or false")
    dot=analysis["normals"]@direction
    if not oriented:dot=np.abs(dot)
    return _whole(np.flatnonzero((dot>=math.cos(angle))&(analysis["areas"]>0)))


def _nearest(analysis,ray,hits):
    """The first triangle along a ray.

    Seen along the ray, each vertex is a point in a plane and the ray is its
    origin. Every triangle no farther from there than rounding explains is hit:
    otherwise a ray at an edge can slip between the two triangles that share it.
    """
    ray=_fields(ray,"ray",("origin","direction"));origin=_vector(ray.get("origin"),"ray origin");direction=_vector(ray.get("direction"),"ray direction",True)
    vertices,triangles=analysis["vertices"],analysis["triangles"];main=int(np.argmax(np.abs(direction)));others=[k for k in range(3) if k!=main]
    offsets=vertices-origin;along=offsets[:,main]/direction[main];seen=offsets[:,others]-along[:,None]*direction[others]
    rounding=_ROUNDING*float(max(np.abs(vertices).max(),np.abs(origin).max()))
    corners=seen[triangles];possible=np.flatnonzero(((corners.min(axis=1)<=rounding)&(corners.max(axis=1)>=-rounding)).all(axis=1))
    corners=corners[possible];sides=np.roll(corners,-1,axis=1)-corners;x,y=np.moveaxis(corners,2,0)
    # Twice the areas between the origin and the three sides, as weights of the corners opposite.
    parts=x[:,[1,2,0]]*y[:,[2,0,1]]-x[:,[2,0,1]]*y[:,[1,2,0]];whole=parts.sum(axis=1);width=np.abs(whole)
    away,_,weights=triangle_distances(np.zeros(2),corners);inside=(width>0)&(parts*np.sign(whole)[:,None]>=0).all(axis=1)
    away[inside]=0;weights[inside]=parts[inside]/whole[inside,None];weights=np.maximum(weights,0);distance=np.einsum("ij,ij->i",weights,along[triangles[possible]])
    # A triangle seen edge-on has no first point of its own. Its neighbours have.
    found=np.flatnonzero((width>rounding*np.linalg.norm(sides,axis=2).max(axis=1))&(away<=rounding**2)&(distance>=-rounding))
    if not len(found):return {}
    best=min(found,key=lambda i:(distance[i],possible[i]));tid=int(possible[best]);bary=weights[best]
    hits.append({"triangle_id":tid,"barycentric":bary.tolist(),"position":(bary@analysis["faces"][tid]).tolist(),"distance":max(0.,float(distance[best])),"method":"nearest_forward_ray_triangle_intersection"})
    return _whole([tid])


def _closest(analysis,point,radius,hits):
    """The triangle closest to a point, if one is within the radius."""
    point=_vector(point,"selection point");radius=_finite(radius,"selection radius",True)
    distances=np.linalg.norm(analysis["centroids"]-point,axis=1);bounds=np.max(np.linalg.norm(analysis["faces"]-analysis["centroids"][:,None],axis=2),axis=1)
    possible=np.flatnonzero(distances-bounds<=radius);best=None
    for tid in possible:
        bary=_closest_triangle(point,analysis["faces"][tid]);position=bary@analysis["faces"][tid];distance=float(np.linalg.norm(position-point))
        if distance<=radius and (best is None or distance<best[0]):best=(distance,int(tid),bary,position)
    if best is None:return {}
    distance,tid,bary,position=best
    hits.append({"triangle_id":tid,"barycentric":bary.tolist(),"position":position.tolist(),"distance":distance})
    return _whole([tid])


def _query_region(context,analysis,query,resolve,hits):
    """The region a query answers for, or None for one that takes its regions or CAD entities as a list."""
    kind=query["kind"];named={key:value for key,value in query.items() if key in _SELECTORS}
    others=[key for key,value in named.items() if value!="all"]
    if others and kind=="combine":raise EvidenceError("INVALID_SELECTION",f'combine takes its regions as a list in selections, not as "{others[0]}"')
    if others and "seed" in query:raise EvidenceError("INVALID_SELECTION",f'{kind} starts from its seed alone, so "{others[0]}" has no meaning beside it. To keep only what lies in another region, intersect the result with it through combine')
    if others and "cad_entities" in query:raise EvidenceError("INVALID_SELECTION",f'cad_entities selects CAD and "{others[0]}" triangles of the reference; use a query for each')
    if kind in ("select","grow","shrink") and not named and not {"seed","cad_entities"}&set(query):raise EvidenceError("INVALID_SELECTION",f"{kind} needs a region: "+_FORMS)
    if kind=="combine" or "cad_entities" in query:return None
    return _region(query["seed"] if "seed" in query else named or "all",context,analysis,resolve,hits)


def _grow(context,analysis,query,selection,shrink=False):
    distance=_finite(query.get("distance",query.get("max_geodesic_distance",analysis["scale"])),"growth distance",True)
    barriers=query.get("barriers",["boundary","nonmanifold","sharp_feature"])
    if not isinstance(barriers,list) or any(barrier not in ("boundary","nonmanifold","sharp_feature") for barrier in barriers):raise EvidenceError("INVALID_QUERY","barriers must be a list of boundary, nonmanifold and sharp_feature")
    angle=_finite(query.get("sharp_angle",math.pi/6),"sharp_angle",True);coherence=_fields(query.get("coherence",{}),"coherence",("normal_change","plane","distance"),"INVALID_QUERY")
    turn=math.cos(_finite(coherence["normal_change"],"coherence normal_change",True)) if "normal_change" in coherence else -math.inf
    level=_plane(coherence["plane"],"coherence plane") if "plane" in coherence else None;near=_finite(coherence.get("distance",0),"coherence distance",True)
    reference=np.mean(analysis["normals"][sorted(selection)],axis=0) if selection else np.zeros(3)
    if np.linalg.norm(reference)>0:reference/=np.linalg.norm(reference)
    stopped=[];selected=set(selection);adj=analysis["adjacency"];crossed="nonmanifold" not in barriers
    named=lambda edge:[int(analysis["representative_vertices"][vertex]) for vertex in edge]
    if shrink and distance==0:return selection,stopped
    if shrink:
        ends=lambda uses:len(uses)==1 or len(uses)>2 and not crossed or any(other not in selected for other,_ in uses)
        seeds=[tid for tid in selected if any(ends(analysis["edges"][edge]) for edge in analysis["triangle_edges"][tid])]
    else:seeds=sorted(selected)
    heap=[(0.,tid) for tid in seeds];heapq.heapify(heap);seen={tid:0. for tid in seeds};visited=set()
    visit_limit=_query_policy(context)["max_growth_visits"]
    while heap:
        if len(visited)>=visit_limit:
            stopped.append({"reason":"work_budget","frontier_triangle_ids":sorted({tid for cost,tid in heap if cost<=distance})});break
        cost,current=heapq.heappop(heap)
        if current in visited or cost>distance:continue
        visited.add(current);neighbors=set(adj[current])
        for edge in analysis["triangle_edges"][current]:
            uses=analysis["edges"][edge]
            if len(uses)>2 and crossed:neighbors.update(tid for tid,_ in uses if tid!=current)
            elif len(uses)>2:stopped.append({"edge":named(edge),"reason":"nonmanifold_ambiguity","incident_triangles":[tid for tid,_ in uses]})
            elif len(uses)==1 and "boundary" in barriers:stopped.append({"edge":named(edge),"reason":"source_boundary"})
        for neighbor in sorted(neighbors):
            if shrink and neighbor not in selected:continue
            dot=float(np.clip(analysis["normals"][current]@analysis["normals"][neighbor],-1,1))
            if "sharp_feature" in barriers and dot<math.cos(angle):
                stopped.append({"triangles":[current,neighbor],"reason":"sharp_feature"});continue
            if float(analysis["normals"][neighbor]@reference)<turn:
                stopped.append({"triangles":[current,neighbor],"reason":"anchored_normal_coherence"});continue
            if level and np.max(np.abs((analysis["faces"][neighbor]-level[0])@level[2]))>near:continue
            new=cost+float(np.linalg.norm(analysis["centroids"][current]-analysis["centroids"][neighbor]))
            if new<seen.get(neighbor,math.inf):seen[neighbor]=new;heapq.heappush(heap,(new,neighbor))
    if shrink:return {tid:parts for tid,parts in selection.items() if tid not in visited},stopped
    return {tid:copy.deepcopy(selection.get(tid,[_FULL])) for tid in selected|visited},stopped


def _measure(analysis,selection):
    total=0.;first=np.zeros(3);second=np.zeros((3,3));positions=[]
    for tid,polygons in selection.items():
        for polygon in polygons:
            points=np.asarray(polygon)@analysis["faces"][tid];positions.extend(points)
            for i in range(1,len(points)-1):
                face=points[[0,i,i+1]];area=float(np.linalg.norm(np.cross(face[1]-face[0],face[2]-face[0]))/2)
                center=face.mean(axis=0);total+=area;first+=area*center
                second+=area*(sum(np.outer(p,p) for p in face)+np.outer(face.sum(axis=0),face.sum(axis=0)))/12
    if not positions:return {"area":0.,"centroid":None,"bounds":None,"principal_axes":None,"guarantee":"floating_point_measurement"}
    positions=np.asarray(positions);centroid=first/total if total>0 else positions.mean(axis=0)
    covariance=second/total-np.outer(centroid,centroid) if total>0 else np.zeros((3,3))
    values,vectors=np.linalg.eigh((covariance+covariance.T)/2)
    return {"area":total,"centroid":centroid.tolist(),"bounds":{"min":positions.min(axis=0).tolist(),"max":positions.max(axis=0).tolist()},
            "principal_axes":{"eigenvalues":np.maximum(values,0).tolist(),"directions":vectors.T.tolist(),"ambiguous":bool(values[-1]<=0 or min(np.diff(values))<max(values[-1],1e-30)*1e-5)},
            "guarantee":"floating_point_measurement","area_units":"square_context_units"}


def _boundary(analysis,selection):
    edges,sides=analysis["edges"],analysis["triangle_edges"];result=[]
    def order(edge):
        first=edges[edge][0][0];return first,sides[first].index(edge)
    # A selection can have thousands of regions, so only the edges of this one are
    # visited, in the order in which the whole mesh lists them.
    for edge in sorted({edge for tid in selection for edge in sides[tid]},key=order):
        uses=edges[edge];owners=[tid for tid,_ in uses if tid in selection]
        if len(uses)!=2 or len(owners)!=2:
            result.append({"edge_vertices":[int(analysis["representative_vertices"][v]) for v in edge],"triangle_ids":owners,
                           "kind":"nonmanifold" if len(uses)>2 else "source_boundary" if len(uses)==1 else "selection_boundary"})
    return result


def _member(tid,parts):
    return {"triangle_id":int(tid)} if len(parts)==1 and np.array_equal(parts[0],_FULL) else {"triangle_id":int(tid),"barycentric_polygons":parts}


def _plane_members(analysis,selection,origin,normal,allowance):
    """The selected triangles that lie in a section plane, their vertices there, and how far they are from it.

    A triangle lies in the plane if its original vertices are as near as 32-bit
    coordinates allow. A fitted or typed plane is less exact than that, so a flat
    region also does if all that is selected of it is within the allowance. The
    last value is how far flat regions reach from a plane that crosses them at a
    small angle, or 0.
    """
    if not selection:return set(),set(),0.,0.
    adjacency,normals,welded=analysis["adjacency"],analysis["normals"],analysis["welded_triangles"]
    # Four times what rounding a point's coordinates to 32 bits can move it, as the plane may come from such points.
    offsets=(analysis["faces"]-origin)@normal;rounding=2**-21*float(np.abs(analysis["vertices"]).max());tolerance=max(rounding,allowance)
    along=normals@normal;members=set();vertices=set()
    def include(group,limit):
        members.update(group);group=np.asarray(group);vertices.update(welded[group][np.abs(offsets[group])<=limit].tolist())
    near=np.flatnonzero((np.abs(offsets)<=rounding).all(axis=1)).tolist()
    for group in connected_components([tid for tid in near if tid in selection],adjacency):
        # The normal of a sliver is mostly rounding, so slivers follow their neighbours.
        if np.abs(along[group]).max()>.9:include(group,rounding)
    low,high=offsets.min(axis=1),offsets.max(axis=1)
    for tid,polygons in selection.items():
        if polygons!=[_FULL]:
            values=np.concatenate(polygons)@offsets[tid];low[tid],high[tid]=values.min(),values.max()
    groups=connected_components(selection,adjacency);order=np.concatenate(groups);starts=np.cumsum([0,*map(len,groups[:-1])])
    facing=np.add.reduceat((np.where(along<0,-1,1)*analysis["areas"])[order,None]*normals[order],starts);length=np.linalg.norm(facing,axis=1)
    parallel=(length>0)&(facing@normal>=math.cos(.1)*length)
    below,above=np.minimum.reduceat(low[order],starts),np.maximum.reduceat(high[order],starts);reach=np.maximum(-below,above);crossed=0.
    for index in np.flatnonzero(parallel&((reach<=tolerance)|(below<0)&(above>0))):
        group=groups[index]
        if reach[index]<=tolerance:include(group,tolerance);continue
        points=np.concatenate([np.asarray(polygon)@analysis["faces"][tid] for tid in group for polygon in selection[tid]])
        if np.ptp(points@(facing[index]/length[index]))<=2*tolerance:crossed=max(crossed,float(reach[index]))
    return members,vertices,max((float(max(-low[tid],high[tid])) for tid in members),default=0.),crossed


def _from_plane(points,origin,normal):
    """The distances of points from a plane, and the most that rounding changes one."""
    offsets=points-origin;return offsets@normal,32*np.finfo(float).eps*((np.abs(offsets)+np.abs(points))@np.abs(normal)).max(axis=-1)


def _met(points,distances):
    """Where the outline of a polygon meets a plane, given its corners' distances from it."""
    found=[]
    for i in range(len(points)):
        j=(i+1)%len(points);a,b=distances[i],distances[j]
        if a==0:found.append(points[i])
        if a*b<0:found.append(points[i]+float(a/(a-b))*(points[j]-points[i]))
    return found


def _runs(values,gap,fixed=()):
    """A common value for each run of values that are no more than a gap apart, or the fixed one that is as near."""
    names={};first=last=-math.inf
    for value in sorted(values):
        if value-last>gap:first=value
        names[value]=next((place for place in fixed if abs(value-place)<=gap),first);last=value
    return names


def _halves(analysis,selection,origin,normal):
    """The parts of a selection on the side of a plane that its normal points to, and on the other.

    A face in the plane is in one of them only: with the triangles that it joins,
    or, if these are on both sides, on the side that it turns its back to.
    """
    members,flat,_,_=_plane_members(analysis,selection,origin,normal,0.);halves=({},{});level={}
    faces,welded,edges,rulers=analysis["faces"],analysis["welded_triangles"],analysis["edges"],analysis["rulers"]
    tids=np.array(list(selection),int);true,bounds=_from_plane(faces[tids],origin,normal);bounds+=_ROUNDING*np.ptp(true,axis=1)
    level_corners=np.isin(welded[tids],list(flat))|np.isin(tids,list(members))[:,None];corners=np.where(level_corners|(np.abs(true)<=bounds[:,None]),0.,true)
    for tid,own,exact,bound in zip(tids.tolist(),corners,true,bounds.tolist()):
        def distance(bary):
            value=float(np.dot(bary,own));return 0. if min(abs(value),abs(float(np.dot(bary,exact))))<=bound else value
        for polygon in selection[tid]:
            away=own.tolist() if polygon==_FULL else [distance(bary) for bary in polygon];low,high=min(away),max(away)
            if low==high==0:level.setdefault(tid,[]).append(polygon)
            for half,beyond in zip(halves,(high,-low)):
                if beyond>0 and (part:=_clip(polygon,distance,half is halves[0]) if low*high<0 else polygon):half.setdefault(tid,[]).append(part)
    sides={}
    for side,ruler in rulers.items():sides.setdefault(id(ruler),[]).append(side)
    def beside(tid):
        a,b,c=sorted(welded[tid].tolist())
        return {other for side in ((a,b),(b,c),(a,c)) for same in (sides[id(rulers[side])] if side in rulers else [side]) if len(edges.get(same,()))<=2 for other,_ in edges.get(same,())}
    joined={tid:beside(tid) for tid in level};solid=[tid for tid in level if analysis["areas"][tid]>0];chosen={}
    for group in connected_components(solid,joined):
        around={i for tid in group for other in joined[tid] for i in (0,1) if other in halves[i]}
        behind=int(float(analysis["areas"][group]@analysis["normals"][group]@normal)>0)
        chosen.update(dict.fromkeys(group,around.pop() if len(around)==1 else behind))
    # What has no area goes wherever something beside it is.
    for tid in sorted(level.keys()-chosen.keys()):
        chosen[tid]=next((chosen[other] for other in sorted(joined[tid]) if other in chosen),next((i for i in (0,1) if joined[tid]&halves[i].keys()),int(not halves[0])))
    for tid,polygons in level.items():halves[chosen[tid]].setdefault(tid,[]).extend(polygons)
    return halves


def _source_sections(analysis,selection,plane,allowance=0.,diagnostics=None):
    origin,raw_normal,normal=_plane(plane,"section plane");x_direction=plane.get("x_direction")
    x,y,normal=_frame(normal,None if x_direction is None else _vector(x_direction,"section plane x_direction"));events={};segments=[];contacts=[];coplanar=[]
    members,flat,deviation,crossed=_plane_members(analysis,selection,origin,normal,allowance)
    if crossed and diagnostics is not None:
        diagnostics.append(diagnostic("SECTION_CROSSES_FLAT_REGION",f"The plane is slightly tilted against a flat region and up to {crossed:.3g} mm from it, so the section is a line across that region, not its outline",
                                      suggested_actions=["For the outline, section in the plane that lad_mesh_fit gives for the region"]))
    welded=analysis["welded_triangles"];rulers=analysis["rulers"];distances_of={}
    def vertex_distance(vertex):
        """Exact represented arithmetic is used for zero, without snapping a physical near-plane band into the requested section."""
        if vertex not in distances_of:
            point=analysis["welded_vertices"][vertex];(value,),bound=_from_plane(point[None],origin,raw_normal)
            if vertex in flat:value=0.
            elif abs(value)<=bound:value=sum((Fraction(float(point[i]))-Fraction(float(origin[i])))*Fraction(float(raw_normal[i])) for i in range(3))
            distances_of[vertex]=value
        return distances_of[vertex]
    def corner_distance(tid,corner):return vertex_distance(int(welded[tid,corner]))
    def lies(tid):return tid in members or all(corner_distance(tid,k)==0 for k in range(3))
    def span(tid,bary):
        """The corners between which a point lies, if all of them are in the plane."""
        corners=[k for k in range(3) if abs(bary[k])>_ROUNDING]
        return corners if tid in members or all(corner_distance(tid,k)==0 for k in corners) else []
    def along(tid,corners):
        """The places of the vertices on the line of a mesh edge, and its two corners in that order, the same for all triangles there."""
        edge=tuple(sorted(int(welded[tid,k]) for k in corners));ruler=rulers.get(edge) or dict(zip(edge,(0.,1.)))
        return ruler,*sorted(corners,key=lambda k:ruler[int(welded[tid,k])])
    def place(tid,bary):
        ruler,first,last=along(tid,span(tid,bary));low,high=ruler[int(welded[tid,first])],ruler[int(welded[tid,last])]
        return ruler,low+float(bary[last])*(high-low)
    def named(ruler,value):
        """What is at a place on a line."""
        ends=list(ruler);return next((("vertex",vertex) for vertex,place in ruler.items() if place==value),("edge_point",ends[0],ends[-1],value))
    # Two pieces that share a point each compute it, a few units in the last place apart.
    # Such runs of points become one. Whatever remains apart only adds a short stretch:
    # every line is divided at all the points on it, so what is left of the outline closes.
    cuts={};inner={};lines={}
    def mark(tid,bary):
        ruler,value=place(tid,bary);cuts.setdefault(tuple(ruler),(ruler,set()))[1].add(value)
    def line(tid,polygons):
        """Where a clipped triangle meets the plane: the ends of its line there, and the shares of it that each piece covers.

        The ends follow from the triangle's own corners alone. A piece cut at the plane has new corners
        a few units in the last place away from it. They are on it: else the piece has no outline there.
        """
        distances=[corner_distance(tid,k) for k in range(3)];ends=_met(np.eye(3),distances);covered=[]
        if not ends:return ends,covered,{}
        true,bound=_from_plane(analysis["faces"][tid],origin,raw_normal);bound+=_ROUNDING*float(np.ptp(true));distances=np.array([float(d) for d in distances])
        way=ends[-1]-ends[0];size=float(np.linalg.norm(way));edge=len(ends)==2 and distances.tolist().count(0)==2
        # Pieces that meet on the line at a small angle to it part by more than rounding, but by nothing that has a size.
        gap=_ROUNDING if edge or not size else min(1e-9/size,.25)
        for polygon in polygons:
            points=np.asarray(polygon,float);away=points@distances;away[np.minimum(np.abs(away),np.abs(points@true))<=bound]=0
            shares=[float((point-ends[0])@way)/size**2 if size else 0. for point in _met(points,away)]
            shares=[0. if share<=gap else 1. if share>=1-gap else share for share in shares]
            if shares:covered.append((min(shares),max(shares)))
        inside={share for shares in covered for share in shares if 0<share<1}
        if not edge:return ends,covered,{0.:0.,1.:1.,**_runs(inside,gap)}
        for share in inside:mark(tid,ends[0]+share*way)
        return ends,covered,None
    for tid,polygons in selection.items():
        if polygons==[_FULL]:continue
        if not lies(tid):lines[tid]=line(tid,polygons);continue
        for polygon in polygons:
            for bary in polygon:
                corners=span(tid,bary)
                if len(corners)==2:mark(tid,bary)
                elif len(corners)==3:
                    known=inner.setdefault(tid,[])
                    if not any(max(abs(p-q) for p,q in zip(bary,other))<=_ROUNDING for other in known):known.append(bary)
    cuts={line:_runs(values,_ROUNDING,ruler.values()) for line,(ruler,values) in cuts.items()}
    def key(tid,bary):
        corners=span(tid,bary)
        if corners:
            if len({int(welded[tid,k]) for k in corners})==1:return ("vertex",int(welded[tid,corners[0]]))
            if len(corners)==2:ruler,value=place(tid,bary);return named(ruler,cuts.get(tuple(ruler),{}).get(value,value))
            return ("interior",int(tid),*next((other for other in inner.get(tid,()) if max(abs(p-q) for p,q in zip(bary,other))<=_ROUNDING),map(float,bary)))
        nonzero=np.flatnonzero(np.abs(bary)>1e-14)
        if len(nonzero)==1:return ("vertex",int(welded[tid,nonzero[0]]))
        if len(nonzero)==2:
            # All sides on one line cross the plane at one place.
            ends=list(along(tid,nonzero)[0]);return next((("vertex",vertex) for vertex in ends[1:-1] if vertex_distance(vertex)==0),("edge",ends[0],ends[-1]))
        return ("interior",int(tid),*tuple(float(v) for v in bary))
    def stretches(tid,a,b):
        """The parts into which other pieces' points divide a line in the plane, as ends with their weights."""
        ends=[key(tid,a),key(tid,b)];between=[]
        side=next((k for k in range(3) if abs(a[k])<=_ROUNDING and abs(b[k])<=_ROUNDING),None)
        if side is not None:
            ruler,first,last=along(tid,[k for k in range(3) if k!=side]);low,high=ruler[int(welded[tid,first])],ruler[int(welded[tid,last])]
            position=[ruler[end[1]] if end[0]=="vertex" else end[3] for end in ends]
            for value in sorted({*cuts.get(tuple(ruler),{}).values(),*ruler.values()},reverse=position[0]>position[1]):
                if min(position)<value<max(position):
                    bary=[0.,0.,0.];bary[last]=(value-low)/(high-low);bary[first]=1-bary[last];between.append((named(ruler,value),bary))
        elif len(selection[tid])>1 and inner.get(tid):
            known=np.asarray(inner[tid]);line=np.subtract(b,a);t=(known-a)@line/(line@line)
            on=(t>0)&(t<1)&(np.abs(known-a-t[:,None]*line).max(axis=1)<=_ROUNDING);between=[(key(tid,inner[tid][i]),inner[tid][i]) for i in sorted(np.flatnonzero(on),key=lambda i:t[i])]
        points=[(ends[0],a),*between,(ends[1],b)]
        return [pair for pair in zip(points,points[1:]) if pair[0][0]!=pair[1][0]]
    def record(tid,identity,bary):
        events.setdefault(identity,{"position":(np.asarray(bary)@analysis["faces"][tid]).tolist(),"provenance":[]})["provenance"].append({"triangle_id":tid,"barycentric":np.asarray(bary).tolist()})
    for tid,polygons in selection.items():
        if lies(tid):coplanar.extend({"triangle_id":tid,"barycentric_polygon":polygon} for polygon in polygons);continue
        if tid not in lines:
            unique={key(tid,b):b for b in _met(np.eye(3),[corner_distance(tid,k) for k in range(3)])};points=list(unique.items())
            parts=stretches(tid,*unique.values()) if len(points)==2 and all(span(tid,b) for _,b in points) else [points] if len(points)==2 else []
        else:
            ends,covered,names=lines[tid];points=[];parts={}
            def at(share):
                bary=ends[int(share)] if share in (0,1) else ends[0]+share*(ends[1]-ends[0])
                return ("interior",int(tid),share) if names and 0<share<1 else key(tid,bary),bary
            for low,high in covered:
                if names:marks=[at(share) for share in sorted(set(names.values())) if names[low]<=share<=names[high]];found=zip(marks,marks[1:])
                else:found=stretches(tid,at(low)[1],at(high)[1])
                parts.update({(first[0],last[0]):[first,last] for first,last in found if first[0]!=last[0]})
            parts=list(parts.values())
            if not parts and covered:points=[at(covered[0][0])]
        for identity,b in {**dict(points),**{identity:b for pair in parts for identity,b in pair}}.items():record(tid,identity,b)
        for pair in parts:segments.append({"endpoints":[identity for identity,_ in pair],"triangle_id":tid,"barycentric_endpoints":[np.asarray(b).tolist() for _,b in pair]})
        if len(points)==1:contacts.append(points[0][0])
    # Coplanar area boundaries retain multiplicity, suppressing only true internal
    # edges: of two selected coplanar source faces, also where triangles without area
    # join them, and between pieces of one face.
    coplanar_edges={}
    def joined(first,second):
        lines=[rulers[side] for side in analysis["triangle_edges"][first] if side in rulers]
        return second in analysis["adjacency"][first] or any(rulers.get(side) is line for line in lines for side in analysis["triangle_edges"][second])
    for item in coplanar:
        tid=item["triangle_id"];polygon=item["barycentric_polygon"]
        for a,b in zip(polygon,polygon[1:]+polygon[:1]):
            for ends in stretches(tid,a,b):
                for identity,bary in ends:record(tid,identity,bary)
                identities=[identity for identity,_ in ends]
                coplanar_edges.setdefault(tuple(sorted(identities)),{}).setdefault(tid,[]).append(
                    {"endpoints":identities,"triangle_id":tid,"barycentric_endpoints":[bary for _,bary in ends],"kind":"coplanar_boundary"})
    for owners in coplanar_edges.values():
        uses=[pieces[0] for pieces in owners.values() if len(pieces)%2]
        if len(uses)==2 and joined(*(use["triangle_id"] for use in uses)):continue
        segments.extend(uses)
    graph={};dedup={}
    for segment in segments:
        a,b=segment["endpoints"];identity=tuple(sorted((a,b)))
        dedup.setdefault(identity,[]).append(segment)
    for a,b in dedup:graph.setdefault(a,set()).add(b);graph.setdefault(b,set()).add(a)
    remaining=set(dedup);curves=[];branches=[event for event,neighbors in graph.items() if len(neighbors)>2]
    for seed in sorted(graph,key=lambda k:(len(graph[k])==2,k)):
        for following in sorted(graph[seed]):
            if tuple(sorted((seed,following))) not in remaining:continue
            chain=[seed];used=[];previous,current=seed,following
            while True:
                edge=tuple(sorted((previous,current)))
                if edge not in remaining:break
                remaining.remove(edge);used.extend(dedup[edge]);chain.append(current)
                if current==seed or len(graph[current])!=2:break
                other=next(v for v in graph[current] if v!=previous);previous,current=current,other
            positions=[events[event]["position"] for event in chain]
            curves.append({"closed":chain[-1]==chain[0],"points":positions,"parameters":[[(np.asarray(p)-origin)@x,(np.asarray(p)-origin)@y] for p in positions],
                           "source_segments":[{k:v for k,v in segment.items() if k!="endpoints"} for segment in used],"guarantee":"floating_point_intersection_with_original_topology"})
    isolated=[events[k] for k in sorted(set(contacts)) if k not in graph]
    multiplicity=[{"triangle_ids":sorted({segment["triangle_id"] for segment in uses}),"kind":"coincident_segment_multiplicity"}
                  for uses in dedup.values() if len({segment["triangle_id"] for segment in uses})>2]
    # How far an outlined face is from a plane that is only approximately its own.
    approximate={"coplanar_deviation":deviation} if deviation>0 else {}
    return {"plane":{"origin":origin.tolist(),"normal":raw_normal.tolist()},**approximate,"frame":{"x_direction":x.tolist(),"y_direction":y.tolist()},"curves":curves,
            "points":isolated,"coplanar_regions":coplanar,"branches":[events[k] for k in branches],"ambiguities":multiplicity,
            "predicate_policy":"filtered exact rational signs on represented source coordinates; binary64 intersection construction",
            "source":"reference","closed_sketch_inferred":False}


def _cad_section(shape,plane):
    from OCP.BRepAdaptor import BRepAdaptor_Curve
    from OCP.BRepAlgoAPI import BRepAlgoAPI_Section
    from OCP.GCPnts import GCPnts_AbscissaPoint
    from OCP.gp import gp_Pln,gp_Pnt,gp_Dir
    import cadquery as cq
    origin,_,normal=_plane(plane,"section plane")
    algorithm=BRepAlgoAPI_Section(shape.wrapped,gp_Pln(gp_Pnt(*origin),gp_Dir(*normal)),False);algorithm.SetNonDestructive(True);algorithm.Build()
    if not algorithm.IsDone():raise EvidenceError("NUMERICAL_FAILURE","Native CAD section failed")
    edges=cq.Shape.cast(algorithm.Shape()).Edges();result=[]
    for edge in edges:
        # Edge.Length() applies one fixed rule, which misses flat ellipses and sharp bends.
        length=GCPnts_AbscissaPoint.Length_s(BRepAdaptor_Curve(edge.wrapped),1e-8)
        count=max(2,min(257,int(length/max(1e-5,length/64))+1))
        positions=[edge.positionAt(float(t)).toTuple() for t in np.linspace(0,1,count)]
        result.append({"closed":edge.IsClosed(),"points":[list(p) for p in positions],"geometry_type":edge.geomType(),"length":length,"guarantee":"kernel_intersection_display_sampling"})
    return {"source":"cad","plane":copy.deepcopy(plane),"curves":result,"points":[],"coplanar_regions":[],"closed_sketch_inferred":False}


def inspect(context,revision,query,resolve_evidence=None,compare=None):
    """Answer a query. `compare` measures a region against the CAD revision, for discrepancies."""
    provenance={"context_ref":context.get("id") if isinstance(context,dict) else None,"source_hash":context.get("source_hash") if isinstance(context,dict) else None,
                "dependency_revisions":[],"parameters":copy.deepcopy(query),"algorithm_versions":{"inspect":VERSION},"numerical_policy":"binary64 measurements; no final acceptance claim"}
    try:
        analysis=_analysis(context);policy=_query_policy(context)
        if not isinstance(query,dict):raise EvidenceError("INVALID_QUERY","Inspection query must be an object")
        if not isinstance(revision,dict) or not isinstance(revision.get("id"),str):raise EvidenceError("STALE_REFERENCE","Inspect requires an exact CAD revision, including an empty r0")
        kind=query.get("kind");diagnostics=[];stopped=[];sections=[];hits=[];partition_groups=None;cad_used=False;cad_members=[];cad_measurements=None;unknown_scope=set()
        if not isinstance(kind,str) or kind not in _OPTIONS:raise EvidenceError("UNSUPPORTED_QUERY",f"Unsupported inspect query kind: {kind}. The kinds are "+", ".join(_OPTIONS))
        unknown=next((key for key in query if key not in _SELECTORS|_OPTIONS[kind]|{"kind","role","limit"}),None)
        if unknown is not None:
            raise EvidenceError("INVALID_SELECTION",f'{kind} has no "{unknown}". Besides a region it takes '+", ".join(sorted(_OPTIONS[kind]|{"limit","role"}))+". A region, at the top level or as selection or scope, is "+_FORMS)
        if query.get("source","reference") not in ("reference","source","cad","both"):raise EvidenceError("INVALID_QUERY",f"The source of a {kind} is reference, cad or both")
        region=_query_region(context,analysis,query,resolve_evidence,hits);selection=region or {}
        if kind=="select" and "cad_entities" in query:
            refs=query["cad_entities"]
            if not isinstance(refs,list) or not refs or not all(isinstance(ref,str) for ref in refs):raise EvidenceError("INVALID_QUERY","cad_entities must be a list of body, feature or construction IDs")
            state=revision.get("state",revision);available=revision.get("entities",{})
            body_ids=state.get("body_ids",[]);features=state.get("features",{});constructions=state.get("constructions",{})
            for ref in refs:
                if ref not in available and ref not in body_ids and ref not in features and ref not in constructions:raise EvidenceError("STALE_REFERENCE","The exact revision has no semantic CAD entity "+ref)
                category="body" if ref in body_ids else "construction" if ref in constructions else "feature"
                cad_members.append({"entity_ref":ref,"cad_revision":revision["id"],"category":category})
                if category=="feature" and ref not in available:diagnostics.append(diagnostic("CAD_FEATURE_TOPOLOGY_UNRESOLVED","Feature identity is retained, but no unique current native face binding was supplied",related_entity_refs=[ref]))
            cad_used=True
        elif kind in ("grow","shrink"):selection,stopped=_grow(context,analysis,query,selection,kind=="shrink")
        elif kind=="combine":
            refs=query.get("selections",query.get("evidence_refs",[]));operation=query.get("operation","union")
            if {"selections","evidence_refs"}<=set(query):raise EvidenceError("INVALID_QUERY","Name all regions to combine in selections; evidence_refs is another name for it")
            if not isinstance(refs,list) or not 1<=len(refs)<=32:raise EvidenceError("INVALID_QUERY","Combine requires 1..32 regions in selections")
            if operation not in ("union","intersection","difference","symmetric_difference"):raise EvidenceError("INVALID_QUERY","The operation of combine is union, intersection, difference or symmetric_difference")
            selection,*others=[_region(item,context,analysis,resolve_evidence,hits) for item in refs]
            for other in others:selection=_set_operation(selection,other,operation)
        elif kind!="select":
            if kind=="partition":
                separator=query.get("separator")
                if separator is not None:
                    origin,_,normal=_plane(separator,"separator")
                    partition_groups=[part for part in _halves(analysis,selection,origin,normal) if part]
                else:partition_groups=[{i:selection[i] for i in group} for group in connected_components(selection,analysis["adjacency"])]
            elif kind=="section":
                planes=query.get("planes",[query.get("plane")]);source=query.get("source","reference")
                if not isinstance(planes,list) or not 1<=len(planes)<=policy["max_planes"]:raise EvidenceError("INVALID_QUERY",f"planes must be a list of 1 to {policy['max_planes']} planes")
                for plane in planes:_plane(plane,"section plane")
                for plane in planes:
                    if source in ("reference","source","both"):sections.append(_source_sections(analysis,selection,plane,context.get("max_deviation",0),diagnostics))
                    if source in ("cad","both"):
                        cad_used=True
                        if revision.get("_shape") is None:
                            diagnostics.append(diagnostic("CAD_UNAVAILABLE","The empty CAD revision has no section geometry"));sections.append({"source":"cad","plane":plane,"curves":[],"points":[],"unavailable":"empty_cad"})
                        else:sections.append(_cad_section(revision["_shape"],plane))
            elif kind=="discrepancies":
                cad_used=True;comparison=None
                empty=revision.get("_shape") is None
                if selection and not empty and compare:
                    # Compare in the region only, or its samples are spread over the whole part.
                    entire=len(selection)==len(analysis["triangles"]) and all(parts==[_FULL] for parts in selection.values())
                    comparison=compare("all" if entire else {"source_members":[_member(tid,parts) for tid,parts in sorted(selection.items())]})
                if not selection:pass  # Nothing to compare.
                elif empty:
                    diagnostics.append(diagnostic("CAD_UNAVAILABLE","Source remains unexplained; distance to an empty CAD boundary is unavailable"))
                elif not comparison:
                    diagnostics.append(diagnostic("COMPARISON_UNAVAILABLE","No current comparison covers this selection; refresh it through compare"))
                else:
                    direction=comparison.get("geometry",{}).get("mesh_to_cad",{})
                    source_samples=comparison.get("source_samples",direction.get("samples",comparison.get("discrepancies",[])))
                    threshold=_finite(query.get("minimum_residual",context.get("max_deviation",0)),"minimum residual",True)
                    ids={s["triangle_id"] for s in source_samples if isinstance(s,dict) and "triangle_id" in s and s.get("distance") is not None and s["distance"]>=threshold}
                    selection={tid:parts for tid,parts in selection.items() if tid in ids}
                    coverage=direction.get("coverage",{})
                    if not coverage.get("complete",False):
                        unknown_scope.update(expand_ranges(coverage.get("unprocessed_triangle_ranges",[])))
                        diagnostics.append(diagnostic("COMPARISON_PARTIAL","Discrepancy selection covers only processed source samples; other source triangles remain unknown"))
            elif kind=="measure" and query.get("source") in ("cad","both"):
                cad_used=True;shape=revision.get("_shape")
                if shape is None:diagnostics.append(diagnostic("CAD_UNAVAILABLE","The empty revision has no native CAD measurements"))
                else:
                    bounds=context["measure_bounds"](shape);measure=context["measure_shape"];area,centroid=measure(shape);volume=None
                    if shape.Solids():volume,centroid=measure(shape,volume=True)
                    cad_measurements={"area":area,"volume":volume,"centroid":centroid,
                                      "bounds":{"min":bounds[:3],"max":bounds[3:]},
                                      "method":"native_analytic_integrals","guarantee":"kernel_numeric","scope":"whole CAD revision","cad_revision":revision["id"]}
        if region=={}:diagnostics.append(diagnostic("EMPTY_SELECTION","The region contains no triangle of the reference, so this answers for nothing",severity="info"))
        elif kind in ("combine","shrink") and not selection:diagnostics.append(diagnostic("EMPTY_SELECTION","No triangle is left in the result",severity="info"))
        maximum=query.get("limit",policy["max_triangles"])
        if type(maximum) is not int or not 1<=maximum<=policy["max_triangles"]:raise EvidenceError("INVALID_QUERY",f"limit must be a whole number of triangles from 1 to {policy['max_triangles']}")
        omitted=[]
        if len(selection)>maximum:
            keys=sorted(selection);omitted=keys[maximum:];selection={i:selection[i] for i in keys[:maximum]}
            diagnostics.append(diagnostic("BUDGET_EXHAUSTED","Selection was truncated; omitted source geometry is not explained"))
        for record in stopped:
            if record["reason"]=="work_budget":
                unknown_scope.update(record["frontier_triangle_ids"]);diagnostics.append(diagnostic("BUDGET_EXHAUSTED","Growth frontier budget exhausted; reachable unprocessed geometry remains unknown"))
        members=[_member(tid,parts) for tid,parts in sorted(selection.items())]
        if partition_groups is None:partition_groups=[{i:selection[i] for i in group} for group in connected_components(selection,analysis["adjacency"])]
        regions=[]
        for group in partition_groups:
            entries=[_member(i,parts) for i,parts in sorted(group.items()) if i in selection]
            if not entries:continue
            regions.append({"region_id":"region-"+canonical_digest([context["source_hash"],entries])[:24],"triangle_ids":[m["triangle_id"] for m in entries],"source_members":entries,
                            "measurements":_measure(analysis,{i:parts for i,parts in group.items() if i in selection}),"boundary":_boundary(analysis,group)})
        dependencies={"context_ref":context["id"],"source_hash":context["source_hash"],"source_geometry_hash":analysis["geometry_hash"]}
        if cad_used:dependencies["cad_revision"]=revision["id"];provenance["dependency_revisions"]=[revision["id"]]
        selected_ids=set(selection)
        payload={"kind":kind,"context_ref":context["id"],"source_hash":context["source_hash"],"source_revision":context["id"],"cad_revision":revision["id"] if cad_used else None,
                 "analysis_policy_id":VERSION,"normalized_query":copy.deepcopy(query),"selection":{"source_members":members,"cad_members":cad_members,"construction_members":[]},
                 "source_selection":{"triangle_ids":sorted(selection)},"regions":regions,"measurements":_measure(analysis,selection),"cad_measurements":cad_measurements,"sections":sections,
                 "hit":next((hit for hit in hits if hit["triangle_id"] in selected_ids),None),"stopped_barriers":stopped[:1000],"omitted_stopped_barrier_count":max(0,len(stopped)-1000),"interpretation_flags":["material_semantics_unresolved","observations_do_not_imply_a_bore_or_boss"],
                 "quality_flags":{"degenerate_triangle_ids":[tid for tid in analysis["degenerate_triangles"] if tid in selected_ids],
                                  "nonmanifold_edge_count":sum(len(uses)>2 and any(tid in selected_ids for tid,_ in uses) for uses in analysis["edges"].values()),
                                  "orientation_conflict_count":sum(len(uses)==2 and uses[0][1]==uses[1][1] and any(tid in selected_ids for tid,_ in uses) for uses in analysis["edges"].values())},
                 "completeness":{"complete":not omitted and not unknown_scope and not any(d["code"] in {"CAD_UNAVAILABLE","COMPARISON_UNAVAILABLE","COMPARISON_PARTIAL","BUDGET_EXHAUSTED"} for d in diagnostics),
                                 "processed_triangle_count":len(selection),"unprocessed_triangle_count":len(set(omitted)|unknown_scope),
                                 "unprocessed_triangle_ranges":triangle_ranges(set(omitted)|unknown_scope),"CAD_available":revision.get("_shape") is not None if cad_used else None},
                 "dependencies":dependencies,"units":context.get("units","mm"),"provenance":provenance}
        if kind=="recognize":
            from mesh_recognition import recognize
            families=query.get("families","auto")
            if not isinstance(families,str) and not (isinstance(families,list) and families and all(isinstance(family,str) for family in families)):raise EvidenceError("INVALID_QUERY",'families must be "auto" or a list of family names')
            recognized=recognize(context,analysis,selection,families,triangle_budget=query.get("recognition_triangle_budget",100000))
            diagnostics.extend(recognized.pop("recognition_diagnostics"))
            payload.update(recognized)
            payload["completeness"]["complete"] &= not payload["recognition_unknown_triangle_ids"]
            unprocessed=set(omitted)|unknown_scope|set(payload["recognition_unknown_triangle_ids"])
            payload["completeness"].update(unprocessed_triangle_count=len(unprocessed),unprocessed_triangle_ranges=triangle_ranges(unprocessed))
        if isinstance(query.get("role"),str):payload["role"]=query["role"]
        payload["id"]="evidence-"+canonical_digest(payload)[:24];payload["evidence_id"]=payload["id"]
        return {"status":"partial" if omitted or any(item["severity"]!="info" for item in diagnostics) else "ok","payload":payload,"diagnostics":diagnostics,"provenance":provenance}
    except (EvidenceError,ValueError,TypeError,KeyError,IndexError,RuntimeError) as error:
        return {"status":"error","payload":None,"diagnostics":[diagnostic(getattr(error,"code","INVALID_QUERY"),str(error),severity="error")],"provenance":provenance}
