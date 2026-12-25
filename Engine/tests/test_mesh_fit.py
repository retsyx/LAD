"""Fitted analytic alternatives, joint hard relationships and profile evidence."""
import json
import math
from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from mesh_inspect import inspect
from mesh_fit import fit


def cylinder_wall(radius=3,height=10,count=32,origin=(0,0,0),top_radius=None):
    top_radius=radius if top_radius is None else top_radius
    vertices=[[r*math.cos(i*2*math.pi/count)+origin[0],r*math.sin(i*2*math.pi/count)+origin[1],z+origin[2]] for z,r in ((0,radius),(height,top_radius)) for i in range(count)]
    triangles=[]
    for i in range(count):j=(i+1)%count;triangles.extend([[i,j,j+count],[i,j+count,i+count]])
    return vertices,triangles


def grid(rows,closed=True):
    """The triangles between successive rows of as many points, and the points."""
    count=len(rows[0]);steps=range(count if closed else count-1);triangles=[]
    for k in range(len(rows)-1):
        for i in steps:
            a,b=count*k+i,count*k+(i+1)%count
            triangles.extend([[a,b,b+count],[a,b+count,a+count]])
    return [p for row in rows for p in row],triangles


def arc(radius,z,count,first=0,degrees=360):
    """Points a step apart on a circle about z; an open arc includes both ends."""
    return [[radius*math.cos(math.radians(first+degrees*i/count)),radius*math.sin(math.radians(first+degrees*i/count)),z] for i in range(count+(degrees<360))]


def prism(outline,height,caps=True):
    """A bar with a convex outline, or only its sides."""
    points,triangles=grid([[[x,y,z] for x,y in outline] for z in (0,height)]);n=len(outline)
    return points,triangles+[[k,k+i,k+i+1] for k in (0,n) for i in range(1,n-1)]*caps


def globe(radius,count,first=-90,last=90):
    """Bands of a sphere between two latitudes, as wide as their facets."""
    steps=round((last-first)*count/360);latitudes=[math.radians(first+(last-first)*i/steps) for i in range(steps+1)]
    return grid([arc(radius*math.cos(a)*(abs(a)<1.57),radius*math.sin(a),count) for a in latitudes])


# Turn and scale of a part as designed, and of two STL files.
POSES=((None,1),(1,.05),(2,40))


def side_by_side(*meshes,seed=None):
    """One part of several surfaces, turned as a whole, with the evidence of each and its turn."""
    points=[];triangles=[];groups=[]
    for vertices,faces in meshes:
        groups.append(list(range(len(triangles),len(triangles)+len(faces))));triangles+=[[k+len(points) for k in face] for face in faces];points+=[list(p) for p in vertices]
    turn=np.eye(3) if seed is None else np.linalg.qr(np.random.default_rng(seed).normal(size=(3,3)))[0]
    turn=turn*np.linalg.det(turn);c=ctx((np.asarray(points)@turn.T).astype(np.float32).astype(float),triangles)
    return c,[evidence(c,{"kind":"select","triangle_ids":ids}) for ids in groups],turn


def moved(mesh,offset):
    return (np.asarray(mesh[0],float)+offset).tolist(),mesh[1]


def as_stl(mesh,seed=None,scale=1,offset=20):
    """Separate triangles in single precision, as an STL has them, turned and moved unless seed is None."""
    points=np.asarray(mesh[0],float)[np.asarray(mesh[1])]*scale
    if seed is not None:
        random=np.random.default_rng(seed);turn,_=np.linalg.qr(random.normal(size=(3,3)))
        if np.linalg.det(turn)<0:turn[:,0]*=-1
        points=random.permutation(points)@turn.T+random.uniform(-1,1,3)*offset*scale
    points=points.reshape(-1,3).astype(np.float32).astype(float)
    return points,np.arange(len(points)).reshape(-1,3)


def ctx(vertices,triangles,**options):
    return {"id":"source-context","source_hash":"immutable-source", "vertices":vertices,"triangles":triangles,"units":"mm","max_deviation":.03,"source_kind":"cad_tessellation",**options}


def evidence(context,query=None):
    result=inspect(context,{"id":"r0"},query or {"kind":"select","scope":"all"})
    if result["status"] not in ("ok","partial"):raise AssertionError(result)
    return result["payload"]


