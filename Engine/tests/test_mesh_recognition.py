"""Optional regional recognizers produce reusable alternatives, never solids."""
import copy
import hashlib
import math
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

import numpy as np
import cadquery as cq

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import mesh_recognition
from mesh_inspect import inspect
from mesh_edits import compile_edit
from mesh_fit import fit
from mesh_tools import open_reference
import worker


def context(mesh):
    return {"id":"recognition-context","source_hash":hashlib.sha256(repr(mesh).encode()).hexdigest(),"units":"mm","max_deviation":.03,"source_kind":"cad_tessellation",**mesh}


def mesh_for(shape):
    vertices,triangles=shape.tessellate(.08,.15)
    return {"vertices":[v.toTuple() for v in vertices],"triangles":triangles}


def stl_mesh(shape,deflection=.1,angle=.3,turned=False):
    """The shape as a single-precision STL holds it, optionally off every axis."""
    vertices,triangles=shape.copy(mesh=False).tessellate(deflection,angle)
    points=np.asarray([v.toTuple() for v in vertices])
    if turned:
        axis=np.array([1,2,3])/math.sqrt(14);cross=np.cross(np.eye(3),axis)
        points=points@(np.eye(3)+math.sin(.7)*cross+(1-math.cos(.7))*cross@cross)+[13.7,-41.3,8.9]
    corners=points.astype(np.float32)[np.asarray(triangles)].reshape(-1,3)
    return {"vertices":corners.astype(float).tolist(),"triangles":np.arange(len(corners)).reshape(-1,3).tolist()}


def moved(points,size=1.,at=(13.7,-41.3,8.9)):
    """Points turned and shifted off every axis, in single precision."""
    axis=np.array([1,2,3])/math.sqrt(14);cross=np.cross(np.eye(3),axis)
    points=np.asarray(points)@(np.eye(3)+math.sin(.7)*cross+(1-math.cos(.7))*cross@cross)+np.array(at)*size
    return points.astype(np.float32).astype(float)


def turned_mesh(profile,count,size=1.,at=(13.7,-41.3,8.9)):
    """The surface that a profile of (radius, height) describes around an axis, off every axis."""
    angles=2*math.pi*np.arange(count)/count
    rings=np.array([[[r*size*math.cos(a),r*size*math.sin(a),z*size] for a in angles] for r,z in profile])
    here,there=np.arange(count),(np.arange(count)+1)%count
    triangles=[]
    for level,((first,_),(second,_)) in enumerate(zip(profile,profile[1:])):
        a,b=level*count,(level+1)*count
        if first>1e-9:triangles.append(np.column_stack((a+here,a+there,b+here)))
        if second>1e-9:triangles.append(np.column_stack((a+there,b+there,b+here)))
    corners=moved(rings.reshape(-1,3),size,at)[np.concatenate(triangles)].reshape(-1,3)
    return {"vertices":corners.tolist(),"triangles":np.arange(len(corners)).reshape(-1,3).tolist()}


