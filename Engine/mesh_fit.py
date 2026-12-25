"""Local geometric alternatives fitted to immutable inspection evidence.

Fits are construction geometry, not solid edits. Observed support, inferred
continuations and sampled diagnostics are kept separate throughout.
"""
from __future__ import annotations

import copy
import functools
import heapq
import itertools
import json
import math

import numpy as np
from scipy.optimize import least_squares

from mesh_inspect import EvidenceError,_analysis,_policy_fields,_selection,_frame,diagnostic
from mesh_recognition import ROUND_TURN
from mesh_reference import angular_interval,canonical_digest

VERSION="iterative-fit-1"
# The supported families, the simplest explanation of a surface first, then those of a section.
FAMILIES=("plane","cylinder","cone","sphere","line","circle","profile","extrusion","revolution")
SUPPORTED=set(FAMILIES)
# Where the evidence has sections, these explain their curves. They never explain the surface that was cut.
CURVES={"line","circle"}
RECOGNIZED={"torus","helical_sweep","rounded_rectangle_extrusion","concentric_spherical_shell"}
# These are read from sections of the mesh. Other members move to them, and a fixed value only gives them another frame.
GENERATED={"profile","extrusion","revolution"}
DIRECTIONS={"axis","normal","direction","x_direction"}
# What a constraint can fix, and the shape of its value.
FIXABLE={"origin":(3,),"center":(3,),**{key:(3,) for key in ("axis","normal","direction","x_direction")},"radius":(),"slope":(),"half_angle":()}
RELATIONS={"coaxial":"an axis and an origin","parallel":"an axis, or both a normal","perpendicular":"an axis, or both a normal","equal_radius":"a radius","concentric":"a center"}
# The slope of a cone .06 degrees from a plane, the flattest one tried.
FLATTEST_CONE=1000.
# A round surface takes at least six facets a turn, which are up to this far across on a sphere.
WIDEST_STEP,WIDEST_FACET=math.radians(61),math.radians(88)
# Fewer than nine sides a turn can as well be designed ones.
AMBIGUOUS_STEP,AMBIGUOUS_FACET=math.radians(41),math.radians(63)
# Every recognized feature is an answer of its own. Only a faceted mesh has more flats than these.
MOST_FEATURES=256
# The most evidence records of one fit, as lad_mesh_fit declares.
MOST_EVIDENCE=32


def _unit(vector):
    vector=np.asarray(vector,float);length=float(np.linalg.norm(vector))
    if not math.isfinite(length) or length<1e-14:raise EvidenceError("NUMERICAL_FAILURE","A fitted direction is degenerate")
    return vector/length


def _canonical(vector):
    vector=_unit(vector)
    return -vector if vector[int(np.argmax(np.abs(vector)))]<0 else vector


def _circle(points,weights=None):
    center=np.average(points,axis=0,weights=weights);q=points-center
    matrix=np.column_stack((2*q,np.ones(len(q))));target=np.sum(q*q,axis=1)
    if np.linalg.matrix_rank(matrix)<3:return None
    if weights is not None:
        root=np.sqrt(weights);matrix=matrix*root[:,None];target=target*root
    answer=np.linalg.lstsq(matrix,target,rcond=None)[0]
    radius2=float(answer[-1]+answer[:-1]@answer[:-1])
    if radius2<=0:return None
    return center+answer[:-1],math.sqrt(radius2)


def _drawn(weights,count):
    """Places drawn evenly over the total weight, the same ones every time, and how often each was drawn.

    That number is the weight of a place from then on. Its own weight has already decided how likely it was.
    """
    total=np.cumsum(weights);draws=(np.arange(count)+np.random.default_rng(0).random(count))/count
    places,times=np.unique(np.searchsorted(total,draws*total[-1]),return_counts=True);return places,times.astype(float)


def _samples(context,evidence,maximum):
    analysis=_analysis(context);selection=_selection(evidence,context,None)
    points=[];weights=[];provenance=[];diagnostics=[];normals=[];verification=[];verification_ids=[]
    for tid,parts in selection.items():
        for polygon in parts:
            bary=np.asarray(polygon,float);vertices=bary@analysis["faces"][tid]
            for i in range(1,len(vertices)-1):
                b=bary[[0,i,i+1]];face=vertices[[0,i,i+1]];area=float(np.linalg.norm(np.cross(face[1]-face[0],face[2]-face[0]))/2)
                verification.extend(face);verification_ids.extend([tid]*3)
                if context.get("source_kind") in ("scan",):
                    # One point of each would not tell the plane of a face of two triangles, or the cone of a single fan.
                    for inner in (b+b.mean(axis=0))/2:
                        points.append(inner@analysis["faces"][tid]);weights.append(max(area/3,1e-20));provenance.append({"triangle_id":tid,"barycentric":inner.tolist(),"category":"triangle_interior"});normals.append(analysis["normals"][tid])
                else:
                    for p,barypoint in zip(face,b):
                        points.append(p);weights.append(max(area/3,1e-20));provenance.append({"triangle_id":tid,"barycentric":barypoint.tolist(),"category":"original_or_clipped_vertex"});normals.append(analysis["normals"][tid])
                diagnostics.append((face.mean(axis=0),tid,area))
    if not points:raise EvidenceError("INSUFFICIENT_EVIDENCE","Evidence contains no source triangles")
    points=np.asarray(points,float);weights=np.asarray(weights,float);normals=np.asarray(normals,float)
    full_points=np.asarray(verification,float)
    # All source IDs remain in the evidence and the independent diagnostic pass.
    if len(points)>maximum:
        indices,weights=_drawn(weights,maximum);points=points[indices];normals=normals[indices];provenance=[provenance[i] for i in indices]
    weights/=max(float(weights.sum()),1e-300)
    return {"points":points,"weights":weights,"normals":normals,"provenance":provenance,"diagnostic":diagnostics,"triangle_ids":sorted(selection),
            "verification_points":full_points,"verification_triangle_ids":verification_ids,"faces":full_points.reshape(-1,3,3)}


def _curve_samples(evidence,maximum,allowance):
    """The corners of the curves in an evidence record's sections, each with a share of their length, or None.

    A plane also cuts the diagonals of walls. Such points on a chord between two
    corners of the mesh are not on the arc that it stands for, so only its ends count.
    """
    points=[];weights=[];provenance=[];chords=[];used=set()
    for number,section in enumerate(evidence.get("sections",[])):
        if section.get("source") not in ("reference","source"):continue
        for index,curve in enumerate(section.get("curves",[])):
            corners=np.asarray(curve["points"],float);closed=bool(curve.get("closed"))
            if closed and np.linalg.norm(corners[0]-corners[-1])<1e-10:corners=corners[:-1]
            if len(corners)<2:continue
            corners=_outline_corners(corners,closed,float(np.abs(corners).max())*2**-21);half=np.linalg.norm(np.diff(corners,axis=0),axis=1)/2;share=np.r_[half,0]+np.r_[0,half]
            chords.append(np.stack((corners[:-1],corners[1:],corners[1:]),axis=1))
            if closed:corners=corners[:-1];share[0]+=share[-1];share=share[:-1]
            points.append(corners);weights.append(share);used.update(segment["triangle_id"] for segment in curve.get("source_segments",[]))
            provenance+=[{"section":number,"curve":index,"position":point,"category":"section_corner"} for point in corners.tolist()]
    if not points:return None
    corners=np.vstack(points);chosen=np.arange(len(corners));weights=np.maximum(np.concatenate(weights),1e-20)
    if len(corners)>maximum:chosen,weights=_drawn(weights,maximum)
    return {"points":corners[chosen],"weights":weights/weights.sum(),"provenance":[provenance[i] for i in chosen],"diagnostic":[],"triangle_ids":sorted(used),
            "verification_points":corners,"verification_triangle_ids":[],"faces":np.concatenate(chords),"curves":len(points),"allowance":allowance}


def _circle_offsets(geometry,points):
    """How far points are outside a circle, and above its plane."""
    q=points-geometry["center"];a=_unit(geometry["normal"]);z=q@a;return np.linalg.norm(q-z[:,None]*a,axis=1)-geometry["radius"],z


def _residual(geometry,points):
    family=geometry["kind"]
    if family=="plane":return (points-geometry["origin"])@_unit(geometry["normal"])
    if family=="line":
        q=points-geometry["origin"];a=_unit(geometry["direction"]);return np.linalg.norm(q-(q@a)[:,None]*a,axis=1)
    if family=="sphere":return np.linalg.norm(points-geometry["center"],axis=1)-geometry["radius"]
    if family=="circle":return np.hypot(*_circle_offsets(geometry,points))
    if family in ("cylinder","cone"):
        q=points-geometry["origin"];a=_unit(geometry["axis"]);z=q@a;rho=np.linalg.norm(q-z[:,None]*a,axis=1)
        if family=="cylinder":return rho-geometry["radius"]
        expected=geometry["radius"]+geometry["slope"]*z
        radial=(rho-expected)/math.sqrt(1+geometry["slope"]**2)
        if abs(geometry["slope"])>1e-12:
            apex=-geometry["radius"]/geometry["slope"]
            radial=np.where(expected<0,np.hypot(rho,z-apex),radial)
        return radial
    return None


def _primitive_starts(family,data,origin,scale):
    points=(data["points"]-origin)/scale;weights=data["weights"];center=np.average(points,axis=0,weights=weights)
    q=points-center;values,vectors=np.linalg.eigh((q*weights[:,None]).T@q)
    if family=="plane":
        if values[1]<max(values[-1],1e-30)*1e-10:return []
        normal=_canonical(vectors[:,0]);return [{"kind":"plane","origin":(origin+center*scale).tolist(),"normal":normal.tolist(),"x_direction":_canonical(vectors[:,-1]).tolist()}]
    if family=="line":
        if values[-1]<=1e-20:return []
        return [{"kind":"line","origin":(origin+center*scale).tolist(),"direction":_canonical(vectors[:,-1]).tolist()}]
    if family=="circle":
        normal=_canonical(vectors[:,0]);x,y,_=_frame(normal);projection=np.column_stack((q@x,q@y));fit=_circle(projection,weights)
        if fit is None:return []
        c,r=fit
        return [{"kind":"circle","center":(origin+(center+x*c[0]+y*c[1])*scale).tolist(),"normal":normal.tolist(),"x_direction":x.tolist(),"radius":r*scale}]
    if family=="sphere":
        matrix=np.column_stack((2*q,np.ones(len(q))));target=np.sum(q*q,axis=1)
        if np.linalg.matrix_rank(matrix)<4:return []
        answer=np.linalg.lstsq(matrix*np.sqrt(weights)[:,None],target*np.sqrt(weights),rcond=None)[0]
        radius2=float(answer[-1]+answer[:3]@answer[:3])
        if radius2<=0 or radius2>1e8:return []
        return [{"kind":"sphere","center":(origin+(center+answer[:3])*scale).tolist(),"radius":math.sqrt(radius2)*scale}]
    normals=data["normals"];normal_cov=(normals*weights[:,None]).T@normals
    _,normal_axes=np.linalg.eigh(normal_cov);axes=[normal_axes[:,0],*vectors.T,*np.eye(3)]
    result=[]
    for raw in axes:
        axis=_canonical(raw)
        if any(abs(float(axis@np.asarray(item["axis"])))>1-1e-8 for item in result):continue
        x,y,axis=_frame(axis);projection=np.column_stack((q@x,q@y));circle=_circle(projection,weights)
        if circle is None:continue
        c,r=circle;point=center+x*c[0]+y*c[1]
        geometry={"kind":family,"origin":(origin+point*scale).tolist(),"axis":axis.tolist(),"radius":r*scale}
        if family=="cone":
            z=(points-point)@axis;rho=np.linalg.norm((points-point)-z[:,None]*axis,axis=1)
            slope,intercept=np.linalg.lstsq(np.column_stack((z,np.ones(len(z))))*np.sqrt(weights)[:,None],rho*np.sqrt(weights),rcond=None)[0]
            if intercept<=0 or abs(slope)>=FLATTEST_CONE:continue
            geometry.update(radius=float(intercept*scale),slope=float(slope),half_angle=abs(math.atan(float(slope))))
        result.append(geometry)
    return result[:6]


def _optimize_primitive(geometry,data,length_scale):
    kind=geometry["kind"];original=copy.deepcopy(geometry);points=data["points"];weights=np.sqrt(data["weights"])
    if kind in ("plane","line"):return geometry,{"iterations":0,"converged":True,"condition_ratio":1.}
    if kind in ("sphere","circle"):
        center=np.asarray(geometry["center"]);start=np.r_[np.zeros(3),geometry["radius"]/length_scale]
        def unpack(v):
            item=copy.deepcopy(original);item["center"]=(center+v[:3]*length_scale).tolist();item["radius"]=float(v[3]*length_scale);return item
        low=[-np.inf]*3+[1e-10];high=[np.inf]*4
    else:
        axis=_unit(geometry["axis"]);x,y,_=_frame(axis);center=np.asarray(geometry["origin"])
        start=[0,0,0,0,geometry["radius"]/length_scale]+([geometry["slope"]] if kind=="cone" else [])
        def unpack(v):
            item=copy.deepcopy(original);a=_unit(axis+v[0]*x+v[1]*y);c=center+length_scale*(v[2]*x+v[3]*y)
            item.update(axis=a.tolist(),origin=c.tolist(),radius=float(v[4]*length_scale))
            if kind=="cone":item.update(slope=float(v[5]),half_angle=abs(math.atan(float(v[5]))))
            return item
        low=[-2,-2,-np.inf,-np.inf,1e-10]+([-FLATTEST_CONE] if kind=="cone" else []);high=[2,2,np.inf,np.inf,np.inf]+([FLATTEST_CONE] if kind=="cone" else [])
    # The distance from a circle has no derivative on it, but its two parts have.
    miss=(lambda item:(_circle_offsets(item,points)*weights).ravel()) if kind=="circle" else lambda item:_residual(item,points)*weights
    answer=least_squares(lambda v:miss(unpack(v))/length_scale,start,bounds=(low,high),max_nfev=100,x_scale="jac",loss="soft_l1",f_scale=1e-4)
    singular=np.linalg.svd(answer.jac,compute_uv=False)
    ratio=float(singular[-1]/singular[0]) if len(singular) and singular[0]>0 else 0.
    return unpack(answer.x),{"iterations":int(answer.nfev),"converged":bool(answer.success),"condition_ratio":ratio,"message":str(answer.message)}