class FitTests(unittest.TestCase):
    def test_cylinder_fit_preserves_observed_extents_and_chord_discrepancy(self):
        c=ctx(*cylinder_wall());e=evidence(c);result=fit(c,[e],families=["cylinder","cone"])
        self.assertEqual(result["status"],"ok",result)
        candidate=next(x for x in result["payload"] if x["family"]=="cylinder");member=candidate["members"][0]
        self.assertAlmostEqual(member["geometry"]["radius"],3,places=7)
        self.assertTrue(np.allclose(member["observed_extent"]["axial_interval"],[-5,5]))
        self.assertFalse(member["observed_extent"]["terminal_faces_observed"])
        self.assertGreater(member["fit_report"]["triangle_interior_sampled_maximum"],0)
        self.assertEqual(candidate["fit_report"]["guarantee"],"sampled_local_fit_only")
        self.assertEqual(candidate["inferred_extensions"][member["id"]]["material_role"],"unknown")

    def test_cone_is_fitted_from_geometric_radius_taper(self):
        c=ctx(*cylinder_wall(radius=4,top_radius=2));result=fit(c,[evidence(c)],families=["cone"])
        self.assertEqual(result["status"],"ok",result);geometry=result["payload"][0]["members"][0]["geometry"]
        self.assertAlmostEqual(abs(geometry["slope"]),.2,places=5)
        member=result["payload"][0]["members"][0];interval=member["observed_extent"]["axial_interval"]
        self.assertTrue(np.allclose(sorted(geometry["radius"]+geometry["slope"]*np.asarray(interval)),[2,4],atol=1e-5))

    def test_extents_are_those_of_the_selected_surface_for_every_kind_of_source(self):
        # Rings of a decimated scan are far apart, those of a dense one exceed the sample budget.
        walls={"two rings":(grid([arc(5,z,48) for z in (0,10)]),"cylinder",10,360),
               "dense":(grid([arc(5,z,96) for z in np.linspace(0,10,16)]),"cylinder",10,360),
               "arc across the start of the circle":(grid([arc(5,z,24,100,170) for z in (0,10)],False),"cylinder",10,170),
               "broken wall":(grid([arc(5,z,40,-150,300) for z in (0,10)],False),"cylinder",10,300),
               "cone":(grid([arc(5,0,48),arc(3,4,48)]),"cone",4,360)}
        for source in ("unknown","scan"):
            for name,(mesh,family,length,degrees) in walls.items():
                for seed,scale in ((None,1),(1,1),(2,.05),(3,30)):
                    with self.subTest(source=source,wall=name,scale=scale,seed=seed):
                        points,triangles=as_stl(mesh,seed,scale)
                        c=ctx(points,triangles,max_deviation=.05*scale,source_kind=source)
                        result=fit(c,[evidence(c)],families=[family]);self.assertTrue(result["payload"],result)
                        member=result["payload"][0]["members"][0];extent=member["observed_extent"]
                        low,high=extent["axial_interval"];self.assertAlmostEqual((high-low)/scale,length,places=3)
                        self.assertEqual(extent["bounds"],{"min":points.min(axis=0).tolist(),"max":points.max(axis=0).tolist()})
                        start,end=extent["angular_interval"]
                        for value in (end-start,extent["angular_span"],2*math.pi-extent["unsupported_angular_gap"]):
                            self.assertAlmostEqual(math.degrees(value),degrees,places=3)
                        # The interval counts from the reported direction and holds every point.
                        axis=np.asarray(member["geometry"]["axis"]);x=np.asarray(extent["angular_zero_direction"]);q=points-member["geometry"]["origin"]
                        beyond=(np.arctan2(q@np.cross(axis,x),q@x)-start+1e-4)%(2*math.pi)
                        self.assertLess(beyond.max(),end-start+2e-4)

    def test_extents_of_a_clipped_selection_end_at_the_cut(self):
        points,triangles=grid([arc(5,z,96) for z in (0,10)])
        for source in ("unknown","scan"):
            c=ctx(points,triangles,source_kind=source)
            e=evidence(c,{"kind":"select","box":{"min":[-9,-9,2],"max":[9,9,5.5],"mode":"clip"}})
            result=fit(c,[e],families=["cylinder"]);self.assertTrue(result["payload"],result)
            extent=result["payload"][0]["members"][0]["observed_extent"];low,high=extent["axial_interval"]
            self.assertAlmostEqual(high-low,3.5,places=6);self.assertAlmostEqual(extent["angular_span"],2*math.pi,places=6)

    def test_a_few_triangles_of_a_scan_are_enough_for_their_surface(self):
        surfaces={"plane":([[0,0,0],[20,0,0],[20,30,0],[0,30,0]],[[0,1,2],[0,2,3]]),"cone":grid([arc(5,0,48),arc(0,8,48)])}
        for family,mesh in surfaces.items():
            for seed in range(6):
                with self.subTest(family=family,seed=seed):
                    c=ctx(*as_stl(mesh,seed),source_kind="scan");result=fit(c,[evidence(c)],families=[family])
                    self.assertTrue(result["payload"],result);geometry=result["payload"][0]["members"][0]["geometry"]
                    if family=="cone":self.assertLess(abs(abs(geometry["slope"])-5/8),.001)

    def test_every_part_of_a_large_selection_counts_by_its_area(self):
        def halves(upper,lean=0):
            """A wall of radius 10 with 128 large triangles up to z=10, and beyond it 5120 small ones that can lean or have another radius."""
            coarse,large=cylinder_wall(10,10,64);fine,small=grid([arc(upper,z,64) for z in np.linspace(10,20,41)])
            c=ctx(coarse+[[x+lean*(z-10),y,z] for x,y,z in fine],large+[[k+len(coarse) for k in face] for face in small])
            return fit(c,[evidence(c)],families=["cylinder"])["payload"][0]["members"][0]
        member=halves(10.02)
        # The areas are as 10 to 10.02, and the error is a hundredth all over.
        self.assertAlmostEqual(member["geometry"]["radius"],(10**2+10.02**2)/20.02,delta=2e-4)
        self.assertAlmostEqual(member["fit_report"]["area_weighted_rms"],.01,delta=2e-4)
        # Least squares through the centers at each height, those of the lower half being at 0 and 10: covariance .1/3 to variance 125/3.
        axis=halves(10,.002)["geometry"]["axis"];self.assertAlmostEqual(axis[0]/axis[2],.0008,delta=1e-5)

    def test_an_edit_with_the_observed_extent_builds_the_selection(self):
        from mesh_edits import compile_edit
        import worker
        # The pointed cone's tip lands on either side of the fitted apex.
        parts=[(grid([arc(5,z,96) for z in (0,2,10)]),"cylinder",250*math.pi,(None,1))]
        parts+=[(grid([arc(5,0,96),arc(2.5,4,96),arc(0,8,96)]),"cone",200*math.pi/3,(None,1,2,3))]
        for mesh,family,volume,seeds in parts:
            for source in ("unknown","scan"):
                for seed in seeds:
                    with self.subTest(family=family,source=source,seed=seed):
                        c=ctx(*as_stl(mesh,seed),source_kind=source);result=fit(c,[evidence(c)],families=[family])
                        self.assertTrue(result["payload"],result);candidate=result["payload"][0]
                        edit={"kind":"body","operation":"create","body_id":"body-main","tool":{"fit_candidate":candidate["id"],"extent":{"mode":"observed"}}}
                        plan=compile_edit(c,{"id":"r0","script":None,"state":{"body_ids":[]}},edit,lambda *_:candidate)
                        shape=worker.build_shape({"title":"Observed","summary":"Observed extent","units":"mm","script":plan["script"]})
                        self.assertLess(abs(shape.Volume()/volume-1),.002)

    def test_a_tilted_flat_face_is_fitted_with_the_default_families(self):
        outline=[[0,0],[30,0],[30,6],[6,6],[6,25],[0,25]];plane=lambda points:[[x,y,0] for x,y in points]
        faces={"two triangles":(plane([[0,0],[20,0],[20,30],[0,30]]),[[0,1,2],[0,2,3]]),
               "divided":grid([[[x,y,0] for x in range(0,25,6)] for y in range(0,25,6)],False),
               "L":(plane(outline),[[0,1,2],[0,2,3],[0,3,4],[0,4,5]]),"disc":(arc(8,0,40),[[0,i,i+1] for i in range(1,39)])}
        for name,(points,triangles) in faces.items():
            for noise in (0,.004):
                for seed in range(4):
                    with self.subTest(face=name,noise=noise,seed=seed):
                        rough=np.asarray(points,float)+np.random.default_rng(seed).normal(size=(len(points),3))*noise
                        c=ctx(*as_stl((rough,triangles),seed));e=evidence(c)
                        self.assertNotEqual(fit(c,[e])["status"],"error")
                        found=fit(c,[e],families=["plane","cone"])["payload"]
                        self.assertIn("plane",[candidate["family"] for candidate in found])

    def test_cones_are_found_from_almost_cylindrical_to_almost_flat(self):
        for angle in (.05,1,45,80,84,85,87,89,89.7):
            a=math.radians(angle);rings=[(10-t*math.sin(a),t*math.cos(a)) for t in (0,2,4)]
            for name,mesh in (("whole",grid([arc(r,z,48) for r,z in rings])),("quarter",grid([arc(r,z,12,0,90) for r,z in rings],False))):
                with self.subTest(half_angle=angle,part=name):
                    c=ctx(*as_stl(mesh,3));result=fit(c,[evidence(c)],families=["cone"]);self.assertTrue(result["payload"],result)
                    self.assertAlmostEqual(math.degrees(result["payload"][0]["members"][0]["geometry"]["half_angle"]),angle,places=2)

    def families(self,mesh,seed,scale,**options):
        c=ctx(*as_stl(mesh,seed,scale),max_deviation=.03*scale,**options);result=fit(c,[evidence(c)]);self.assertNotEqual(result["status"],"error",result)
        return [candidate["family"] for candidate in result["payload"]],result

    def test_a_flat_face_is_a_plane_first_and_no_curved_surface(self):
        flat=lambda outline:[[x,y,0] for x,y in outline]
        faces={"two triangles":(flat([[0,0],[20,0],[20,30],[0,30]]),[[0,1,2],[0,2,3]]),"narrow":(flat([[0,0],[100,0],[100,2],[0,2]]),[[0,1,2],[0,2,3]]),
               "one triangle":(flat([[0,0],[20,0],[7,13]]),[[0,1,2]]),"divided":grid([flat([[x,y] for x in range(0,25,6)]) for y in range(0,25,6)],False),
               "L":(flat([[0,0],[30,0],[30,6],[6,6],[6,25],[0,25]]),[[0,1,2],[0,2,3],[0,3,4],[0,4,5]]),"disc":(arc(8,0,40),[[0,i,i+1] for i in range(1,39)])}
        for name,mesh in faces.items():
            for source in ("unknown","scan"):
                for seed,scale in (*POSES,*((seed,1) for seed in range(10,20))):
                    with self.subTest(face=name,source=source,seed=seed,scale=scale):
                        found,_=self.families(mesh,seed,scale,source_kind=source);self.assertEqual(found[0],"plane");self.assertFalse({"cylinder","cone","sphere"}&set(found),found)

    def test_faces_between_corners_on_a_curved_surface_do_not_make_it_one(self):
        square=[(0,0),(10,0),(10,10),(0,10)];polygon=lambda n:[point[:2] for point in arc(10,0,n)]
        wall=lambda *outline:grid([[[x,y,z] for x,y in outline] for z in (0,20)],False)
        block=[[x,y,z] for z,a in ((1,1),(0,0)) for x,y in ((a,a),(20-a,a),(20-a,10-a),(a,10-a))]
        parts={"box":prism([(0,0),(20,0),(20,30),(0,30)],10),"cube":prism(square,10),"long bar":prism([(0,0),(2,0),(2,2),(0,2)],60),"square tube":prism(square,30,False),
               "triangular bar":prism(polygon(3),20),"pentagonal sides":prism(polygon(5),20,False),"nut":prism(polygon(6),5),"octagonal bar":prism(polygon(8),20),"pin":prism(polygon(24),20),
               "right angle":wall((10,0),(0,0),(0,10)),"slight bend":wall((-10,0),(0,0),(9.85,1.74)),"channel":wall((0,10),(0,0),(20,0),(20,10)),"groove":wall((-7,7),(0,0),(10,0),(17,7)),
               "corner of a cube":([[0,0,0],[10,0,0],[10,10,0],[0,10,0],[0,0,10],[10,0,10],[0,10,10]],[[0,1,2],[0,2,3],[0,1,5],[0,5,4],[0,3,6],[0,6,4]]),
               "chamfered face":(block,[[0,1,2],[0,2,3]]+[t for i in range(4) for t in ([4+i,4+(i+1)%4,(i+1)%4],[4+i,(i+1)%4,i])]),
               "pyramid":([[0,0,10],[10,10,0],[-10,10,0],[-10,-10,0],[10,-10,0]],[[0,1,2],[0,2,3],[0,3,4],[0,4,1]])}
        for name,mesh in parts.items():
            for source,poses in (("unknown",POSES),("scan",POSES[1:2])):
                for seed,scale in poses:
                    with self.subTest(part=name,source=source,seed=seed,scale=scale):
                        found,_=self.families(mesh,seed,scale,source_kind=source);self.assertFalse({"cylinder","cone","sphere"}&set(found),found)
        c=ctx(*parts["box"]);result=fit(c,[evidence(c)],families=["cylinder","sphere"])
        self.assertEqual(result["status"],"no_result");self.assertIn("CORNERS_ONLY",[d["code"] for d in result["diagnostics"]])

    def test_the_true_surface_comes_first_however_coarse_its_mesh(self):
        # The radius of a cone is measured halfway.
        surfaces={"cylinder":lambda n:grid([arc(5,z,n) for z in (0,10)]),"thin cylinder":lambda n:grid([arc(5,z,n) for z in (0,.4)]),"cone":lambda n:grid([arc(6,0,n),arc(4,3,n)]),
                  "chamfer cone":lambda n:grid([arc(5.2,0,n),arc(4.8,.4,n)]),"pointed cone":lambda n:grid([arc(5,0,n),arc(0,8,n)]),"sphere":lambda n:globe(5,n),
                  "half cylinder":lambda n:grid([arc(5,z,n//2,0,180) for z in (0,10)],False),"quarter cone":lambda n:grid([arc(6,0,n//4,0,90),arc(4,3,n//4,0,90)],False),"dome sphere":lambda n:globe(5,n,30)}
        for name,surface in surfaces.items():
            family=name.split()[-1]
            for count in (6,7,8,12,24,60) if name in ("cylinder","cone","sphere") else (6,16,60):
                if count<12 and name.split()[0] in ("half","quarter","dome"):continue
                for seed,scale in POSES:
                    with self.subTest(surface=name,segments=count,seed=seed,scale=scale):
                        found,result=self.families(surface(count),seed,scale);self.assertEqual(found[:1],[family],result["diagnostics"])
                        member=result["payload"][0]["members"][0];geometry,doubts=member["geometry"],member["conditioning_report"]["ambiguous_parameters"]
                        if family=="cone":self.assertAlmostEqual(abs(geometry["slope"]),{"cone":2/3,"chamfer":1,"pointed":5/8,"quarter":2/3}[name.split()[0]],places=3)
                        else:self.assertAlmostEqual(geometry["radius"]/scale,5,places=3)
                        # A few sides a turn may be straight ones by design.
                        self.assertEqual("arcs_or_straight_sides" in doubts,count<9);self.assertEqual(["ARCS_OR_STRAIGHT_SIDES"]*(count<9),[d["code"] for d in result["diagnostics"]])
                        self.assertEqual("facets_stray_beyond_tolerance" in doubts,count<30)

    def test_the_order_of_alternatives_does_not_depend_on_the_pose(self):
        surfaces={"band of a sphere":(globe(5,24,30,45),["cone","sphere"]),"slight draft":(grid([arc(5,0,48),arc(4.9,10,48)]),["cone"]),"bore":(grid([arc(5,z,32) for z in (0,3,10)]),["cylinder"])}
        for name,(mesh,families) in surfaces.items():
            for seed in range(12):
                with self.subTest(surface=name,seed=seed):self.assertEqual(self.families(mesh,seed,(1,.05,40)[seed%3])[0],families)

    def test_omitted_alternatives_are_counted(self):
        c=ctx(*globe(5,24,30,45),fit_policy={"max_candidates":1});result=fit(c,[evidence(c)])
        self.assertEqual((result["status"],[candidate["family"] for candidate in result["payload"]]),("ok",["cone"]))
        note,=result["diagnostics"];self.assertEqual((note["code"],note["omitted_count"]),("ALTERNATIVES_OMITTED",1));self.assertIn("sphere",note["message"])

    def test_every_recognized_feature_is_returned(self):
        import cadquery as cq
        from mesh_edits import compile_edit
        from mesh_tools import _summary
        import worker
        centers=[(20.*x-50,20.*y-50) for x in range(6) for y in range(6)]
        points,triangles=cq.Workplane().box(120,120,8).faces(">Z").workplane().pushPoints(centers).hole(6).val().tessellate(.05,.2)
        c=ctx([p.toTuple() for p in points],triangles);e=evidence(c,{"kind":"recognize","scope":"all"})
        # The top and bottom, and the four sides.
        for families,holes,flats in (("auto",36,6),(["cylinder"],36,0)):
            result=fit(c,[e],families=families);found=[member for candidate in result["payload"] for member in candidate["members"]];bores=[m for m in found if m["family"]=="cylinder"]
            self.assertEqual((len(result["payload"]),len(bores),len(found)-len(bores)),(holes+flats,holes,flats))
            at=sorted(tuple(np.round(m["geometry"]["origin"][:2],4)+0.) for m in bores);self.assertEqual(at,sorted(centers))
            self.assertTrue(np.allclose([m["geometry"]["radius"] for m in bores],3,atol=1e-5));self.assertNotIn("FEATURES_OMITTED",[d["code"] for d in result["diagnostics"]])
            # The answer and its record are about as large as the features, however large the part is.
            shown=_summary(result);self.assertEqual([item["id"] for item in shown["payload"]],[item["id"] for item in result["payload"]])
            self.assertLess(len(json.dumps(shown)),1000*len(shown["payload"]));self.assertLess(len(json.dumps(result)),20*len(triangles)+5000*len(found))
        hole=result["payload"][30];left,=hole["unresolved_evidence"];self.assertEqual(left["triangle_count"],len(triangles)-len(hole["members"][0]["supporting_triangle_ids"]))
        edit={"kind":"body","operation":"create","body_id":"pin","tool":{"fit_candidate":hole["id"],"extent":{"mode":"observed"}}}
        plan=compile_edit(c,{"id":"r0","script":None,"state":{"body_ids":[]}},edit,lambda *_:hole)
        self.assertAlmostEqual(worker.build_shape({"title":"Pin","summary":"One hole","units":"mm","script":plan["script"]}).Volume(),72*math.pi,places=2)
        # Only more features than anyone could go through are cut, and counted.
        many=[{**e["recognition_records"][-1],"id":f"recognition-{i}","area":float(i)} for i in range(300)]
        cut=fit(c,[{**e,"recognition_records":many}],families=[many[0]["family"]]);self.assertEqual([item["members"][0]["recognition_record_id"] for item in cut["payload"]],[f"recognition-{i}" for i in range(299,43,-1)])
        self.assertEqual([(d["code"],d["omitted_count"]) for d in cut["diagnostics"]],[("FEATURES_OMITTED",44)]);self.assertEqual(_summary(cut)["payload"][-1]["omitted_count"],192)

    def test_a_partial_fit_names_the_faces_that_stray_between_their_corners(self):
        # A shaft with a flat, whose last two triangles have all their corners on the round.
        c=ctx(*as_stl(prism([point[:2] for point in arc(8,0,48,45,270)],20,False)))
        self.assertEqual(fit(c,[evidence(c)],families=["cylinder"])["status"],"no_result")
        c["fit_policy"]={"allow_partial":True};result=fit(c,[evidence(c)]);candidate=result["payload"][0]
        self.assertEqual((result["status"],candidate["family"]),("partial","cylinder"));self.assertAlmostEqual(candidate["members"][0]["geometry"]["radius"],8,places=6)
        self.assertEqual({item["triangle_id"] for item in candidate["unresolved_evidence"]},{96,97})
        self.assertAlmostEqual(max(item["distance"] for item in candidate["unresolved_evidence"]),8-8*math.cos(math.radians(45)),places=6)

    def test_a_failure_of_one_family_is_reported_and_leaves_the_others(self):
        import mesh_fit
        from unittest import mock
        optimize=mesh_fit._optimize_primitive;c=ctx(*as_stl(cylinder_wall(),1));e=evidence(c)
        def failing(*families):
            def solve(geometry,*arguments):
                if geometry["kind"] in families:raise ValueError("no convergence")
                return optimize(geometry,*arguments)
            return mock.patch.object(mesh_fit,"_optimize_primitive",solve)
        with failing("cone"):result=fit(c,[e])
        self.assertIn("cylinder",[candidate["family"] for candidate in result["payload"]])
        self.assertTrue(any(d["code"]=="NUMERICAL_FAILURE" and "cone" in d["message"] for d in result["diagnostics"]))
        with failing("cone","cylinder"):nothing=fit(c,[e],families=["cone","cylinder"])
        self.assertEqual(nothing["status"],"no_result")
        self.assertEqual(sum(d["code"]=="NUMERICAL_FAILURE" for d in nothing["diagnostics"]),2)
        with failing("cone"):wrong=fit(c,[e],constraints=[{"kind":"fixed"}])
        self.assertEqual(wrong["status"],"error")

    def test_sphere_alternative_and_small_cap_identifiability(self):
        import cadquery as cq
        shape=cq.Solid.makeSphere(5,angleDegrees1=-90,angleDegrees2=90);vertices,triangles=shape.tessellate(.1,.3)
        c=ctx([v.toTuple() for v in vertices],triangles);result=fit(c,[evidence(c)],families=["sphere"])
        self.assertEqual(result["status"],"ok",result)
        self.assertAlmostEqual(result["payload"][0]["members"][0]["geometry"]["radius"],5,places=5)

    def test_a_fit_takes_as_many_records_as_its_tool_offers(self):
        engine=Path(__file__).resolve().parents[1];tools=json.loads((engine/"agent-tools.json").read_text())
        most=next(tool for tool in tools if tool["name"]=="lad_mesh_fit")["inputSchema"]["properties"]["evidenceIDs"]["maxItems"];self.assertIn(f"takes 1 to {most} evidence IDs",(engine/"mesh-api.md").read_text())
        radii=[2+.05*k for k in range(most)]
        c,records,_=side_by_side(*(moved(cylinder_wall(radius),[k%8*10,k//8*10,0]) for k,radius in enumerate(radii)),seed=3)
        result=fit(c,records,families=["cylinder"]);self.assertEqual(result["status"],"ok",result["diagnostics"])
        np.testing.assert_allclose([member["geometry"]["radius"] for member in result["payload"][0]["members"]],radii,atol=1e-4)
        refused=fit(c,records+records[:1]);self.assertEqual((refused["status"],refused["diagnostics"][0]["message"]),("error",f"A fit takes 1 to {most} evidence records"))

    def test_joint_counterbore_is_one_alternative_with_shared_axis(self):
        a,ta=cylinder_wall(2,5);b,tb=cylinder_wall(3,3,origin=(0,0,5));c=ctx(a+b,ta+[[i+len(a) for i in t] for t in tb])
        first=evidence(c,{"kind":"select","triangle_ids":list(range(len(ta)))});second=evidence(c,{"kind":"select","triangle_ids":list(range(len(ta),len(ta)+len(tb)))})
        constraints=[{"kind":"coaxial","members":[first["id"],second["id"]],"strength":"hard"}]
        result=fit(c,[first,second],families=["cylinder"],constraints=constraints)
        self.assertEqual(result["status"],"ok",result);candidate=result["payload"][0]
        self.assertEqual(candidate["family"],"joint");self.assertEqual(len(candidate["members"]),2)
        self.assertTrue(candidate["hard_constraint_report"][0]["satisfied"])
        self.assertTrue(np.array_equal(candidate["members"][0]["geometry"]["axis"],candidate["members"][1]["geometry"]["axis"]))
        self.assertNotEqual(candidate["members"][0]["observed_extent"]["axial_interval"],candidate["members"][1]["observed_extent"]["axial_interval"])

    def test_conflicting_fixed_values_and_unsupported_tangency_are_not_silently_relaxed(self):
        c=ctx(*cylinder_wall());e=evidence(c)
        constraints=[{"kind":"fixed","parameter":"radius","value":2},{"kind":"fixed","parameter":"radius","value":3}]
        result=fit(c,[e],families=["cylinder"],constraints=constraints)
        self.assertEqual(result["status"],"no_result");self.assertEqual(result["diagnostics"][0]["code"],"CONSTRAINT_CONFLICT")
        unsupported=fit(c,[e],families=["cylinder"],constraints=[{"kind":"tangent"}])
        self.assertEqual(unsupported["status"],"error");self.assertEqual(unsupported["diagnostics"][0]["code"],"UNSUPPORTED_CONSTRAINT")

    def families_of(self,result):
        return [[member["family"] for member in candidate["members"]] for candidate in result["payload"]]

    def test_constraints_hold_with_the_default_families(self):
        # A countersink is as good a sphere, which has no axis.
        parts={"cylinder":[grid([arc(radius,z,32) for z in (0,10)]) for radius in (3,5)],"cone":[grid([arc(radius,0,24),arc(radius-.7,.8,24)]) for radius in (4,6)]}
        for family,(first,second) in parts.items():
            for seed in (None,1,2):
                c,(a,b),turn=side_by_side(first,moved(second,(20,0,0)),seed=seed);axis=turn[:,2]
                members=[fit(c,[e])["payload"][0]["members"][0] for e in (a,b)];ids=[member["id"] for member in members];parallel={"kind":"parallel","members":[a["id"],b["id"]]}
                pairs={"parallel":[parallel],"by member":[{"kind":"parallel","members":ids}],"mixed":[{"kind":"parallel","members":[a["id"],ids[1]]}],"soft":[{**parallel,"strength":"soft","weight":2}],
                       "chained":[parallel,{"kind":"fixed","parameter":"axis","value":(-axis).tolist(),"evidence_ref":b["id"]}]}
                for name,constraints in pairs.items():
                    with self.subTest(constraint=name,family=family,seed=seed):
                        result=fit(c,[a,b],constraints=constraints);self.assertEqual((result["status"],self.families_of(result)[:1]),("ok",[[family]*2]),result["diagnostics"])
                        one,other=(member["geometry"] for member in result["payload"][0]["members"]);self.assertAlmostEqual(abs(np.dot(one["axis"],axis)),1,places=9)
                        if name!="soft":self.assertTrue(np.array_equal(one["axis"],other["axis"]))
                radius=members[0]["geometry"]["radius"]+.01
                for name,constraint in {"axis":{"parameter":"axis","value":axis.tolist()},"origin":{"parameter":"origin","value":(axis*.4).tolist()},"member":{"parameter":"radius","value":radius,"member":ids[0]}}.items():
                    with self.subTest(fixed=name,family=family,seed=seed):
                        result=fit(c,[a],constraints=[{"kind":"fixed",**constraint}]);self.assertEqual((result["status"],self.families_of(result)[0]),("ok",[family]),result["diagnostics"])
                        self.assertTrue(np.allclose(result["payload"][0]["members"][0]["geometry"][constraint["parameter"]],constraint["value"],atol=1e-9))
        c,_,_=side_by_side(prism([(0,0),(20,0),(20,30),(0,30)],5));sides=[evidence(c,{"kind":"select","triangle_ids":ids}) for ids in ([8,9],[10,11])]
        self.assertEqual(self.families_of(fit(c,sides,constraints=[{"kind":"parallel","members":[e["id"] for e in sides]}])),[["plane","plane"]])

    def test_the_slope_of_a_cone_turns_with_a_constrained_axis(self):
        # These axes have two equal coordinates, so rounding decides which way each fitted one points.
        cones=[grid([arc(5,0,48),arc(3,4,48)]),moved(grid([arc(2,0,40),arc(6,4,40)]),(0,0,10))];axis=np.array([1,-1,0])/2**.5;frame=np.column_stack(([0,0,1],np.cross(axis,[0,0,1]),axis))
        for seed in range(6):
            with self.subTest(seed=seed):
                noise=np.random.default_rng(seed);meshes=[((np.asarray(points)@frame.T+noise.normal(size=(len(points),3))*1e-6).tolist(),faces) for points,faces in cones]
                c,(a,b),_=side_by_side(*meshes);shared={"kind":"coaxial","members":[a["id"],b["id"]]};angle={"kind":"fixed","parameter":"half_angle","value":math.pi/4,"evidence_ref":b["id"]}
                for sign in (1,-1):
                    result=fit(c,[a,b],constraints=[shared,angle,{"kind":"fixed","parameter":"axis","value":(sign*axis).tolist(),"evidence_ref":a["id"]}])
                    self.assertTrue(result["payload"],result["diagnostics"]);first,second=(member["geometry"] for member in result["payload"][0]["members"])
                    self.assertAlmostEqual(first["slope"],-sign/2,places=5);self.assertAlmostEqual(second["slope"],sign,places=9)

    def test_fixed_values_reach_every_member_they_are_tied_to(self):
        steps=[cylinder_wall(2,5),moved(cylinder_wall(3,3),(0,0,5)),moved(cylinder_wall(4,3),(0,0,8))];off=lambda line,point:np.linalg.norm(np.cross(np.subtract(point,line["origin"]),line["axis"]))
        c,records,turn=side_by_side(*steps,seed=4);point=lambda x,z:(turn@[x,0,z]).tolist()
        fixed=lambda k,value,parameter="origin":{"kind":"fixed","parameter":parameter,"value":value,"evidence_ref":records[k]["id"]}
        tied=lambda kind,*pairs:[{"kind":kind,"members":[records[i]["id"],records[j]["id"]]} for i,j in pairs]
        def cylinders(*constraints,count=3):
            result=fit(c,records[:count],families=["cylinder"],constraints=list(constraints));self.assertEqual(result["status"],"ok",result["diagnostics"]);return [member["geometry"] for member in result["payload"][0]["members"]]
        for pair in ((0,1),(1,0)):
            for held in ((0,),(1,),(0,1)):
                with self.subTest(pair=pair,held=held):
                    # None of these points is on a fitted axis, but all are within the tolerance of one.
                    places={0:point(0,1),1:point(.008,6)} if len(held)>1 else {held[0]:point(.005,1)}
                    lines=cylinders(*tied("coaxial",pair),*(fixed(k,places[k]) for k in held),count=2)
                    for k in held:self.assertEqual(lines[k]["origin"],places[k])
                    self.assertLess(max(off(lines[0],lines[1]["origin"]),off(lines[1],lines[0]["origin"])),1e-8)
                    if len(held)>1:np.testing.assert_allclose(np.cross(lines[0]["axis"],np.subtract(places[1],places[0])),0,atol=1e-9)
        for chain in (((0,1),(1,2)),((1,2),(0,1)),((1,0),(2,1))):
            for k in range(3):
                with self.subTest(chain=chain,held=k):
                    lines=cylinders(*tied("coaxial",*chain),fixed(k,point(.005,1)));self.assertLess(max(off(line,point(.005,1)) for line in lines),1e-8)
                    tilt=turn@[.0005,0,1]
                    for kind in ("coaxial","parallel"):
                        for line in cylinders(*tied(kind,*chain),fixed(k,tilt.tolist(),"axis")):np.testing.assert_allclose(np.cross(line["axis"],tilt),0,atol=1e-9)
        for name,constraints in {"axis elsewhere":[fixed(0,point(0,1)),fixed(1,point(.008,6)),fixed(0,point(0,1),"axis")],"axis off the mesh":[fixed(0,point(0,1)),fixed(1,point(.1,6))]}.items():
            with self.subTest(conflict=name):
                result=fit(c,records[:2],families=["cylinder"],constraints=tied("coaxial",(0,1))+constraints);self.assertEqual((result["status"],result["diagnostics"][0]["code"]),("no_result","CONSTRAINT_CONFLICT"))

    def test_a_constraint_no_fit_can_satisfy_is_named_with_the_reason(self):
        bore=grid([arc(3,z,32) for z in (0,10)]);c,(a,b),_=side_by_side(bore,moved(bore,(20,0,0)),seed=3);parallel={"kind":"parallel","members":[a["id"],b["id"]]}
        def refused(constraints,*texts,records=(a,b)):
            result=fit(c,list(records),constraints=constraints);self.assertEqual((result["status"],[d["code"] for d in result["diagnostics"]]),("no_result",["CONSTRAINT_CONFLICT"]))
            for text in texts:self.assertIn(text,result["diagnostics"][0]["message"])
        refused([parallel,{"kind":"fixed","parameter":"radius","value":3.5,"evidence_ref":b["id"]}],"Constraint 2 (fixed radius)","0.5 mm")
        refused([{"kind":"concentric","members":[a["id"],b["id"]]}],"Constraint 1 (concentric)","a center","cylinder")
        refused([{"kind":"fixed","parameter":"normal","value":[0,0,1]}],"Constraint 1 (fixed)","normal","cylinder",records=(a,))
        refused([{"kind":"fixed","parameter":"radius","value":3,"evidence_ref":a["id"]},{"kind":"fixed","parameter":"radius","value":3.01,"evidence_ref":b["id"]},{"kind":"equal_radius","members":[a["id"],b["id"]]}],"not all together")
        # A fit of this evidence that the requested families leave out.
        c,(band,),_=side_by_side(globe(5,24,30,45));cone=fit(c,[band],families=["cone"])["payload"][0]["members"][0]["id"]
        result=fit(c,[band],families=["sphere"],constraints=[{"kind":"fixed","parameter":"radius","value":5,"member":cone}])
        self.assertEqual(result["status"],"no_result");self.assertIn("names a cone",result["diagnostics"][0]["message"])

    def test_malformed_constraints_end_the_call(self):
        bore=grid([arc(3,z,32) for z in (0,10)]);c,(a,b),_=side_by_side(bore,moved(bore,(20,0,0)));pair=[a["id"],b["id"]];fixed={"kind":"fixed","evidence_ref":a["id"]}
        malformed=["parallel",{},{"kind":"tangent","members":pair},{"kind":"parallel"},{"kind":"parallel","members":pair[:1]},{"kind":"parallel","members":[pair[0]]*2},{"kind":"parallel","members":[pair[0],"evidence-other"]},{"kind":"parallel","members":pair,"strength":"firm"},
                   {"kind":"parallel","members":pair,"strength":"soft","weight":-1},{**fixed,"parameter":"colour","value":1},{**fixed,"parameter":"radius"},{**fixed,"parameter":"radius","value":"wide"},{**fixed,"parameter":"axis","value":[0,1]},{**fixed,"parameter":"axis","value":[0,0,0]},
                   {**fixed,"parameter":"radius","value":math.inf},{"kind":"fixed","parameter":"radius","value":3}]
        for constraint in malformed:
            with self.subTest(constraint=constraint):
                result=fit(c,[a,b],constraints=[{"kind":"parallel","members":pair},constraint]);self.assertEqual((result["status"],result["payload"]),("error",None));self.assertIn("Constraint 2",result["diagnostics"][0]["message"])

    def test_the_likeliest_of_many_combinations_is_tried_first(self):
        # Each band is as good a cone as a sphere, so there are 256 combinations.
        band=globe(5,24,30,45);c,records,turn=side_by_side(*[moved(band,(15*i,0,0)) for i in range(8)],seed=1)
        result=fit(c,records);self.assertEqual(self.families_of(result)[0],["cone"]*8);self.assertIn("BUDGET_EXHAUSTED",[d["code"] for d in result["diagnostics"]])
        result=fit(c,records,constraints=[{"kind":"parallel","members":[records[0]["id"],record["id"]]} for record in records[1:]])
        self.assertEqual((result["status"],self.families_of(result)),("ok",[["cone"]*8]))
        result=fit(c,records,constraints=[{"kind":"fixed","parameter":"center","value":(turn@[105,0,0]).tolist(),"evidence_ref":records[7]["id"]}])
        self.assertEqual(self.families_of(result)[0],["cone"]*7+["sphere"])

    def test_a_fixed_value_picks_the_recognized_features_that_have_it(self):
        import cadquery as cq
        plate=cq.Workplane().box(60,40,8).faces(">Z").workplane().pushPoints([(-20,0),(0,0)]).hole(6).faces(">Z").workplane().pushPoints([(20,0)]).hole(8)
        points,triangles=plate.val().tessellate(.05,.2);c=ctx([p.toTuple() for p in points],triangles);e=evidence(c,{"kind":"recognize","scope":"all"})
        bore=max((m for item in fit(c,[e],families=["cylinder"])["payload"] for m in item["members"]),key=lambda m:m["geometry"]["radius"]);radius=bore["geometry"]["radius"]
        fixed=lambda **changes:fit(c,[e],constraints=[{"kind":"fixed","parameter":"radius","value":radius,**changes}])
        for changes in ({},{"evidence_ref":e["id"]},{"member":bore["id"]},{"member":bore["recognition_record_id"]}):
            found=fixed(**changes);self.assertEqual([item["members"][0]["id"] for item in found["payload"]],[bore["id"]],found["diagnostics"])
        self.assertEqual([d["code"] for d in fixed(value=radius+1)["diagnostics"]],["RECOGNITION_REFIT_UNSUPPORTED"])
        self.assertEqual(fixed(parameter="pitch")["status"],"error");self.assertEqual(fixed(parameter="slope")["status"],"no_result")

    def test_a_constraint_does_not_move_a_section_away_from_its_mesh(self):
        c=ctx(*cylinder_wall());e=evidence(c,{"kind":"section","planes":[{"origin":[0,0,z],"normal":[0,0,1]} for z in (2,8)]})
        for family,parameter,same,other in (("extrusion","direction",[0,0,1],[1,0,1]),("profile","origin",[0,0,2],[5,0,2])):
            fixed=lambda value:fit(c,[e],families=[family],constraints=[{"kind":"fixed","parameter":parameter,"value":value}])
            self.assertEqual(fixed(same)["status"],"ok");self.assertEqual(fixed(other)["status"],"no_result")

    def test_profiles_and_extrusions_require_observed_sections_and_preserve_open_traces(self):
        c=ctx(*cylinder_wall());e=evidence(c,{"kind":"section","planes":[{"origin":[0,0,z],"normal":[0,0,1]} for z in (2,8)]})
        result=fit(c,[e],families=["profile","extrusion"])
        self.assertIn(result["status"],("ok","partial"),result)
        profile=next(x for x in result["payload"] if x["family"]=="profile")["members"][0]["geometry"]
        self.assertTrue(profile["loops"][0]["closed"])
        self.assertEqual([segment["kind"] for segment in profile["loops"][0]["segments"]],["circle"])
        extrusion=next(x for x in result["payload"] if x["family"]=="extrusion")["members"][0]["geometry"]
        self.assertAlmostEqual(extrusion["observed_interval"][1]-extrusion["observed_interval"][0],6)
        self.assertNotIn("height",extrusion,"Observed section spacing is not an automatically inferred solid termination")

    def test_revolution_checks_multiple_azimuths_and_all_selected_points(self):
        c=ctx(*cylinder_wall());result=fit(c,[evidence(c)],families=["revolution"])
        self.assertIn(result["status"],("ok","partial"),result)
        geometry=result["payload"][0]["members"][0]["geometry"]
        self.assertEqual(geometry["kind"],"revolution");self.assertNotIn("angle_degrees",geometry)
        self.assertTrue(geometry["observed_angle_intervals"])

    def test_stale_evidence_and_empty_search_do_not_manufacture_a_model(self):
        c=ctx(*cylinder_wall());e=evidence(c);e["source_hash"]="stale"
        result=fit(c,[e],families=["cylinder"]);self.assertEqual(result["status"],"error")
        unsupported=fit(c,[evidence(c)],families=["freeform"])
        self.assertEqual(unsupported["status"],"no_result");self.assertEqual(unsupported["payload"],[])


if __name__=="__main__":unittest.main()
