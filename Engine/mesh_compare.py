"""Revision-pinned unsigned discrepancy feedback and conservative final checking.

Only compare is public reconstruction work here.  Mesh bounds and splines are
internal numerical oracles; no recognition/fitting/assembly pipeline is exposed.
"""
from __future__ import annotations

import hashlib
import copy
import heapq
import io
import math
import time

import numpy as np
from mesh_inspect import _FULL,_analysis,_policy_fields,_region
from mesh_reference import (ReferenceMesh, canonical_digest, connected_components, reference,
                            triangle_distances, triangle_ranges)


def _shape(value):
    import cadquery as cq
    if value is None:return None
    if isinstance(value,cq.Workplane):value=value.val()
    if isinstance(value,cq.Assembly):value=value.toCompound()
    if not isinstance(value,cq.Shape):value=cq.Shape.cast(value)
    return value


def geometry_digest(shape):
    shape=_shape(shape)
    if shape is None or shape.isNull():return hashlib.sha256(b"empty CAD boundary").hexdigest()
    isolated=shape.copy(mesh=False);stream=io.BytesIO()
    if not isolated.exportBrep(stream):raise ValueError("Could not fingerprint native CAD geometry")
    return hashlib.sha256(stream.getvalue()).hexdigest()


def _reference(context):
    if not isinstance(context,dict):raise ValueError("A reference context is required")
    vertices=np.asarray(context.get("vertices"),float);triangles=np.asarray(context.get("triangles"),dtype=np.int64)
    if vertices.ndim!=2 or vertices.shape[1]!=3 or not len(vertices) or not np.isfinite(vertices).all():raise ValueError("Reference vertices must be finite xyz coordinates")
    raw=np.asarray(context.get("triangles"))
    if raw.dtype.kind not in "iu" or triangles.ndim!=2 or triangles.shape[1]!=3 or not len(triangles) or not np.array_equal(raw,triangles) or triangles.min()<0 or triangles.max()>=len(vertices):raise ValueError("Reference triangles must have valid integer indices")
    delta=context.get("max_deviation")
    if isinstance(delta,bool) or not isinstance(delta,(float,int)) or not math.isfinite(delta) or delta<0:raise ValueError("Reference maximum deviation must be finite and nonnegative")
    if not isinstance(context.get("units"),str) or not context["units"] or not context.get("source_hash"):raise ValueError("Reference units and source hash are required")
    shared=reference(vertices,triangles)
    if shared.comparison is None:
        shared.comparison=_Source(vertices,triangles,shared.digest,shared=shared)
    return shared.comparison


class _Source:
    def __init__(self,vertices,triangles,digest,build_index=True,shared=None):
        shared=shared if shared is not None else ReferenceMesh(vertices,triangles,digest)
        self.vertices,self.triangles,self.digest=shared.vertices,shared.triangles,digest
        self.faces,self.centroids=shared.faces,shared.centroids
        cross=np.cross(self.faces[:,1]-self.faces[:,0],self.faces[:,2]-self.faces[:,0]);twice=np.linalg.norm(cross,axis=1)
        if not np.isfinite(twice).all():raise ValueError("Reference dynamic range exceeds numerical analysis")
        self.areas=twice/2;self.normals=np.divide(cross,twice[:,None],out=np.zeros_like(cross),where=twice[:,None]>0)
        self.areas.setflags(write=False);self.normals.setflags(write=False)
        self.low,self.high,self.span=shared.low,shared.high,max(shared.scale,1e-12)
        self.unique,_,self.welded=shared.welding;self.indexed=shared.indexed
        incidence=shared.incidence(self.areas)
        self.edges,self.adjacency=incidence.edges,incidence.connected
        self.components=connected_components(set(np.flatnonzero(self.areas>0)),self.adjacency)
        self._tree=[];self.root=self._build(np.arange(len(triangles))) if build_index else None
        self._audit=None

    def _build(self,indices):
        values=self.faces[indices];low=values.min(axis=(0,1));high=values.max(axis=(0,1));index=len(self._tree)
        self._tree.append(None)
        if len(indices)<=12:self._tree[index]=(low,high,None,None,indices)
        else:
            axis=int(np.argmax(np.ptp(self.centroids[indices],axis=0)));order=indices[np.argsort(self.centroids[indices,axis],kind="stable")];middle=len(order)//2
            left=self._build(order[:middle]);right=self._build(order[middle:]);self._tree[index]=(low,high,left,right,None)
        return index

    def closest(self,point):
        queue=[(0.,self.root)];best=math.inf;witness=None;triangle=None;bary=None
        while queue:
            lower,index=heapq.heappop(queue)
            if lower>best:continue
            low,high,left,right,indices=self._tree[index]
            if indices is not None:
                distances,points,weights=triangle_distances(point,self.faces[indices])
                local=int(np.argmin(distances))
                if distances[local]<best:best=float(distances[local]);witness=points[local];triangle=int(indices[local]);bary=weights[local]
            else:
                for child in (left,right):
                    a,b,*_=self._tree[child];delta=np.maximum(np.maximum(a-point,point-b),0);bound=float(delta@delta)
                    if bound<=best:heapq.heappush(queue,(bound,child))
        return math.sqrt(max(0,best)),witness,triangle,bary


def _late(deadline):
    return deadline is not None and time.monotonic()>=deadline


def _share(deadline,part):
    """The end of a step that may use only part of the time left."""
    if deadline is None:return None
    now=time.monotonic();return now+(deadline-now)*part


_OUT_OF_TIME="Time ran out before this check finished"


def _unfinished(kind,**details):
    return {"kind":kind,"status":"inconclusive","reason":_OUT_OF_TIME,**details}


def _scope(context,source,scope,resolve):
    """The source triangles to compare, the selected polygons of clipped ones, and whether it is everything."""
    if scope=="all":return np.arange(len(source.triangles)),{},True,{"source":"all","cad":"all"}
    refs=None
    if isinstance(scope,dict) and "cad_face_refs" in scope:refs=scope["cad_face_refs"];scope={key:value for key,value in scope.items() if key!="cad_face_refs"}
    selection=_region(scope,context,_analysis(context),resolve,[]) if refs is None or scope else {}
    ids=sorted(selection);clipped={tid:parts for tid,parts in selection.items() if parts!=[_FULL]}
    return np.asarray(ids,int),clipped,False,{"source_triangle_ids":ids,"cad_face_refs":refs,"source_selection_rule":"samples lie in the selected region, also within clipped triangles","target_rule":"source points search the complete exposed CAD boundary; reverse CAD scope remains explicit"}


def _spread(areas,corners,budget):
    """Samples in proportion to area, spread over the inside of each triangle: the triangle and barycentric weights of each.

    `corners` gives the corners of the triangles with these indices.

    A triangle with n samples has one in each of n strips of equal area, from the
    far corner to the shortest side. Steps of the golden ratio set the places
    along the strips, so that neighbours lie apart whatever n is. Where they start
    differs, or triangles with only one sample would all have it in the middle,
    where the facets of a round surface are farthest from it.
    """
    total=float(areas.sum())
    if not total>0:
        picks=np.linspace(0,len(areas)-1,min(budget,len(areas)),dtype=int);return picks,np.full((len(picks),3),1/3),0.
    picks=np.searchsorted(np.cumsum(areas),(np.arange(budget)+.5)*total/budget);rows=np.arange(budget)
    first=np.searchsorted(picks,picks);place=rows-first;count=np.bincount(picks)[picks]
    down=np.sqrt((place+.5+((.5+first*.5698402909980532)%1-.5)/count)/count);across=(.5+first*.7548776662466927+place*(math.sqrt(5)-1)/2)%1
    points=corners(picks);far=np.argmin(np.linalg.norm(np.roll(points,-1,axis=1)-np.roll(points,1,axis=1),axis=2),axis=1)
    weights=np.empty((budget,3));weights[rows,far]=1-down;weights[rows,(far+1)%3]=down*(1-across);weights[rows,(far+2)%3]=down*across
    return picks,weights,total/budget