def _upright(circle):
    """The cylinder that a circle is a section of."""
    return {"origin":circle["center"],"axis":circle["normal"],"radius":circle["radius"]}


def _azimuths(geometry,points,resolution):
    """Azimuths about a surface's axis, undefined for points on the axis."""
    x,y,_=_frame(geometry["axis"]);q=points-np.asarray(geometry["origin"]);u,v=q@x,q@y
    return np.where(np.hypot(u,v)>resolution,np.arctan2(v,u),np.nan)


def _extent(geometry,data):
    # A fit's own samples can be a part of the source, or lie inside its triangles.
    points=data["verification_points"];kind=geometry["kind"]
    result={"bounds":{"min":points.min(axis=0).tolist(),"max":points.max(axis=0).tolist()},"triangle_ids":data["triangle_ids"],"classification":"observed_support_only"}
    if kind in ("cylinder","cone"):
        axis=_unit(geometry["axis"]);z=(points-geometry["origin"])@axis;low,high=float(z.min()),float(z.max())
        if geometry.get("slope"):
            # An observed tip is the apex. Rounding puts it on either side, and past it there is no cone.
            apex=-geometry["radius"]/geometry["slope"]
            low,high=(apex if geometry["radius"]+geometry["slope"]*z<=data["resolution"] else z for z in (low,high))
        start,end,_=angular_interval(_azimuths(geometry,data["faces"],data["resolution"]))
        result.update(axial_interval=[low,high],angular_interval=[start,end],angular_zero_direction=_frame(axis)[0].tolist(),angular_span=end-start,
                      terminal_faces_observed=False,unsupported_angular_gap=2*math.pi-(end-start),seam_convention="largest unsupported gap; no convex filling of footprint")
    elif kind=="circle":
        start,end,_=angular_interval(_azimuths(_upright(geometry),data["faces"],data["resolution"]))
        result.update(angular_interval=[start,end],angular_zero_direction=_frame(geometry["normal"])[0].tolist(),angular_span=end-start,unsupported_angular_gap=2*math.pi-(end-start))
    elif kind=="line":
        t=(points-geometry["origin"])@_unit(geometry["direction"]);result["parameter_interval"]=[float(t.min()),float(t.max())]
    elif kind=="sphere":
        directions=(points-geometry["center"])/geometry["radius"];result["direction_span_singular_values"]=np.linalg.svd(directions-directions.mean(axis=0),compute_uv=False).tolist()
    return result


def _stats(geometry,data):
    residual=np.abs(_residual(geometry,data["points"]));original=np.abs(_residual(geometry,data["verification_points"]))
    if "curves" in data:middle=data["faces"][:,:2].mean(axis=1);rms,between="length_weighted_rms","chord_middle_sampled_maximum";method="corners of the sections' curves; independent middles of the chords between them"
    else:middle=np.asarray([p for p,_,_ in data["diagnostic"]]);rms,between="area_weighted_rms","triangle_interior_sampled_maximum";method="area-aware original/clipped vertices or scan interiors; independent original triangle centroids"
    check=np.abs(_residual(geometry,middle))
    return {"source_vertex_or_fit_sample_maximum":float(original.max()),"optimization_sample_maximum":float(residual.max()),rms:float(np.sqrt(np.sum(data["weights"]*residual**2))),
            between:float(check.max()),"sample_count":len(residual),"diagnostic_sample_count":len(check),"guarantee":"sampled","method":method,
            "residual_samples":[{**p,"distance":float(r)} for p,r in zip(data["provenance"],residual)]}


def _misfit(report):
    return next((report[key] for key in ("area_weighted_rms","length_weighted_rms","sampled_maximum") if key in report),0)