def drilled_plate(radii,count,pitch,blind=0.,height=5.):
    """A closed square plate with a grid of holes, every other one `blind` deep if that is given."""
    side=round(math.sqrt(len(radii)));angles=2*math.pi*np.arange(count)/count
    ring=np.column_stack((np.cos(angles),np.sin(angles)));edge=ring/np.abs(ring).max(axis=1)[:,None]*pitch/2
    result=[]
    def band(center,first,low,second,high,kept=slice(None)):
        a,b=(np.column_stack((np.broadcast_to(loop,ring.shape)+center,np.full(count,z))) for loop,z in ((first,low),(second,high)))
        c,d=np.roll(a,-1,axis=0),np.roll(b,-1,axis=0)
        result.append(np.concatenate((np.stack((a,c,b),axis=1)[kept],np.stack((c,d,b),axis=1)[kept])))
    for index,radius in enumerate(radii):
        cell=np.array([index%side,index//side]);center=cell*pitch;hole=ring*radius
        border=(cell[None]==0)&np.isclose(edge,-pitch/2)|(cell[None]==side-1)&np.isclose(edge,pitch/2)
        band(center,hole,height,edge,height)
        band(center,edge,0.,edge,height,(border&np.roll(border,-1,axis=0)).any(axis=1))
        low=height-blind if blind and index%2 else 0.
        if low:band(center,np.zeros(2),low,hole,low);band(center,edge,0.,np.zeros(2),0.)
        else:band(center,edge,0.,hole,0.)
        band(center,hole,height,hole,low)
    corners=np.concatenate(result);corners=corners[np.linalg.norm(np.cross(corners[:,1]-corners[:,0],corners[:,2]-corners[:,0]),axis=1)>1e-9]
    return corners.reshape(-1,3)


def screw_mesh(pitch=4.,rotation=None,translation=None):
    vertices=[];faces=[];count=128;period=abs(pitch)
    p0,p1,p2,p3=(period*.125,period*.375,period*.625,period*.875)
    for ra,rb,pa,pb in [(8,10,p0,p1),(10,10,p1,p2),(10,8,p2,p3)]:
        base=len(vertices)
        for i in range(count+1):
            angle=6*math.pi*i/count
            for radius,phase in [(ra,pa),(rb,pb)]:
                vertices.append([radius*math.cos(angle),radius*math.sin(angle),pitch*angle/(2*math.pi)+phase])
        for i in range(count):
            a=base+2*i;faces.extend([[a,a+2,a+3],[a,a+3,a+1]])
    points=np.asarray(vertices)
    if rotation is not None:points=points@np.asarray(rotation).T
    if translation is not None:points+=translation
    return {"vertices":points.tolist(),"triangles":faces}


class RecognitionTests(unittest.TestCase):
    def recognize(self,c,families="auto",**query):
        result=inspect(c,{"id":"empty-r0"},{"kind":"recognize","scope":"all","families":families,**query})
        self.assertIn(result["status"],("ok","partial"),result)
        return result["payload"]

    def test_tangent_torus_patch_retains_own_original_support_and_yields_fitted_member(self):
        shape=(cq.Workplane("XZ").moveTo(6,0).lineTo(12,0).lineTo(12,2)
               .radiusArc((10,4),-2).lineTo(6,4).close().revolve(360,(0,0),(0,1)).val())
        c=context(mesh_for(shape));before=copy.deepcopy(c)
        evidence=self.recognize(c,["torus"])
        entries=evidence["recognition_records"];self.assertTrue(entries)
        self.assertTrue(evidence["recognition_unknown_triangle_ids"])
        for entry in entries:
            geometry=entry["geometry"]
            self.assertAlmostEqual(geometry["major_radius"],10,places=5)
            self.assertAlmostEqual(geometry["minor_radius"],2,places=5)
            self.assertAlmostEqual(geometry["center"][2],2,places=5)
            self.assertLess(entry["fit_report"]["source_vertex_maximum"],1e-5)
            self.assertLess(len(entry["triangle_ids"]),len(c["triangles"]))
        fitted=fit(c,[evidence],families=["torus"])
        self.assertTrue(fitted["payload"],fitted)
        member=fitted["payload"][0]["members"][0]
        self.assertEqual(member["geometry"]["kind"],"torus")
        self.assertEqual(member["inferred_extent"]["material_role"],"unknown")
        self.assertTrue(fitted["payload"][0]["unresolved_evidence"])
        self.assertEqual(c,before)
        later=inspect(c,{"id":"later-r7"},{"kind":"recognize","scope":"all","families":["torus"]})
        self.assertEqual(evidence["id"],later["payload"]["id"])

    def surfaces(self,mesh,families="auto"):
        """Recognized curved surfaces as (family, radii), each with its record."""
        records=self.recognize(context(mesh),families)["recognition_records"]
        return sorted((((r["family"],*[round(r["geometry"][k],3) for k in ("radius","major_radius","minor_radius") if k in r["geometry"]]),r)
                       for r in records if r["family"]!="plane"),key=lambda item:item[0])

    def test_bores_fillets_and_steps_are_cylinders_and_never_tori(self):
        plate=cq.Workplane().box(60,40,8)
        parts={"bore":(plate.faces(">Z").workplane().hole(6),[3]),
               "four bores":(plate.faces(">Z").workplane().rect(40,20,forConstruction=True).vertices().hole(6),[3]*4),
               "vertical fillets":(plate.edges("|Z").fillet(5),[5]*4),
               "slot":(plate.faces(">Z").workplane().slot2D(20,6).cutThruAll(),[3]*2),
               "counterbore":(plate.faces(">Z").workplane().cboreHole(6,12,4),[3,6]),
               "stepped shaft":(cq.Workplane().circle(5).extrude(12).faces(">Z").workplane().circle(8).extrude(10).faces(">Z").workplane().circle(4).extrude(15),[4,5,8])}
        for name,(part,radii) in parts.items():
            for turned in (False,True):
                with self.subTest(part=name,turned=turned):
                    mesh=stl_mesh(part.val(),.02,.1,turned);found=self.surfaces(mesh)
                    self.assertEqual([key for key,_ in found],[("cylinder",r) for r in radii])
                    for (_,radius),record in found:
                        # Facets miss the surface by the chord error of a 0.1 radian step.
                        deviation=record["fit_report"]["triangle_centroid_maximum"]
                        self.assertGreater(deviation,0);self.assertLess(deviation,radius*.1**2/8)
                    self.assertEqual(self.surfaces(mesh,["torus"]),[])

    def test_parts_of_one_cylinder_are_measured_and_cut_separately(self):
        W=cq.Workplane;whole=2*math.pi
        def block(x,y,z,z0=0):return W().box(x,y,z,centered=(True,True,False)).translate((0,0,z0))
        def rod(radius,low,high):return W().circle(radius).extrude(high-low).translate((0,0,low))
        # Each part with the blanks it is rebuilt from, its exact volume and the
        # intervals its cylinders cover, positive where the material is inside.
        parts={
            "opposed blind holes":([(30,30,40,0)],block(30,30,40).cut(rod(5,0,6)).cut(rod(5,34,40)),36000-12*25*math.pi,[(-1,0,6),(-1,34,40)]),
            "opposed holes of different depth":([(30,30,40,0)],block(30,30,40).cut(rod(5,0,6)).cut(rod(5,31,40)),36000-15*25*math.pi,[(-1,0,6),(-1,31,40)]),
            "bosses on two sides":([(30,30,10,0)],block(30,30,10).union(rod(6,-7,0)).union(rod(6,10,22)),9000+19*36*math.pi,[(1,-7,0),(1,10,22)]),
            "shaft through a block":([(30,30,20,0)],block(30,30,20).union(rod(6,-15,35)),18000+30*36*math.pi,[(1,-15,0),(1,20,35)]),
            "hole opposite a boss":([(30,30,20,0)],block(30,30,20).union(rod(6,20,28)).cut(rod(6,0,11)),18000-3*36*math.pi,[(-1,0,11),(1,20,28)]),
            "clevis":([(24,24,28,0)],block(24,24,28).cut(block(24,24,12,8).translate((4,0,0))).cut(rod(4,-1,40)),(28*24-12*20)*24-16*16*math.pi,[(-1,0,8),(-1,20,28)]),
            "grooved bore":([(40,40,40,0)],block(40,40,40).cut(rod(8,0,40)).cut(rod(10,18,22)),64000-(36*64+4*100)*math.pi,[(-1,0,18),(-1,18,22),(-1,22,40)])}
        for name,(blanks,part,volume,expected) in parts.items():
            for turned in (False,True):
                with self.subTest(part=name,turned=turned):
                    c=context(stl_mesh(part.val(),.3,.6,turned));evidence=self.recognize(c,["cylinder"])
                    records=evidence["recognition_records"];found=[]
                    for record in records:
                        geometry,extent=record["geometry"],record["observed_extent"]
                        axis=np.asarray(geometry["axis"]);corners=np.asarray(c["vertices"]).reshape(-1,3,3)[record["triangle_ids"]].reshape(-1,3)
                        low,high=((corners-geometry["origin"])@axis).min(),((corners-geometry["origin"])@axis).max()
                        self.assertAlmostEqual(low,0,places=4);self.assertEqual(extent["axial_interval"][0],0)
                        self.assertAlmostEqual(extent["axial_interval"][1],high,places=4)
                        self.assertAlmostEqual(extent["angular_span"],whole,places=5)
                        np.testing.assert_allclose([extent["bounds"]["min"],extent["bounds"]["max"]],[corners.min(axis=0),corners.max(axis=0)])
                        self.assertLess(record["fit_report"]["source_vertex_maximum"],1e-4)
                        if not turned:
                            ends=sorted((geometry["origin"][2],geometry["origin"][2]+axis[2]*high))
                            found.append((record["orientation_agreement"],*[round(end,3) for end in ends]))
                        else:found.append((record["orientation_agreement"],round(high,3)))
                    self.assertEqual(sorted(found),sorted(expected if not turned else [(sign,high-low) for sign,low,high in expected]))
                    if turned:continue
                    c["fit_policy"]={"max_candidates":16}
                    fitted=fit(c,[evidence],families=["cylinder"])["payload"];self.assertEqual(len(fitted),len(records))
                    orientation={record["id"]:record["orientation_agreement"] for record in records}
                    edits=[{"kind":"body","operation":"fuse" if index else "create","target_body":"part",
                            "tool":{"family":"box","geometry":{"origin":[-x/2,-y/2,z0],"size":[x,y,z]}}} for index,(x,y,z,z0) in enumerate(blanks)]
                    if name=="clevis":edits.append({"kind":"body","operation":"cut","target_body":"part","tool":{"family":"box","geometry":{"origin":[-8,-12,8],"size":[24,24,12]}}})
                    for candidate in sorted(fitted,key=lambda entry:-orientation[entry["members"][0]["recognition_record_id"]]):
                        member=candidate["members"][0]
                        edits.append({"kind":"body","operation":"fuse" if orientation[member["recognition_record_id"]]>0 else "cut","target_body":"part",
                                      "tool":{"fit_candidate":candidate["id"],"member_id":member["id"],"extent":{"mode":"observed"}}})
                    plan=compile_edit({"id":c["id"],"units":"mm","max_deviation":0.},{"id":"r0","script":None,"state":{"body_ids":[]}},
                                      {"operation":"group","edits":edits},lambda identity,*_:next(entry for entry in fitted if entry["id"]==identity))
                    built=worker.build_shape({"title":"t","summary":"s","units":"mm","script":plan["script"]})
                    self.assertAlmostEqual(built.Volume()/volume,1,places=5)

    def test_half_shells_facing_each_other_are_two_cylinders(self):
        ring=cq.Workplane().circle(20).circle(15).extrude(12)
        shells=ring.cut(cq.Workplane().rect(60,6).extrude(12))
        found=self.surfaces(stl_mesh(shells.val(),.05,.2,True),["cylinder"])
        self.assertEqual([key for key,_ in found],[("cylinder",15)]*2+[("cylinder",20)]*2)
        for (_,radius),record in found:
            self.assertAlmostEqual(record["observed_extent"]["angular_span"],math.pi-2*math.asin(3/radius),places=4)
            self.assertAlmostEqual(record["observed_extent"]["axial_interval"][1],12,places=4)

    def test_a_seam_in_the_mesh_does_not_split_a_cylinder(self):
        def wall(low,high,start,turn,count):
            angles=start+turn*np.arange(count+1)/count
            bottom,top=(np.column_stack((10*np.cos(angles),10*np.sin(angles),np.full(count+1,float(z)))) for z in (low,high))
            return np.stack((bottom[:-1],bottom[1:],top[1:],bottom[:-1],top[1:],top[:-1]),axis=1).reshape(-1,3,3)
        half=wall(0,20,math.pi,math.pi,16);cracked=half.astype(np.float32)
        cracked[np.abs(half[...,1])<1e-9]=np.nextafter(cracked[np.abs(half[...,1])<1e-9],np.float32(100))
        walls={"a seam along the axis":([wall(0,20,0,math.pi,16),cracked],[20]),
               "a seam around the axis":([wall(0,10,0,2*math.pi,32),wall(10,20,.05,2*math.pi,48)],[20]),
               "a gap along the axis":([wall(0,20,.1,math.pi-.2,16),wall(0,20,math.pi+.1,math.pi-.2,16)],[20,20]),
               "a gap around the axis":([wall(0,8,0,2*math.pi,32),wall(12,20,.05,2*math.pi,48)],[8,8])}
        for name,(patches,lengths) in walls.items():
            with self.subTest(walls=name):
                corners=np.concatenate(patches).reshape(-1,3)
                found=self.surfaces({"vertices":corners.tolist(),"triangles":np.arange(len(corners)).reshape(-1,3).tolist()},["cylinder"])
                self.assertEqual([round(record["observed_extent"]["axial_interval"][1],3) for _,record in found],lengths)

    def test_chamfers_and_cones_are_not_spheres(self):
        # Their two rings of corners always lie on a sphere.
        shapes={"chamfered pin":[(0,0),(4,0),(5,1),(5,29),(4,30),(0,30)],"cone":[(8,0),(3,10)],"tip":[(8,0),(0,6)],
                "two-ring band of a ball":[(20*math.cos(a),20*math.sin(a)) for a in (.1,.4)],
                "countersunk washer":[(20,0),(20,8),(5,8),(2.5,5.5),(2.5,0),(20,0)],
                # All of this pin's corners lie on one sphere.
                "chamfered pin as long as it is wide":[(0,0),(3,0),(5,2),(5,8),(3,10),(0,10)]}
        for name,profile in shapes.items():
            for count in (32,128):
                for size in (.02,40):
                    with self.subTest(shape=name,count=count,size=size):
                        found={key[0] for key,_ in self.surfaces(turned_mesh(profile,count,size))}
                        self.assertFalse(found&{"sphere","torus","concentric_spherical_shell"},found)

    def test_balls_domes_and_bands_are_spheres(self):
        def arc(radius,low,high,rings):return [(radius*math.cos(a),radius*math.sin(a)) for a in np.linspace(low,high,rings)]
        half=math.pi/2
        shapes={"ball":(arc(10,-half,half,13),24,10,528),"coarse ball":(arc(10,-half,half,7),8,10,80),
                "cap":([(0,0)]+arc(30,half-.5,half,6),32,30,288),"tip and two rings":(arc(30,half-.5,half,3),32,30,96),
                "three-ring band":(arc(20,-.3,.4,3),48,20,192),"ball-ended pin":([(0,-20),(6,-20)]+arc(6,0,half,9),32,6,480),
                "dome on a step":([(0,-9),(12,-9),(12,0)]+arc(9,0,half,7),32,9,352)}
        for name,(profile,count,radius,triangles) in shapes.items():
            for size in (.02,1,40):
                with self.subTest(shape=name,size=size):
                    found=[record for key,record in self.surfaces(turned_mesh(profile,count,size)) if key[0]=="sphere"]
                    self.assertEqual([len(record["triangle_ids"]) for record in found],[triangles])
                    self.assertAlmostEqual(found[0]["geometry"]["radius"]/size/radius,1,places=4)

    def test_parts_far_from_the_origin_are_recognized_as_well_as_at_it(self):
        """However coarse the numbers are there, in single precision or in text."""
        ball=cq.Solid.makeSphere(5,angleDegrees1=-90,angleDegrees2=90)
        block=cq.Workplane("XY").box(20,20,10).edges("|Z").fillet(3).faces(">Z").workplane().hole(6).val()
        ring=cq.Solid.makeTorus(8,2)
        plate=cq.Workplane("XY").box(60,60,10).cut(cq.Workplane("XY").rect(12,10).extrude(20).edges("|Z").fillet(2)).val()
        screw=screw_mesh(3.)
        parts={"ball":(["sphere"],stl_mesh(ball,.01,.1)),"block":(["plane","cylinder"],stl_mesh(block)),"ring":(["torus"],stl_mesh(ring,.03,.2)),
               "plate":(["rounded_rectangle_extrusion"],stl_mesh(plate,.01,.1)),"screw":(["helical_sweep"],screw)}
        text=lambda form:np.vectorize(lambda value:float(form%value))
        single=lambda points:points
        for name,(families,mesh) in parts.items():
            points,triangles=np.asarray(mesh["vertices"],float),np.asarray(mesh["triangles"])
            def found(at,written):
                vertices=written(moved(points[triangles].reshape(-1,3),at=at))
                records=self.recognize(context({"vertices":vertices.tolist(),"triangles":np.arange(len(vertices)).reshape(-1,3).tolist()}),families)["recognition_records"]
                return sorted((record["family"],record["triangle_ids"],record["geometry"]) for record in records)
            expected=found((0,0,0),single)
            self.assertTrue(expected)
            for at,written,step in (((300,200,0),single,2**-15),((1000,2000,-500),single,2**-13),((1000,2000,-500),text("%.4f"),1e-4),((0,0,0),text("%.4f"),1e-4),((300,200,0),text("%.6e"),1e-4)):
                with self.subTest(name=name,at=at,step=step):
                    records=found(at,written)
                    self.assertEqual([record[:2] for record in records],[record[:2] for record in expected])
                    for (_,_,geometry),(_,_,other) in zip(records,expected):
                        for key in {"radius","major_radius","minor_radius","pitch"}&set(other):self.assertLess(abs(geometry[key]-other[key]),4*step)
                        for key in ("width","height","corner_radius") if "dimensions" in other else ():self.assertLess(abs(geometry["dimensions"][key]-other["dimensions"][key]),4*step)

    def test_shapes_that_nearly_match_are_told_apart_far_from_the_origin(self):
        wall=lambda at,low,high:turned_mesh([(0,0),(low,0),(low+(high-low)/4,2.5),((low+high)/2,5),(high-(high-low)/4,7.5),(high,10),(0,10)],64,at=at)
        def dome(at,rise):
            size=(64+rise*rise)/(2*rise)
            return turned_mesh([(0,0),(8,0),*((radius,4+math.sqrt(size*size-radius*radius)-(size-rise)) for radius in range(8,-1,-1))],48,at=at)
        # Rounding moves a corner by up to 2.6e-5 mm at the first place and by 1.1e-4 mm at the second.
        for at,apart in (((300,200,0),.002),((1000,2000,-500),.006)):
            with self.subTest(at=at):
                def largest(mesh,family):
                    return max((len(record["triangle_ids"]) for record in self.recognize(context(mesh),[family])["recognition_records"]),default=0)
                self.assertEqual(largest(wall(at,3,3),"cylinder"),512)
                self.assertLess(largest(wall(at,3,3+apart),"cylinder"),64)
                # All of the bulging top is 720 triangles.
                self.assertLess(largest(dome(at,apart),"plane"),300)

    def test_narrow_bands_far_from_the_origin_do_not_name_a_shape(self):
        """A band that bends no more than the rounding lies on many tori, or on a cone as well."""
        pin=cq.Workplane("XY").circle(3).extrude(20).union(cq.Workplane("XY").sphere(6).translate((0,0,24))).val()
        rim=cq.Workplane("XY").circle(8).extrude(14).edges(">Z").fillet(.5).val()
        for name,shape,angle,at in (("pin",pin,.12,(5000,-3000,100)),("pin",pin,.3,(20000,-3000,100)),("rim",rim,.12,(5000,-3000,100))):
            points=np.asarray(stl_mesh(shape,.05,angle)["vertices"]);faces=points.reshape(-1,3,3)
            area=np.linalg.norm(np.cross(faces[:,1]-faces[:,0],faces[:,2]-faces[:,0]),axis=1)/2
            for written in ("single","text"):
                with self.subTest(name=name,at=at,written=written):
                    vertices=(points+at).astype(np.float32).astype(float) if written=="single" else np.round(points+at,4)
                    records=self.recognize(context({"vertices":vertices.tolist(),"triangles":np.arange(len(vertices)).reshape(-1,3).tolist()}))["recognition_records"]
                    curved=[record for record in records if record["family"] in ("sphere","torus")]
                    self.assertEqual([record["family"] for record in curved],["sphere" if name=="pin" else "torus"])
                    geometry=curved[0]["geometry"]
                    if name=="pin":
                        self.assertAlmostEqual(geometry["radius"],6,delta=.002)
                        # No triangle of the ball is missing.
                        on_ball=(np.abs(np.linalg.norm(faces-(0,0,24),axis=2)-6)<1e-5).all(axis=1)&(area>1e-9)
                        self.assertEqual(curved[0]["triangle_ids"],np.flatnonzero(on_ball).tolist())
                    else:
                        self.assertAlmostEqual(geometry["major_radius"],7.5,delta=.002);self.assertAlmostEqual(geometry["minor_radius"],.5,delta=.002)

    def test_the_numbers_of_a_mesh_tell_how_they_were_rounded(self):
        exact=np.random.default_rng(3).uniform(-1,1,(400,3))*[4,900,30]+[2,1100,0]
        def rounding(values,**context):
            return mesh_recognition._rounding(context,{"vertices":values,"welded_vertices":np.unique(values,axis=0)})
        single=lambda values:float(np.spacing(np.float32(np.abs(values).max())))/2
        written=lambda form:np.vectorize(lambda value:float(form%value))(exact)
        self.assertEqual(rounding(exact),0)
        rounded=exact.astype(np.float32).astype(float)
        self.assertEqual(rounding(rounded),single(rounded))
        for form,step in (("%.6e",1e-3),("%g",1e-2),("%.4f",1e-4),("%.3f",1e-3),("%.6f",1e-6),("%.9g",1e-5)):
            with self.subTest(form=form):self.assertAlmostEqual(rounding(written(form)),step/2+single(exact),delta=1e-12)
        # So few digits may be meant.
        self.assertEqual(rounding(written("%.1f")),single(written("%.1f")))
        self.assertEqual(rounding(np.zeros((3,3))),0)
        # The file's own numbers count, in the units of the analysis.
        self.assertAlmostEqual(rounding(rounded*25.4,original_vertices=rounded),25.4*single(rounded),delta=1e-15)

    def test_every_hole_of_a_plate_is_found(self):
        # (holes, segments, radii, distance between them, depth of every other one)
        plates=[(1,16,[2],6,0),(9,16,[2],6,0),(9,8,[2,2.2,2.5],6,3),(25,16,[2],4.1,0),(25,64,[1.5,1.7,2],4.5,2),(49,8,[1.5,1.8,2.1],6,0),(196,8,[2],6,3)]
        for number,count,radii,pitch,blind in plates:
            radii=[radii[index%len(radii)] for index in range(number)]
            expected=sorted((("cylinder",float(radius)),blind if blind and index%2 else 5) for index,radius in enumerate(radii))
            corners=moved(drilled_plate(radii,count,pitch,blind))
            mesh={"vertices":corners.tolist(),"triangles":np.arange(len(corners)).reshape(-1,3).tolist()}
            def holes(families):
                result=inspect(context(mesh),{"id":"r0"},{"kind":"recognize","scope":"all","families":families})
                self.assertNotIn("BUDGET_EXHAUSTED",[entry["code"] for entry in result["diagnostics"]])
                return sorted(((record["family"],round(record["geometry"]["radius"],3)),round(record["observed_extent"]["axial_interval"][1],3))
                              for record in result["payload"]["recognition_records"] if record["family"]!="plane")
            with self.subTest(holes=number,segments=count):
                if number<100:self.assertEqual(holes("auto"),expected)
                # Each hole is settled by its own wall, not by a search at random.
                with patch("mesh_recognition._circle_consensus",return_value=([],None)):self.assertEqual(holes(["cylinder"]),expected)
                self.assertEqual(holes(["cylinder"]),expected)

    def test_holes_are_found_within_the_region_a_query_names(self):
        corners=drilled_plate([2.]*49,8,6);c=context({"vertices":corners.tolist(),"triangles":np.arange(len(corners)).reshape(-1,3).tolist()})
        walls=set(np.flatnonzero((np.abs(np.linalg.norm((corners[:,:2]+3)%6-3,axis=1).reshape(-1,3)-2)<1e-6).all(axis=1)
                                 &(np.ptp(corners[:,2].reshape(-1,3),axis=1)>1)).tolist());self.assertEqual(len(walls),49*16)
        for mode,top,number in (("inside",6,9),("intersects",2.5,9),("clip",6,9),("clip",2.5,0)):
            box={"min":[-3,-3,-1],"max":[15,15,top],"mode":mode}
            selected=inspect(c,{"id":"r0"},{"kind":"select","box":box})["payload"]
            for region,resolver in (({"box":box},None),({"selection":{"evidence_ref":selected["id"]}},lambda _:selected)):
                with self.subTest(mode=mode,top=top,region=list(region)):
                    result=inspect(c,{"id":"r0"},{"kind":"recognize","families":["cylinder"],**region},resolver)["payload"]
                    self.assertEqual(result["source_selection"],selected["source_selection"])
                    scope={member["triangle_id"] for member in result["selection"]["source_members"]}
                    found=[record["triangle_ids"] for record in result["recognition_records"]]
                    self.assertEqual([len(ids) for ids in found],[16]*number)
                    self.assertEqual({tid for ids in found for tid in ids},walls&scope if number else set())
                    self.assertEqual(len(walls&scope),9*16)
                    self.assertEqual(set(result["recognition_unknown_triangle_ids"]),scope-{tid for ids in found for tid in ids})

    def test_a_wall_settles_its_cylinder_by_itself_between_curved_faces(self):
        # Between the round faces of a tube no facet of a coarse hole need be
        # parallel to the hole.
        tube=cq.Workplane().circle(22).circle(18).extrude(20)
        for index in range(10):
            tube=tube.cut(cq.Workplane().transformed(rotate=(90,index*36,0),offset=(0,0,10)).circle(2).extrude(40))
        found=self.surfaces(stl_mesh(tube.val(),.3,.6),["cylinder"])
        self.assertEqual([key for key,_ in found],[("cylinder",2)]*10+[("cylinder",18),("cylinder",22)])

    def test_a_search_that_stopped_at_its_limit_says_so(self):
        # Three uneven strips between tangent faces do not settle a cylinder by
        # themselves, and forty such fillets are too many for a search at random.
        angles=np.array([0,.2,.6,.9]);arc=np.column_stack((np.cos(angles),np.sin(angles)))*2
        profile=np.vstack((arc[0]-[0,3],arc,arc[-1]+4*np.array([-math.sin(.9),math.cos(.9)])))
        corners=[]
        for index in range(40):
            rows=[np.column_stack((profile+[97.*(index%8)+index,89.*(index//8)],np.full(6,float(z)))) for z in range(4)]
            for low,high in zip(rows,rows[1:]):
                corners+=[*np.stack((low[:-1],low[1:],high[1:]),axis=1),*np.stack((low[:-1],high[1:],high[:-1]),axis=1)]
        corners=moved(np.reshape(corners,(-1,3)))
        result=inspect(context({"vertices":corners.tolist(),"triangles":np.arange(len(corners)).reshape(-1,3).tolist()}),
                       {"id":"r0"},{"kind":"recognize","scope":"all","families":["cylinder"]})
        found={tid for record in result["payload"]["recognition_records"] for tid in record["triangle_ids"]}
        missed={tid for tid in range(len(corners)//3) if tid%5 in (1,2,3)}-found
        limits=[entry for entry in result["diagnostics"] if entry["code"]=="BUDGET_EXHAUSTED"]
        self.assertTrue(missed);self.assertEqual(len(limits),1)
        self.assertEqual(missed-set(limits[0]["triangle_ids"]),set())
        self.assertFalse(result["payload"]["completeness"]["complete"])

    def test_flats_cut_into_a_cylinder_are_not_part_of_it(self):
        shaft=cq.Workplane().circle(8).extrude(20)
        bar=cq.Workplane().polygon(6,16).extrude(30)
        # The flats of the turned bar are wider than the arcs its corners keep.
        parts={"two flats":(shaft.intersect(cq.Workplane().rect(12,40).extrude(20)),8,4),
               "turned square bar":(cq.Workplane().rect(12,12).extrude(20).intersect(cq.Workplane().circle(6.5).extrude(20)),6.5,6),
               "neck inside a hexagonal bar's corners":(bar.cut(cq.Workplane().circle(20).circle(7).extrude(2).translate((0,0,14))),7,20)}
        for name,(part,radius,planes) in parts.items():
            with self.subTest(part=name):
                mesh=stl_mesh(part.val(),.05,.1,True)
                self.assertEqual({key for key,_ in self.surfaces(mesh)},{("cylinder",radius)})
                flats=[r["area"] for r in self.recognize(context(mesh),["plane"])["recognition_records"]]
                self.assertEqual(len(flats),planes)
                self.assertAlmostEqual(sum(flats),sum(f.Area() for f in part.faces("%PLANE").vals()),delta=.5)

    def test_polygons_with_their_corners_on_a_circle_are_not_cylinders(self):
        block=cq.Workplane().box(60,60,10)
        square=cq.Workplane().box(30,30,10).edges("|Z").chamfer(6)
        hexagon=cq.Workplane().polygon(6,30).extrude(10,both=True).edges("|Z").chamfer(1.5)
        for name,pocket in (("square",square),("hexagon",hexagon)):
            with self.subTest(pocket=name):
                self.assertEqual(self.surfaces(stl_mesh(block.cut(pocket).val())),[])
        # A part splits a hexagonal bar's sides into more facets, still six a turn.
        rings=[[8*math.cos(i*math.pi/3),8*math.sin(i*math.pi/3),z] for z in (0,3,7,12) for i in range(6)]
        sides=[t for k in range(3) for i in range(6) for a,b in [(6*k+i,6*k+(i+1)%6)] for t in ([a,b,b+6],[a,b+6,a+6])]
        self.assertEqual(self.surfaces({"vertices":rings,"triangles":sides}),[])

    def test_tori_are_found_beside_the_cylinders_they_touch(self):
        plate=cq.Workplane().box(50,50,6)
        boss=(plate.faces(">Z").workplane().circle(8).extrude(12).edges(cq.selectors.BoxSelector((-9,-9,2.5),(9,9,3.5))).fillet(3)
              .faces("<Z").workplane().pushPoints([(18,18),(-18,18)]).hole(5))
        groove=cq.Workplane().circle(10).extrude(20).cut(cq.Solid.makeTorus(10,1.5,cq.Vector(0,0,10)))
        ground=cq.Solid.makeTorus(10,3).intersect(cq.Solid.makeCylinder(12.4,20,cq.Vector(0,0,-10)))
        half=cq.Solid.makeTorus(10,3).intersect(cq.Solid.makeBox(40,40,40,cq.Vector(-20,0,-20)))
        parts={"ring":(cq.Workplane(obj=cq.Solid.makeTorus(10,3)),set(),(10,3)),
               "half ring":(cq.Workplane(obj=half),set(),(10,3)),
               "fillet between a boss and its plate":(boss,{2.5,8},(11,3)),
               "groove":(groove,{10},(10,1.5)),
               "cylinder ground onto a ring":(cq.Workplane(obj=ground),{12.4},(10,3))}
        for name,(part,radii,torus) in parts.items():
            for deflection,angle in ((.5,.8),(.05,.2)):
                with self.subTest(part=name,deflection=deflection):
                    # No plane or cylinder gives the coarse half ring's axis away.
                    if name=="half ring" and deflection>.1:continue
                    found=self.surfaces(stl_mesh(part.val(),deflection,angle,True))
                    self.assertEqual({key[1:] for key,_ in found if key[0]=="torus"},{tuple(map(float,torus))})
                    cylinders={key[1] for key,_ in found if key[0]=="cylinder"}
                    self.assertTrue(radii<=cylinders,cylinders)

    def test_a_straight_round_edge_square_to_a_bore_is_not_a_torus(self):
        # Both ends of the edge lie on a torus about the bore's axis.
        lever=(cq.Workplane().box(30,4,1.5,centered=(False,True,True)).union(cq.Workplane().circle(6).extrude(1.5).translate((0,0,-.75)))
               .cut(cq.Workplane().circle(3).extrude(4,both=True)).union(cq.Workplane("XZ").center(30,0).circle(.75).extrude(2,both=True)))
        for deflection,angle in ((.1,.5),(.02,.2)):
            with self.subTest(deflection=deflection):
                found={key for key,_ in self.surfaces(stl_mesh(lever.val(),deflection,angle,True))}
                self.assertNotIn("torus",{key[0] for key in found});self.assertIn(("cylinder",3),found)

    def test_few_uneven_rings_do_not_establish_a_torus(self):
        # Three rings lie on one torus: a roller of two tapers, unlike an arc
        # tessellated in two even steps, says nothing for that torus.
        def turned(profile,count=48):
            points=[[r*math.cos(2*math.pi*i/count),r*math.sin(2*math.pi*i/count),z] for r,z in profile for i in range(count)]
            sides=[t for k in range(len(profile)-1) for i in range(count) for a,b in [(count*k+i,count*k+(i+1)%count)] for t in ([a,b,b+count],[a,b+count,a+count])]
            return {"vertices":points,"triangles":sides}
        self.assertNotIn("torus",[key[0] for key,_ in self.surfaces(turned([(20,0),(25,5),(20,15)]))])
        arc=[(16+3*math.cos(a),3*math.sin(a)) for a in (0,math.pi/4,math.pi/2)]
        self.assertEqual({key for key,_ in self.surfaces(turned(arc),["torus"])},{("torus",16.,3.)})

    def test_signed_pitch_flanks_survive_rotated_translated_frames(self):
        angle=.63;rotation=np.array([[1,0,0],[0,math.cos(angle),-math.sin(angle)],[0,math.sin(angle),math.cos(angle)]])
        for pitch,turn in ((4.,None),(-3.25,rotation)):
            with self.subTest(pitch=pitch):
                c=context(screw_mesh(pitch,turn,[3,-2,5] if turn is not None else None))
                evidence=self.recognize(c,["helical_sweep"])
                self.assertEqual(len(evidence["recognition_records"]),1)
                entry=evidence["recognition_records"][0];geometry=entry["geometry"]
                self.assertAlmostEqual(geometry["pitch"],abs(pitch),places=5)
                self.assertEqual(geometry["handedness"],"right" if pitch>0 else "left")
                self.assertEqual(len(geometry["profile"]["loops"][0]["points"]),4)
                self.assertLess(entry["fit_report"]["source_vertex_maximum"],1e-5)
                self.assertEqual(entry["observed_extent"]["axial_interval"][0],0)
                self.assertGreater(entry["observed_extent"]["axial_interval"][1],2*abs(pitch))
                self.assertTrue(fit(c,[evidence],families=["helical_sweep"])["payload"])

    def test_rounded_opening_and_concentric_shell_remain_distinct_alternatives(self):
        sphere=lambda r:cq.Solid.makeSphere(r,angleDegrees1=-90,angleDegrees2=90)
        shell=sphere(20).cut(sphere(17))
        tool=cq.Workplane("XZ",origin=(0,-25,-5)).rect(8,5).extrude(-25).edges("|Y").fillet(1.25).val()
        c=context(mesh_for(shell.cut(tool).clean()))
        evidence=self.recognize(c,["rounded_rectangle_extrusion","concentric_spherical_shell","sphere"])
        entries=evidence["recognition_records"]
        rounded=next(entry for entry in entries if entry["family"]=="rounded_rectangle_extrusion")
        d=rounded["geometry"]["dimensions"]
        self.assertAlmostEqual(d["width"],8,places=4);self.assertAlmostEqual(d["height"],5,places=4)
        self.assertAlmostEqual(d["corner_radius"],1.25,places=4)
        self.assertEqual(len(rounded["geometry"]["profile"]["loops"][0]["segments"]),8)
        skeleton=next(entry for entry in entries if entry["family"]=="concentric_spherical_shell")
        self.assertAlmostEqual(skeleton["geometry"]["outer_radius"],20,places=4)
        self.assertAlmostEqual(skeleton["geometry"]["inner_radius"],17,places=4)
        a,b=(set(item["triangle_ids"]) for item in skeleton["surface_members"])
        self.assertFalse(a&b);self.assertTrue(a);self.assertTrue(b)
        fitted=fit(c,[evidence],families=["concentric_spherical_shell"])
        self.assertTrue(fitted["payload"],fitted)
        self.assertEqual(len(fitted["payload"][0]["members"]),1)
        self.assertTrue(fitted["payload"][0]["unresolved_evidence"])
        self.assertEqual(set(rounded["triangle_ids"])&(a|b),set())

    def test_square_pockets_and_bosses_are_found_however_they_are_turned(self):
        def turned_by(record):
            """How far the found square is turned, up to the quarter turns that leave it as it is."""
            g=record["geometry"];axis,x=(np.array(vector) for vector in (g["direction"],g["profile"]["x_direction"]))
            angle=g["dimensions"]["angle_radians"];side=x*math.cos(angle)+np.cross(axis,x)*math.sin(angle)
            return math.degrees(math.atan2(side[1],side[0]))%90
        plate=cq.Workplane("XY").box(60,60,10)
        for turn in (15.,31.,60.,76.):
            block=cq.Workplane("XY").rect(12,12).extrude(12).edges("|Z").fillet(3).rotate((0,0,0),(0,0,1),turn).translate((3,-2,0))
            for shape in (plate.cut(block),plate.union(block)):
                with self.subTest(turn=turn,volume=shape.val().Volume()):
                    records=self.recognize(context(stl_mesh(shape.val(),.01,.1)),["rounded_rectangle_extrusion"])["recognition_records"]
                    found=[record for record in records if abs(record["geometry"]["direction"][2])>.999]
                    self.assertEqual(len(found),1)
                    size=found[0]["geometry"]["dimensions"]
                    for key,expected in (("width",12),("height",12),("corner_radius",3)):self.assertAlmostEqual(size[key],expected,places=5)
                    self.assertAlmostEqual(turned_by(found[0]),turn,places=4)
        # The outline alone, in small steps, from square to long.
        for width,height,radius in ((12,12,3),(12,12,.5),(12,12,5.7),(12.001,12,3),(12.5,12,3),(30,8,2)):
            corner=np.linspace(0,math.pi/2,9)
            outline=np.concatenate([np.column_stack(((width/2-radius)*x+radius*np.cos(corner+start),(height/2-radius)*y+radius*np.sin(corner+start)))
                                    for x,y,start in ((1,1,0),(-1,1,math.pi/2),(-1,-1,math.pi),(1,-1,3*math.pi/2))])
            for turn in np.arange(0,180,3.):
                with self.subTest(width=width,radius=radius,turn=turn):
                    a=math.radians(turn);found=mesh_recognition._rounded_rectangle(outline@np.array([[math.cos(a),math.sin(a)],[-math.sin(a),math.cos(a)]])+[3,-2],86.,86.)
                    self.assertIsNotNone(found)
                    self.assertLess(max(abs(found["width"]-width),abs(found["height"]-height),abs(found["corner_radius"]-radius)),1e-5)
                    away=abs((found["angle_radians"]-a+math.pi/4)%(math.pi/2 if width==height else math.pi)-math.pi/4)
                    self.assertLess(away,1e-5)

    def test_rounded_profiles_are_found_in_parts_turned_in_space(self):
        """Their own corners tell their direction, and the wall that joins those what else is near."""
        def block(width,height,radius,turn,at=(0,0,-8),length=30):
            return cq.Workplane("XY").rect(width,height).extrude(length).edges("|Z").fillet(radius).rotate((0,0,0),(0,0,1),turn).translate(at)
        plate,large=cq.Workplane("XY").box(70,70,12),cq.Workplane("XY").box(110,110,10)
        pin=cq.Workplane("XY").circle(3).extrude(11).translate((0,0,-6))
        parts={"pocket":(plate.cut(block(14,14,2.5,33)),[(14,14,2.5)]),"boss":(plate.union(block(20,9,2,52,(4,-7,0),16)),[(20,9,2)]),
               "large plate":(large.cut(block(16,10,3,70)),[(16,10,3)]),"at the edge":(plate.cut(block(12,12,2.5,0,(28.5,0,-8))),[(12,12,2.5)]),
               "around a pin":(plate.cut(block(20,16,3,25)).union(pin),[(20,16,3)]),
               "side by side":(large.cut(block(12,12,2.5,20,(-10,0,-8))).cut(block(16,10,2.5,65,(10,0,-8))),[(12,12,2.5),(16,10,2.5)])}
        for name,(part,expected) in parts.items():
            for angle,turns in ((.3,(0,110)),(.12,(40,75,145))):
                mesh=stl_mesh(part.val(),.1,angle);points=np.asarray(mesh["vertices"])
                for turn in turns:
                    with self.subTest(name=name,angle=angle,turn=turn):
                        rotation=cq.Plane((0,0,0)).rotated((turn,turn*.6,turn*1.7));matrix=np.array([rotation.xDir.toTuple(),rotation.yDir.toTuple(),rotation.zDir.toTuple()])
                        records=self.recognize(context({**mesh,"vertices":(points@matrix).astype(np.float32).astype(float).tolist()}),["rounded_rectangle_extrusion"])["recognition_records"]
                        found=sorted(tuple(round(record["geometry"]["dimensions"][key],3) for key in ("width","height","corner_radius")) for record in records)
                        self.assertEqual(found,expected)
                        for record in records:self.assertGreater(abs(np.dot(record["geometry"]["direction"],matrix[2])),1-1e-9)

    def test_scope_clips_and_budget_never_widen_original_support(self):
        c=context(mesh_for(cq.Solid.makeBox(2,3,4)))
        result=inspect(c,{"id":"r0"},{"kind":"recognize","scope":"all","families":["plane"],"recognition_triangle_budget":2})
        self.assertEqual(result["status"],"partial")
        p=result["payload"];self.assertEqual(p["recognition_work"]["processed_triangle_count"],2)
        self.assertTrue(set(range(2,len(c["triangles"])))<=set(p["recognition_unknown_triangle_ids"]))
        selected=inspect(c,{"id":"r0"},{"kind":"select","box":{"min":[0,0,0],"max":[1,1,1],"mode":"clip"}})["payload"]
        clipped=inspect(c,{"id":"r0"},{"kind":"recognize","selection":{"evidence_ref":selected["id"]},"families":["plane"]},lambda _:selected)
        self.assertEqual(clipped["status"],"partial")
        self.assertFalse(clipped["payload"]["recognition_records"])
        self.assertTrue(any(d["code"]=="CLIPPED_RECOGNITION_SCOPE" for d in clipped["diagnostics"]))
        ordinary=inspect(c,{"id":"r0"},{"kind":"select","scope":"all"})["payload"]
        missing=fit(c,[ordinary],families=["torus"])
        self.assertEqual(missing["status"],"no_result")
        self.assertTrue(any(d["code"]=="RECOGNITION_EVIDENCE_REQUIRED" for d in missing["diagnostics"]))

    def test_private_dense_holder_recognition_when_supplied(self):
        supplied=os.environ.get("LAD_MESH_HOLDER_STL")
        if not supplied:self.skipTest("Set LAD_MESH_HOLDER_STL for private dense-holder recognition")
        path=Path(supplied);before=hashlib.sha256(path.read_bytes()).hexdigest()
        c,_=open_reference(path,units="mm",max_deviation=.03,source_kind="cad_tessellation")
        self.assertGreater(len(c["triangles"]),12000)
        evidence=self.recognize(c)
        entries=evidence["recognition_records"]
        self.assertTrue(any(x["family"]=="helical_sweep" and abs(x["geometry"]["pitch"]-4)<.001 for x in entries))
        self.assertTrue(any(x["family"]=="rounded_rectangle_extrusion" and abs(x["geometry"]["dimensions"]["width"]-15)<.01 for x in entries))
        self.assertTrue(any(x["family"]=="concentric_spherical_shell" and abs(x["geometry"]["outer_radius"]-50)<.01 and abs(x["geometry"]["inner_radius"]-45)<.01 for x in entries))
        for major,minor in ((24.5,2.),(23.5,1.)):
            self.assertTrue(any(x["family"]=="torus" and abs(x["geometry"]["major_radius"]-major)<.01 and abs(x["geometry"]["minor_radius"]-minor)<.01 for x in entries))
        self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(),before)

    def test_degenerate_reference_facets_remain_unknown_and_plane_residuals_are_measured(self):
        c=context({"vertices":[[0,0,0],[1,0,0],[1,1,0],[0,1,1e-8]],"triangles":[[0,1,2],[0,2,3],[0,0,1]]})
        before=copy.deepcopy(c)
        result=inspect(c,{"id":"r0"},{"kind":"recognize","scope":"all","families":["plane"]})
        self.assertEqual(result["status"],"partial",result)
        evidence=result["payload"]
        self.assertIn(2,evidence["recognition_unknown_triangle_ids"])
        self.assertTrue(any(d["code"]=="DEGENERATE_RECOGNITION_SCOPE" for d in result["diagnostics"]))
        plane=evidence["recognition_records"][0]
        self.assertGreater(plane["fit_report"]["source_vertex_maximum"],0)
        self.assertGreater(plane["fit_report"]["triangle_centroid_maximum"],0)
        self.assertEqual(c,before)
        empty=context({"vertices":[[0,0,0],[1,0,0],[2,0,0]],"triangles":[[0,1,2]]})
        only=self.recognize(empty,["plane"])
        self.assertEqual(only["recognition_unknown_triangle_ids"],[0])
        self.assertFalse(only["recognition_records"])

    def test_mixed_evidence_and_unsupported_regional_refinement_are_explicit(self):
        c=context(mesh_for(cq.Solid.makeTorus(10,2)))
        recognized=self.recognize(c,["torus"],role="first")
        ordinary=inspect(c,{"id":"r0"},{"kind":"select","scope":"all"})["payload"]
        for families in ("auto",["torus","plane"]):
            mixed=fit(c,[recognized,ordinary],families=families)
            self.assertEqual(mixed["status"],"no_result")
            self.assertEqual(mixed["payload"],[])
            self.assertTrue(any(d["code"]=="UNSUPPORTED_MIXED_EVIDENCE" and "atomic edit group" in d["message"] for d in mixed["diagnostics"]))
        unchanged=fit(c,[recognized],families=["torus"],constraints=[{"kind":"fixed","parameter":"major_radius","value":10}])
        self.assertTrue(unchanged["payload"],unchanged)
        changed=fit(c,[recognized],families=["torus"],constraints=[{"kind":"fixed","parameter":"major_radius","value":11}])
        self.assertEqual(changed["status"],"no_result")
        self.assertTrue(any(d["code"]=="RECOGNITION_REFIT_UNSUPPORTED" for d in changed["diagnostics"]))
        second=self.recognize(c,["torus"],role="second")
        relational=fit(c,[recognized,second],families=["torus"],constraints=[{"kind":"parallel","members":[recognized["id"],second["id"]]}])
        self.assertEqual(relational["status"],"no_result")
        self.assertTrue(any(d["code"]=="UNSUPPORTED_RECOGNITION_CONSTRAINT" for d in relational["diagnostics"]))


if __name__=="__main__":unittest.main()