def _source_samples(source,ids,budget,clipped):
    if not len(ids):return []
    # Whole triangles, or for a clipped one the triangles of its selected parts.
    cells=ids;corners=None;areas=source.areas[ids]
    if clipped:
        parts=[(tid,polygon,i) for tid in ids.tolist() for polygon in clipped.get(tid,[_FULL]) for i in range(1,len(polygon)-1)]
        cells=np.asarray([tid for tid,_,_ in parts]);corners=np.asarray([[polygon[0],polygon[i],polygon[i+1]] for _,polygon,i in parts])
        areas=source.areas[cells]*np.abs(np.linalg.det(corners))
    def sample(cell,bary,stratum,weight):
        if corners is not None:bary=(np.asarray(bary)@corners[cell]).tolist()
        tid=int(cells[cell]);return {"triangle_id":tid,"barycentric":bary,"position":(np.asarray(bary)@source.faces[tid]).tolist(),"stratum":stratum,"area_weight":weight}
    # Interior points never substitute vertices for area evidence.
    picks,barys,weight=_spread(areas,lambda picks:source.faces[cells[picks]] if corners is None else corners[picks]@source.faces[cells[picks]],budget)
    rows=[sample(cell,bary,"area",weight) for cell,bary in zip(picks.tolist(),barys.tolist())]
    largest={}
    for cell,tid in enumerate(cells.tolist()):
        if tid not in largest or areas[cell]>areas[largest[tid]]:largest[tid]=cell
    for component in source.components[:max(1,budget//4)]:
        candidates=[largest[t] for t in component if t in largest]
        if candidates:rows.append(sample(max(candidates,key=lambda cell:areas[cell]),[1/3]*3,"component_guard",0.))
    for cell in np.flatnonzero(source.areas[cells]==0)[:budget//8]:
        for bary in ([1,0,0],[0,1,0],[0,0,1]):rows.append(sample(cell,bary,"lower_dimensional",0.))
    for row in rows:row["id"]="mesh-sample-"+canonical_digest([source.digest,row["triangle_id"],row["barycentric"],row["stratum"]])[:20]
    return rows


def _nearest_cad(point,boundary,faces,refs):
    import cadquery as cq
    from OCP.BRepExtrema import BRepExtrema_DistShapeShape
    solver=BRepExtrema_DistShapeShape(cq.Vertex.makeVertex(*point).wrapped,boundary.wrapped)
    if not solver.IsDone() or not solver.NbSolution():raise RuntimeError("Native boundary distance did not complete")
    witness=solver.PointOnShape2(1);support=solver.SupportOnShape2(1);entity=None
    for i,face in enumerate(faces):
        if support.IsSame(face.wrapped):entity=refs[i];break
    return float(solver.Value()),list(witness.Coord()),entity


def _cad_samples(shape,refs,budget,span):
    from OCP.BRepMesh import BRepMesh_IncrementalMesh
    from OCP.BRep import BRep_Tool
    from OCP.TopLoc import TopLoc_Location
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.BRepClass import BRepClass_FaceClassifier
    from OCP.TopAbs import TopAbs_IN,TopAbs_ON
    from OCP.gp import gp_Pnt2d
    isolated=shape.copy(mesh=False);mesher=BRepMesh_IncrementalMesh(isolated.wrapped,max(span/180,.002),False,.45,True)
    if not mesher.IsDone():raise RuntimeError("Preview sampling triangulation failed")
    cells=[];faces=isolated.Faces()
    for fi,face in enumerate(faces):
        loc=TopLoc_Location();poly=BRep_Tool.Triangulation_s(face.wrapped,loc)
        if poly is None:continue
        transform=loc.Transformation();adaptor=BRepAdaptor_Surface(face.wrapped)
        for index in range(1,poly.NbTriangles()+1):
            node_ids=poly.Triangle(index).Get();points=np.asarray([poly.Node(i).Transformed(transform).Coord() for i in node_ids]);area=float(np.linalg.norm(np.cross(points[1]-points[0],points[2]-points[0]))/2)
            cells.append((fi,index,node_ids,points,area,poly,adaptor))
    if not cells:return [],{"complete":False,"reason":"No sampling cells"}
    picks,barys,weight=_spread(np.asarray([c[4] for c in cells]),lambda picks:np.asarray([cells[i][3] for i in picks]),budget)
    selected=[(i,bary,weight,"area") for i,bary in zip(picks.tolist(),barys)]
    face_cells={}
    for i,c in enumerate(cells):face_cells.setdefault(c[0],[]).append(i)
    ordered=sorted(face_cells,key=lambda fi:-sum(cells[i][4] for i in face_cells[fi]))
    for fi in ordered[:max(1,budget//2)]:
        choices=face_cells[fi]
        selected.append((max(choices,key=lambda i:cells[i][4]),np.full(3,1/3),0.,"face_guard"))
    rows=[]
    for index,bary,weight,stratum in selected:
        fi,triangle,node_ids,points,area,poly,adaptor=cells[index];face=faces[fi]
        point=bary@points;uv=None
        if poly.HasUVNodes():
            uv=bary@np.asarray([poly.UVNode(i).Coord() for i in node_ids])
            classifier=BRepClass_FaceClassifier(face.wrapped,gp_Pnt2d(*uv),1e-9)
            if classifier.State() in (TopAbs_IN,TopAbs_ON):point=np.asarray(adaptor.Value(*uv).Coord())
            else:uv=None
        if uv is None:
            distance,witness,_=_nearest_cad(point,face,[face],[refs[fi]]);point=np.asarray(witness)
        rows.append({"id":"cad-sample-"+canonical_digest([refs[fi],triangle,bary.tolist(),stratum])[:20],"cad_entity_ref":refs[fi],"position":point.tolist(),"uv":uv.tolist() if uv is not None else None,"stratum":stratum,"area_weight":weight})
    return rows,{"complete":False,"method":"isolated acceleration triangulation chooses UV/trim-valid native surface samples; no meshing-error certificate","sampling_deflection":max(span/180,.002),"sampled_face_refs":sorted({r["cad_entity_ref"] for r in rows}),"face_count":len(faces)}


def _stats(samples,domain,target,units,coverage):
    finite=[s for s in samples if s.get("distance") is not None and math.isfinite(s["distance"])];weighted=[s for s in finite if s.get("area_weight",0)>0]
    quantiles=None;rms=None
    if weighted:
        values=np.asarray([s["distance"] for s in weighted]);weights=np.asarray([s["area_weight"] for s in weighted]);order=np.argsort(values);cdf=np.cumsum(weights[order])/sum(weights)
        rms=float(np.sqrt(np.average(values**2,weights=weights)));quantiles={str(q):float(values[order[min(np.searchsorted(cdf,q),len(order)-1)]]) for q in [.5,.9,.95,.99]}
    return {
        "domain_ref":domain,"target_ref":target,
        "sampled_max":max((s["distance"] for s in finite),default=None),
        "area_weighted_rms":rms,"area_weighted_quantiles":quantiles,
        "lower_bound":None,"upper_bound":None,"guarantee":"sampled" if finite else "unavailable",
        "units":units,"samples":samples,
        "witness_refs":[s["id"] for s in sorted(finite,key=lambda r:-r["distance"])[:16]],
        "coverage":coverage,
        "numeric_policy":"ordinary floating/native closest distances are estimates, not rigorous lower witnesses",
        "unavailable_reason":None if finite else "No nonempty opposite boundary or no completed samples"}


def _residual_regions(source,samples,threshold,model_ref):
    by_triangle={}
    for sample in samples:
        if sample.get("distance") is not None and sample["distance"]>threshold:by_triangle.setdefault(sample["triangle_id"],[]).append(sample)
    rows=[]
    for group in connected_components(set(by_triangle),source.adjacency):
        evidence=[s for t in group for s in by_triangle[t]]
        rows.append({
            "id":"residual-"+canonical_digest([source.digest,model_ref,group])[:20],"direction":"mesh_to_cad",
            "triangle_ids":group,"sample_ids":[s["id"] for s in evidence],
            "minimum_distance":min(s["distance"] for s in evidence),
            "maximum_distance":max(s["distance"] for s in evidence),
            "area_estimate":sum(s["area_weight"] for s in evidence),
            "location":max(evidence,key=lambda s:s["distance"])["position"],
            "connectivity":"original exact-incidence adjacency among sampled failing triangles",
            "complete":False,"unprocessed_complement":True,"guarantee":"sampled"})
    return sorted(rows,key=lambda r:-r["maximum_distance"])


def _native_checks(shape,final=False,face_budget=2048):
    if shape is None or shape.isNull():return [{"kind":"required_body","status":"fail","reason":"The CAD revision is empty"}]
    from OCP.BRepCheck import BRepCheck_Analyzer
    from OCP.BRep import BRep_Tool
    solids=shape.Solids();shells=shape.Shells();faces=shape.Faces()
    only_solids=bool(solids) and sum(len(s.Faces()) for s in solids)==len(faces)
    checks=[{"kind":"required_body","status":"pass" if only_solids else "fail","solid_count":len(solids),"reason":None if only_solids else "The target contains no solid or includes standalone construction surfaces"},
            {"kind":"native_brep_validity","status":"pass" if BRepCheck_Analyzer(shape.wrapped,True,False,True).IsValid() else "fail","method":"OCCT exact-method curve-on-surface and native topology checks; not a Hausdorff certificate"},
            {"kind":"closed_positive_solids","status":"pass" if solids and shells and all(BRep_Tool.IsClosed_s(s.wrapped) for s in shells) and all(math.isfinite(s.Volume()) and s.Volume()>0 for s in solids) else "fail"}]
    if final and solids and len(faces)>face_budget:
        checks.append({"kind":"native_self_interference","status":"inconclusive","reason":"Native self-interference face budget exceeded","face_budget":face_budget})
    elif final and solids:
        from OCP.BOPAlgo import BOPAlgo_CheckerSI
        checker=BOPAlgo_CheckerSI();checker.SetNonDestructive(True);checker.SetLevelOfCheck(9);checker.AddArgument(shape.wrapped);checker.Perform()
        complete=not checker.HasErrors();count=int(checker.DS().Interferences().Extent())
        checks.append({"kind":"native_self_interference","status":"inconclusive" if not complete else "pass" if count==0 else "fail","interference_count":count,"method":"OCCT BOPAlgo_CheckerSI level9 non-destructive"})
    return checks


def _result_requirement(requirement,status,reason=None,**values):
    identity=requirement.get("id")
    if not identity:
        try:identity="requirement-"+canonical_digest(requirement)[:16]
        except (ValueError,TypeError):identity="invalid-requirement-"+hashlib.sha256(repr(requirement).encode()).hexdigest()[:16]
    return {"id":identity,"kind":requirement.get("kind"),"mandatory":requirement.get("mandatory",True),"status":status,"reason":reason,**values}


def _numbers(values,count=3):
    a=np.asarray(values,float)
    if a.shape!=(count,) or not np.isfinite(a).all():raise ValueError("Expected finite coordinates")
    return a


def _material_along(shape,starts,step):
    """Where material lies on some parallel lines, each from a start by the same step, as intervals of the distance."""
    import cadquery as cq
    from OCP.BRepAlgoAPI import BRepAlgoAPI_Common
    from OCP.TopTools import TopTools_ListOfShape
    lines,parts=TopTools_ListOfShape(),TopTools_ListOfShape();parts.Append(shape.wrapped);length=float(np.linalg.norm(step))
    for start in starts:lines.Append(cq.Edge.makeLine(cq.Vector(*start),cq.Vector(*(start+step))).wrapped)
    common=BRepAlgoAPI_Common();common.SetArguments(lines);common.SetTools(parts);common.SetNonDestructive(True);common.Build()
    if not common.IsDone():raise RuntimeError("the part could not be intersected with the axis")
    material=cq.Shape.cast(common.Shape());at=lambda vertex:float((np.asarray(vertex.toTuple())-starts[0])@step)/length
    # A line that only touches the part leaves a vertex without an edge.
    return sorted([[min(ends),max(ends)] for edge in material.Edges() if (ends:=[at(v) for v in edge.Vertices()])]+[[at(v)]*2 for v in material.Vertices()])


def _opens(shape,point,direction,radius,reach,tolerance):
    """Whether a bore that ends at a point of its axis is open there: within reach, a place without material all around it."""
    if reach<=tolerance:return False
    side=np.eye(3)[int(np.argmin(np.abs(direction)))];side=np.cross(direction,side);side/=np.linalg.norm(side);across=np.cross(direction,side)
    # Just outside the bore, where every kind of bottom has material from the end of the wall on. No line points along x, y or z, where a face may touch the bore.
    angles=(np.arange(12)+.3)*math.pi/6;end=0.
    around=point+radius*(1+1e-4)*(np.cos(angles)[:,None]*side+np.sin(angles)[:,None]*across)
    for low,high in [*_material_along(shape,around,direction*reach),[reach,reach]]:
        if low-end>tolerance:return True
        end=max(end,high)
    return False


def _cylinder_requirement(shape,requirement):
    import cadquery as cq
    from OCP.BRepAdaptor import BRepAdaptor_Surface
    from OCP.BRepTools import BRepTools
    from OCP.GeomAbs import GeomAbs_Cylinder,GeomAbs_Line
    from OCP.BRepTools import BRepTools_WireExplorer
    from OCP.BRepAdaptor import BRepAdaptor_Curve2d
    from OCP.BRepBndLib import BRepBndLib
    from OCP.Bnd import Bnd_Box,Bnd_Box2d
    from OCP.BndLib import BndLib_Add2dCurve
    origin=_numbers(requirement.get("origin",[0,0,0]));axis=_numbers(requirement["axis"]);axis=axis/np.max(np.abs(axis))
    axis/=np.linalg.norm(axis);radius=float(requirement["radius"]);tolerance=float(requirement.get("tolerance",1e-6))
    bore=requirement["kind"] in {"bore","through_bore"};patches=[];incomplete=[];turn=max(1e-7,tolerance/max(radius,1))
    side=np.eye(3)[int(np.argmin(np.abs(axis)))];side-=axis*(side@axis);side/=np.linalg.norm(side);across=np.cross(axis,side)
    desired=requirement.get("axial_range")
    if desired is not None:desired=np.sort(_numbers(desired,2))
    for index,face in enumerate(shape.Faces()):
        adaptor=BRepAdaptor_Surface(face.wrapped)
        if adaptor.GetType()!=GeomAbs_Cylinder:continue
        cylinder=adaptor.Cylinder();direction=np.asarray(cylinder.Axis().Direction().Coord());point=np.asarray(cylinder.Location().Coord())
        if abs(cylinder.Radius()-radius)>tolerance or np.linalg.norm(np.cross(direction,axis))>max(1e-8,tolerance/max(radius,1)) or np.linalg.norm(np.cross(point-origin,axis))>tolerance:continue
        u0,u1,v0,v1=BRepTools.UVBounds_s(face.wrapped);midpoint=np.asarray(adaptor.Value((u0+u1)/2,(v0+v1)/2).Coord());radial=midpoint-point-direction*np.dot(midpoint-point,direction)
        sign=float(np.dot(face.normalAt(cq.Vector(*midpoint)).toTuple(),radial))
        if bore and sign>=0:continue
        height=lambda v:float((point+direction*v-origin)@axis)
        # A patch between two heights and two angles. Where something is cut out of it, it is no whole wall.
        cuts=[]
        for wire in face.Wires():
            explorer=BRepTools_WireExplorer(wire.wrapped,face.wrapped)
            while explorer.More():
                curve=BRepAdaptor_Curve2d(explorer.Current(),face.wrapped)
                straight=curve.GetType()==GeomAbs_Line
                if straight:
                    line=curve.Line();u,v=line.Location().Coord();d=line.Direction()
                    straight=abs(d.X())<1e-8 and min(abs(u-u0),abs(u-u1))<=turn or abs(d.Y())<1e-8 and min(abs(v-v0),abs(v-v1))<=max(1e-7,tolerance)
                if not straight:
                    box=Bnd_Box2d();BndLib_Add2dCurve.Add_s(curve,0.,box);_,low,_,high=box.Get();cuts.append((low,high))
                explorer.Next()
        if cuts:incomplete.append((index+1,sorted([height(v0),height(v1)])))
        first,later=[math.atan2(q@across,q@side) for q in (np.asarray(adaptor.Value(u,v0).Coord())-origin for u in (u0,u0+min(1.,(u1-u0)/2)))]
        arc=(first if (later-first)%(2*math.pi)<math.pi else first-(u1-u0),u1-u0);low=v0
        for start,end in [*sorted(cuts),(v1,v1)]:
            if start-low>1e-7:
                interval=sorted([height(low),height(start)])
                patches.append((interval,arc,{"face_index":index+1,"axial_range":interval,"radius":cylinder.Radius(),"inward":sign<0},(point,direction)))
            low=max(low,end)
    def whole(arcs):
        """Whether arcs (start, length) leave no gap: another one goes on where each ends."""
        return bool(arcs) and all(any((start+length+turn-other)%(2*math.pi)<=span or span>=2*math.pi-turn for other,span in arcs) for start,length in arcs)
    # One wall may be several patches side by side, such as the two arcs of a drawn circle.
    heights=sorted({value for interval,*_ in patches for value in interval});matches=[];walls=[]
    for low,high in zip(heights,heights[1:]):
        if high-low<=min(tolerance,1e-7):continue
        around=[patch for patch in patches if patch[0][0]<=low and patch[0][1]>=high]
        if whole([arc for _,arc,*_ in around]):
            walls.append([low,high]);matches+=[match for _,_,match,_ in around if match not in matches]
    incomplete+=[(match["face_index"],interval) for interval,_,match,_ in patches if match not in matches]
    if not matches:
        return _result_requirement(requirement,"inconclusive" if incomplete else "fail","Matching exposed cylindrical support has unsupported trims" if incomplete else "No compatible exposed inward bore wall" if bore else "No compatible exposed cylindrical wall",candidate_faces=[index for index,_ in incomplete])
    merged=[]
    for a,b in walls:
        if merged and a<=merged[-1][1]+tolerance:merged[-1][1]=max(merged[-1][1],b)
        else:merged.append([a,b])
    wall=None
    if desired is not None:
        wall=next(([a,b] for a,b in merged if a<=desired[0]+tolerance and b>=desired[1]-tolerance),None)
        cut=[index for index,(a,b) in incomplete if a<desired[1] and b>desired[0]]
        if wall is None:
            return _result_requirement(requirement,"inconclusive" if cut else "fail","Something is cut out of the cylindrical wall within the required axial extent" if cut else "Exposed cylindrical wall does not cover the required axial extent",observed_intervals=merged,candidate_faces=cut)
    if requirement.get("through",requirement["kind"]=="through_bore"):
        # At least as large as the part, whatever mesh the shape may carry.
        box=Bnd_Box();BRepBndLib.Add_s(shape.wrapped,box,False);limits=np.reshape(box.Get(),(2,3))
        corners=np.asarray([[x,y,z] for x in limits[:,0] for y in limits[:,1] for z in limits[:,2]])
        axial=(corners-origin)@axis;span=max(float(np.ptp(axial)),radius,1);low=float(axial.min())-span;high=float(axial.max())+span
        material=[[low+a,low+b] for a,b in _material_along(shape,[origin+axis*low],axis*(high-low))]
        if material and wall is None:return _result_requirement(requirement,"fail","Material obstructs the full bore centerline",observed_intervals=merged)
        if any(a<wall[1]-1e-6 and b>wall[0]+1e-6 for a,b in material):return _result_requirement(requirement,"fail","Material obstructs the bore within its wall",observed_intervals=merged)
        # The axis may run into something else once the bore has come out of its wall.
        for end,sense,beyond in ((wall[0],-1,[-b for _,b in material if b<=wall[0]+1e-6]),(wall[1],1,[a for a,_ in material if a>=wall[1]-1e-6])) if material else ():
            if not beyond:continue
            _,_,match,(point,direction)=min(patches,key=lambda patch:min(abs(value-end) for value in patch[0]));out=direction*(sense if direction@axis>0 else -sense)
            if not _opens(shape,point+direction*((origin+axis*end-point)@direction),out,match["radius"],min(beyond)-sense*end,tolerance):
                return _result_requirement(requirement,"fail",f"The bore does not come out at the end of its wall at {end:.6g} along the axis",observed_intervals=merged)
    return _result_requirement(requirement,"pass",method="actual exposed analytic cylinder/regular trim checks and native through-path intersection",matched_faces=matches)


# The keys each kind of requirement reads as numbers, with their count, and those it needs.
_FEATURE_KEYS={"axis":3,"radius":0,"origin":3,"axial_range":2,"tolerance":0},("axis","radius")
_REQUIREMENT_KEYS={"body_count":({},()),"volume":({"minimum":0,"maximum":0,"tolerance":0},()),"bounds":({"minimum":3,"maximum":3,"tolerance":0},("minimum","maximum")),
                   "cylinder":_FEATURE_KEYS,"bore":_FEATURE_KEYS,"through_bore":_FEATURE_KEYS}
# All that each kind says besides what every requirement has.
REQUIREMENT_KEYS={kind:tuple(numbers) or ("count",) for kind,(numbers,_) in _REQUIREMENT_KEYS.items()}


def check_requirement(requirement):
    """Refuse a requirement that no part could ever be checked against, and name the key at fault and what belongs there."""
    kind=requirement.get("kind")
    if not isinstance(kind,str) or kind not in _REQUIREMENT_KEYS:raise ValueError("kind "+"is missing; it "*(kind is None)+"must be one of "+", ".join(_REQUIREMENT_KEYS))
    keys,needed=_REQUIREMENT_KEYS[kind]
    for key,count in keys.items():
        value=requirement.get(key);expected="a positive number" if key in ("radius","tolerance") else {0:"a number",2:"two different numbers",3:"three numbers [x, y, z]"}[count]
        if value is None and key in needed:raise ValueError(f"{key} is missing; it must be {expected}")
        if key not in requirement or value is None and key=="axial_range":continue
        try:array=np.asarray(value)
        except ValueError:array=np.empty(0)
        if array.shape!=((count,) if count else ()) or array.dtype.kind not in "iuf" or not np.isfinite(array).all() or expected.startswith("a positive") and array<=0 or count==2 and array[0]==array[1]:
            raise ValueError(f"{key} must be {expected}")
    if "axis" in keys and not np.any(requirement["axis"]):raise ValueError("axis must not be [0, 0, 0]")
    if {"minimum","maximum"}<=set(requirement) and np.any(np.greater(requirement["minimum"],requirement["maximum"])):raise ValueError("minimum must not exceed maximum")
    if kind=="body_count":
        count=requirement.get("count",requirement.get("value"))
        if type(count) is not int or count<1:raise ValueError("count must be a positive integer")
    if type(requirement.get("mandatory",True)) is not bool:raise ValueError("mandatory must be true or false")


def requirement_definitions(context):
    """The policy's own requirements, by the ID that stands for each of them in a list."""
    records=context.get("policy",{}).get("requirement_definitions",{})
    return {record["id"]:record for record in records} if isinstance(records,list) else records


def check_requirements(context,target,requirements):
    """Check immutable predicates against the actual target, never fit metadata."""
    if not isinstance(requirements,list):raise ValueError("Requirements must be a list")
    shape=_shape(target.get("shape") if isinstance(target,dict) else target);results=[]
    for requirement in requirements:
        if isinstance(requirement,str):
            definitions=requirement_definitions(context)
            if requirement not in definitions:
                results.append({"id":requirement,"kind":"reference","mandatory":True,"status":"inconclusive","reason":"Unresolved requirement reference"});continue
            requirement={**definitions[requirement],"id":requirement}
        if not isinstance(requirement,dict):raise ValueError("A requirement must be an object or stable ID")
        kind=requirement.get("kind")
        if shape is None or shape.isNull() or not shape.Solids():results.append(_result_requirement(requirement,"fail","Required solid is absent"));continue
        try:
            check_requirement(requirement)
            if kind=="body_count":
                count=requirement.get("count",requirement.get("value"));actual=len(shape.Solids());results.append(_result_requirement(requirement,"pass" if actual==count else "fail",observed=actual,expected=count))
            elif kind=="volume":
                value=sum(context["measure_shape"](s,volume=True)[0] for s in shape.Solids());low=requirement.get("minimum",-math.inf);high=requirement.get("maximum",math.inf);tol=float(requirement.get("tolerance",1e-8))
                status="fail" if value<low-tol or value>high+tol else "inconclusive" if abs(value-low)<=tol or abs(value-high)<=tol else "pass"
                results.append(_result_requirement(requirement,status,observed=value,units=context["units"]+"^3",method="OCCT native volume integrals with declared tolerance",tolerance=tol))
            elif kind=="bounds":
                low=_numbers(requirement["minimum"]);high=_numbers(requirement["maximum"]);actual_low,actual_high=np.reshape(context["measure_bounds"](shape),(2,3));tol=float(requirement.get("tolerance",1e-6))
                status="pass" if np.all(actual_low>=low-tol) and np.all(actual_high<=high+tol) else "fail"
                results.append(_result_requirement(requirement,status,observed={"minimum":actual_low.tolist(),"maximum":actual_high.tolist()},method="extents of the exact surfaces and edges",tolerance=tol))
            else:results.append(_cylinder_requirement(shape,requirement))
        except (ValueError,KeyError,TypeError) as error:results.append(_result_requirement(requirement,"inconclusive",str(error)))
        except Exception as error:results.append(_result_requirement(requirement,"inconclusive",f"Native requirement check did not complete: {error}"))
    return results


def audit_body(shape,*,face_budget=2048):
    """Current-body gates only; unfinished reconstruction never blocks edits."""
    if type(face_budget) is not int or not 1<=face_budget<=20000:raise ValueError("Native face budget must be from 1 to 20,000")
    shape=_shape(shape)
    try:
        checks=_native_checks(shape.copy(mesh=False) if shape is not None else None,True,face_budget)
        status="fail" if any(c["status"]=="fail" for c in checks) else "inconclusive" if any(c["status"]!="pass" for c in checks) else "pass"
        return {"status":status,"checks":checks,"native_geometry_digest":geometry_digest(shape),"scope":"current body validity only; reference agreement and completion obligations are separate","face_budget":face_budget}
    except Exception as error:return {"status":"inconclusive","checks":[{"kind":"native_body_audit","status":"inconclusive","reason":str(error)}],"scope":"current body validity only"}


def _settings(context):
    outer=context.get("policy",{})
    values=outer.get("compare_policy",context.get("compare_policy",{}))
    if "compare_policy" in outer and "compare_policy" in context and values!=context["compare_policy"]:raise ValueError("Inconsistent comparison policy dependencies")
    _policy_fields(values,"compare_policy",{"preview_samples":(16,2048),"final_max_cells":(1,2_000_000),"native_si_face_budget":(1,20000),"feature_pair_budget":(1,2_000_000)},
                   ("sharp_feature_degrees","source_audit","require_material_difference","polygon_sides"))
    if "sharp_feature_degrees" in values:
        v=values["sharp_feature_degrees"]
        if isinstance(v,bool) or not isinstance(v,(int,float)) or not math.isfinite(v) or not 0<v<180:raise ValueError("compare_policy.sharp_feature_degrees must be between 0 and 180")
    if "require_material_difference" in values and type(values["require_material_difference"]) is not bool:raise ValueError("compare_policy.require_material_difference must be true or false")
    sides=values.get("polygon_sides",[])
    if not isinstance(sides,list) or len(sides)>64 or any(type(count) is not int or count<3 for count in sides):raise ValueError("compare_policy.polygon_sides must be a list of up to 64 whole numbers from 3")
    _policy_fields(values.get("source_audit",{}),"compare_policy.source_audit",dict.fromkeys(("max_node_pairs","max_candidate_pairs","max_exact_pairs","max_issues"),(1,10_000_000)))
    return values


def _source_audit(source,policy,deadline=None):
    from mesh_intersections import audit_self_intersections
    budgets=policy.get("source_audit",{})
    allowed={"max_node_pairs","max_candidate_pairs","max_exact_pairs","max_issues"}
    options={k:v for k,v in budgets.items() if k in allowed}
    key=canonical_digest(options)
    if source._audit is not None and source._audit[0]==key:return source._audit[1]
    audit=audit_self_intersections(source.unique,source.indexed,**options,deadline=deadline)
    closed=bool(source.components) and all(len(uses)==2 for uses in source.edges.values())
    oriented=closed and all(uses[0][1]!=uses[1][1] for uses in source.edges.values())
    duplicate=len({tuple(sorted(t)) for t in source.indexed[source.areas>0]})!=int(np.count_nonzero(source.areas))
    links={}
    for (a,b),uses in source.edges.items():
        for vertex in (a,b):
            local=links.setdefault(vertex,{})
            for tid,_ in uses:local.setdefault(tid,set()).update(other for other,_ in uses if other!=tid)
    nonmanifold_vertices=[]
    for vertex,local in links.items():
        if any(len(neighbors)!=2 for neighbors in local.values()) or len(connected_components(set(local),local))!=1:nonmanifold_vertices.append(vertex)
    euler=[];component_bounds=[]
    for group in source.components:
        faces=source.indexed[group];edges={tuple(sorted((int(a),int(b)))) for tri in faces for a,b in zip(tri,np.roll(tri,-1))}
        euler.append(int(len(np.unique(faces))-len(edges)+len(group)))
        xyz=source.faces[group];component_bounds.append((xyz.min(axis=(0,1)),xyz.max(axis=(0,1))))
    disjoint_boxes=all(np.any(a[1]<b[0]) or np.any(b[1]<a[0]) for i,a in enumerate(component_bounds) for b in component_bounds[i+1:])
    result={"intersection_audit":audit,"closed":closed,"orientation_consistent":oriented,"duplicate_faces":duplicate,"nonmanifold_vertex_ids":nonmanifold_vertices,"component_count":len(source.components),"euler_characteristics":sorted(euler),"component_bounds_disjoint":disjoint_boxes,"degenerate_primitive_count":int(np.count_nonzero(source.areas==0)),"reference_unchanged":True}
    if audit.get("reason")!="time_limit":source._audit=(key,result)
    return result


def _original_analysis(context,source):
    """Audit incidence/embedding before rounded physical unit conversion."""
    original=np.asarray(context.get("original_vertices",source.vertices),float)
    if original.shape!=source.vertices.shape or not np.isfinite(original).all():raise ValueError("Original reference coordinates are unavailable or inconsistent")
    if np.array_equal(original,source.vertices):return source,source,True
    key=hashlib.sha256(original.tobytes()+source.triangles.tobytes()).hexdigest()
    prior=getattr(source,"_original_analysis",None)
    if prior is None or prior.digest!=key:
        prior=_Source(original,source.triangles,key,build_index=False);source._original_analysis=prior
    _,representatives=np.unique(original,axis=0,return_index=True)
    working=copy.copy(prior)
    working.vertices=source.vertices;working.faces=source.faces;working.unique=source.vertices[representatives];working.span=source.span
    # Incidence cannot be inferred after a conversion collapses distinct source
    # positions. Keep original predicates and withhold resolved feature semantics.
    stable=len(working.unique)==len(source.unique) and np.array_equal(prior.areas>0,source.areas>0)
    return prior,working,stable


def _native_euler(shape):
    from OCP.BRep import BRep_Tool
    return sorted(len(shell.Vertices())-sum(not BRep_Tool.Degenerated_s(e.wrapped) for e in shell.Edges())+sum(2-len(f.Wires()) for f in shell.Faces()) for shell in shape.Shells())


def _protected_checks(source,shape,context,deadline=None):
    """Sharp edges are a separate mandatory feature baseline (see mesh_edges)."""
    from mesh_edges import OutOfPairs,match_edges
    policy=_settings(context);degrees=float(policy.get("sharp_feature_degrees",30))
    if not 0<degrees<180:raise ValueError("Sharp feature threshold must be between 0 and 180 degrees")
    check={"kind":"observed_sharp_features","threshold_degrees":degrees,
           "scope":"reference edges folded by at least the threshold (sharp_feature_degrees)",
           "method":"facing CAD faces and distance along mesh and CAD edges, in both directions; facets that are chords of smooth CAD faces are left to the continuous comparison"}
    signs=np.ones(len(source.triangles))
    for group in source.components:
        values=source.faces[group];shifted=values-values.mean(axis=(0,1))
        terms=np.einsum("ij,ij->i",shifted[:,0],np.cross(shifted[:,1],shifted[:,2]));v=math.fsum(float(t) for t in terms)
        uncertainty=64*np.finfo(float).eps*float(np.sum(np.abs(terms)))
        if abs(v)<=uncertainty:return {**check,"status":"inconclusive","reason":"Outward source orientation is numerically unresolved"}
        signs[group]=1 if v>=0 else -1
    def clock():
        if _late(deadline):raise TimeoutError
    try:return {**check,**match_edges(source,signs,shape,allowance=float(context["max_deviation"]),angle=math.radians(degrees),budget=int(policy.get("feature_pair_budget",1_000_000)),clock=clock)}
    except TimeoutError:return _unfinished("observed_sharp_features")
    except OutOfPairs:return {**check,"status":"inconclusive","reason":"More mesh and CAD edges lie near each other than feature_pair_budget allows"}


def _representation(context,source,shape,target):
    record=target.get("representation",{})
    if record.get("status") in {"faceted","triangle_wrapping","rejected"}:return {"kind":"reconstructed_representation","status":"fail","reason":"Faceted source wrapping is not a reconstructed CAD deliverable"}
    if record.get("source_hash") not in (None,context["source_hash"]):return {"kind":"reconstructed_representation","status":"inconclusive","reason":"Representation provenance belongs to a different source"}
    method=record.get("method")
    if record.get("status")=="reconstructed_brep" and method=="typed_cad_construction":
        operations=record.get("operations",[])
        forbidden={"triangle_mesh","mesh_to_brep","per_triangle_faces","faceted_import","triangle_spline_wrapping"}
        if any(isinstance(op,dict) and (op.get("kind") in forbidden or op.get("operation") in forbidden or op.get("per_triangle") is True) for op in operations):return {"kind":"reconstructed_representation","status":"fail","reason":"Construction provenance repeats source triangles"}
        return {"kind":"reconstructed_representation","status":"pass","method":"host typed compact CAD construction provenance","operations":operations}
    if record.get("status")=="reconstructed_brep" and method=="authored_program":return _authored_representation(context,source,shape,target.get("authored_program"))
    return {"kind":"reconstructed_representation","status":"inconclusive","reason":"Reconstructed regional construction provenance is unavailable or unsupported"}


def _repeated_facets(source,shape,allowance):
    """The CAD faces that repeat flat facets of the source, not the surface or profile behind them.

    Their corners are vertices of the source. They split a flat area into
    triangles, or lie amid others like them, each meeting three or more at a
    shallow angle, as the chords of a round surface do. The sides of a prism or
    pyramid over any polygon do neither.
    """
    from OCP.BRep import BRep_Tool
    from OCP.BRepAdaptor import BRepAdaptor_Curve,BRepAdaptor_Surface
    from OCP.BRepTools import BRepTools_WireExplorer
    from OCP.GeomAbs import GeomAbs_Line,GeomAbs_Plane
    from OCP.TopoDS import TopoDS,TopoDS_Iterator
    from scipy.spatial import cKDTree
    outlines=[]
    for index,face in enumerate(shape.Faces()):
        wires=TopoDS_Iterator(face.wrapped)
        if not wires.More():continue
        wire=TopoDS.Wire(wires.Value());wires.Next()
        if wires.More():continue
        walk,corners,straight=BRepTools_WireExplorer(wire,face.wrapped),[],True
        while walk.More():
            straight=straight and BRepAdaptor_Curve(walk.Current()).GetType()==GeomAbs_Line
            corners.append(BRep_Tool.Pnt_s(walk.CurrentVertex()).Coord());walk.Next()
        flat=straight and BRepAdaptor_Surface(face.wrapped,False).GetType()==GeomAbs_Plane
        if len(corners)==3 or len(corners)>3 and flat:outlines.append((index,flat,np.asarray(corners)))
    if len(outlines)<_REPEATED_FACETS:return []
    gaps,vertices=cKDTree(source.unique).query(np.concatenate([corners for _,_,corners in outlines]))
    triangles=None;sides={};first=0
    for number,(_,flat,corners) in enumerate(outlines):
        found=slice(first,first+len(corners));first=found.stop;ids=vertices[found].tolist()
        if gaps[found].max()>allowance or len(set(ids))<len(ids):continue
        if not flat:
            # A curved patch as small as one facet is that facet in disguise.
            if triangles is None:triangles={tuple(sorted(row)) for row in source.indexed.tolist()}
            if tuple(sorted(ids)) not in triangles:continue
        offsets=corners-corners.mean(axis=0);along=np.roll(corners,-1,axis=0)-corners
        inward=np.cross(np.cross(offsets,np.roll(offsets,-1,axis=0)).sum(axis=0),along);length=np.linalg.norm(inward,axis=1)
        if not length.all():continue
        for a,b,direction in zip(ids,ids[1:]+ids[:1],inward/length[:,None]):sides.setdefault((min(a,b),max(a,b)),[]).append((number,direction))
    shallow=np.zeros(len(outlines),dtype=int);split=np.zeros(len(outlines),dtype=bool)
    for uses in sides.values():
        if len(uses)!=2:continue
        (one,a),(other,b)=uses;turn=float(-a@b)
        if turn>=math.cos(math.radians(30)):shallow[[one,other]]+=1
        if turn>=math.cos(math.radians(1)) and len(outlines[one][2])==len(outlines[other][2])==3:split[[one,other]]=True
    return [(outlines[number][0]+1,outlines[number][2].mean(axis=0).tolist()) for number in np.flatnonzero(split|(shallow>=3)).tolist()]


# Fewer can be a detail that is flat by itself. A box from triangles has 12.
_REPEATED_FACETS=6


def _authored_representation(context,source,shape,program):
    """Judge an authored program by the faces it builds, however it builds them."""
    import ast
    def result(status,**details):return {"kind":"reconstructed_representation","status":status,**details}
    try:tree=ast.parse(program or "")
    except (SyntaxError,ValueError):return result("inconclusive",reason="The authored program is not valid Python")
    if not tree.body:return result("inconclusive",reason="The authored program is unavailable")
    # Replacing one of LAD's helpers would change what later typed edits build.
    from mesh_edits import replaced_names
    replaced=replaced_names(program)
    if replaced:return result("inconclusive",reason=f"Names that start with _lad_recon belong to LAD, whose helpers a program can call but not change: {', '.join(replaced)}. Leave out such definitions and use other names")
    repeated=_repeated_facets(source,shape,float(context["max_deviation"]))
    if len(repeated)>=_REPEATED_FACETS:
        place=", ".join(f"{value:.6g}" for value in repeated[0][1])
        return result("inconclusive",repeated_facet_count=len(repeated),repeated_facets=[{"cad_face_index":index,"location":location} for index,location in repeated[:50]],
                      reason=f"{len(repeated)} of the result's {len(shape.Faces())} faces repeat flat facets of the reference, one of them at ({place}). Build the surface or profile that the facets approximate instead, or if the design itself has these flat faces, build it with typed edits from an empty revision")
    return result("pass",method="corners and folds of the faces that the authored program builds",source_hash=context["source_hash"])


def _requirements(context,target,key):
    result=[];seen=set()
    for values in (context.get("policy",{}).get(key,[]),target.get("state",{}).get(key,[]),target.get(key,[])):
        if not isinstance(values,list):raise ValueError(key+" must be a list")
        for value in values:
            identity=value if isinstance(value,str) else value.get("id") or canonical_digest(value)
            if identity not in seen:result.append(value);seen.add(identity)
    return result


def _chords(sides,radius,allowance,tolerance):
    """Which flat sides may be chords of a round surface, and how far the farthest lies from the circle through their corners.

    The sides are given by the places of their corners about the circle's
    centre. A chord is no farther from the circle than the allowance. If it is one
    of more than twelve in a full turn, it may be twice as far, since a round
    surface halfway between corners and middles then still passes. And three or
    more chords follow each other. The chamfers of a square block, whose corners
    also lie on one circle, stand alone.
    """
    arcs=[];same=4*tolerance/radius
    for index,places in sides.items():
        angles=np.sort(np.arctan2(places[:,1],places[:,0]));angles=angles[(angles-np.roll(angles,1))%(2*math.pi)>same]
        if len(angles)!=2:continue
        start,width=(angles[0],angles[1]-angles[0]) if angles[1]-angles[0]<=math.pi else (angles[1],angles[0]-angles[1]+2*math.pi)
        depth=radius*(1-math.cos(width/2))
        if depth<=allowance*(2 if width<2*math.pi/12.5 else 1):arcs.append((index,start,start+width,depth))
    if not arcs:return [],0.
    _,starts,ends,depths=map(np.asarray,zip(*arcs));follows=np.abs((starts-ends[:,None]+math.pi)%(2*math.pi)-math.pi)<=same
    linked=follows|follows.T;runs=[group for group in connected_components(range(len(arcs)),[np.flatnonzero(row).tolist() for row in linked]) if len(group)>=3]
    chosen=[number for group in runs for number in group]
    return sorted(arcs[number][0] for number in chosen),float(max((depths[number] for number in chosen),default=0.))


def _circular_strip_check(source,shape,allowance,polygons=(),deadline=None):
    """Do not approve replayed circular tessellation strips as compact CAD.

    Co-circular source contours do not prove original intent. A polygonal result
    in this ambiguous case remains inconclusive, rather than a false accusation
    that every many-sided mechanical profile is a faceted reconstruction. The
    policy can declare the numbers of sides that polygons have by design.
    """
    tolerance=max(source.span*3e-6,1e-10);supports=[];seen=set();directions={}
    for normal,area in zip(source.normals,source.areas):
        if not area:continue
        normal=normal if normal[np.argmax(np.abs(normal))]>=0 else -normal
        key=tuple(np.round(normal,3))
        if key not in directions:directions[key]=[0.,np.zeros(3)]
        directions[key][0]+=float(area);directions[key][1]+=normal*area
    axes=[value[1]/np.linalg.norm(value[1]) for value in sorted(directions.values(),key=lambda value:-value[0])[:12]]
    for axis in axes:
        signature=tuple(np.round(axis,6))
        if signature in seen:continue
        if _late(deadline):return _unfinished("circular_tessellation_replay",suspect_supports=supports)
        seen.add(signature);axial=source.unique@axis;low,high=float(axial.min()),float(axial.max())
        if high-low<=tolerance:continue
        levels=source.faces@axis;cap=(np.max(np.abs(levels-low),axis=1)<=tolerance)|(np.max(np.abs(levels-high),axis=1)<=tolerance)
        side=(~cap)&(source.areas>0)
        if not np.any(side) or np.max(np.abs(source.normals[side]@axis))>1e-4:continue
        rim={}
        for edge,uses in source.edges.items():
            if len(uses)==2 and bool(cap[uses[0][0]])!=bool(cap[uses[1][0]]) and max(abs(axial[v]-low) for v in edge)<=tolerance:
                for a,b in (edge,edge[::-1]):rim.setdefault(a,set()).add(b)
        remaining=set(rim)
        while remaining:
            if _late(deadline):return _unfinished("circular_tessellation_replay",suspect_supports=supports)
            first=min(remaining);remaining.remove(first);queue=[first];group=[first]
            while queue:
                current=queue.pop()
                for neighbor in rim[current]&remaining:remaining.remove(neighbor);queue.append(neighbor);group.append(neighbor)
            if len(group)<8 or len(group) in polygons or any(len(rim[v])!=2 for v in group):continue
            points=source.unique[group];origin=points.mean(axis=0);basis=np.eye(3)[int(np.argmin(np.abs(axis)))];x=basis-axis*float(axis@basis);x/=np.linalg.norm(x);y=np.cross(axis,x)
            xy=np.column_stack(((points-origin)@x,(points-origin)@y));matrix=np.column_stack((2*xy,np.ones(len(xy))))
            fitted,_,rank,_=np.linalg.lstsq(matrix,np.sum(xy*xy,axis=1),rcond=None)
            radius2=float(fitted[2]+fitted[:2]@fitted[:2])
            if rank<3 or radius2<=0:continue
            radius=math.sqrt(radius2);center=origin+x*fitted[0]+y*fitted[1]
            if np.max(np.abs(np.linalg.norm(xy-fitted[:2],axis=1)-radius))>tolerance:continue
            sides={}
            for index,face in enumerate(shape.Faces()):
                if face.geomType()!="PLANE":continue
                vertices=np.asarray([v.toTuple() for v in face.Vertices()])
                if len(vertices)<3:continue
                offset=vertices-center;z=offset@axis
                if np.ptp(z)<=tolerance or min(z)<-tolerance or max(z)>high-low+tolerance:continue
                radial=np.linalg.norm(offset-z[:,None]*axis,axis=1)
                if np.max(np.abs(radial-radius))<=tolerance:sides[index+1]=np.column_stack((offset@x,offset@y))
            strips,depth=_chords(sides,radius,allowance,tolerance)
            if strips:supports.append({"axis":axis.tolist(),"circle_center":center.tolist(),"radius":radius,"source_rim_vertex_count":len(group),"candidate_planar_strip_faces":strips,"distance_from_circle":depth})
    reason=None
    if supports:
        first=supports[0];place=", ".join(f"{round(value,6)+0:.6g}" for value in first["circle_center"]);counts=sorted({support["source_rim_vertex_count"] for support in supports})
        reason=(f"{len(first['candidate_planar_strip_faces'])} flat sides around ({place}) lie within {first['distance_from_circle']:.3g} mm of a circle of radius {first['radius']:.6g} mm, as the facets of a round surface do. "
                f"If the design is round there, build the round surface. If it is meant to have these flat sides, open the mesh again with \"polygon_sides\":{counts} in the policy's compare_policy and build the design there")
    return {"kind":"circular_tessellation_replay","status":"inconclusive" if supports else "pass","suspect_supports":supports,"reason":reason,"method":"source rim incidence/circle evidence plus actual exposed planar strips no farther from the circle than the chords of an acceptable round surface; face count alone is not used"}


def _identified(report):
    report["comparison_id"]="comparison-"+canonical_digest({k:v for k,v in report.items() if k!="comparison_id"})[:24]
    return report


def compare(context,target,scope="all",quality="preview",*,resolve_evidence=None,deadline=None,interim=lambda report:None):
    """Compare a reference with a CAD target. The scope names a region like an inspection query does.

    A final comparison stops at `deadline`, a time.monotonic(), with what it has
    established. Native checks cannot be stopped: before one, `interim`
    receives the report that stands if it takes too long.
    """
    if quality not in {"preview","final"}:raise ValueError("Comparison quality must be preview or final")
    settings=_settings(context);source=_reference(context);target=dict(target) if isinstance(target,dict) else {"shape":target}
    shape=_shape(target.get("shape"));model_ref=target.get("id",target.get("model_ref","unidentified-native-result"));native_digest=geometry_digest(shape)
    if target.get("units",context["units"])!=context["units"]:raise ValueError("CAD target and reference coordinate units differ")
    geometry_hash=target.get("geometry_hash",native_digest);context_revision=context.get("context_revision",context.get("revision",context.get("id")))
    ids,clipped,whole,domains=_scope(context,source,scope,resolve_evidence);units=context["units"];policy=context.get("policy",{})
    budget=settings.get("preview_samples",256)
    if type(budget) is not int or not 16<=budget<=2048:raise ValueError("preview_samples must be between 16 and 2048")
    source_rows=_source_samples(source,ids,budget,clipped);cad_rows=[];limitations=[] if len(ids) or domains["cad_face_refs"] else ["The scope contains no triangle of the reference, so nothing was compared"];methods=["deterministic original-triangle interior sampling","native bounded-boundary minimum-distance estimates","original-triangle BVH closest-point estimates"]
    faces=shape.Faces() if shape is not None and not shape.isNull() else []
    refs=target.get("cad_face_refs") or [f"{model_ref}/face/{i+1}" for i in range(len(faces))]
    if len(refs)!=len(faces):raise ValueError("CAD face reference count does not match exact target faces")
    selected_cad=domains.get("cad_face_refs")
    if selected_cad is not None and (not isinstance(selected_cad,list) or not all(isinstance(r,str) and r in refs for r in selected_cad)):raise ValueError("Unknown or stale revision-scoped CAD face reference")
    if faces:
        import cadquery as cq
        boundary=cq.Compound.makeCompound(faces);sampling=_share(deadline,.25)
        for row in source_rows:
            if _late(sampling):row.update(distance=None,unavailable_reason="Time ran out before this sample was measured");continue
            try:distance,witness,entity=_nearest_cad(row["position"],boundary,faces,refs);row.update(distance=distance,nearest_position=witness,nearest_cad_entity_ref=entity)
            except Exception as error:row.update(distance=None,unavailable_reason=str(error))
        try:
            cad_rows,cad_coverage=_cad_samples(shape,refs,budget,source.span)
            explicit=domains.get("cad_face_refs")
            if not whole:
                if explicit is None:cad_rows=[];cad_coverage.update(reason="A mesh-only local scope does not define reverse CAD coverage",sampled_face_refs=[])
                else:cad_rows=[r for r in cad_rows if r["cad_entity_ref"] in set(explicit)]
            for row in cad_rows:
                distance,witness,triangle,bary=source.closest(np.asarray(row["position"]));row.update(distance=distance,nearest_position=witness.tolist(),triangle_id=triangle,nearest_barycentric=bary.tolist())
        except Exception as error:cad_coverage={"complete":False,"reason":str(error)};limitations.append("CAD sampling incomplete: "+str(error))
    else:
        for row in source_rows:row.update(distance=None,unavailable_reason="The current CAD body is empty")
        cad_coverage={"complete":False,"reason":"No exposed CAD boundary"}
    sampled=sorted({r["triangle_id"] for r in source_rows if r.get("distance") is not None});unprocessed=np.setdiff1d(ids,np.asarray(sampled,dtype=np.int64))
    source_coverage={
        "complete":False,"requested_triangle_count":len(ids),
        "processed_triangle_count":len(sampled),"processed_triangle_ranges":triangle_ranges(sampled),
        "unprocessed_triangle_count":len(unprocessed),"unprocessed_triangle_ranges":triangle_ranges(unprocessed),
        "source_samples_reusable":True,
        "sampling_fingerprint":canonical_digest([source.digest,ids.tolist(),budget,*([clipped] if clipped else [])]),
        "surface_interiors_sampled":True,"component_count":len(source.components),
        "component_guard_budget":max(1,budget//4),"guarantee":"sampled; no whole-cell acceptance claim"}
    m2c=_stats(source_rows,{"source_hash":context["source_hash"],**domains},{"geometry_hash":geometry_hash,"native_geometry_digest":native_digest,"boundary":"all exposed target faces"},units,source_coverage)
    c2m=_stats(cad_rows,{"model_ref":model_ref,"cad_face_refs":domains.get("cad_face_refs","all")},{"source_hash":context["source_hash"],"triangles":"all original triangles including interiors and lower-dimensional images"},units,cad_coverage)
    residuals=_residual_regions(source,source_rows,float(context["max_deviation"]),model_ref)
    if not faces and len(ids):
        residuals=[{"id":"unexplained-empty-"+canonical_digest([source.digest,group])[:20],"direction":"mesh_to_cad","category":"unexplained","triangle_ids":group,"sample_ids":[],"minimum_distance":None,"maximum_distance":None,"reason":"The current CAD boundary is empty","complete":True,"guarantee":"unavailable"} for group in connected_components(set(ids.tolist()),source.adjacency)]
    m2c["residual_regions"]=residuals;c2m["residual_regions"]=[]
    for face_ref in sorted({r["cad_entity_ref"] for r in cad_rows}):
        rows=[r for r in cad_rows if r["cad_entity_ref"]==face_ref and r["distance"]>context["max_deviation"]]
        if rows:
            c2m["residual_regions"].append({
                "id":"cad-residual-"+canonical_digest([geometry_hash,face_ref])[:20],"direction":"cad_to_mesh",
                "cad_entity_refs":[face_ref],"sample_ids":[r["id"] for r in rows],
                "triangle_ids":sorted({r["triangle_id"] for r in rows}),
                "minimum_distance":min(r["distance"] for r in rows),
                "maximum_distance":max(r["distance"] for r in rows),"complete":False,"guarantee":"sampled"})
    validity=_native_checks(shape,False);representation=_representation(context,source,shape,target) if faces else {"kind":"reconstructed_representation","status":"not_evaluated","reason":"No current CAD boundary"}
    completion=check_requirements(context,target,_requirements(context,target,"completion_obligations"));invariants=check_requirements(context,target,_requirements(context,target,"active_invariants"));constraints=check_requirements(context,target,_requirements(context,target,"constraints"))
    feature_checks={"completion_obligations":completion,"active_invariants":invariants,"constraints":constraints,"observed_features":{"status":"not_evaluated","reason":"Protected source topology is a final-only computation"}}
    material={"available":False,"assumptions":policy.get("reference_interpretation",{"material":"unknown"}),"estimates_or_bounds":None,"ambiguous_regions":[],"reason":"Unsigned surface distances are supplied; signed material differences are not computed"}
    report={
        "comparison_id":None,"context_revision":context_revision,"source_hash":context["source_hash"],
        "model_ref":model_ref,"geometry_hash":geometry_hash,"native_geometry_digest":native_digest,
        "scope_requested":scope,
        "scope_completed":{"source_sample_count":len(sampled),"cad_sample_count":len(cad_rows),
                           "whole_continuous_cover":False},
        "scope_unknown":{"source_triangle_count":len(unprocessed),
                         "reverse_domain_unspecified":not whole and domains.get("cad_face_refs") is None},
        "quality_requested":quality,"units":units,"methods_used":methods,
        "geometry":{
            "mesh_to_cad":m2c,"cad_to_mesh":c2m,
            "symmetric":{"lower_bound":None,"upper_bound":None,"decision":"not_evaluated","guarantee":"sampled"},
            "discrepancies":residuals+c2m["residual_regions"]},
        "source_samples":source_rows,"validity_checks":validity,"representation_checks":[representation],
        "feature_checks":feature_checks,"material":material,
        "reference_assumptions":{
            "source":"immutable original triangle surface set",
            "comparison_arithmetic_margin":context.get("conversion_arithmetic_margin",0),
            "material_interpretation":policy.get("reference_interpretation",{"material":"unknown"})},
        "acceptance":"not_evaluated","limitations":limitations,
        "dependencies":{"context_revision":context_revision,"source_hash":context["source_hash"],
                        "geometry_hash":geometry_hash,"native_geometry_digest":native_digest,
                        "policy_fingerprint":canonical_digest(policy)},
        "provenance":{
            "parameters":{"scope":scope,"quality":quality},
            "algorithm_versions":{"compare":"iterative-compare-1","bounds":"adaptive-outward-native-surfaces-3"},
            "reference_samples":source_coverage["sampling_fingerprint"]}}
    if quality=="final" and whole:
        _final(context,shape,refs,source,report,deadline,interim)
    elif quality=="final":report["limitations"].append("A local comparison cannot approve whole-reconstruction acceptance")
    return _identified(report)


def _suspects(report,refs,allowance):
    """The samples farthest beyond the allowance. Their distances are estimates, so mesh_bounds has to prove one."""
    def beyond(key):return heapq.nlargest(3,(s for s in report["geometry"][key]["samples"] if s.get("distance") is not None and s["distance"]>allowance),key=lambda s:s["distance"])
    found=[(s["distance"],"source",s["triangle_id"],s["barycentric"]) for s in beyond("mesh_to_cad")]+[(s["distance"],"result",refs.index(s["cad_entity_ref"]),s["position"]) for s in beyond("cad_to_mesh")]
    return [suspect for _,*suspect in sorted(found,key=lambda row:-row[0])]


def _record_bounds(report,bounds):
    report["methods_used"].append(bounds["report"]["error_verification_method"])
    geometry=report["geometry"];directions=[geometry["mesh_to_cad"],geometry["cad_to_mesh"]]
    for direction,name in zip(directions,("source_to_result_deviation","result_to_source_deviation")):
        value=bounds["report"][name]
        direction.update(lower_bound=value["lower_bound"],upper_bound=value["upper_bound"],guarantee="bounded" if value["complete"] else "partial_bounds" if value["lower_bound"] else "unavailable",continuous_coverage={"complete":value["complete"],"processed_cells":value["processed_cells"]},bound_method=value["method"])
    uppers=[direction["upper_bound"] for direction in directions]
    geometry["symmetric"]={"lower_bound":max(direction["lower_bound"] for direction in directions),"upper_bound":max(uppers) if all(v is not None for v in uppers) else None,
                           "decision":"pass" if bounds["accepted"] else "fail" if bounds["refuted"] else "inconclusive","guarantee":"bounded" if bounds["accepted"] else "partial_bounds"}
    geometry["verification_issues"]=bounds["issues"]
    report["scope_completed"]["whole_continuous_cover"]=bool(bounds["accepted"])


def _final(context,shape,refs,source,report,deadline,interim):
    policy=context.get("policy",{});checks=[]
    settings=_settings(context)
    def stands(explanation,*unfinished):
        issue={"code":"TIME_LIMIT","explanation":explanation+" This neither accepts nor rejects the result."}
        interim(_identified({**report,"acceptance":"inconclusive","validity_checks":[*report["validity_checks"],*unfinished],
                             "geometry":{**report["geometry"],"verification_issues":[issue]}}))
    stands("Time ran out during the CAD kernel's checks of the result, before its surfaces were compared with the source. A result with fewer and simpler faces is checked faster.",_unfinished("native_self_interference"))
    body=audit_body(shape,face_budget=int(settings.get("native_si_face_budget",2048)))
    report["validity_checks"]=body["checks"]
    if body["status"]=="fail":report["acceptance"]="fail";return
    if shape is None or not shape.Faces():report["acceptance"]="fail";return
    def measure(**options):
        from mesh_bounds import verify
        return verify(source.faces,shape.copy(mesh=False),float(context["max_deviation"]),max_cells=settings.get("final_max_cells",2_000_000),
                      arithmetic_margin=float(context.get("conversion_arithmetic_margin",0)),deadline=deadline,welded=(source.unique,source.indexed),**options)
    suspects=_suspects(report,refs,float(context["max_deviation"]))
    if suspects:
        bounds=measure(suspects=suspects)
        if bounds["refuted"]:_record_bounds(report,bounds);report["acceptance"]="fail";return
    audit_source,feature_source,conversion_stable=_original_analysis(context,source)
    audit=_source_audit(audit_source,settings,_share(deadline,.5));report["reference_assumptions"]["source_audit"]={**audit,"predicates_frame":"original represented source coordinates before positive uniform unit conversion","working_incidence_preserved":conversion_stable}
    interpretation=policy.get("reference_interpretation",{})
    if not conversion_stable:checks.append({"kind":"reference_material_interpretation","status":"inconclusive","reason":"Unit conversion cannot preserve source incidence/feature resolution at the working precision"})
    elif interpretation.get("material")!="oriented_closed_boundary":checks.append({"kind":"reference_material_interpretation","status":"inconclusive","reason":"Reference material and cavity interpretation has not been accepted"})
    elif not audit["closed"] or not audit["orientation_consistent"] or audit["duplicate_faces"] or audit["nonmanifold_vertex_ids"]:checks.append({"kind":"reference_material_interpretation","status":"inconclusive","reason":"Source closure/orientation/manifold prerequisites remain unresolved"})
    elif audit["intersection_audit"].get("pairs"):checks.append({"kind":"reference_material_interpretation","status":"inconclusive","reason":"The source mesh intersects itself. The pairs of the source audit are triangles that meet elsewhere than in a shared edge or corner"})
    elif audit["intersection_audit"].get("reason")=="time_limit":checks.append(_unfinished("reference_material_interpretation"))
    elif audit["intersection_audit"]["status"]!="complete":checks.append({"kind":"reference_material_interpretation","status":"inconclusive","reason":"The source mesh was not fully checked for intersections with itself: the source audit reached its limit of work. It found none before that"})
    elif audit["component_count"]==1 and interpretation.get("nesting") in {"single_component","explicit"}:checks.append({"kind":"reference_material_interpretation","status":"pass","assumption":"One closed embedded orientable source boundary denotes its enclosed material"})
    elif interpretation.get("nesting")=="explicit" and audit["component_bounds_disjoint"]:checks.append({"kind":"reference_material_interpretation","status":"pass","assumption":"Explicit separate bodies with disjoint source boundary bounds"})
    else:checks.append({"kind":"reference_material_interpretation","status":"inconclusive","reason":"Nested/contacting source shell material semantics require an unsupported explicit shell interpretation"})
    if checks[-1]["status"]=="pass":
        expected=audit["euler_characteristics"];observed=_native_euler(shape);count=len(shape.Solids())
        checks.append({"kind":"interpreted_source_topology","status":"pass" if expected==observed and count==audit["component_count"] else "fail","source_euler_characteristics":expected,"cad_euler_characteristics":observed,"expected_body_count":audit["component_count"],"actual_body_count":count})
        report["feature_checks"]["observed_features"]=_protected_checks(feature_source,shape,context,_share(deadline,.5));checks.append(report["feature_checks"]["observed_features"])
    report["validity_checks"].extend(checks)
    circular=_circular_strip_check(feature_source,shape,float(context["max_deviation"]),settings.get("polygon_sides",()),_share(deadline,.5));report["representation_checks"].append(circular)
    all_checks=list(report["validity_checks"])+report["representation_checks"]
    for key in ("completion_obligations","active_invariants","constraints"):all_checks.extend(c for c in report["feature_checks"][key] if c.get("mandatory",True))
    if any(c["status"]=="fail" for c in all_checks):report["acceptance"]="fail";return
    # The program or the policy has to change before any pass, whatever the distances are.
    unresolved=next((check for check in report["representation_checks"] if check["status"]!="pass" and check.get("reason")!=_OUT_OF_TIME),None)
    if unresolved is not None:
        report["geometry"]["verification_issues"]=[{"code":"NOT_MEASURED","explanation":f"The distances were sampled but not bounded, because the {unresolved['kind']} check does not pass yet."}]
        report["acceptance"]="inconclusive";return
    stands("Time ran out during the continuous comparison, before it could report its bounds.")
    bounds=measure();_record_bounds(report,bounds);geometric_pass=bounds["accepted"]
    if settings.get("require_material_difference",False):all_checks.append({"status":"inconclusive","kind":"signed_material_difference"});report["limitations"].append("Mandatory signed material-difference bounds are not implemented")
    report["acceptance"]="fail" if bounds["refuted"] else "pass" if geometric_pass and all(c["status"]=="pass" for c in all_checks) else "inconclusive"