def _flat_faces(analysis,triangle_ids,resolution):
    """A number for each selected triangle, which neighbors in one plane share."""
    from scipy.sparse import coo_matrix
    from scipy.sparse.csgraph import connected_components
    triangles,place=np.unique(triangle_ids,return_inverse=True)
    corners=analysis["welded_triangles"][triangles];points=analysis["welded_vertices"]
    edges=np.sort(corners[:,[[0,1],[1,2],[2,0]]].reshape(-1,2),axis=1);opposite=corners[:,[2,0,1]].ravel()
    order=np.lexsort(edges.T);shared=np.flatnonzero((edges[order[1:]]==edges[order[:-1]]).all(axis=1))
    first,second=order[shared],order[shared+1]
    a,b,c,d=(points[i] for i in (edges[first,0],edges[first,1],opposite[first],opposite[second]))
    # The four corners of two neighbors in one plane are a solid without thickness.
    area=lambda p,q,r:np.linalg.norm(np.cross(q-p,r-p),axis=1)
    volume=np.abs(np.einsum("ij,ij->i",np.cross(b-a,c-a),d-a))
    level=volume<=resolution*np.max([area(a,b,c),area(a,b,d),area(a,c,d),area(b,c,d)],axis=0)
    count,number=connected_components(coo_matrix((np.ones(level.sum()),(first[level]//3,second[level]//3)),shape=(len(triangles),)*2),directed=False)
    # Many small steps can add up to a bend. Its triangles stand for themselves.
    owner=np.repeat(number,3);q=analysis["faces"][triangles].reshape(-1,3)
    q=q-(np.column_stack([np.bincount(owner,axis,count) for axis in q.T])/np.bincount(owner,minlength=count)[:,None])[owner]
    spread=np.stack([np.bincount(owner,q[:,i]*q[:,j],count) for i in range(3) for j in range(3)],axis=1).reshape(-1,3,3)
    height=np.zeros(count);np.maximum.at(height,owner,np.abs(np.einsum("ij,ij->i",q,np.linalg.eigh(spread)[1][owner,:,0])))
    bent=np.flatnonzero(height[number]>2*resolution);number[bent]=count+bent
    return np.unique(number,return_inverse=True)[1][place]


def _measure_faces(analysis,data):
    faces=data["faces"];cross=np.cross(faces[:,1]-faces[:,0],faces[:,2]-faces[:,0]);length=np.linalg.norm(cross,axis=1)
    data["face_normals"]=cross/np.maximum(length,1e-300)[:,None]
    data["face_area"],data["flat"]=np.maximum(length/2,1e-20),_flat_faces(analysis,data["verification_triangle_ids"][::3],data["resolution"])
    data["flat_area"]=np.bincount(data["flat"],data["face_area"])


def _surface_normals(geometry,points):
    if geometry["kind"]=="sphere":direction=points-geometry["center"]
    else:
        axis=_unit(geometry["axis"]);q=points-geometry["origin"];radial=q-(q@axis)[:,None]*axis
        direction=radial/np.maximum(np.linalg.norm(radial,axis=1),1e-300)[:,None]-geometry.get("slope",0)*axis
    return direction/np.maximum(np.linalg.norm(direction,axis=1),1e-300)[:,None]


def _median(values,weights):
    order=np.argsort(values);total=np.cumsum(weights[order])
    return float(values[order][np.searchsorted(total,total[-1]/2)])


def _turns(geometry,data):
    """How far each flat face turns about an axis."""
    azimuths=_azimuths(geometry,data["faces"],data["resolution"]);flat=data["flat"];count=len(data["flat_area"])
    middle=np.arctan2(np.bincount(flat,np.nansum(np.sin(azimuths),axis=1),count),np.bincount(flat,np.nansum(np.cos(azimuths),axis=1),count))
    offset=np.nan_to_num((azimuths-middle[flat][:,None]+math.pi)%(2*math.pi)-math.pi);low,high=np.zeros(count),np.zeros(count)
    np.minimum.at(low,flat,offset.min(axis=1));np.maximum.at(high,flat,offset.max(axis=1))
    return np.where(high-low>math.pi,2*math.pi,high-low),azimuths


def _steps(azimuths,least):
    """The angles between successive corners all around, leaving out those between copies of one corner."""
    around=np.sort(azimuths[np.isfinite(azimuths)]);steps=np.sort(np.diff(np.r_[around,around[0]+2*math.pi]));return steps[steps>least]


def _two_circles(points,resolution):
    """Whether two planes hold all these points of a sphere: "crossing", or the common axis of parallel ones.

    Two circles with a common axis always lie on a sphere, and so do two that share two points.
    """
    points=points[np.linspace(0,len(points)-1,min(len(points),3000),dtype=int)];chosen=[0];apart=np.linalg.norm(points-points[0],axis=1)
    for _ in range(4):chosen.append(int(np.argmax(apart)));apart=np.minimum(apart,np.linalg.norm(points-points[chosen[-1]],axis=1))
    result=None
    # Three of any five points share a plane.
    for a,b,c in itertools.combinations(points[chosen],3):
        normal=np.cross(b-a,c-a);length=np.linalg.norm(normal)
        if length<=1e-12*apart.max()**2:continue
        height=(points-a)@(normal/length);off=np.abs(height)>4*resolution;rest=points[off]
        if not len(rest) or np.ptp(height[off])<=8*resolution:return normal/length
        q=rest-rest.mean(axis=0)
        if np.abs(q@np.linalg.eigh(q.T@q)[1][:,0]).max()<=4*resolution:result="crossing"
    return result


def _curve_support(geometry,data,tolerance):
    """_support for a line or a circle and the chords of a section. Half of their length has to lie on it, and those on a circle must be drawn like an arc."""
    start,end=data["faces"][:,0],data["faces"][:,1];corner=np.maximum(*(np.abs(_residual(geometry,points)) for points in (start,end)));on=corner<=tolerance
    distance=np.maximum(corner,np.abs(_residual(geometry,(start+end)/2)));length=np.linalg.norm(end-start,axis=1)
    if length[on].sum()<length.sum()/2:return on,distance,None
    if geometry["kind"]=="line":return on,distance,[]
    a,b=start[on]-geometry["center"],end[on]-geometry["center"];turns=np.arctan2(np.linalg.norm(np.cross(a,b),axis=1),np.sum(a*b,axis=1));between=float(distance[on].max())
    return on,distance,["arcs_or_straight_sides"]*(between>data["allowance"]) if _drawn_round(turns,between,data["allowance"],True,False) else None


def _support(geometry,data,tolerance):
    """Which selected faces lie on a fitted shape, their distances from it, and the doubts they leave.

    Corners prove little: those of any box lie on a sphere, those of two faces that meet on a cylinder.
    Between its corners a face may be further off than the tolerance only as a facet of a round surface is:
    it looks the way the surface does, and is about as wide as the others. The doubts are None if the faces
    that do lie on the shape don't show that it is round.
    """
    kind=geometry["kind"];faces,resolution=data["faces"],data["resolution"]
    if "curves" in data:return _curve_support(geometry,data,tolerance)
    flat,area=data["flat"],data["flat_area"];count=len(area)
    inside=np.concatenate((faces.mean(axis=1)[:,None],(faces+np.roll(faces,-1,axis=1))/2),axis=1)
    distance=np.abs(_residual(geometry,inside.reshape(-1,3))).reshape(-1,4).max(axis=1)
    if kind in ("plane","line"):return distance<=tolerance,distance,[]
    if kind=="circle":
        steps=_steps(_azimuths(_upright(geometry),faces,resolution),4*resolution/geometry["radius"])
        if len(steps)>3 and steps[-1]>2.2*np.median(steps[:-1]):steps=steps[:-1]
        even=len(steps)>2 and steps[-1]<=min(WIDEST_STEP,2.2*np.median(steps))
        return np.ones(len(faces),bool),distance,(["arcs_or_straight_sides"]*bool(np.median(steps)>AMBIGUOUS_STEP) if even else None)
    stray=np.zeros(count);np.maximum.at(stray,flat,distance);near=stray<=tolerance
    middle=np.column_stack([np.bincount(flat,data["face_area"]*axis,count) for axis in faces.mean(axis=1).T])/area[:,None]
    facing=np.bincount(flat,data["face_area"]*np.abs(np.einsum("ij,ij->i",data["face_normals"],_surface_normals(geometry,middle)[flat])),count)/area
    if kind=="sphere":
        direction=_surface_normals(geometry,faces.reshape(-1,3));owner=np.repeat(flat,3)
        middle=np.column_stack([np.bincount(owner,axis,count) for axis in direction.T]);middle/=np.maximum(np.linalg.norm(middle,axis=1),1e-300)[:,None]
        turn=np.zeros(count);np.maximum.at(turn,owner,4*np.arcsin(np.minimum(np.linalg.norm(direction-middle[owner],axis=1)/2,1)))
    else:turn,azimuths=_turns(geometry,data)
    # Meshers leave slivers that look any way.
    away=~near&(facing<math.sqrt(.5));away&=area[away].sum()>.02*area.sum()
    good=near|(turn<=(WIDEST_FACET if kind=="sphere" else WIDEST_STEP))&~away
    if not good.any():return good[flat],distance,None
    # One surface's facets turn evenly or stray evenly, whichever its mesher kept.
    good&=near|(turn<=2.2*_median(turn[good],area[good]))|(stray<=5*_median(stray[good],area[good]))
    step=_median(turn[good],area[good]);on=good[flat];coarse=not near[good].all();doubts=[]
    corners=faces[on].reshape(-1,3)
    if len(corners)<6000:corners=corners[np.unique(np.round(corners/resolution),axis=0,return_index=True)[1]]
    if kind=="sphere":
        # The corner where three designed faces meet can be as regular as a few facets.
        circles=_two_circles(corners,resolution) if len(corners)>5 and not (coarse and good.sum()<6) else "crossing"
        if isinstance(circles,str):return on,distance,None
        if circles is not None:
            # One band is as good a cone. It is the sphere's only if it is no wider than its facets.
            around,azimuths=_turns({"origin":geometry["center"],"axis":circles},data);around=around[good];pace=_median(around,area[good])
            width=np.ptp(np.arcsin(np.clip((corners-geometry["center"])@circles/geometry["radius"],-1,1)))
            if angular_interval(azimuths[on])[2]<2.9*pace or coarse and (width>2.2*pace or around.max()>min(WIDEST_STEP,2.2*pace)):return on,distance,None
            doubts.append("small_cap_or_ring_does_not_identify_sphere_uniquely")
    else:
        if angular_interval(azimuths[on])[2]<2.9*step or len(corners)<(7 if kind=="cone" else 6):return on,distance,None
        # Sides this wide are a designed shape's unless they go all around.
        if coarse and step>AMBIGUOUS_STEP and angular_interval(azimuths[on])[2]<2*math.pi-1e-3:return on,distance,None
        # Chamfering a regular polygon leaves its corners on one circle, but wide and narrow sides alternate.
        narrow=_steps(azimuths[on],.05*step)<.8*step
        if coarse and step>math.radians(30) and min(narrow.sum(),(~narrow).sum())>2 and narrow.mean()>1/3:return on,distance,None
    if coarse:doubts.extend(["facets_stray_beyond_tolerance"]+["arcs_or_straight_sides"]*(step>(AMBIGUOUS_FACET if kind=="sphere" else AMBIGUOUS_STEP)))
    return on,distance,doubts


def _doubts(geometry,extent,solver,support):
    result=list(support[2])
    if solver.get("condition_ratio",1)<1e-5:result.append("poor_parameter_identifiability")
    if geometry["kind"] in ("cylinder","circle") and extent["angular_span"]<math.pi/3:result.append(f"radius_and_{'axis' if 'axis' in geometry else 'center'}_weakly_determined_on_short_arc")
    if geometry["kind"]=="sphere":
        span=extent["direction_span_singular_values"]
        if span[-1]<max(span[0],1e-30)*.05:result.append("small_cap_or_ring_does_not_identify_sphere_uniquely")
    return list(dict.fromkeys(result))


def _fit_primitive(family,data,smallest,tolerance,partial):
    """The best fit of a family as (geometry, solver, report, support), acceptable if _explains agrees."""
    # Any two flat faces that meet have a common cylinder, cone and sphere.
    if family in ("cylinder","cone","sphere") and len(data["flat_area"])<3:return None
    center=np.average(data["points"],axis=0,weights=data["weights"]);scale=max(float(np.linalg.norm(np.ptp(data["points"],axis=0))),smallest);found=[];failure=None
    for geometry in _primitive_starts(family,data,center,scale):
        try:geometry,solver=_optimize_primitive(geometry,data,scale)
        except (ValueError,np.linalg.LinAlgError) as error:failure=error;continue
        report=_stats(geometry,data)
        if partial or report["source_vertex_or_fit_sample_maximum"]<=tolerance:found.append((geometry,solver,report))
    if not found and failure:raise failure
    # Rounding decides which of the surfaces through the same corners passes closest. The faces between them tell more.
    level=1.5*max(min((_misfit(item[2]) for item in found),default=0),data["resolution"]);missed=None
    found.sort(key=lambda item:max(_misfit(item[2])-level,0) or -1/(1+item[2].get("triangle_interior_sampled_maximum",0)))
    for item in found:
        item=(*item,_support(item[0],data,tolerance))
        if _explains(item[3],partial):return item
        missed=missed or item
    return missed


def _corners_only(missed,identity):
    names=" or ".join(family for family,_ in missed);away=max(float(support[1].max()) for _,support in missed)
    return diagnostic("CORNERS_ONLY",f"No {names} explains this selection: only the corners of its faces lie on one, by chance. Between them the faces are up to {away:.3g} mm off, or are too few to show a round surface. Select the faces of one surface and fit them again.",evidence_refs=[identity])


def _no_arc(support,identity):
    return diagnostic("CORNERS_ONLY",f"No circle explains this section: only the corners of its curves lie on one, by chance. The straight sides between them are up to {float(support[1].max()):.3g} mm off, or are too few to show an arc. A profile has their outline.",evidence_refs=[identity])


def _explains(support,partial):
    return support[2] is not None and (partial or bool(support[0].all()))


def _profiles_from_sections(evidence,tolerance,allowance,given=None):
    """The first section's outline, once for each reading of it, with the greatest deviation and no differing triangles.

    In a given frame it has the same place, as far as the plane of that frame allows.
    """
    sections=[s for s in evidence.get("sections",[]) if s.get("source") in ("reference","source")]
    section=next((s for s in sections if s.get("curves")),None)
    if section is None or section.get("branches"):return []
    given=given or {**section["plane"],"x_direction":section["frame"]["x_direction"]};points=np.vstack([curve["points"] for curve in section["curves"]])
    away=lambda plane:float(np.abs((points-np.asarray(plane["origin"]))@_unit(plane["normal"])).max());lift=away(given)
    if lift<=away(section["plane"])+tolerance*.01:lift=0.
    if lift>tolerance:raise EvidenceError("CONSTRAINT_CONFLICT",f"the profile is then {lift:.3g} mm from its section, more than the {tolerance:.3g} mm allowed")
    within=lambda limit:math.sqrt(max(limit**2-lift**2,1e-6*limit**2))
    origin=np.asarray(given["origin"]);normal=_unit(given["normal"]);x=_unit(given["x_direction"]);y=np.cross(normal,x)
    outlines=[]
    for curve in section["curves"]:
        p=np.asarray(curve["points"],float);q=np.column_stack(((p-origin)@x,(p-origin)@y));closed=bool(curve.get("closed"))
        if closed and np.linalg.norm(q[0]-q[-1])<1e-10:q=q[:-1]
        if len(q)<2:return []
        outlines.append((q,closed))
    result=[]
    for fitted,error in _fit_outlines(outlines,within(tolerance),within(allowance)):
        # Nesting is an observed planar relationship; loops remain individually
        # addressable and are not silently filled into an arbitrary sketch.
        loops=[{"closed":closed,"segments":segments,"observed":True,"inferred_closing_segment":False,"role":"unclassified_nested_or_disconnected" if i else "outer"}
               for i,((_,closed),segments) in enumerate(zip(outlines,fitted))]
        result.append(({"kind":"profile","origin":origin.tolist(),"normal":normal.tolist(),"x_direction":x.tolist(),"loops":loops},math.hypot(error,lift),[]))
    return result


def _fit_outlines(outlines,tolerance,allowance):
    """Line and arc segments for (points, closed) outlines, with their greatest deviation.

    A coarsely meshed circle and a regular polygon have the same section. When
    its straight segments leave the arcs by more than the allowance, both
    readings are given: straight sides, as the mesh has them, and then arcs.
    """
    result=[]
    for coarse in (True,False):
        fitted=[_fit_polycurve(points,closed,tolerance,allowance,coarse) for points,closed in outlines]
        if not all(fitted):continue
        error=0.
        for (points,closed),segments in zip(outlines,fitted):
            ends=np.vstack((points,points[:1])) if closed else points
            error=max(error,float(_polycurve_distance(np.vstack((ends,(ends[1:]+ends[:-1])/2)),segments).max()))
        result.insert(0,(fitted,error))
        if error<=allowance:break
    return result


def _outline_corners(points,closed,slack):
    """The points where an outline turns.

    A plane also cuts the diagonals of flat walls, and every triangle around a
    vertex that it touches. Those points say nothing about the outline's shape.
    """
    if closed:
        points=np.roll(points,-int(np.argmax(np.sum((points-points.mean(axis=0))**2,axis=1))),axis=0)
        points=np.vstack((points,points[:1]));middle=int(np.argmax(np.sum((points-points[0])**2,axis=1)))
        spans=[(0,middle),(middle,len(points)-1)]
    else:spans=[(0,len(points)-1)]
    kept={index for span in spans for index in span}
    while spans:
        start,end=spans.pop()
        if end-start<2:continue
        distance=_segment_distance(points[start+1:end],points[start],points[end]);worst=int(np.argmax(distance))
        if distance[worst]>slack:
            worst+=start+1;kept.add(worst);spans+=[(start,worst),(worst,end)]
    # A split can fall inside a straight side whose ends are equally far off.
    kept=sorted(kept);corners=[kept[0]]
    for index,following in zip(kept[1:],kept[2:]):
        if _segment_distance(points[corners[-1]:following+1],points[corners[-1]],points[following]).max()>slack:corners.append(index)
    return points[corners+[kept[-1]]]


def _segment_distance(points,start,end):
    edge=end-start;length=float(edge@edge)
    if length<=0:return np.linalg.norm(points-start,axis=1)
    t=np.clip((points-start)@edge/length,0,1);return np.linalg.norm(points-start-t[:,None]*edge,axis=1)


def _round(points):
    """Center and radius of the circle nearest to plane points, or None."""
    middle=points.mean(axis=0);q=points-middle;square=np.sum(q*q,axis=1);(a,b),(_,c)=q.T@q;u,v=square@q;determinant=a*c-b*b
    if determinant<=1e-20*(a+c)**2:return None
    center=np.array([c*u-b*v,a*v-b*u])/(2*determinant);return middle+center,math.sqrt(float(square.mean()+center@center))


def _chords(corners,center,radius):
    """The greatest distance of corners from a circle and of the chords between them, and each chord's turn."""
    q=corners-center;edges=np.diff(corners,axis=0)
    turns=np.arctan2(q[:-1,0]*q[1:,1]-q[:-1,1]*q[1:,0],np.sum(q[:-1]*q[1:],axis=1))
    t=np.clip(-np.sum(q[:-1]*edges,axis=1)/np.maximum(np.sum(edges*edges,axis=1),1e-300),0,1)
    between=np.abs(np.linalg.norm(q[:-1]+t[:,None]*edges,axis=1)-radius)
    return float(np.abs(np.linalg.norm(q,axis=1)-radius).max()),float(between.max()),turns


def _drawn_round(turns,between,allowance,coarse,tangent):
    """Whether chords with these turns are how a mesh draws an arc.

    Corners alone never establish one: those of a square lie on a circle, and so
    do those of a round part with a flat. Within the allowance an arc and its
    chords are the same. A coarser mesh still draws an arc with equal chords, and
    one that rounds a corner starts and ends tangent to its neighbors.
    """
    turns=np.abs(turns);widest=float(turns.max())
    if widest>ROUND_TURN:return False
    if between<=allowance:return tangent or len(turns)>=3
    return coarse and (tangent or len(turns)>=4) and widest<=1.25*float(np.median(turns))


def _fit_polycurve(points,closed,tolerance,allowance,coarse):
    slack=tolerance*.01;reach=tolerance-slack;corners=_outline_corners(np.asarray(points,float),closed,slack)
    if closed:
        if len(corners)<4:return None
        circle=_round(corners[:-1])
        if circle:
            center,radius=circle;away,between,turns=_chords(corners,center,radius)
            once=abs(abs(float(turns.sum()))-2*math.pi)<1e-6 and (np.all(turns>0) or np.all(turns<0))
            if once and away<=reach and _drawn_round(turns,between,allowance,coarse,False):return [{"kind":"circle","center":center.tolist(),"radius":radius}]
        # An outline that starts inside an arc divides it. Start after the longest side.
        corners=_started_at(corners,int(np.argmax(np.sum(np.diff(corners,axis=0)**2,axis=1)))+1)
    found=_fewest_segments(corners,closed,reach,allowance,coarse)
    arc=next((segment for segment in found[1] if segment["kind"]=="arc"),None) if closed and found else None
    if arc:
        # That side may be a chord too, but one end of this arc is a true end.
        joint=arc["end"] if arc is not found[1][-1] else arc["start"]
        again=_fewest_segments(_started_at(corners,int(np.flatnonzero(np.all(corners==joint,axis=1))[0])),closed,reach,allowance,coarse)
        if again and again[0]<found[0]:found=again
    # Long chains of tiny straight chords are not a smooth profile fallback.
    if not found or len(found[1])>12 and all(segment["kind"]=="line" for segment in found[1]):return None
    return found[1]


def _started_at(corners,index):
    return np.vstack((corners[index:-1],corners[:index+1]))


def _fewest_segments(corners,closed,reach,allowance,coarse):
    """The cheapest chain of lines and arcs through some of the corners, all others being within reach."""
    last=len(corners)-1;edges=np.diff(corners,axis=0);before=np.roll(edges,1,axis=0)
    turn=np.arctan2(before[:,0]*edges[:,1]-before[:,1]*edges[:,0],np.sum(before*edges,axis=1))
    turn=np.append(turn,turn[0]);joins=np.ones(last+1,bool)
    if last>=128:
        # An outline bends evenly except where one segment meets the next.
        lengths=np.linalg.norm(edges,axis=1);bend=2*turn[:-1]/(lengths+np.roll(lengths,1));change=np.abs(np.roll(bend,-1)-np.roll(bend,1))
        joins[:]=False;joins[np.argsort(-change,kind="stable")[:64]]=True;joins[np.linspace(0,last,64,dtype=int)]=True
    best={0:(0.,[])}
    for start in range(last):
        if start not in best or len(best[start][1])>=24:continue
        score,chain=best[start];ahead=corners[start+1:]-corners[start];far=np.linalg.norm(ahead,axis=1)
        def offer(end,cost,error,segment):
            total=score+cost+.1*error/reach
            if end not in best or total<best[end][0]:best[end]=(total,chain+[segment])
        # Lines from here within reach of every corner passed lie in one shrinking sector.
        outside=far>reach;angles=np.arctan2(ahead[:,1],ahead[:,0]);base=angles[int(np.argmax(outside))]
        angles=np.remainder(angles-base+math.pi,2*math.pi)-math.pi;half=np.where(outside,np.arcsin(np.minimum(reach/np.maximum(far,1e-300),1)),4.)
        closing=np.maximum.accumulate(angles-half)>np.minimum.accumulate(angles+half)
        for end in (start+1+np.flatnonzero(joins[start+1:]&~closing)).tolist():
            error=float(_segment_distance(corners[start:end+1],corners[start],corners[end]).max())
            if error<=reach and far[end-start-1]>0:offer(end,2,error,{"kind":"line","start":corners[start].tolist(),"end":corners[end].tolist()})
        for end in range(start+2,last+1):
            if not joins[end] or far[end-start-1]<=.01*reach:continue
            span=corners[start:end+1];circle=_round(span)
            if circle is None:continue
            center,radius=circle;away,_,turns=_chords(span,center,radius)
            # No circle comes near a longer span when none comes near this one.
            if away>10*reach:break
            angle=float(turns.sum())/2;side=math.copysign(1,angle)
            if np.any(side*turns<=0) or abs(angle)>=math.pi:continue
            first=(span[0]-center)*radius/np.linalg.norm(span[0]-center)
            mid=center+[first[0]*math.cos(angle)-first[1]*math.sin(angle),first[0]*math.sin(angle)+first[1]*math.cos(angle)]
            # The arc that is built passes through these three points.
            circle=_round(np.array([span[0],mid,span[-1]]))
            if circle is None:continue
            away,between,turns=_chords(span,*circle);half=np.abs(turns[[0,-1]])/2
            tangent=(closed or start>0 and end<last) and bool(np.all(np.abs(side*turn[[start,end]]-half)<=half/2))
            if away<=reach and _drawn_round(turns,between,allowance,coarse,tangent):
                offer(end,3,min(max(away,between),reach),{"kind":"arc","start":span[0].tolist(),"mid":mid.tolist(),"end":span[-1].tolist()})
    return best.get(last)


def _polycurve_distance(points,segments):
    result=np.full(len(points),np.inf)
    for segment in segments:
        if segment["kind"]=="circle":
            result=np.minimum(result,np.abs(np.linalg.norm(points-segment["center"],axis=1)-segment["radius"]));continue
        a,b=np.asarray(segment["start"]),np.asarray(segment["end"])
        if segment["kind"]=="line":distance=_segment_distance(points,a,b)
        else:
            mid=np.asarray(segment["mid"]);circle=_round(np.asarray([a,mid,b]))
            if circle is None:continue
            center,radius=circle;angles=np.unwrap(np.arctan2(np.asarray([a,mid,b])[:,1]-center[1],np.asarray([a,mid,b])[:,0]-center[0]))
            theta=np.arctan2(points[:,1]-center[1],points[:,0]-center[0]);theta+=np.round(((angles[0]+angles[-1])/2-theta)/(2*math.pi))*2*math.pi
            inside=(theta>=min(angles[0],angles[-1]))&(theta<=max(angles[0],angles[-1]))
            distance=np.where(inside,np.abs(np.linalg.norm(points-center,axis=1)-radius),np.minimum(np.linalg.norm(points-a,axis=1),np.linalg.norm(points-b,axis=1)))
        result=np.minimum(result,distance)
    return result


def _leaving(segments,outlines,tolerance):
    """Points of the (points, closed) outlines that segments were fitted to, how far a surface may stay away from each, and a function.

    For other points, that function gives the distance from the segments and whether it is more than the tolerance,
    and on an arc also more than the depth of the outlines' own chords.
    """
    loops=[_outline_corners(loop,closed,tolerance*.01) for loop,closed in outlines]
    points=np.vstack([np.vstack((loop,(loop[1:]+loop[:-1])/2)) for loop in loops]);distances=np.array([_polycurve_distance(points,[segment]) for segment in segments]);nearest=distances.argmin(axis=0)
    limits=[max(tolerance,float(distance[nearest==i].max(initial=0))+tolerance*.01) for i,distance in enumerate(distances)]
    def away(points):
        # Meshes repeat the same few places of a profile many times.
        places,index=np.unique(np.round(points/(tolerance*1e-3)).astype(np.int64),axis=0,return_index=True,return_inverse=True)[1:];points=points[places]
        distance=np.full(len(points),np.inf);outside=np.ones(len(points),bool)
        for segment,limit in zip(segments,limits):
            d=_polycurve_distance(points,[segment]);distance=np.minimum(distance,d);outside&=d>limit
        index=index.reshape(-1);return distance[index],outside[index]
    return points,np.where(distances<=np.asarray(limits)[:,None],np.asarray(limits)[:,None],tolerance).max(axis=0),away


def _turned(points,axis):
    """Radius and height of points about an axis through the origin, and the directions that they lie in."""
    height=points@axis;outward=points-height[...,None]*axis;radius=np.linalg.norm(outward,axis=-1)
    return np.stack((radius,height),axis=-1),outward/np.maximum(radius,1e-300)[...,None]


def _turning_axes(middles,normals,areas,size):
    """Up to three axes that surface normals point at, best first, as (center, direction). Middles are relative to the surface's own."""
    moments=np.cross(middles,normals);weighted=normals*areas[:,None]
    # A normal at p meets the axis (c, a) when a.(p x n) + n.(c x a) is zero. First take c x a as unknown.
    mixed=moments.T@weighted;square=moments.T@(moments*areas[:,None])-mixed@np.linalg.pinv(normals.T@weighted,rcond=1e-9,hermitian=True)@mixed.T
    starts=np.vstack([np.linalg.eigh(matrix)[1].T for matrix in (square,normals.T@weighted,middles.T@(middles*areas[:,None]))]+[np.eye(3)]);found=[]
    for axis in starts:
        center=np.zeros(3);scale=.01
        for _ in range(8):
            x,y,axis=_frame(axis);arms=np.cross(middles-center,normals)/size;residual=arms@axis;weights=areas/(1+(residual/scale)**2);turned=np.cross(axis,normals)
            columns=np.column_stack((turned@x,turned@y,arms@x,arms@y));step=np.linalg.pinv(columns.T@(columns*weights[:,None]),rcond=3e-4,hermitian=True)@-(columns.T@(weights*residual))
            center=center+size*(step[0]*x+step[1]*y);axis=_unit(axis+step[2]*x+step[3]*y)
            if np.linalg.norm(step)<1e-7:break
        residual=np.cross(middles-center,normals)@axis/size;score=float(areas@(residual**2/(residual**2+scale**2)))
        same=next((item for item in found if np.linalg.norm(np.cross(axis,item[2]))<1e-3 and np.linalg.norm(np.cross(center-item[1],axis))<1e-3*size),None)
        if same:same[3]+=1
        else:found.append([score,center,axis,1])
    # Any line through its center is an axis of a sphere. Several starts agree on the one that a mesh of it has.
    found.sort(key=lambda item:item[0]/item[3]);limit=10*found[0][0]/found[0][3]
    return [(center,axis) for score,center,axis,count in found[:3] if score/count<=limit]


def _meridian(analysis,selection,ids,faces,center,axis,radial,eps):
    """The outlines of a turned surface in the half plane that starts at the axis, as (radius and height, closed, closed along the axis).

    A chord between two corners of the mesh stands for the arc between them, so
    a point on it has the radius that the arc has there. Parts of the outline that
    end on the axis are joined along it wherever that runs through the solid.
    """
    from mesh_inspect import _source_sections
    # Just beside the axis, the plane meets no corner of the mesh that lies on it.
    normal=np.cross(radial,axis);height=(faces-center)@normal;near=ids[(height.min(axis=1)<=eps)&(height.max(axis=1)>=-eps)]
    section=_source_sections(analysis,{tid:selection[tid] for tid in np.unique(near).tolist()},{"origin":(center+normal*eps*.05).tolist(),"normal":normal.tolist()})
    if section["branches"] or section["coplanar_regions"]:return []
    outlines=[];runs=[]
    for curve in section["curves"]:
        points=np.asarray(curve["points"])-center;used=curve["source_segments"];count=len(points)-1
        if len(used)!=count:return []
        corners=analysis["faces"][[segment["triangle_id"] for segment in used]]-center;ends=np.asarray([segment["barycentric_endpoints"] for segment in used])
        places=ends@corners;drawn=ends@_turned(corners,axis)[0];pick=np.arange(count);first=np.linalg.norm(places-points[:-1,None],axis=2).argmin(axis=1)
        flat=np.vstack((drawn[pick,first],drawn[-1:,1-first[-1]]));side=points@radial;level=points@axis
        if curve["closed"]:
            start=int(side[:-1].argmin())
            if side[start]>eps:outlines.append((flat[:-1],True,False));continue
            flat,side,level=(np.concatenate((value[start:-1],value[:start+1])) for value in (flat,side,level))
        # Points beside the axis are on it, the nearest of them in a row. None stands for the far side.
        items=[];nearest=math.inf
        for i in range(len(side)):
            if i and side[i]*side[i-1]<0 and min(abs(side[i]),abs(side[i-1]))>eps:
                t=side[i-1]/(side[i-1]-side[i]);items.append((0.,float(level[i-1]+t*(level[i]-level[i-1]))))
            if abs(side[i])>eps:items.append(tuple(flat[i].tolist()) if side[i]>0 else None);nearest=math.inf
            elif abs(side[i])<nearest:items[len(items)-(nearest<math.inf):]=[(0.,float(level[i]))];nearest=abs(side[i])
        run=[]
        for item in items+[None]:
            if item and item[0]>0:run.append(item);continue
            if run and run[-1][0]>0:
                run+=[item]*(item is not None);(runs if curve["closed"] else outlines).append(run if curve["closed"] else (np.asarray(run),False,False))
            run=[item] if item else []
    # Along the axis, the surface enters and leaves the solid in turn.
    ends=sorted((run[end][1],index,end) for index,run in enumerate(runs) for end in (0,-1));partner={}
    for a,b in zip(ends[::2],ends[1::2]):partner[a[1:]]=b[1:];partner[b[1:]]=a[1:]
    remaining=set(range(len(runs)))
    while remaining:
        index,end=min(remaining),0;loop=[]
        while index in remaining:
            remaining.remove(index);loop+=runs[index] if end==0 else runs[index][::-1];index,end=partner[(index,-1 if end==0 else 0)]
        outlines.append((np.asarray(loop),True,True))
    return [outline for outline in outlines if len(outline[0])>1]


def _settled_axis(meridian,faces,normals,areas,center,axis,tolerance):
    """Move an axis until the corners of triangles, given in random order, keep to one meridian outline all around it."""
    for _ in range(5):
        x,y,axis=_frame(axis);radial=x*math.cos(.4)+y*math.sin(.4);loops=meridian(center,axis,radial)
        if not loops:break
        start=np.vstack([loop[:len(loop) if closed else -1] for loop,closed,_ in loops]);end=np.vstack([np.roll(loop,-1,axis=0)[:len(loop) if closed else -1] for loop,closed,_ in loops])
        edge=end-start;length=np.linalg.norm(edge,axis=1);keep=(length>tolerance*1e-6)&(np.maximum(start[:,0],end[:,0])>0);start,edge,length=start[keep],edge[keep],length[keep]
        across=np.column_stack((-edge[:,1],edge[:,0]))/length[:,None];count=max(200,2**20//len(start));some=faces[:count]-center
        flat,outward=_turned(some,axis);middle=_turned(some.mean(axis=1),axis)[1];facing=np.column_stack((np.sum(normals[:count]*middle,axis=1),normals[:count]@axis))
        flat=flat.reshape(-1,2);outward=outward.reshape(-1,3);weights=np.repeat(areas[:count],3);away=flat[:,None]-start;along=np.clip(np.sum(away*edge,axis=2)/length**2,0,1)
        distance=np.linalg.norm(away-along[:,:,None]*edge,axis=2);distance[np.repeat(np.abs(facing@across.T)<.9,3,axis=0)]=np.inf;nearest=distance.argmin(axis=1)
        good=np.isfinite(distance[np.arange(len(flat)),nearest]);nearest=nearest[good];flat=flat[good];outward=outward[good];weights=weights[good]
        if len(flat)<8:break
        n=across[nearest];residual=np.sum(n*(flat-start[nearest]),axis=1);lean=(n[:,1]*flat[:,0]-n[:,0]*flat[:,1])[:,None]
        # The outline has the axis's own error at its azimuth: a shift and a lean of the profile.
        columns=np.column_stack((-n[:,:1]*outward@np.column_stack((x,y)),lean*outward@np.column_stack((x,y)),n,n[:,0]*flat[:,1],n[:,1]*flat[:,0]))
        scale=max(3*float(np.median(np.abs(residual))),tolerance*.1);root=np.sqrt(weights/(1+(residual/scale)**2))[:,None];sizes=np.maximum(np.linalg.norm(columns*root,axis=0),1e-300)
        step=(np.linalg.lstsq(columns*root/sizes,-residual*root[:,0],rcond=1e-6)[0]/sizes)[:4];center=center+step[0]*x+step[1]*y;axis=_unit(axis+step[2]*x+step[3]*y)
        if np.linalg.norm(step[:2])+np.linalg.norm(step[2:])*np.abs(flat).max()<tolerance*1e-4:break
    return center,axis


def _trued(loops,slack):
    """Fitted loops of (radius, height) whose lines are exactly level or parallel to the axis, and arcs centered on it, where they are within slack of that.

    The kernel turns anything else into a cone or a torus that is almost a plane, a cylinder or a ball, and often into an invalid solid.
    """
    result=[]
    for loop in copy.deepcopy(loops):
        result.append(loop)
        if loop[0]["kind"]=="circle":continue
        joints=[segment["start"] for segment in loop]+[loop[-1]["end"]]*(loop[-1]["end"]!=loop[0]["start"]);ends=[(i,(i+1)%len(joints)) for i in range(len(loop))]
        for k in (0,1):
            groups=[{i} for i in range(len(joints))]
            for segment,(i,j) in zip(loop,ends):
                a,b=joints[i],joints[j]
                if segment["kind"]=="line" and abs(a[k]-b[k])<=slack and abs(a[k]-b[k])<abs(a[1-k]-b[1-k]):
                    for member in (both:=groups[i]|groups[j]):groups[member]=both
            values=[[joints[i][k] for i in group] for group in groups]
            for joint,value in zip(joints,values):joint[k]=0. if k==0 and 0 in value else sum(value)/len(value)
        for segment,(i,j) in zip(loop,ends):
            a,b=(np.asarray(joints[k]) for k in (i,j));segment["start"],segment["end"]=a.tolist(),b.tolist()
            circle=_round(np.array([a,segment["mid"],b])) if segment["kind"]=="arc" else None
            if circle is None or abs(circle[0][0])>slack or a[1]==b[1]:continue
            center=np.array([0.,float(b@b-a@a)/(2*(b[1]-a[1]))]);toward=np.asarray(segment["mid"])-center;mid=center+toward*np.linalg.norm(a-center)/np.linalg.norm(toward)
            if np.linalg.norm(mid-segment["mid"])<=slack:segment["mid"]=mid.tolist()
    return result


def _angles_covered(faces,axis,x,y,eps):
    """The angles about the axis that triangles span, merged and in order."""
    flat,_=_turned(faces,axis);angle=np.mod(np.arctan2(faces@y,faces@x),2*math.pi);on=flat[:,:,0]<=eps;usable=(~on).sum(axis=1)>=2
    angle=angle[usable];on=on[usable];angle=np.sort(np.where(on,np.take_along_axis(angle,np.argmin(on,axis=1)[:,None],axis=1),angle),axis=1)
    gaps=np.diff(np.column_stack((angle,angle[:,0]+2*math.pi)),axis=1);cut=gaps.argmax(axis=1);rows=np.arange(len(angle));start=angle[rows,(cut+1)%3];end=start+2*math.pi-gaps[rows,cut]
    over=end>2*math.pi;spans=np.vstack((np.column_stack((start,np.minimum(end,2*math.pi))),np.column_stack((np.zeros(over.sum()),end[over]-2*math.pi))));spans=spans[np.argsort(spans[:,0])];merged=[]
    if len(spans):
        reach=np.maximum.accumulate(spans[:,1]);breaks=np.flatnonzero(spans[1:,0]>reach[:-1]+1e-9)
        merged=[[float(spans[a,0]),float(reach[b])] for a,b in zip([0,*(breaks+1)],[*breaks,len(spans)-1])]
    return merged


def _revolution(context,evidence,tolerance,allowance,partial,given=None):
    """Readings of the selected surface as one that is turned about an axis, the best or a given one, each with the depth of coarse chords; and what leaves it."""
    analysis=_analysis(context);selection=_selection(evidence,context,None);ids,faces,whole=_selected_triangles(analysis,selection)
    across=np.cross(faces[:,1]-faces[:,0],faces[:,2]-faces[:,0]);areas=np.linalg.norm(across,axis=1)/2;chosen=np.flatnonzero(areas>1e-12*areas.max(initial=0))
    if len(chosen)<4:return [],None
    middle=areas@faces.mean(axis=1)/areas.sum();size=float(np.linalg.norm(np.ptp(faces.reshape(-1,3),axis=0)));eps=tolerance*.01;best=None;about="About this axis" if given else "About the best axis found"
    chosen=np.random.default_rng(0).permutation(chosen)[:5000]
    some=faces[chosen];normals=across[chosen]/(2*areas[chosen,None]);weights=areas[chosen]/areas[chosen].sum()
    meridian=lambda center,axis,radial:_meridian(analysis,selection,ids,faces,center,axis,radial,eps)
    for center,axis in [(np.asarray(given["origin"],float),_unit(given["axis"]))] if given else _turning_axes(some.mean(axis=1)-middle,normals,weights,size):
        if not given:
            center,axis=_settled_axis(meridian,some,normals,weights,center+middle,axis,tolerance)
            axis=_canonical(_unit(np.where(np.abs(axis)*size<eps*.1,0,axis)));center=center+axis*((middle-center)@axis)
        x,y,_=_frame(axis)
        covered=_angles_covered(faces-center,axis,x,y,eps)
        if not covered:continue
        spans=np.array(covered);widths=np.cumsum(spans[:,1]-spans[:,0]);sections=[]
        for share in (.117,.454,.783):
            i=int(np.searchsorted(widths,share*widths[-1]));angle=spans[i,1]-(widths[i]-share*widths[-1]);radial=x*math.cos(angle)+y*math.sin(angle)
            outlines=meridian(center,axis,radial)
            if outlines:sections.append((radial,outlines))
        if len(sections)<2:continue
        near=_turned(some[:1000]-center,axis)[0].reshape(-1,2)
        for radial,outlines in sections:
            # A few triangles show whether this outline can be that of most of the surface.
            off=(_outline_distance(near,[loop for loop,_,_ in outlines]).reshape(-1,3)>2*tolerance).any(axis=1);agreed=[]
            if weights[:1000]@off>.6*weights[:1000].sum():continue
            for fitted,error in _fit_outlines([(loop,closed) for loop,closed,_ in outlines],tolerance,allowance):
                fitted=_trued(fitted,tolerance*.1);segments=[segment for loop in fitted for segment in loop];others=[other for _,other in sections if other is not outlines]
                reach,depth,wrong,distance,flush,apart=_turned_deviation(segments,outlines,others,faces-center,whole,axis,tolerance,allowance)
                share=float(areas[wrong].sum()/areas.sum());mismatch=None
                if share:mismatch=f"{about}, {int(wrong.sum())} triangles with {share:.2%} of the area leave the turned outline by up to {float(distance[wrong].max()):.3g} mm, more than the {tolerance:.3g} mm allowed."+" Their corners lie on it: this is a flat, or a coarse part of the mesh."*bool(flush[wrong].all())
                elif apart:mismatch=f"{about}, the outline at one angle is up to {apart:.3g} mm from the outline at another, more than the {tolerance:.3g} mm allowed."
                loops=[{"closed":closed,"segments":loop,"observed":True,"role":"unclassified","inferred_axis_closure":inferred} for (_,closed,inferred),loop in zip(outlines,fitted)]
                plane=_unit(given["x_direction"]) if given else radial
                geometry={"kind":"revolution","origin":center.tolist(),"axis":axis.tolist(),"x_direction":plane.tolist(),
                          "profile":{"kind":"profile","origin":center.tolist(),"normal":np.cross(plane,axis).tolist(),"x_direction":plane.tolist(),"loops":loops},"observed_angle_intervals":covered}
                differing=[{"triangle_id":int(tid),"distance":float(value),"category":"revolution_surface_check"} for tid,value in zip(ids[wrong],distance[wrong])]
                reading=((geometry,max(error,reach),differing),max(depth,error if error>allowance else 0.))
                if not mismatch:agreed.append(reading)
                elif best is None or (share,apart)<best[0]:best=(share,apart),reading,mismatch
            if agreed:return agreed,None
    # An axis that most of the surface does not turn about says nothing.
    if not best or best[0][0]>.5:return [],"Most of the surface does not turn about this axis." if given else None
    if given:return [best[1]] if partial else [],best[2]
    return [best[1]] if partial else [],best[2]+" Fit a selection of turned surfaces only. fit_policy allow_partial accepts the revolution and lists the triangles that differ."


def _turned_deviation(segments,outlines,others,faces,whole,axis,tolerance,allowance):
    """How far a surface leaves a turned profile.

    Gives the greatest distance, the depth of coarse chords, which triangles are not part of the turned surface,
    the distance of each, whether its corners are on that surface, and how far other outlines are off.
    """
    drawn=lambda outlines:[np.vstack((loop,loop[:1])) if closed else loop for loop,closed,_ in outlines]
    points,allowed,away=_leaving(segments,[(loop,closed) for loop,closed,_ in outlines],tolerance);flat,outward=_turned(faces,axis);following=np.roll(flat,-1,axis=1);depth=apart=0.
    corners,_=away(flat.reshape(-1,2));corners=corners.reshape(-1,3);halves=(flat+following)/2;actual,_=_turned((faces+np.roll(faces,-1,axis=1))/2,axis)
    sides,outside=(value.reshape(-1,3) for value in away(actual.reshape(-1,2)));outside&=sides>allowance;bent=away(halves.reshape(-1,2))[1].reshape(-1,3)
    # A side runs below the turned surface by the depth of a chord. A deeper one than allowed must be like the other chords there.
    deep=outside&~bent
    if deep.any():
        from scipy.spatial import cKDTree
        turn=np.arccos(np.clip(np.sum(outward*np.roll(outward,-1,axis=1),axis=2),-1,1));ring=(np.abs(flat-following).max(axis=2)<=tolerance)&(flat[:,:,0]>tolerance)&(turn>1e-6)
        if ring.sum()>=4:
            usual=np.median(turn[ring][cKDTree(halves[ring]).query(halves[deep],k=min(12,int(ring.sum())))[1]],axis=1);even=turn[deep]<=np.minimum(ROUND_TURN,1.25*usual)
            depth=float(sides[deep][even].max(initial=0));outside[deep]=~even
    wrong=(corners>np.where(whole,tolerance,allowance)[:,None])|outside;distance=np.maximum(corners,sides).max(axis=1);reach=float(distance.max())
    for other in others:
        other_points=np.vstack(drawn(other));far,out=away(other_points);reach=max(reach,float(far.max()));apart=max(apart,float(far[out].max(initial=0)))
        # Outlines of a part of the surface can end at different places.
        if all(closed for _,closed,_ in outlines+other):missing=_outline_distance(points,drawn(other));apart=max(apart,float(missing[missing>allowed].max(initial=0)))
    return reach,depth,wrong.any(axis=1),distance,(corners<=tolerance).all(axis=1),apart


def _straight_chords(depth,family,allowance,identity):
    return diagnostic("ARCS_OR_STRAIGHT_SIDES",f"The mesh runs straight up to {depth:.3g} mm from the arcs of a returned {family}, more than the {allowance:.3g} mm allowed. A coarsely meshed round shape and one with straight sides look the same. "
                      "Use the arcs only where the design is known to be round; no part made with them can agree with this mesh.",evidence_refs=[identity])


def _generated_candidates(family,evidence,tolerance,context,partial,given=None):
    """Each reading of the evidence as this family: its geometry, greatest deviation, ambiguities and differing triangles; and diagnostics.

    Given a geometry, its frame, axis or direction is kept, and everything else read from the mesh.
    """
    allowance=max(tolerance,float(context.get("max_deviation",0)))
    if family=="revolution":found,mismatch=_revolution(context,evidence,tolerance,allowance,partial,given)
    else:found=[(reading,reading[1] if reading[1]>allowance else 0.) for reading in _profiles_from_sections(evidence,tolerance,allowance,given if family=="profile" else None)]
    notes=[];deepest=max((depth for _,depth in found),default=0)
    if deepest:notes=[_straight_chords(deepest,family,allowance,evidence.get("id"))]
    if family=="extrusion":
        checked=[(*_extrusion(context,evidence,geometry,error,tolerance,given and given["direction"]),depth) for (geometry,error,_),depth in found]
        found=[(reading,depth) for reading,mismatch,depth in checked if reading and (partial or not mismatch)]
        mismatch=next((text for _,text,_ in checked if text),None) if partial or not found else None
    if family!="profile" and mismatch:notes.append(diagnostic("NOT_ONE_"+family.upper(),mismatch,evidence_refs=[evidence.get("id")]))
    return [(geometry,error,["unobserved_extents"]+["arcs_or_straight_sides"]*(depth>0),differing) for (geometry,error,differing),depth in found],notes


def _generated_report(reading):
    """What a member says of one reading."""
    geometry,error,ambiguity,differing=reading
    return {"geometry":geometry,"fit_report":{"sampled_maximum":error,"guarantee":"sampled_section_fit"},"conditioning_report":{"ambiguous_parameters":ambiguity},"unresolved_evidence":differing}


def _outline_distance(points,outlines):
    """Distance from plane points to the nearest straight segment of closed outlines."""
    start=np.vstack(outlines);edge=np.vstack([np.roll(outline,-1,axis=0) for outline in outlines])-start;length=np.maximum(np.sum(edge*edge,axis=1),1e-300);result=[]
    for part in np.array_split(points,max(1,len(points)*len(start)//2**20)):
        away=part[:,None]-start;t=np.clip(np.sum(away*edge,axis=2)/length,0,1);result.append(np.linalg.norm(away-t[:,:,None]*edge,axis=2).min(axis=1))
    return np.concatenate(result)


def _extrusion(context,evidence,geometry,error,tolerance,given=None):
    """The profile extruded through all sections, its greatest deviation and the triangles that leave it; and what is wrong with it.

    It runs along the normal of the profile, or along a given direction, which can be the opposite one or lean.
    """
    sections=[s for s in evidence.get("sections",[]) if s.get("source") in ("reference","source") and s.get("curves")]
    if len(sections)<2 or any(not loop["closed"] for loop in geometry["loops"]):return None,None
    normal=_unit(geometry["normal"]);origin=np.asarray(geometry["origin"]);x=_unit(geometry["x_direction"]);frame=np.column_stack((x,np.cross(normal,x)))
    if any(abs(float(_unit(s["plane"]["normal"])@normal))<1-1e-7 or len(s["curves"])!=len(geometry["loops"]) or not all(curve["closed"] for curve in s["curves"]) for s in sections):
        return None,"The sections are not parallel, or have different numbers of closed outlines. An extrusion has the same outlines at every height."
    levels=np.array([float((np.asarray(s["plane"]["origin"])-origin)@normal) for s in sections]);low,high=float(levels.min()),float(levels.max())
    if high-low<=tolerance:return None,None
    direction,along,lean=normal,1.,np.zeros(2)
    if given:
        direction=_unit(given);along=float(direction@normal)
        if abs(along)<1e-9:return None,"This direction runs along the sections, not through them."
        lean=direction@frame/along
    # Points are compared where the direction meets the plane of the profile.
    flattened=lambda points:(points-origin)@frame-((points-origin)@normal)[...,None]*lean
    outlines=[[flattened(np.asarray(curve["points"],float)) for curve in s["curves"]] for s in sections]
    between=lambda loops:np.vstack([np.vstack((loop,(loop+np.roll(loop,-1,axis=0))/2)) for loop in loops])
    segments=[segment for loop in geometry["loops"] for segment in loop["segments"]]
    # Corners stay within the tolerance. Between them the surface may leave an arc by as much as the first section's chords do.
    first,allowed,away=_leaving(segments,[(loop,True) for loop in outlines[0]],tolerance);worst=slope=0.;mismatch=None
    for level,loops in zip(levels[1:],outlines[1:]):
        distance,outside=away(between(loops));missing=_outline_distance(first,loops);error=max(error,float(distance.max()))
        corners=away(np.vstack([_outline_corners(loop,True,tolerance*.01) for loop in loops]))[0];worst=max([worst,*distance[outside],*missing[missing>allowed],*corners[corners>tolerance]])
        if level!=levels[0]:slope=max(slope,float(max(_outline_distance(between(loops),outlines[0]).max(),missing.max())/abs(level-levels[0])))
    if worst:mismatch=f"The outline at one section is up to {worst:.3g} mm from the outline at another, more than the {tolerance:.3g} mm allowed."
    # Equal outlines say nothing about what lies between them.
    ids,faces,whole=_selected_triangles(_analysis(context),_selection(evidence,context,None));height=(faces-origin)@normal;flat=flattened(faces);differing={}
    def check(chosen,limit=None):
        """Note the chosen triangles that leave the profile at a corner, a side or the middle."""
        corners=flat[chosen];points=np.concatenate((corners,(corners+np.roll(corners,-1,axis=1))/2,corners.mean(axis=1,keepdims=True)),axis=1)
        distance,outside=(value.reshape(points.shape[:2]) for value in away(points.reshape(-1,2)))
        outside[:,:3]|=(distance[:,:3]>tolerance)&whole[chosen][:,None]
        if limit is not None:outside&=distance<=limit[:,None]
        for tid,far in zip(ids[chosen],np.where(outside,distance,0).max(axis=1)):
            if far:differing[int(tid)]=max(differing.get(int(tid),0.),float(far))
        return float(np.where(outside,distance,0).max(initial=0)),float(distance.max(initial=0))
    rounding=1e-9*(high-low);inside=(height.max(axis=1)>low+rounding)&(height.min(axis=1)<high-rounding)
    far,reach=check(inside);error=max(error,reach)
    if far and not mismatch:mismatch=f"Between the sections the surface leaves their common outline by up to {far:.3g} mm, more than the {tolerance:.3g} mm allowed."
    # Close sections of a leaning wall agree with each other. See whether the walls beyond them go on leaning alike.
    across=np.cross(faces[:,1]-faces[:,0],faces[:,2]-faces[:,0]);before=dict(differing)
    beyond=~inside&(np.abs(across@normal)<.71*np.linalg.norm(across,axis=1));far,_=check(beyond,2*slope*np.abs(height[beyond]-levels[0]).max(axis=1,initial=0))
    if far<=2*reach:differing=before
    elif not mismatch:mismatch=f"The outline changes a little between these close sections, and the walls beyond them go on to leave it by {far:.3g} mm, more than the {tolerance:.3g} mm allowed."
    if mismatch and given:mismatch="Along this direction, "+mismatch[0].lower()+mismatch[1:]
    elif mismatch:mismatch+=" Take the sections from one straight part. fit_policy allow_partial accepts the extrusion and lists the triangles that differ."
    unresolved=[{"triangle_id":tid,"distance":distance,"category":"extrusion_wall_check"} for tid,distance in sorted(differing.items())]
    return ({"kind":"extrusion","profile":geometry,"direction":direction.tolist(),"observed_interval":sorted((low/along+0.,high/along+0.))},error,unresolved),mismatch


def _selected_triangles(analysis,selection):
    """Corners of the selected triangles and of the pieces of clipped ones, with their source triangle IDs and whether they are whole."""
    whole=[];ids=[];pieces=[]
    for tid,parts in selection.items():
        for part in parts:
            if len(part)==3 and np.array_equal(part,np.eye(3)):whole.append(tid);continue
            corners=np.asarray(part,float)@analysis["faces"][tid]
            for i in range(1,len(corners)-1):ids.append(tid);pieces.append(corners[[0,i,i+1]])
    return np.array(whole+ids,int),np.concatenate((analysis["faces"][np.array(whole,int)],np.reshape(pieces,(-1,3,3)))),np.arange(len(whole)+len(ids))<len(whole)


def _references(constraint):
    """The members or evidence records a constraint names; None is the only one there is."""
    if constraint["kind"]=="fixed":return [constraint.get("member",constraint.get("target",constraint.get("evidence_ref")))]
    return constraint.get("members",constraint.get("evidence_refs",constraint.get("entities")))


def _check_constraints(constraints,several,fixable):
    """Refuse the records that make no sense for any fit."""
    for index,raw in enumerate(constraints,1):
        def refuse(problem,code="INVALID_CONSTRAINT"):raise EvidenceError(code,f"Constraint {index}: {problem}")
        if not isinstance(raw,dict) or raw.get("strength","hard") not in ("hard","soft"):refuse("the record needs a kind, and hard or soft strength")
        weight=raw.get("weight",1);kind=raw.get("kind")
        if not isinstance(weight,(int,float)) or not math.isfinite(weight) or weight<0:refuse("a weight must be finite and not negative")
        if kind=="fixed":
            parameter=raw.get("parameter")
            if not isinstance(parameter,str) or parameter not in fixable:refuse(f"parameter {parameter!r} is none of {', '.join(fixable)}")
            try:value=np.asarray(raw.get("value"),float)
            except (TypeError,ValueError):value=np.asarray(math.nan)
            if value.shape!=fixable[parameter] or not np.isfinite(value).all():refuse(f"{parameter} needs {'a finite number' if fixable[parameter]==() else 'finite coordinates, as many as the fit has'}")
            if parameter in DIRECTIONS and np.linalg.norm(value)<1e-12:refuse(f"{parameter} needs a length")
            if parameter=="radius" and value<=0:refuse("a radius must remain positive","CONSTRAINT_CONFLICT")
            if parameter=="half_angle" and not 0<=value<math.pi/2:refuse("a cone half-angle must be in [0, pi/2)","CONSTRAINT_CONFLICT")
            name=_references(raw)[0]
            if name is None and several or name is not None and not isinstance(name,str):refuse("it must name the member or evidence record it fixes")
        elif isinstance(kind,str) and kind in RELATIONS:
            names=_references(raw)
            if not isinstance(names,list) or len(names)!=2 or not all(isinstance(name,str) for name in names) or names[0]==names[1]:refuse(f"{kind} needs two different members or evidence records")
        else:refuse(f"kind {kind!r} is not implemented","UNSUPPORTED_CONSTRAINT")


def _applies(constraint,geometries):
    """Whether these fits have what the constraint is about."""
    has=lambda key:all(key in geometry for geometry in geometries);kind=constraint["kind"]
    if kind=="fixed":return has(constraint["parameter"])
    if kind in ("parallel","perpendicular"):return has("axis") or has("normal")
    return has("axis") and has("origin") if kind=="coaxial" else has("radius" if kind=="equal_radius" else "center")


def _bind_constraints(constraints,options):
    """The constraints, each with the places of the records it names, and the fits of every record to which they can apply."""
    left=[list(choices) for choices in options];rules=[];names=lambda choices:" or ".join(dict.fromkeys(member["family"] for member in choices))
    for index,raw in enumerate(constraints,1):
        places=[]
        for name in _references(raw):
            named=[(place,member["id"]) for place,choices in enumerate(options) for member in choices if name is None or name in (member["id"],member["role"],member["evidence_id"],member.get("recognition_record_id"))]
            if len({place for place,_ in named})>1:raise EvidenceError("INVALID_CONSTRAINT",f"Constraint {index}: {name} names more than one evidence record")
            if not named:
                for choices in options:
                    family=next((family for family in FAMILIES if name=="member-"+canonical_digest([choices[0]["evidence_id"],family])[:20]),None)
                    if family:raise EvidenceError("CONSTRAINT_CONFLICT",f"Constraint {index} names a {family}, but this evidence was fitted only as {names(choices)}")
                raise EvidenceError("INVALID_CONSTRAINT",f"Constraint {index}: {name} is neither one of these evidence records nor a member fitted to one")
            place=named[0][0];places.append(place);left[place]=[member for member in left[place] if (place,member["id"]) in named]
            if not left[place]:raise EvidenceError("CONSTRAINT_CONFLICT",f"Constraint {index} names another member of the same evidence than one before it")
        if len(places)>len(set(places)):raise EvidenceError("INVALID_CONSTRAINT",f"Constraint {index}: {raw['kind']} needs two different evidence records")
        rules.append((raw,places))
    settled=False
    while not settled:
        settled=True
        for index,(raw,places) in enumerate(rules,1):
            for place,other in zip(places,places[::-1]):
                fit=[member for member in left[place] if any(_applies(raw,[member["geometry"]] if place==other else [member["geometry"],partner["geometry"]]) for partner in left[other])]
                if not fit:
                    need=f"a fit with {raw['parameter']}" if place==other else f"two fits that both have {RELATIONS[raw['kind']]}"
                    raise EvidenceError("CONSTRAINT_CONFLICT",f"Constraint {index} ({raw['kind']}) needs {need}, but the evidence fits only as "+" and as ".join(names(left[i]) for i in places))
                settled&=len(fit)==len(left[place]);left[place]=fit
    return rules,left


def _combinations(options,rules):
    """Each choice of one fit for every record to which the constraints apply, the likeliest first."""
    heap=[(0,0,())]
    while heap:
        rank,_,chosen=heapq.heappop(heap);place=len(chosen);members=[options[i][k] for i,k in enumerate(chosen)]
        if place==len(options):yield members;continue
        checks=[(raw,places) for raw,places in rules if max(places)==place]
        for k,member in enumerate(options[place]):
            if all(_applies(raw,[(*members,member)[i]["geometry"] for i in places]) for raw,places in checks):heapq.heappush(heap,(rank+k,-place,(*chosen,k)))


def _compile_constraints(rules,members):
    result=[];fixed={}
    for raw,places in rules:
        item=copy.deepcopy(raw);chosen=[members[place] for place in places]
        if item["kind"]=="fixed":
            geometry=chosen[0]["geometry"];parameter,value=item["parameter"],item["value"];item["member"]=chosen[0]["id"]
            if parameter in DIRECTIONS:item["value"]=_unit(value).tolist()
            if parameter=="half_angle":item.update(parameter="slope",value=math.tan(float(value))*(-1 if geometry["slope"]<0 else 1),derived_parameter="half_angle")
            if item.get("strength","hard")=="hard" and fixed.setdefault((item["member"],item["parameter"]),item["value"])!=item["value"]:raise EvidenceError("CONSTRAINT_CONFLICT","One parameter has contradictory fixed values")
        else:item["members"]=[member["id"] for member in chosen]
        result.append(item)
    return result


def _held(members,constraints):
    """The parameters that must stay as they are."""
    return {(c["member"],c["parameter"]) for c in constraints if c["kind"]=="fixed" and c.get("strength","hard")=="hard"}|{(m["id"],key) for m in members if m["family"] in GENERATED for key in m["geometry"]}


def _shared(kind,a,b):
    return {"equal_radius":"radius","concentric":"center"}.get(kind,"axis" if "axis" in a and "axis" in b else "normal")


def _aligned(members,constraints):
    """Members whose axes point the way that a constraint gives them. The slope of a cone turns with its axis."""
    members=copy.deepcopy(members);items={member["id"]:member["geometry"] for member in members};fixed=[c for c in constraints if c["kind"]=="fixed"]
    firm={member["id"] for member in members if member["family"] in GENERATED}|{c["member"] for c in fixed if c["parameter"] in ("axis","normal") or c["parameter"]=="slope" and "derived_parameter" not in c}
    def turn(identity,key):
        geometry=items[identity];geometry[key]=[-value for value in geometry[key]]
        if "slope" in geometry:geometry["slope"]*=-1
    for c in fixed:
        if c["parameter"] in ("axis","normal") and np.dot(items[c["member"]][c["parameter"]],c["value"])<0:turn(c["member"],c["parameter"])
    for c in constraints*len(constraints):
        if c["kind"] not in ("parallel","coaxial"):continue
        a,b=c["members"];key=_shared(c["kind"],items[a],items[b])
        if np.dot(items[a][key],items[b][key])<0 and not {a,b}<=firm:turn(a if b in firm else b,key)
    for c in fixed:
        if "derived_parameter" in c:c["value"]=math.copysign(c["value"],items[c["member"]]["slope"])
    return members


def _constrain(members,constraints):
    members=copy.deepcopy(members);items={member["id"]:member["geometry"] for member in members};held=_held(members,constraints)
    for c in constraints:
        if c["kind"]=="fixed" and c.get("strength","hard")=="hard":items[c["member"]][c["parameter"]]=copy.deepcopy(c["value"])
    relations=[c for c in constraints if c["kind"]!="fixed" and c.get("strength","hard")=="hard"];coaxial=[c for c in relations if c["kind"]=="coaxial"];groups=[]
    for c in coaxial:
        joined=[group for group in groups if group&set(c["members"])];groups=[group for group in groups if group not in joined]+[set(c["members"]).union(*joined)]
    for group in groups:
        # Two fixed points on one axis leave no choice of its direction.
        points=[np.asarray(items[identity]["origin"]) for identity in sorted(group) if (identity,"origin") in held]
        along=max((b-a for a,b in itertools.combinations(points,2)),key=np.linalg.norm,default=np.zeros(3))
        if np.linalg.norm(along)<1e-12 or any((identity,"axis") in held for identity in group):continue
        for identity in group:items[identity]["axis"]=(_unit(along)*math.copysign(1,float(along@items[identity]["axis"]))).tolist();held.add((identity,"axis"))
    def pair(c,key):
        """The member that leads and the one that follows it, unless both must stay. What follows a parameter that must stay has to stay too."""
        first,second=c["members"]
        if (second,key) in held:first,second=second,first
        if (second,key) in held:return None
        if (first,key) in held and c["kind"]!="perpendicular":held.add((second,key))
        return items[first],items[second]
    for c in relations*len(relations):
        key=_shared(c["kind"],*(items[identity] for identity in c["members"]));a,b=pair(c,key) or (None,None)
        if b and c["kind"]=="perpendicular":
            aa=_unit(a[key]);bb=np.asarray(b[key])-aa*float(np.asarray(b[key])@aa)
            if np.linalg.norm(bb)<1e-12:bb=_frame(aa)[0]
            b[key]=_unit(bb).tolist()
        elif b:b[key]=copy.deepcopy(a[key])
    for c in coaxial*len(coaxial):
        a,b=pair(c,"origin") or (None,None)
        if b:axis=_unit(a["axis"]);b["origin"]=(np.asarray(a["origin"])+axis*float((np.asarray(b["origin"])-a["origin"])@axis)).tolist()
    for geometry in items.values():
        if geometry.get("kind")=="cone":geometry["half_angle"]=abs(math.atan(geometry["slope"]))
        if "radius" in geometry and (not math.isfinite(geometry["radius"]) or geometry["radius"]<=0):raise EvidenceError("CONSTRAINT_CONFLICT","Fitted geometry requires a positive finite radius")
        if "x_direction" in geometry:
            normal=_unit(geometry.get("normal",geometry.get("axis")));x=np.asarray(geometry["x_direction"])-normal*float(np.asarray(geometry["x_direction"])@normal)
            if np.linalg.norm(x)<1e-12:x=_frame(normal)[0]
            geometry["x_direction"]=_unit(x).tolist()
    return members


def _constraint_reports(members,constraints,scale):
    items={m["id"]:m["geometry"] for m in members};hard=[];soft=[]
    for c in constraints:
        kind=c["kind"]
        if kind=="fixed":
            residual=float(np.linalg.norm(np.asarray(items[c["member"]][c["parameter"]])-c["value"]));tolerance=1e-8 if c["parameter"] in {"axis","normal","direction","x_direction","half_angle","slope"} else scale*1e-9
        else:
            a,b=[items[identity] for identity in c["members"]]
            if kind=="equal_radius":residual=abs(a["radius"]-b["radius"]);tolerance=scale*1e-9
            elif kind=="concentric":residual=float(np.linalg.norm(np.asarray(a["center"])-b["center"]));tolerance=scale*1e-9
            else:
                key="axis" if "axis" in a else "normal";aa,bb=_unit(a[key]),_unit(b[key]);residual=float(abs(aa@bb) if kind=="perpendicular" else np.linalg.norm(np.cross(aa,bb)));tolerance=1e-8
                if kind=="coaxial":residual=max(residual,float(np.linalg.norm(np.cross(np.asarray(a["origin"])-b["origin"],aa)))/scale)
        record={"constraint":c,"residual":residual,"construction_tolerance":tolerance,"satisfied":residual<=tolerance}
        (hard if c.get("strength","hard")=="hard" else soft).append(record)
    return hard,soft


def _joint_refine(members,data_byid,constraints,scale):
    if not constraints:return members
    members=_aligned(members,constraints);held=_held(members,constraints)
    named={identity for c in constraints for identity in ([c["member"]] if c["kind"]=="fixed" else c["members"])}
    variables=[];start=[];lower=[];upper=[]
    for member in members:
        identity=member["id"];geometry=member["geometry"]
        for key in ("origin","center","radius","slope","axis","normal","direction"):
            if identity not in named or key not in geometry or (identity,key) in held:continue
            values=geometry[key] if isinstance(geometry[key],list) else [geometry[key]]
            for i,value in enumerate(values):
                directional=key in {"slope","axis","normal","direction"}
                variables.append((identity,key,i if isinstance(geometry[key],list) else None));start.append(float(value) if directional else float(value)/scale)
                lower.append(1e-12 if key=="radius" else -np.inf);upper.append(np.inf)
    if not variables:return _constrain(members,constraints)
    def unpack(values):
        result=copy.deepcopy(members);items={m["id"]:m["geometry"] for m in result}
        for (identity,key,index),value in zip(variables,values):
            physical=float(value if key in {"slope","axis","normal","direction"} else value*scale)
            if index is None:items[identity][key]=physical
            else:items[identity][key][index]=physical
        for geometry in items.values():
            for key in ("axis","normal","direction"):
                if key in geometry and np.linalg.norm(geometry[key])>1e-12:geometry[key]=_unit(geometry[key]).tolist()
        return _constrain(result,constraints)
    def residual(values):
        current=unpack(values);result=[]
        for member in current:
            if member["id"] not in named:continue
            data=data_byid[member["id"]];r=_residual(member["geometry"],data["points"])
            if r is not None:result.extend(r*np.sqrt(data["weights"])/scale)
        _,soft=_constraint_reports(current,constraints,scale)
        for record in soft:
            c=record["constraint"];weight=float(c.get("weight",1))
            physical=c["kind"] in {"equal_radius","concentric"} or c["kind"]=="fixed" and c.get("parameter") not in {"axis","normal","direction","slope","half_angle"}
            result.append(math.sqrt(weight)*record["residual"]/(scale if physical else 1.))
        return np.asarray(result)
    answer=least_squares(residual,start,bounds=(lower,upper),max_nfev=80,loss="soft_l1",f_scale=1e-4)
    return unpack(answer.x)


def _joint(chosen,rules,sources,supports,reread,tolerance,partial,scale):
    """One combination of fits, moved together as the constraints ask, if they still explain their evidence."""
    members=copy.deepcopy(chosen);compiled=_compile_constraints(rules,members)
    if compiled:members=_joint_refine(members,sources,compiled,scale)
    hard,soft=_constraint_reports(members,compiled,scale);unresolved=[]
    if any(not record["satisfied"] for record in hard):raise EvidenceError("CONSTRAINT_CONFLICT","the values they give contradict each other")
    for member in members:
        geometry=member["geometry"];data=sources[member["id"]]
        if member["family"] in GENERATED:
            before=next(item["geometry"] for item in chosen if item["id"]==member["id"])
            if any(np.abs(np.subtract(geometry[key],before[key])).max()>1e-12 for key in FIXABLE if key in before):member.update(reread(member))
            unresolved.extend(member.pop("unresolved_evidence"));continue
        support=supports[member["id"]]
        if compiled:
            support=_support(geometry,data,tolerance);report=_stats(geometry,data);away=report["source_vertex_or_fit_sample_maximum"]
            if away>tolerance and not partial:raise EvidenceError("CONSTRAINT_CONFLICT",f"the fitted {member['family']} is then {away:.3g} mm from the mesh, more than the {tolerance:.3g} mm allowed")
            if not _explains(support,partial):raise EvidenceError("CONSTRAINT_CONFLICT",f"only the corners of the mesh faces are then on the {member['family']}")
            member["fit_report"],member["observed_extent"]=report,_extent(geometry,data)
            member["conditioning_report"]["ambiguous_parameters"]=_doubts(geometry,member["observed_extent"],member["conditioning_report"]["solver"],support)
        if partial:
            values=np.abs(_residual(geometry,data["verification_points"]));tids=data["verification_triangle_ids"]
            unresolved.extend({"triangle_id":tid,"distance":float(values[i]),"category":"original_vertex_check"} for i,tid in enumerate(tids) if values[i]>tolerance)
            unresolved.extend({"triangle_id":tids[3*i],"distance":float(support[1][i]),"category":"between_corners_check"} for i in np.flatnonzero(~support[0]) if tids)
            if "curves" in data:unresolved.extend({"position":data["verification_points"][i].tolist(),"distance":float(values[i]),"category":"section_corner_check"} for i in np.flatnonzero(values>tolerance))
    return members,compiled,hard,soft,unresolved


def _refusal(rules,options,joint,reason):
    """Which constraints cannot hold, and why."""
    def alone(rule):
        if len(rules)==1:return reason
        reasons=[]
        for chosen in itertools.islice(_combinations(options,[rule]),4):
            try:joint(chosen,[rule]);return None
            except (ValueError,np.linalg.LinAlgError) as error:reasons.append(str(error))
        return reasons[0]
    refused=[f"Constraint {index} ({' '.join(filter(None,(rule[0]['kind'],rule[0].get('parameter'))))}) cannot hold: {why}." for index,rule in enumerate(rules[:16],1) if (why:=alone(rule))]
    return " ".join(refused) or f"Each constraint can hold alone, but not all together: {reason}."


def _recognized_candidates(context,records,requested,constraints,limit,tolerance,provenance):
    """Consume optional recognizer output as alternatives, never a solid union."""
    choices=[];diagnostics=[]
    for evidence in records:
        if evidence.get("context_ref")!=context["id"] or evidence.get("source_hash")!=context["source_hash"]:
            raise EvidenceError("STALE_REFERENCE","Recognized evidence belongs to another source context")
        supported=[]
        for entry in evidence["recognition_records"]:
            family=entry["family"]
            if family not in requested:continue
            report=copy.deepcopy(entry["fit_report"])
            error=report["source_vertex_maximum"]
            if error>tolerance and not context.get("fit_policy",{}).get("allow_partial",False):continue
            report.update(source_vertex_or_fit_sample_maximum=error,recognized_region_ref=entry["id"])
            supported.append({"id":"member-"+canonical_digest([evidence["id"],entry["id"]])[:20],"evidence_id":evidence["id"],"role":evidence.get("role",entry["id"]),
                              "family":family,"geometry":copy.deepcopy(entry["geometry"]),"observed_extent":copy.deepcopy(entry["observed_extent"]),
                              "inferred_extent":{"material_role":"unknown","terminal_faces":"unresolved","unobserved_trims":"unresolved"},
                              "fit_report":report,"conditioning_report":{"method":"bounded_regional_recognition","unique_original_design":False},
                              "supporting_triangle_ids":entry["triangle_ids"],"recognition_record_id":entry["id"],"recognition_area":entry["area"]})
        if not supported:
            return {"status":"no_result","payload":[],"diagnostics":[diagnostic("NO_ACCEPTABLE_FIT","No recognized region matches the requested families and local fitting policy",evidence_refs=[evidence["id"]])],"provenance":provenance}
        choices.append(supported)
    number=lambda value:isinstance(value,(int,float)) or isinstance(value,list) and all(isinstance(item,(int,float)) for item in value)
    _check_constraints(constraints,len(records)>1,{**FIXABLE,**{key:np.shape(value) for supported in choices for member in supported for key,value in member["geometry"].items() if number(value)}})
    # Regional recognition has already fitted finite source support. Do not move a specialized fit under a
    # constraint without a new source-residual implementation. Exact existing fixed values are useful and
    # can be checked independently without changing it.
    if any(constraint["kind"]!="fixed" for constraint in constraints):
        return {"status":"no_result","payload":[],"diagnostics":[diagnostic("UNSUPPORTED_RECOGNITION_CONSTRAINT","Regional recognition alternatives currently support checking existing fixed values only; use a targeted primitive fit for relational refinement")],"provenance":provenance}
    rules,choices=_bind_constraints(constraints,choices);combinations=[[member] for member in choices[0]]
    if len(choices)>1:
        combinations=list(itertools.islice(_combinations(choices,rules),65))
        if len(combinations)>64:diagnostics.append(diagnostic("BUDGET_EXHAUSTED","Regional joint alternatives evaluate the 64 combinations of the largest features"));del combinations[64:]
    candidates=[]
    for chosen in combinations:
        members=copy.deepcopy(chosen);compiled=_compile_constraints(rules,members)
        hard,soft=_constraint_reports(members,compiled,_analysis(context)["scale"])
        if any(not item["satisfied"] for item in hard):continue
        support={tid for member in members for tid in member["supporting_triangle_ids"]}
        observed={tid for record in records for tid in record["source_selection"]["triangle_ids"]}
        # One feature leaves nearly all of a part, so the rest is counted: it is what the members' own triangles leave of the evidence.
        unresolved=[{"category":"not_supported_by_this_alternative","triangle_count":len(observed-support)}]*bool(observed-support)
        dependencies={"source_hash":context["source_hash"],"evidence_dependencies":[record.get("dependencies",{}) for record in records]}
        candidate={"context_revision":context["id"],"context_ref":context["id"],"source_hash":context["source_hash"],"source_revision":context["id"],"based_on_revision":None,
                   "evidence_ids":[record["id"] for record in records],"family":members[0]["family"] if len(members)==1 else "joint","members":members,
                   "parameter_values":{m["id"]:m["geometry"] for m in members},"hard_constraint_report":hard,"soft_constraint_report":soft,"shared_parameters":[],
                   "semantic_bindings":{m["role"]:m["id"] for m in members},"supported_evidence":[m["evidence_id"] for m in members],"unresolved_evidence":unresolved,
                   "observed_extent":{m["id"]:m["observed_extent"] for m in members},"inferred_extensions":{m["id"]:m["inferred_extent"] for m in members},
                   "fit_report":{"guarantee":"sampled_local_fit_only","distance_tolerance":tolerance,"public_max_deviation":context.get("max_deviation"),"recognition_does_not_decide_material":True},
                   "conditioning_report":{m["id"]:m["conditioning_report"] for m in members},"complexity":{"members":len(members),"representation":"analytic_or_compact_line_arc_profile"},
                   "dependencies":dependencies,"dependency_fingerprint":canonical_digest(dependencies),"units":"mm","provenance":provenance}
        candidate["id"]="fit-"+canonical_digest(candidate)[:24];candidates.append(candidate)
    if not candidates:
        return {"status":"no_result","payload":[],"diagnostics":diagnostics+[diagnostic("RECOGNITION_REFIT_UNSUPPORTED","No recognized feature has these fixed values. A changed value requires refitting the recognized surface, which is not implemented; use a targeted ordinary primitive fit or an explicit authored construction")],"provenance":provenance}
    candidates.sort(key=lambda c:(-sum(m["recognition_area"] for m in c["members"]),c["id"]))
    status="partial" if diagnostics or any(c["unresolved_evidence"] for c in candidates) else "ok"
    if len(choices)>1:
        if len(candidates)>limit:diagnostics.append(_omitted(candidates,limit))
    elif len(candidates)>MOST_FEATURES:
        limit=MOST_FEATURES
        diagnostics.append(diagnostic("FEATURES_OMITTED",f"These are the {limit} largest recognized features. {len(candidates)-limit} smaller ones are left out: fit fewer families, or recognize a smaller region.",omitted_count=len(candidates)-limit))
    else:limit=len(candidates)
    return {"status":status,"payload":candidates[:limit],"diagnostics":diagnostics,"provenance":provenance}


def _omitted(candidates,limit):
    left=", ".join(" + ".join(member["family"] for member in candidate["members"]) for candidate in candidates[limit:limit+8])
    return diagnostic("ALTERNATIVES_OMITTED",f"{len(candidates)-limit} further alternatives fit too, but come after these: {left}{', ...' if len(candidates)>limit+8 else ''}. Name their families to get them.",severity="info",omitted_count=len(candidates)-limit)


def _ranked(items,misfit,complexity,resolution,unresolved=lambda item:0):
    """The best explanation first, and the simplest of those that explain about as much about equally well."""
    items=sorted(items,key=complexity);result=[]
    while items:
        most=1.1*min(map(unresolved,items));level=1.5*max(min(misfit(item) for item in items if unresolved(item)<=most),resolution)
        result.append(items.pop(next(i for i,item in enumerate(items) if unresolved(item)<=most and misfit(item)<=level)))
    return result


def _fit_policy(context):
    policy=_policy_fields(context.get("fit_policy",context.get("policy",{}).get("fit_policy",{})),"fit_policy",{"sample_budget":(16,10_000),"max_candidates":(1,16)},("distance_tolerance","allow_partial"))
    tolerance=policy.get("distance_tolerance",1)
    if isinstance(tolerance,bool) or not isinstance(tolerance,(int,float)) or not 0<tolerance<math.inf:raise EvidenceError("INVALID_POLICY","fit_policy.distance_tolerance must be a positive number")
    if type(policy.get("allow_partial",False)) is not bool:raise EvidenceError("INVALID_POLICY","fit_policy.allow_partial must be true or false")
    return policy


def fit(context,evidence_records,families="auto",constraints=()):
    provenance={"context_ref":context.get("id") if isinstance(context,dict) else None,"source_hash":context.get("source_hash") if isinstance(context,dict) else None,
                "dependency_revisions":[],"parameters":{"families":families,"constraints":constraints},"algorithm_versions":{"fit":VERSION}}
    try:
        analysis=_analysis(context);policy=_fit_policy(context);maximum=policy.get("sample_budget",2048);limit=policy.get("max_candidates",3)
        records=evidence_records if isinstance(evidence_records,list) else [evidence_records]
        if not 1<=len(records)<=MOST_EVIDENCE or not all(isinstance(record,dict) for record in records):raise EvidenceError("INVALID_EVIDENCE",f"A fit takes 1 to {MOST_EVIDENCE} evidence records")
        requested=set(SUPPORTED|RECOGNIZED) if families=="auto" else {families} if isinstance(families,str) else set(families)
        diagnostics=[diagnostic("UNSUPPORTED_FAMILY",f"No implemented fitter for {name}") for name in requested-(SUPPORTED|RECOGNIZED)]
        requested &= SUPPORTED|RECOGNIZED
        if not isinstance(constraints,(list,tuple)) or len(constraints)>128:raise EvidenceError("INVALID_CONSTRAINT","Constraints must be a list of at most 128")
        dependencies=[];options=[];sources={};supports={};readings={};partial=policy.get("allow_partial",False)
        tolerance=float(policy.get("distance_tolerance",max(float(context.get("max_deviation",0)),analysis["scale"]*1e-6)))
        if all("recognition_records" in record for record in records):
            result=_recognized_candidates(context,records,requested,constraints,limit,tolerance,provenance)
            result["diagnostics"]=diagnostics+result["diagnostics"]
            if diagnostics and result["status"]=="ok":result["status"]="partial"
            return result
        _check_constraints(constraints,len(records)>1,FIXABLE)
        if any("recognition_records" in record for record in records):
            return {"status":"no_result","payload":[],"diagnostics":diagnostics+[diagnostic("UNSUPPORTED_MIXED_EVIDENCE","Fit recognized regional evidence separately from ordinary selections or sections. Use the resulting explicit tools in an atomic edit group; mixed joint regional refinement is not implemented.")],"provenance":provenance}
        if requested&RECOGNIZED and families!="auto":diagnostics.append(diagnostic("RECOGNITION_EVIDENCE_REQUIRED","Specialized regional families require evidence from inspect kind=recognize; ordinary fitting never starts expensive recognition implicitly"))
        for record in records:
            if record.get("context_ref")!=context["id"] or record.get("source_hash")!=context["source_hash"]:raise EvidenceError("STALE_REFERENCE","Fit evidence belongs to a different source context")
            identity=record.get("id",record.get("evidence_id"))
            if not isinstance(identity,str):raise EvidenceError("INVALID_EVIDENCE","Evidence must have an immutable ID")
            dependencies.append(record.get("dependencies",{}));data=_samples(context,record,maximum)
            curves=_curve_samples(record,maximum,max(tolerance,float(context.get("max_deviation",0)))) if requested&CURVES else None
            # Distances below this say nothing: they are far within the tolerance, or the rounding of a 32-bit STL.
            for samples in filter(None,(data,curves)):samples["resolution"]=max(tolerance/100,float(np.abs(samples["verification_points"]).max())*2**-21)
            _measure_faces(analysis,data);fits=[];missed=[]
            def attempt(nothing,function,family,*arguments):
                """One family's fit. The others can still explain the evidence if its arithmetic fails."""
                try:return function(family,*arguments)
                except (ValueError,np.linalg.LinAlgError) as error:
                    diagnostics.append(diagnostic("NUMERICAL_FAILURE",f"The {family} fit failed, so it was not ruled out: {error}",evidence_refs=[identity]));return nothing
            family_order=[name for name in FAMILIES if name in requested]
            for family in family_order:
                if family in ("profile","extrusion","revolution"):
                    if family=="revolution" and families=="auto" and fits and not record.get("sections"):continue
                    generated,notes=attempt(([],[]),_generated_candidates,family,record,tolerance,context,partial);diagnostics.extend(notes)
                    for index,reading in enumerate(generated):
                        fits.append({"id":"member-"+canonical_digest([identity,family]+[index]*(index>0))[:20],"evidence_id":identity,"role":record.get("role",identity),"family":family,**_generated_report(reading),
                                     "observed_extent":{"classification":"observed_sections","terminal_faces_observed":False},"inferred_extent":{"closure":"none_inferred","end_caps":"unresolved"}})
                        readings[fits[-1]["id"]]=record,index
                    if family=="revolution" and not generated and not notes:diagnostics.append(diagnostic("INSUFFICIENT_EVIDENCE","Revolution fitting requires several meridian observations and a resolved axis; arbitrary revolution inference is unavailable",evidence_refs=[identity]))
                    continue
                samples=curves if family in CURVES and record.get("sections") else data
                fitted=samples and attempt(None,_fit_primitive,family,samples,analysis["scale"]*1e-6,tolerance,partial)
                if not fitted:continue
                geometry,solver,report,support=fitted
                if not _explains(support,partial):
                    if samples is data:missed.append((family,support))
                    elif support[0].all() and families!="auto":diagnostics.append(_no_arc(support,identity))
                    continue
                extent=_extent(geometry,samples)
                fits.append({"id":"member-"+canonical_digest([identity,family])[:20],"evidence_id":identity,"role":record.get("role",identity),"family":family,"geometry":geometry,
                             "observed_extent":extent,"inferred_extent":{"support_surface":"unbounded_continuation","terminal_faces":"unresolved","material_role":"unknown"},
                             "fit_report":report,"conditioning_report":{"solver":solver,"ambiguous_parameters":_doubts(geometry,extent,solver,support)}})
                supports[fits[-1]["id"]]=support
            sources.update((member["id"],curves if member["family"] in CURVES and curves else data) for member in fits)
            cone=next((member for member in fits if member["family"]=="cone"),None)
            if cone and any(member["family"]=="cylinder" for member in fits):
                low,high=cone["observed_extent"]["axial_interval"]
                # Rounding gives a cylinder a slope too. Such a cone is no other explanation.
                if abs(cone["geometry"]["slope"])*(high-low)<=data["resolution"]:fits.remove(cone)
            if missed and (not fits or families!="auto"):diagnostics.append(_corners_only(missed,identity))
            if not fits:
                message="No attempted permitted family meets the selected evidence's local fitting policy"
                if curves and curves["curves"]>1 and requested&CURVES:message+=f". The section has {curves['curves']} curves, and a line or circle has to explain all of them: select one surface and section only that"
                return {"status":"no_result","payload":[],"diagnostics":diagnostics+[diagnostic("NO_ACCEPTABLE_FIT",message,evidence_refs=[identity])],"provenance":provenance}
            options.append(_ranked(fits,lambda member:_misfit(member["fit_report"]),lambda member:FAMILIES.index(member["family"]),data["resolution"]))
            best=options[-1][0];doubtful="arcs_or_straight_sides" in best["conditioning_report"]["ambiguous_parameters"]
            if doubtful and best["family"]=="circle" and curves:diagnostics.append(_straight_chords(float(supports[best["id"]][1].max()),"circle",curves["allowance"],identity))
            if doubtful and best["family"] in ("cylinder","cone","sphere"):
                diagnostics.append(diagnostic("ARCS_OR_STRAIGHT_SIDES",f"The selection's flat sides are up to {float(supports[best['id']][1].max()):.3g} mm from the returned {best['family']}, with few of them to a turn. A coarsely meshed round shape and one with straight sides look the same. Use the {best['family']} only where the design is known to be round.",evidence_refs=[identity]))
        rules,options=_bind_constraints(constraints,options);candidates=[];reason=None
        @functools.lru_cache(maxsize=None)
        def read(identity,frame):
            record,index=readings[identity];given=json.loads(frame);found,notes=_generated_candidates(given["kind"],record,tolerance,context,partial,given)
            return found[index] if index<len(found) else next((note["message"] for note in notes if note["code"].startswith("NOT_ONE")),f"The sections then give no such {given['kind']}")
        def reread(member):
            """A member read from sections, read again in the frame that constraints give it. Its outline keeps its place on the mesh."""
            geometry=member["geometry"];found=read(member["id"],json.dumps(geometry))
            if isinstance(found,str):raise EvidenceError("CONSTRAINT_CONFLICT",found[0].lower()+found[1:].rstrip("."))
            report=_generated_report(copy.deepcopy(found));report["geometry"].update((key,geometry[key]) for key in FIXABLE if key in geometry);return report
        joint=lambda chosen,rules:_joint(chosen,rules,sources,supports,reread,tolerance,partial,analysis["scale"])
        combinations=list(itertools.islice(_combinations(options,rules),65))
        if len(combinations)>64:diagnostics.append(diagnostic("BUDGET_EXHAUSTED","Joint search evaluates the 64 likeliest family combinations; unattempted alternatives remain unknown"))
        for chosen in combinations[:64]:
            try:members,compiled,hard,soft,unresolved=joint(chosen,rules)
            except (ValueError,np.linalg.LinAlgError) as error:reason=reason or str(error);continue
            candidate={"context_revision":context["id"],"context_ref":context["id"],"source_hash":context["source_hash"],"source_revision":context["id"],
                       "based_on_revision":next((record.get("cad_revision") for record in records if record.get("cad_revision")),None),"evidence_ids":[record.get("id",record.get("evidence_id")) for record in records],
                       "family":members[0]["family"] if len(members)==1 else "joint","members":members,"parameter_values":{m["id"]:m["geometry"] for m in members},
                       "hard_constraint_report":hard,"soft_constraint_report":soft,"shared_parameters":[{"relationship":c} for c in compiled if c["kind"]!="fixed"],
                       "semantic_bindings":{m["role"]:m["id"] for m in members},"supported_evidence":[m["evidence_id"] for m in members],"unresolved_evidence":unresolved,
                       "observed_extent":{m["id"]:m["observed_extent"] for m in members},"inferred_extensions":{m["id"]:m["inferred_extent"] for m in members},
                       "fit_report":{"guarantee":"sampled_local_fit_only","distance_tolerance":tolerance,"public_max_deviation":context.get("max_deviation"),"robustly_excluded_source_remains_in_reference":True},
                       "conditioning_report":{m["id"]:m.get("conditioning_report",{}) for m in members},"complexity":{"members":len(members),"representation":"analytic_or_compact_line_arc_profile"},
                       "dependencies":{"source_hash":context["source_hash"],"evidence_dependencies":dependencies},"units":context.get("units","mm"),"provenance":provenance}
            candidate["dependency_fingerprint"]=canonical_digest(candidate["dependencies"]);candidate["id"]="fit-"+canonical_digest(candidate)[:24];candidates.append(candidate)
        if not candidates:return {"status":"no_result","payload":[],"diagnostics":diagnostics+[diagnostic("CONSTRAINT_CONFLICT",_refusal(rules,options,joint,reason)) if constraints else diagnostic("NO_ACCEPTABLE_FIT",f"No joint alternative explains the evidence: {reason}")],"provenance":provenance}
        ranked=_ranked(candidates,lambda candidate:max(_misfit(member["fit_report"]) for member in candidate["members"]),lambda candidate:sum(FAMILIES.index(member["family"]) for member in candidate["members"]),
                       max(samples["resolution"] for samples in sources.values()),lambda candidate:len(candidate["unresolved_evidence"]))
        status="partial" if diagnostics or ranked[0]["unresolved_evidence"] else "ok"
        if len(ranked)>limit:diagnostics.append(_omitted(ranked,limit))
        return {"status":status,"payload":ranked[:limit],"diagnostics":diagnostics,"provenance":provenance}
    except (EvidenceError,ValueError,TypeError,KeyError,IndexError,np.linalg.LinAlgError) as error:
        conflict=getattr(error,"code",None)=="CONSTRAINT_CONFLICT"
        return {"status":"no_result" if conflict else "error","payload":[] if conflict else None,"diagnostics":[diagnostic(getattr(error,"code","NUMERICAL_FAILURE"),str(error),severity="warning" if conflict else "error")],"provenance":provenance}
