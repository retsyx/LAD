"""Outlines, extrusions and revolutions read from sections of a mesh, and the bodies built from them."""
import copy
import math
from pathlib import Path
import sys
import unittest

import cadquery as cq
import numpy as np

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from mesh_compare import compare,geometry_digest
from mesh_edits import compile_edit
from mesh_fit import fit
from mesh_inspect import inspect
import worker


def turned_about(axis,angle):
    a=np.asarray(axis,float)/np.linalg.norm(axis);k=np.array([[0,-a[2],a[1]],[a[2],0,-a[0]],[-a[1],a[0],0]])
    return np.eye(3)+math.sin(angle)*k+(1-math.cos(angle))*k@k


# (rotation, shift, scale, whether coordinates are rounded as in an STL file)
POSES={"as drawn":(np.eye(3),np.zeros(3),1.,False),"tilted STL":(turned_about([1,2,3],.8),np.array([31.7,-12.3,55.1]),1.,True),
       "small":(turned_about([3,-1,2],2.1),np.array([.3,.1,-.2]),.05,True),"large":(turned_about([-1,1,1],1.3),np.array([310.,-120.,55.]),20.,True)}


def arc(center,radius,start,end,count):
    return [[center[0]+radius*math.cos(start+(end-start)*i/count),center[1]+radius*math.sin(start+(end-start)*i/count)] for i in range(count+1)]


def distinct(points):
    result=[p for p,q in zip(points,points[-1:]+points[:-1]) if math.dist(p,q)>1e-9]
    return result


def regular(count,radius,phase=.2,center=(0,0)):
    return arc(center,radius,phase,phase+2*math.pi,count)[:-1]


def rounded(width,height,radius,chords):
    x,y=width/2-radius,height/2-radius
    return distinct([p for center,start in (((x,-y),-math.pi/2),((x,y),0),((-x,y),math.pi/2),((-x,-y),math.pi)) for p in arc(center,radius,start,start+math.pi/2,chords)])


def slot(length,radius,chords):
    return distinct(arc((length/2,0),radius,-math.pi/2,math.pi/2,chords)+arc((-length/2,0),radius,math.pi/2,3*math.pi/2,chords))


def signed_area(points):
    x,y=np.asarray(points,float).T
    return float((x*np.roll(y,-1)-y*np.roll(x,-1)).sum()/2)


def turned_volume(outline):
    a=np.asarray(outline,float);b=np.roll(a,-1,axis=0)
    return abs(math.pi/3*float(np.sum((a[:,0]*b[:,1]-b[:,0]*a[:,1])*(a[:,0]+b[:,0]))))


def walls(outlines,low=0.,high=10.):
    """The side walls that sweep closed outlines from one height to another, two triangles to each side."""
    vertices=[];triangles=[]
    for outline in outlines:
        first,count=len(vertices),len(outline);vertices+=[[x,y,z] for z in (low,high) for x,y in outline]
        for i in range(count):
            a,b=first+i,first+(i+1)%count;triangles+=[[a,b,b+count],[a,b+count,a+count]]
    return np.asarray(vertices,float),np.asarray(triangles)


def drilled_plate(outline,holes,pose,height=10.):
    """A closed plate with holes, triangulated by the kernel from polygons."""
    wire=lambda points:cq.Wire.makePolygon([cq.Vector(*p) for p in points],close=True)
    vertices,triangles=cq.Solid.extrudeLinear(wire(outline),[wire(hole) for hole in holes],cq.Vector(0,0,height)).tessellate(1e-3)
    return posed([v.toTuple() for v in vertices],pose),np.asarray(triangles)


def turned(outline,count,phase=.3):
    """The closed surface that a (radius, height) outline sweeps; points on the axis become one vertex each."""
    vertices=[];rows=[];triangles=[]
    for radius,height in outline:
        ring=[(radius*math.cos(phase+2*math.pi*i/count),radius*math.sin(phase+2*math.pi*i/count),height) for i in range(count if radius else 1)]
        rows.append([len(vertices)+i%len(ring) for i in range(count+1)]);vertices+=ring
    for low,high in zip(rows,rows[1:]+rows[:1]):
        for i in range(count):
            triangles+=[t for t in ([low[i],low[i+1],high[i+1]],[low[i],high[i+1],high[i]]) if len(set(t))==3]
    return np.asarray(vertices,float),np.asarray(triangles)


def posed(vertices,pose):
    rotation,shift,scale,single=POSES[pose];moved=scale*np.asarray(vertices)@rotation.T+shift
    return moved.astype(np.float32).astype(float) if single else moved


def reference(vertices,triangles,allowed,**options):
    return {"id":"source","source_hash":"immutable-source","vertices":vertices,"triangles":triangles,"units":"mm","max_deviation":allowed,"source_kind":"unknown",**options}


def sections(context,pose,heights,**query):
    rotation,shift,scale,_=POSES[pose]
    planes=[{"origin":(scale*rotation@[0,0,z]+shift).tolist(),"normal":rotation[:,2].tolist()} for z in heights]
    result=inspect(context,{"id":"r0"},{"kind":"section","planes":planes,**query})
    if result["status"] not in ("ok","partial"):raise AssertionError(result)
    return result["payload"]


def everything(context):
    return inspect(context,{"id":"r0"},{"kind":"select","scope":"all"})["payload"]


def kinds(loop):return "".join(segment["kind"][0] for segment in loop["segments"])


def arc_radius(segment):
    a,b,c=(math.dist(segment[p],segment[q]) for p,q in (("start","mid"),("mid","end"),("end","start")))
    s=(a+b+c)/2
    return a*b*c/(4*math.sqrt(max(s*(s-a)*(s-b)*(s-c),1e-300)))


def built(member,**choices):
    """The body that the edit compiler makes from a fitted member."""
    candidate={"id":"fit","members":[copy.deepcopy(member)],"evidence_ids":[]}
    if member["family"]=="profile":choices.setdefault("realization","extrusion")
    plan=compile_edit({"id":"source","units":"mm"},{"id":"r0","script":None,"state":{"body_ids":[]}},
                      {"kind":"body","operation":"create","tool":{"fit_candidate":"fit",**choices}},lambda *_:candidate)
    return worker.build_shape({"title":"Fitted body","summary":"Body of a fitted section","units":"mm","script":plan["script"]})


class OutlineFitTests(unittest.TestCase):
    HEIGHTS=(.01,5.03)

    def outline(self,points,height,pose,allowed=.05,holes=()):
        scale=POSES[pose][2];vertices,triangles=walls([points,*holes]);context=reference(posed(vertices,pose),triangles,allowed*scale)
        result=fit(context,[sections(context,pose,[height])],families=["profile"])
        return result,[candidate["members"][0] for candidate in result["payload"]],scale

    def test_the_sides_of_regular_polygons_are_not_replaced_by_the_circle_through_their_corners(self):
        for count in range(3,25):
            points=regular(count,5);away=5*(1-math.cos(math.pi/count))
            for pose in POSES:
                for height in (0.,.01,5.03) if pose=="as drawn" else (.01,5.03):
                    with self.subTest(count=count,pose=pose,height=height):
                        result,members,scale=self.outline(points,height,pose)
                        readings=[kinds(member["geometry"]["loops"][0]) for member in members]
                        # Fewer than seven sides are never round, and a circle within the allowance always is.
                        expected=["l"*count] if count<7 else ["l"*count,"c"] if count<=12 else ["c"]
                        self.assertEqual(readings,expected)
                        if readings[0][0]=="l":
                            if height==5.03:self.assertAlmostEqual(built(members[0],extent={"mode":"depth","depth":2*scale}).Volume()/(2*scale**3*signed_area(points)),1,places=5)
                            self.assertLess(members[0]["fit_report"]["sampled_maximum"],1e-5*scale)
                        if readings[-1]=="c":
                            # The report measures the sides, not only the corners.
                            self.assertAlmostEqual(members[-1]["fit_report"]["sampled_maximum"]/scale,away,delta=2e-3)
                            self.assertEqual(result["status"],"partial" if away>.05 else "ok")
                            self.assertEqual("arcs_or_straight_sides" in members[-1]["conditioning_report"]["ambiguous_parameters"],away>.05)
                            self.assertEqual([d["code"] for d in result["diagnostics"]],["ARCS_OR_STRAIGHT_SIDES"] if away>.05 else [])

    def test_straight_outlines_are_exact_however_close_to_a_corner_the_section_cuts_a_triangle(self):
        star=[[r*math.cos(math.pi*i/5),r*math.sin(math.pi*i/5)] for i in range(10) for r in [8 if i%2==0 else 3.5]]
        for name,points in {"rectangle":[[0,0],[20,0],[20,12],[0,12]],"L":[[0,0],[20,0],[20,5],[5,5],[5,14],[0,14]],"star":star,
                            "chamfered":[[1,0],[19,0],[20,1],[20,11],[19,12],[1,12],[0,11],[0,1]]}.items():
            for pose in POSES:
                for height in self.HEIGHTS:
                    with self.subTest(name=name,pose=pose,height=height):
                        result,(member,),scale=self.outline(points,height,pose,allowed=.2)
                        self.assertEqual((result["status"],kinds(member["geometry"]["loops"][0])),("ok","l"*len(points)))
                        if height==.01:self.assertAlmostEqual(built(member,extent={"mode":"depth","depth":scale}).Volume()/scale**3/signed_area(points),1,places=5)

    def test_arcs_keep_their_radius_and_end_where_the_outline_turns_straight(self):
        flat=arc((0,0),6,.8,2*math.pi-.8,40)
        for name,points,turns,lines,radius in (("rounded rectangle",rounded(20,12,2,4),4,4,2),("one more chord",rounded(20,12,2,5),4,4,2),("three chords",rounded(20,12,1,3),4,4,1),
                                               ("two chords",rounded(20,12,.6,2),4,4,.6),("slot",slot(12,4,16),2,2,4),("finely meshed slot",slot(12,4,120),2,2,4),("flat on a round",flat,1,1,6)):
            for pose in POSES:
                for height in self.HEIGHTS:
                    with self.subTest(name=name,pose=pose,height=height):
                        result,(member,),scale=self.outline(points,height,pose);segments=member["geometry"]["loops"][0]["segments"]
                        self.assertEqual((result["status"],sorted(kinds(member["geometry"]["loops"][0]))),("ok",["a"]*turns+["l"]*lines))
                        for segment in segments:
                            if segment["kind"]=="arc":self.assertAlmostEqual(arc_radius(segment)/scale,radius,delta=2e-3)

    def test_a_flat_on_a_round_part_is_reported_and_coarse_slots_are_read_both_ways(self):
        for pose in POSES:
            with self.subTest(pose=pose):
                # Every corner of a round bar with a flat lies on its circle.
                result,(member,),scale=self.outline(arc((0,0),6,.4,2*math.pi-.4,60),5.03,pose)
                self.assertEqual((result["status"],sorted(kinds(member["geometry"]["loops"][0]))),("ok",["a","l"]))
                result,members,scale=self.outline(slot(12,4,4),5.03,pose)
                self.assertEqual([sorted(kinds(member["geometry"]["loops"][0])) for member in members],[["l"]*10,["a","a","l","l"]])
                self.assertAlmostEqual(members[1]["fit_report"]["sampled_maximum"]/scale,4*(1-math.cos(math.pi/8)),places=4)
                self.assertEqual(result["status"],"partial")

    def test_a_tight_fit_tolerance_still_accepts_chords_within_the_source_allowance(self):
        vertices,triangles=walls([regular(32,3)])
        context=reference(vertices,triangles,.03,fit_policy={"distance_tolerance":.001})
        result=fit(context,[sections(context,"as drawn",[5.03])],families=["profile"])
        self.assertEqual((result["status"],kinds(result["payload"][0]["members"][0]["geometry"]["loops"][0])),("ok","c"))

    def test_a_drilled_plate_is_rebuilt_with_one_wall_to_each_hole_and_passes_the_final_comparison(self):
        # No quarter of these circles ends at a corner of the mesh.
        centers=((-6,2),(7,-1));holes=[regular(26,3,center=centers[0]),regular(31,2,center=centers[1])]
        for pose in ("as drawn","tilted STL"):
            with self.subTest(pose=pose):
                context=reference(*drilled_plate([[-15,-8],[15,-8],[15,8],[-15,8]],holes,pose),.05)
                result=fit(context,[sections(context,pose,[5.03])],families=["profile"]);member=result["payload"][0]["members"][0]
                self.assertEqual((result["status"],sorted(kinds(loop) for loop in member["geometry"]["loops"])),("ok",["c","c","llll"]))
                rotation,shift,_,_=POSES[pose]
                body=built(member,extent={"mode":"bounded","interval":[-5.03,4.97]},loop_roles=["outer" if kinds(loop)=="llll" else "hole" for loop in member["geometry"]["loops"]])
                self.assertEqual(sum(face.geomType()=="CYLINDER" for face in body.Faces()),2)
                self.assertAlmostEqual(body.Volume(),4800-130*math.pi,delta=.01)
                context["policy"]={"reference_interpretation":{"material":"oriented_closed_boundary","nesting":"single_component"},"completion_obligations":[
                    {"id":str(x),"kind":"through_bore","origin":(rotation@[x,y,0]+shift).tolist(),"axis":rotation[:,2].tolist(),"radius":radius,"tolerance":1e-4} for (x,y),radius in zip(centers,(3,2))]}
                context["measure_shape"]=worker._shape_measurements
                report=compare(context,{"id":"r1","shape":body,"geometry_hash":geometry_digest(body),"representation":{"status":"reconstructed_brep","method":"typed_cad_construction","source_hash":context["source_hash"]}},quality="final")
                self.assertEqual([check["status"] for check in report["feature_checks"]["completion_obligations"]],["pass","pass"])
                self.assertEqual(report["acceptance"],"pass",report)

    def test_shafts_and_cones_with_a_vertex_on_the_axis_have_straight_profiles(self):
        for name,outline in {"shaft":[[0,0],[5,0],[5,20],[0,20]],"cone":[[0,0],[7,0],[0,15]],"stepped":[[0,0],[7,0],[7,6],[4,6],[4,16],[2,16],[2,30],[0,30]]}.items():
            vertices,triangles=turned(outline,48)
            for pose in POSES:
                with self.subTest(name=name,pose=pose):
                    scale=POSES[pose][2];context=reference(posed(vertices,pose),triangles,.05*scale)
                    result=fit(context,[everything(context)],families=["revolution"])
                    self.assertTrue(result["payload"],result["diagnostics"])
                    loop,=result["payload"][0]["members"][0]["geometry"]["profile"]["loops"]
                    self.assertEqual(kinds(loop),"l"*len(outline))
                    self.assertGreater(min(p[0] for segment in loop["segments"] for p in (segment["start"],segment["end"])),-1e-9*scale)



class CurveFitTests(unittest.TestCase):
    """A line or a circle as the whole section of one surface."""
    def cut(self,outlines,families,pose="as drawn",height=5.03,closed=True,faces=None,**options):
        """The fit to a section of upright walls. Faces chooses some of the walls, in the order of their sides."""
        vertices,triangles=walls(outlines)
        if not closed:triangles=triangles[:-2]
        if faces is not None:triangles=triangles[[2*k+i for k in faces for i in (0,1)]]
        context=reference(posed(vertices,pose),triangles,.05*POSES[pose][2],**options)
        return fit(context,[sections(context,pose,[height])],families=families)

    def test_a_circle_is_that_of_the_mesh_corners_and_has_its_measured_depth(self):
        for pose,(rotation,shift,scale,single) in POSES.items():
            exact=(2e-5 if single else 1e-9)*scale
            for count in (5,6,7,12,48):
                for height in (.01,5.03):
                    with self.subTest(pose=pose,count=count,height=height):
                        result=self.cut([regular(count,5,center=(3,2))],["circle"],pose,height);away=5*(1-math.cos(math.pi/count));codes=[d["code"] for d in result["diagnostics"]]
                        # As in a profile, fewer than seven sides are straight ones.
                        if count<7:self.assertEqual((result["status"],codes),("no_result",["CORNERS_ONLY","NO_ACCEPTABLE_FIT"]));continue
                        member,=result["payload"][0]["members"];geometry,report=member["geometry"],member["fit_report"]
                        np.testing.assert_allclose(geometry["center"],scale*rotation@[3,2,height]+shift,atol=exact);self.assertAlmostEqual(geometry["radius"],5*scale,delta=exact)
                        np.testing.assert_allclose(np.cross(geometry["normal"],rotation[:,2]),0,atol=1e-5)
                        self.assertAlmostEqual(report["chord_middle_sampled_maximum"],away*scale,delta=exact);self.assertLess(report["source_vertex_or_fit_sample_maximum"],exact)
                        coarse=away>.05;self.assertEqual((result["status"],codes),("partial",["ARCS_OR_STRAIGHT_SIDES"]) if coarse else ("ok",[]))
                        self.assertEqual(member["conditioning_report"]["ambiguous_parameters"],["arcs_or_straight_sides"]*coarse)

    def test_an_arc_reports_the_part_of_the_circle_that_was_observed(self):
        for degrees in (30,90,250):
            with self.subTest(degrees=degrees):
                member,=self.cut([arc((3,2),5,0,math.radians(degrees),degrees//5)],["circle"],closed=False)["payload"][0]["members"]
                np.testing.assert_allclose([*member["geometry"]["center"],member["geometry"]["radius"]],[3,2,5.03,5],atol=1e-9)
                self.assertAlmostEqual(math.degrees(member["observed_extent"]["angular_span"]),degrees)
                self.assertEqual(member["conditioning_report"]["ambiguous_parameters"],["radius_and_center_weakly_determined_on_short_arc"]*(degrees<60))

    def test_a_line_runs_along_a_straight_wall_and_past_a_gap_in_it(self):
        rectangle=[[0,0],[20,0],[20,12],[0,12]];notched=[[0,0],[5,0],[5,3],[11,3],[11,0],[20,0],[20,12],[0,12]]
        for pose,(rotation,shift,scale,single) in POSES.items():
            for outline,faces in ((rectangle,[0]),(notched,[0,4])):
                with self.subTest(pose=pose,faces=faces):
                    result=self.cut([outline],["line","circle"],pose,faces=faces);member,=result["payload"][0]["members"];geometry=member["geometry"]
                    self.assertEqual((len(result["payload"]),member["family"]),(1,"line"));origin=((np.asarray(geometry["origin"])-shift)/scale)@rotation
                    np.testing.assert_allclose(np.cross(geometry["direction"],rotation[:,0]),0,atol=1e-5);np.testing.assert_allclose(origin[1:],[0,5.03],atol=1e-5)
                    ends=(np.asarray(geometry["origin"])[:,None]+np.outer(geometry["direction"],member["observed_extent"]["parameter_interval"])-shift[:,None]).T@rotation[:,0]/scale
                    np.testing.assert_allclose(sorted(ends),[0,20],atol=1e-5)

    def test_a_section_with_more_than_one_line_or_circle_has_no_single_answer(self):
        plate=[[-15,-8],[15,-8],[15,8],[-15,8]];hole=regular(48,3);partial={"fit_policy":{"allow_partial":True}}
        for name,outlines in {"plate and hole":[plate,hole],"two holes":[hole,regular(48,3,center=(9,0))],"slot":[slot(12,4,16)],
                              "round with a flat":[arc((0,0),6,.4,2*math.pi-.4,60)],"chamfered hexagon":[[p for k in range(6) for p in arc((0,0),5,k*math.pi/3+.2,k*math.pi/3+.9,1)]]}.items():
            for options in ({},partial):
                with self.subTest(name=name,options=options):
                    result=self.cut(outlines,["line","circle"],**options);self.assertEqual((result["status"],result["payload"]),("no_result",[]))
                    self.assertEqual("has 2 curves" in result["diagnostics"][-1]["message"],len(outlines)==2)

    def test_a_partial_circle_lists_the_corners_that_leave_it(self):
        rings=[regular(48,3),regular(48,8)];self.assertEqual(self.cut(rings,["circle"])["status"],"no_result")
        result=self.cut(rings,["circle"],fit_policy={"allow_partial":True});candidate,=result["payload"];left=candidate["unresolved_evidence"]
        self.assertEqual((result["status"],len(left),{item["category"] for item in left}),("partial",48,{"section_corner_check"}))
        self.assertAlmostEqual(candidate["members"][0]["geometry"]["radius"],8,delta=.05)
        for item in left:self.assertAlmostEqual(math.hypot(*item["position"][:2]),3);self.assertAlmostEqual(item["distance"],5,delta=.05)

    def test_the_surface_that_was_cut_comes_before_its_section(self):
        vertices,triangles=walls([regular(64,5)]);context=reference(vertices,triangles,.05);result=fit(context,[sections(context,"as drawn",[5.03])])
        self.assertEqual([candidate["family"] for candidate in result["payload"]],["cylinder","circle","profile"])
        whole=fit(context,[everything(context)],families=["cylinder"])["payload"][0]["members"][0];cylinder=result["payload"][0]["members"][0]
        self.assertEqual((cylinder["geometry"],cylinder["fit_report"]),(whole["geometry"],whole["fit_report"]))
        # Where the plane misses the part, only the surface can be fitted.
        missed=sections(context,"as drawn",[50.]);self.assertEqual(fit(context,[missed],families=["line","circle"])["status"],"no_result")
        self.assertEqual([candidate["family"] for candidate in fit(context,[missed],families=["line","circle","cylinder"])["payload"]],["cylinder"])


class ExtrusionFitTests(unittest.TestCase):
    BOX=[[0,0],[20,0],[20,12],[0,12]]

    def extrusions(self,vertices,triangles,pose,heights,**options):
        scale=POSES[pose][2];context=reference(posed(vertices,pose),triangles,.05*scale,**options)
        return fit(context,[sections(context,pose,heights)],families=["extrusion"])

    def swept(self,outline,moved,levels):
        """The walls of an outline that `moved(points, fraction)` changes along ten units of height."""
        outline=np.asarray(outline,float);rows=[np.column_stack((moved(outline,k/levels),np.full(len(outline),10*k/levels))) for k in range(levels+1)];n=len(outline)
        return np.vstack(rows),np.array([t for k in range(levels) for i in range(n) for a,b in [(k*n+i,k*n+(i+1)%n)] for t in ([a,b,b+n],[a,b+n,a+n])])

    def cut(self,tool):
        vertices,triangles=cq.Workplane("XY").box(20,12,10,centered=False).cut(tool).val().tessellate(.01,.2)
        return np.array([v.toTuple() for v in vertices]),np.array(triangles)

    def test_the_same_outline_at_any_two_heights_is_an_extrusion(self):
        for name,outline,holes in (("box",self.BOX,[]),("L",[[0,0],[20,0],[20,5],[5,5],[5,14],[0,14]],[]),("slot",slot(12,4,16),[]),("hexagon",regular(6,5),[]),("round",regular(48,5),[]),
                                   ("drilled plate",self.BOX,[regular(26,3,center=(8,6)),regular(26,1.5,center=(15,4))])):
            for pose in POSES:
                scale=POSES[pose][2];vertices,triangles=drilled_plate(outline,holes,pose)
                for heights in ((2.03,7.9),(.01,9.99),(5,5.3),(1,3,9)):
                    with self.subTest(name=name,pose=pose,heights=heights):
                        context=reference(vertices,triangles,.05*scale);result=fit(context,[sections(context,pose,heights)],families=["extrusion"])
                        self.assertEqual((result["status"],len(result["payload"])),("ok",1));member=result["payload"][0]["members"][0]
                        low,high=member["geometry"]["observed_interval"];self.assertAlmostEqual((high-low)/scale,heights[-1]-heights[0],places=6)
                        self.assertEqual(result["payload"][0]["unresolved_evidence"],[]);self.assertLess(member["fit_report"]["sampled_maximum"],.05*scale)
                        if heights!=(2.03,7.9):continue
                        loops=member["geometry"]["profile"]["loops"];areas=[abs(signed_area([segment.get("start") for segment in loop["segments"]])) if len(loop["segments"])>1 else math.pi*loop["segments"][0]["radius"]**2 for loop in loops]
                        body=built(member,extent={"mode":"bounded","interval":[-2.03*scale,7.97*scale]},**({"loop_roles":["outer" if area==max(areas) else "hole" for area in areas]} if holes else {}))
                        # Arcs hold a little more than the chords that the mesh draws them with.
                        exact=10*(abs(signed_area(outline))-sum(abs(signed_area(hole)) for hole in holes))
                        self.assertAlmostEqual(body.Volume()/scale**3/exact,1,delta=5e-3)
                        box=body.BoundingBox();size=np.ptp(vertices,axis=0)
                        for got,value in zip((box.xlen,box.ylen,box.zlen),size):self.assertAlmostEqual(got/scale,value/scale,delta=.06)

    def test_walls_that_lean_twist_or_swell_are_not_an_extrusion_however_close_the_sections(self):
        def leaning(p,f):return p+[f,0]
        def growing(p,f):return p+(p-p.mean(axis=0))/np.abs(p-p.mean(axis=0)).max(axis=0)*f
        def turning(angle):return lambda p,f:(p-p.mean(axis=0))@turned_about([0,0,1],angle*f)[:2,:2].T+p.mean(axis=0)
        def swelling(p,f):return p+(p-p.mean(axis=0))*.4*f*(1-f)
        square=[[-5,-5],[5,-5],[5,5],[-5,5]];cases=[]
        for levels in (1,30):
            cases+=[("lean",self.BOX,leaning,levels,((1,9),(4,6),(5,5.3))),("taper",self.BOX,growing,levels,((1,9),(4,6),(5,5.3))),("round taper",regular(48,5),growing,levels,((1,9),(4,6),(5,5.3))),
                    ("coarse taper",regular(8,5),lambda p,f:p*(1-.06*f),levels,((1,9),(9,1),(5,5.5))),
                    ("twist",square,turning(.3),levels,((1,9),(5,5.3))),("quarter turn",square,turning(math.pi/2),levels,((.0005,9.9995),))]
        cases.append(("barrel",regular(48,5),swelling,30,((1,9),(3,7))))
        for name,outline,moved,levels,spans in cases:
            for pose in ("as drawn","tilted STL") if levels==1 else ("small",):
                for heights in spans:
                    with self.subTest(name=name,levels=levels,pose=pose,heights=heights):
                        result=self.extrusions(*self.swept(outline,moved,levels),pose,heights)
                        self.assertEqual((result["status"],[d["code"] for d in result["diagnostics"] if d["code"]!="ARCS_OR_STRAIGHT_SIDES"]),("no_result",["NOT_ONE_EXTRUSION","NO_ACCEPTABLE_FIT"]))
        # A taper within the tolerance is one, and the report has its size.
        result=self.extrusions(*self.swept(self.BOX,lambda p,f:p+[.04*f,0],1),"as drawn",(1,9))
        self.assertEqual(result["status"],"ok");self.assertAlmostEqual(result["payload"][0]["members"][0]["fit_report"]["sampled_maximum"],.036,places=6)

    def test_what_lies_between_equal_sections_is_part_of_the_answer(self):
        across=cq.Workplane("XY").box(30,30,2,centered=False)
        parts={"side hole":(cq.Workplane("XZ").center(10,5).circle(2).extrude(-30),(1,9)),"gap":(across.translate((-5,-5,4)),(1,9)),
               "groove":(across.translate((-5,11,4)),(1,9)),"cavity":(cq.Workplane("XY").box(8,5,4,centered=False).translate((5,4,3)),(1,9))}
        for name,(tool,heights) in parts.items():
            for pose in ("as drawn","tilted STL"):
                with self.subTest(name=name,pose=pose):
                    vertices,triangles=self.cut(tool);result=self.extrusions(vertices,triangles,pose,heights)
                    self.assertEqual((result["status"],result["diagnostics"][0]["code"]),("no_result","NOT_ONE_EXTRUSION"))
                    result=self.extrusions(vertices,triangles,pose,heights,fit_policy={"allow_partial":True});self.assertEqual(result["status"],"partial")
                    # Exactly the triangles that reach into the plate's walls are left unexplained.
                    listed={item["triangle_id"] for item in result["payload"][0]["unresolved_evidence"]};corners=vertices[triangles]
                    away=np.minimum.reduce([corners[:,:,0],20-corners[:,:,0],corners[:,:,1],12-corners[:,:,1]]).max(axis=1)
                    self.assertTrue(listed);self.assertTrue(set(np.flatnonzero((away>.05)&(corners[:,:,2].max(axis=1)>1)&(corners[:,:,2].min(axis=1)<9)))<=listed)
                    # The straight part below is an extrusion.
                    self.assertEqual(self.extrusions(vertices,triangles,pose,(.5,2.5))["status"],"ok")

    def test_sections_with_another_number_of_outlines_never_match(self):
        vertices,triangles=self.cut(cq.Workplane("XY").center(8,6).circle(2).extrude(6))
        for heights in ((1,9),(9,1)):
            for options in ({},{"fit_policy":{"allow_partial":True}}):
                with self.subTest(heights=heights,options=options):
                    result=self.extrusions(vertices,triangles,"as drawn",heights,**options)
                    self.assertEqual((result["status"],result["diagnostics"][0]["code"]),("no_result","NOT_ONE_EXTRUSION"))

    def test_a_coarse_cylinder_is_an_extrusion_of_its_sides_or_of_a_circle(self):
        for count,readings in ((8,["l"*8,"c"]),(14,["c"])):
            for pose in POSES:
                with self.subTest(count=count,pose=pose):
                    result=self.extrusions(*walls([regular(count,5)]),pose,(2.03,7.9))
                    self.assertEqual([kinds(c["members"][0]["geometry"]["profile"]["loops"][0]) for c in result["payload"]],readings)
                    self.assertEqual((result["status"],[d["code"] for d in result["diagnostics"]]),("partial",["ARCS_OR_STRAIGHT_SIDES"]))


class RevolutionFitTests(unittest.TestCase):
    def test_bodies_that_reach_the_axis_can_be_built_from_their_fits(self):
        rng=np.random.default_rng(5)
        outlines=[[[0,0],[5,0],[5,20],[0,20]],[[0,0],[7,0],[0,15]],[[0,0],[9,0],[9,12],[7,12],[7,2],[0,2]],[[0,0],[7,0],[7,6],[4,6],[4,16],[0,16]]]
        for case in range(24):
            outline=outlines[case%4];vertices,triangles=turned(outline,48,phase=rng.uniform(0,1))
            rotation=turned_about(rng.normal(size=3),rng.uniform(0,3)) if case>=4 else np.eye(3);points=vertices@rotation.T+(rng.uniform(-50,50,3) if case>=4 else 0)
            context=reference(points.astype(np.float32).astype(float) if case%2 else points,triangles,.05)
            with self.subTest(case=case):
                member=fit(context,[everything(context)],families=["revolution"])["payload"][0]["members"][0]
                self.assertEqual(min(p[0] for loop in member["geometry"]["profile"]["loops"] for segment in loop["segments"] for p in (segment["start"],segment["end"])),0)
                self.assertAlmostEqual(built(member,angle_degrees=360).Volume()/turned_volume(outline),1,places=5)

    def setUp(self):self.rng=np.random.default_rng(3)

    def fitted(self,vertices,triangles,allowed=.05,choose=None,**options):
        """The fit of a part in a random pose with coordinates rounded as in an STL file, and its rotation, shift and vertices."""
        rotation=turned_about(self.rng.normal(size=3),self.rng.uniform(0,3));shift=self.rng.uniform(-2,2,3)*np.ptp(vertices,axis=0).max()
        context=reference((vertices@rotation.T+shift).astype(np.float32).astype(float),triangles,allowed,**options)
        evidence=everything(context) if choose is None else inspect(context,{"id":"r0"},{"kind":"select","triangle_ids":[int(i) for i in choose]})["payload"]
        return fit(context,[evidence],families=["revolution"]),rotation,shift,context["vertices"]

    def meshed(self,part):
        vertices,triangles=part.val().tessellate(.01,.15)
        return np.array([v.toTuple() for v in vertices]),np.array(triangles)

    def check(self,found,volume,size=1.,faces=None):
        """One reading about the true axis that rebuilds a part with this volume and these kinds of faces; gives its outlines."""
        result,rotation,shift,vertices=found;self.assertEqual((result["status"],len(result["payload"])),("ok",1))
        member=result["payload"][0]["members"][0];geometry=member["geometry"];axis=rotation@[0,0,1]
        self.assertLess(np.linalg.norm(np.cross(geometry["axis"],axis)),1e-4);self.assertLess(np.linalg.norm(np.cross(np.asarray(geometry["origin"])-shift,axis))/size,1e-3)
        self.assertLessEqual(member["fit_report"]["sampled_maximum"],.05*size);loops=geometry["profile"]["loops"]
        wide=[max(p[0] for segment in loop["segments"] for p in ([segment["start"],segment["end"]] if "start" in segment else [segment["center"]])) for loop in loops]
        body=built(member,angle_degrees=360,**({"loop_roles":["outer" if w==max(wide) else "hole" for w in wide]} if len(loops)>1 else {}))
        self.assertTrue(body.isValid());self.assertAlmostEqual(body.Volume()/size**3/volume,1,delta=1e-4)
        if faces:self.assertEqual({face.geomType() for face in body.Faces()},faces)
        box=body.BoundingBox()
        for got,value in zip((box.xmin,box.ymin,box.zmin,box.xmax,box.ymax,box.zmax),(*vertices.min(axis=0),*vertices.max(axis=0))):self.assertAlmostEqual((got-value)/size,0,delta=.06)
        return sorted("".join(sorted(kinds(loop))) for loop in loops)

    def test_turned_parts_are_found_in_any_pose_and_rebuilt_exactly(self):
        pi=math.pi;edge=math.sqrt(30**2-12**2)-24
        flat={"flanged bush":[[3,0],[9,0],[9,2],[5,2],[5,18],[3,18]],"stepped shaft":[[0,0],[8,0],[8,6],[4,6],[4,15],[2,15],[2,30],[0,30]],"washer":[[4,0],[12,0],[12,1],[4,1]],
              "tapered bush":[[3,0],[9,0],[4,20],[3,20]],"cup":[[0,0],[9,0],[9,14],[7.5,14],[7.5,2],[0,2]]}
        parts={name:(outline,"l"*len(outline),turned_volume(outline)) for name,outline in flat.items()}
        parts.update({"domed knob":([[0,-3],[3,-3],[3,4]]+arc((0,4),5,0,pi/2,24)[:-1]+[[0,9]],"allll",pi*9*7+2/3*pi*125),
                      "lens":([[0,0]]+[[12,0]]+arc((0,-24),30,math.asin((edge+24)/30),pi/2,16)[:-1]+[[0,6]],"alll",pi*144*edge+pi*(6-edge)**2*(90-6+edge)/3),
                      "grooved roller":([[0,0],[10,0]]+arc((10,15),3,-pi/2,-3*pi/2,24)+[[10,30],[0,30]],"alllll",pi*3000-2*pi*(10-4/pi)*4.5*pi),
                      "ring":(regular(48,3,center=(14,0)),"c",2*pi**2*14*9),"ball":([[0,-6]]+arc((0,0),6,-pi/2,pi/2,32)[1:-1]+[[0,6]],"al",4/3*pi*216)})
        faces={"tapered bush":{"CONE","CYLINDER","PLANE"},"domed knob":{"SPHERE","CYLINDER","PLANE"},"lens":{"SPHERE","CYLINDER","PLANE"},"grooved roller":{"TORUS","CYLINDER","PLANE"},"ring":{"TORUS"},"ball":{"SPHERE"}}
        for name,(outline,shape,volume) in parts.items():
            for count,size in ((60,1.),(64,.05),(56,20.)):
                with self.subTest(name=name,count=count,size=size):
                    vertices,triangles=turned((np.asarray(outline)*size).tolist(),count)
                    self.assertEqual(self.check(self.fitted(vertices,triangles,.05*size),volume,size,faces.get(name,{"CYLINDER","PLANE"})),[shape])

    def test_the_uneven_meshes_of_a_cad_kernel_and_hollows_on_the_axis_make_no_difference(self):
        shaft=cq.Workplane("XY").circle(8).extrude(30);above=lambda height:cq.Workplane("XY").workplane(offset=height)
        for name,part,shapes in (("blind bore",shaft.cut(above(10).circle(3).extrude(30)),["llllll"]),("cone",cq.Workplane(obj=cq.Solid.makeCone(9,2,20)),["llll"]),("ring",cq.Workplane(obj=cq.Solid.makeTorus(12,3)),["c"]),
                                 ("ball inside",shaft.cut(above(15).sphere(5)),["alllll"]),("two hollows",shaft.cut(above(8).sphere(4)).cut(above(20).circle(3).extrude(5)),["alllllllll"]),
                                 ("hollow around the axis",shaft.cut(above(10).circle(6).circle(3).extrude(8)),["llll","llll"])):
            with self.subTest(name=name):
                self.assertEqual(self.check(self.fitted(*self.meshed(part)),part.val().Volume()),shapes)

    def test_parts_that_do_not_turn_about_one_axis_are_refused_or_partial(self):
        shaft=cq.Workplane("XY").circle(8).extrude(30);bush=shaft.cut(cq.Workplane("XY").circle(3).extrude(30));beside=lambda x:cq.Workplane("XY").center(x,0)
        spoiled={"flat":shaft.cut(beside(12).rect(10,40).extrude(40)),"narrow flat":shaft.cut(beside(12.85).rect(10,40).extrude(40)),"keyway":bush.cut(beside(8).rect(3,2).extrude(40)),
                 "hole beside the axis":bush.cut(beside(5.5).circle(1).extrude(40)),"cross hole":shaft.cut(cq.Workplane("XZ").center(0,15).circle(2).extrude(20,both=True)),
                 "boss":shaft.union(cq.Workplane("XZ").center(0,10).circle(2).extrude(10)),"hexagonal head":shaft.union(cq.Workplane("XY").workplane(offset=-6).polygon(6,26).extrude(6))}
        for name,part in spoiled.items():
            with self.subTest(name=name):
                vertices,triangles=self.meshed(part);result,*_=self.fitted(vertices,triangles)
                self.assertEqual((result["status"],[d["code"] for d in result["diagnostics"]]),("no_result",["NOT_ONE_REVOLUTION","NO_ACCEPTABLE_FIT"]))
                result,*_=self.fitted(vertices,triangles,fit_policy={"allow_partial":True});self.assertEqual(result["status"],"partial")
                listed={item["triangle_id"] for item in result["payload"][0]["unresolved_evidence"]}
                if name in ("flat","narrow flat"):self.assertEqual(listed,set(np.flatnonzero(np.ptp(vertices[triangles][:,:,0],axis=1)+np.abs(vertices[triangles][:,0,0]-(7 if name=="flat" else 7.85))<1e-6)))
        for name,part in {"cube":cq.Workplane("XY").box(10,10,10),"oval":cq.Workplane("XY").ellipse(9,8.6).extrude(12),"hexagon":cq.Workplane("XY").polygon(6,12).extrude(10),"slot":cq.Workplane("XY").slot2D(20,8).extrude(6)}.items():
            with self.subTest(name=name):self.assertEqual(self.fitted(*self.meshed(part))[0]["status"],"no_result")

    def test_a_coarse_round_part_and_one_with_even_sides_are_told_apart_by_the_reader(self):
        for count in (8,12,16):
            with self.subTest(count=count):
                result,*_=self.fitted(*turned([[0,0],[8,0],[8,10],[0,10]],count));member=result["payload"][0]["members"][0]
                self.assertEqual((result["status"],[d["code"] for d in result["diagnostics"]]),("partial",["ARCS_OR_STRAIGHT_SIDES"]))
                self.assertAlmostEqual(member["fit_report"]["sampled_maximum"],8*(1-math.cos(math.pi/count)),places=4);self.assertIn("arcs_or_straight_sides",member["conditioning_report"]["ambiguous_parameters"])

    def test_a_part_of_a_turned_surface_reports_the_angles_it_covers(self):
        outline=[[3,0],[8,0],[8,4],[5,4],[5,20],[3,20]];vertices,triangles=turned(outline,72,phase=0);middle=vertices[triangles].mean(axis=1);angle=np.degrees(np.arctan2(middle[:,1],middle[:,0]))
        for name,chosen,covered in (("130 degrees",np.abs(angle)<65,130),("bore",np.abs(np.hypot(middle[:,0],middle[:,1])-3)<.05,360)):
            with self.subTest(name=name):
                result,rotation,shift,_=self.fitted(vertices,triangles,choose=np.flatnonzero(chosen));geometry=result["payload"][0]["members"][0]["geometry"]
                self.assertEqual(result["status"],"ok");self.assertLess(np.linalg.norm(np.cross(geometry["axis"],rotation@[0,0,1])),1e-4)
                self.assertAlmostEqual(math.degrees(sum(b-a for a,b in geometry["observed_angle_intervals"])),covered,places=2)



class ConstrainedFrameTests(unittest.TestCase):
    """Fixed values that describe the same shape in another frame, and those that would take it off the mesh."""
    L=[[0,0],[20,0],[20,5],[5,5],[5,14],[0,14]];SHAFT=[[0,0],[7,0],[7,6],[4,6],[4,16],[0,16]]

    def same(self,body,other,scale):
        self.assertAlmostEqual(body.Volume()/other.Volume(),1,places=5)
        for one,two in ((body.Center(),other.Center()),(body.BoundingBox().center,other.BoundingBox().center)):self.assertLess((one-two).Length,2e-5*scale)

    def refit(self,context,evidence,family,**fixed):
        return fit(context,[evidence],families=[family],constraints=[{"kind":"fixed","parameter":key,"value":np.asarray(value,float).tolist()} for key,value in fixed.items()])

    def accepted(self,context,evidence,family,**fixed):
        result=self.refit(context,evidence,family,**fixed);self.assertEqual(result["status"],"ok",result["diagnostics"]);member,=result["payload"][0]["members"]
        for key,value in fixed.items():np.testing.assert_allclose(member["geometry"][key],value,atol=1e-9)
        return member

    def refused(self,text,*arguments,**fixed):
        result=self.refit(*arguments,**fixed);self.assertEqual((result["status"],[d["code"] for d in result["diagnostics"]]),("no_result",["CONSTRAINT_CONFLICT"]));self.assertIn(text,result["diagnostics"][0]["message"])

    def test_an_outline_keeps_its_place_in_another_frame(self):
        vertices,triangles=walls([self.L])
        for pose in ("as drawn","tilted STL"):
            rotation,shift,scale,_=POSES[pose];context=reference(posed(vertices,pose),triangles,.05*scale);section=sections(context,pose,[5.03]);place=lambda p:rotation@p+shift
            body=built(self.accepted(context,section,"profile"),extent={"mode":"bounded","interval":[0,2]})
            for name,fixed in {"origin":{"origin":place([7,-3,5.03])},"turned":{"x_direction":rotation@[math.cos(2),math.sin(2),0]},"opposite":{"normal":-rotation[:,2]},
                               "all":{"origin":place([7,-3,5.03]),"normal":-rotation[:,2],"x_direction":rotation@[0,1,0]}}.items():
                with self.subTest(pose=pose,frame=name):
                    member=self.accepted(context,section,"profile",**fixed);self.assertLess(member["fit_report"]["sampled_maximum"],1e-5*scale)
                    self.same(built(member,extent={"mode":"bounded","interval":[-2,0] if "normal" in fixed else [0,2]}),body,scale)

    def test_a_profile_leaves_the_plane_of_its_section_only_within_the_tolerance(self):
        context=reference(*walls([self.L]),.05);section=sections(context,"as drawn",[5.03]);allowed=.05
        for name,away,fixed in (("raised",.03,{"origin":[1,2,5.06]}),("too high",.07,{"origin":[1,2,5.1]}),("leaning",.04,{"normal":[.002,0,1]}),("leaning too far",.08,{"normal":[0,20/14*.004,1]}),("across",20.,{"normal":[1,0,0]})):
            with self.subTest(name=name):
                # The outline is 20 by 14, and starts at the origin of its own frame.
                if away>allowed:self.refused(f"{away:.3g} mm from its section",context,section,"profile",**{key:value for key,value in fixed.items()});continue
                fixed={key:np.asarray(value)/(np.linalg.norm(value) if key=="normal" else 1) for key,value in fixed.items()}
                self.assertAlmostEqual(self.accepted(context,section,"profile",**fixed)["fit_report"]["sampled_maximum"],away,places=6)

    def test_an_extrusion_runs_the_other_way_or_leans_within_the_tolerance(self):
        vertices,triangles=walls([self.L])
        for pose in ("as drawn","tilted STL"):
            with self.subTest(pose=pose):
                rotation,_,scale,_=POSES[pose];context=reference(posed(vertices,pose),triangles,.05*scale);section=sections(context,pose,[1,9]);extent={"extent":{"mode":"observed"}}
                self.same(built(self.accepted(context,section,"extrusion",direction=-rotation[:,2]),**extent),built(self.accepted(context,section,"extrusion"),**extent),scale)
                # The walls reach 9 beyond the first section.
                lean=lambda slope:rotation@[slope,0,1]/math.hypot(slope,1)
                self.assertAlmostEqual(self.accepted(context,section,"extrusion",direction=lean(.004))["fit_report"]["sampled_maximum"],.036,places=4)
                self.refused("Along this direction".lower(),context,section,"extrusion",direction=lean(.007));self.refused("not through",context,section,"extrusion",direction=rotation[:,0])

    def test_a_turned_part_keeps_its_place_about_another_point_of_its_axis(self):
        vertices,triangles=turned(self.SHAFT,48)
        for pose in ("as drawn","tilted STL"):
            rotation,shift,scale,_=POSES[pose];context=reference(posed(vertices,pose),triangles,.05*scale);whole=everything(context);place=lambda p:rotation@p+shift
            original=self.accepted(context,whole,"revolution");body=built(original,angle_degrees=360);up=np.asarray(original["geometry"]["axis"])
            for name,fixed in {"end":{"origin":place([0,0,0])},"opposite":{"axis":-up},"turned":{"x_direction":rotation@[0,1,0]-up*(up@rotation@[0,1,0])},"designed":{"origin":place([0,0,16]),"axis":-rotation[:,2],"x_direction":rotation[:,0]}}.items():
                with self.subTest(pose=pose,frame=name):
                    member=self.accepted(context,whole,"revolution",**fixed);self.same(built(member,angle_degrees=360),body,scale)
                    self.assertLess(member["fit_report"]["sampled_maximum"],original["fit_report"]["sampled_maximum"]+1e-4)
            with self.subTest(pose=pose):
                # Read on one side of a shifted axis, the outline is off by twice the shift on the other.
                error=self.accepted(context,whole,"revolution",origin=place([.01,0,3]))["fit_report"]["sampled_maximum"];self.assertGreater(error,.01);self.assertLess(error,.05)
                self.refused("this axis",context,whole,"revolution",origin=place([.2,0,3]));self.refused("this axis",context,whole,"revolution",axis=rotation@[0,.6,.8])

    def test_a_partial_revolution_lists_the_same_triangles_about_another_point(self):
        part=cq.Workplane("XY").circle(8).extrude(30).cut(cq.Workplane("XY").center(12,0).rect(10,40).extrude(40));points,triangles=part.val().tessellate(.01,.2)
        vertices=np.array([p.toTuple() for p in points]);triangles=np.asarray(triangles);flat=np.flatnonzero((np.abs(vertices[triangles][:,:,0]-7)<1e-9).all(axis=1))
        context=reference(vertices,triangles,.05,fit_policy={"allow_partial":True});whole=everything(context)
        for fixed in ({},{"origin":[0,0,-4]},{"axis":[0,0,-1]},{"origin":[0,0,30],"axis":[0,0,1]}):
            with self.subTest(fixed=fixed):
                candidate,=self.refit(context,whole,"revolution",**fixed)["payload"];listed=candidate["unresolved_evidence"]
                self.assertEqual({item["triangle_id"] for item in listed},set(flat.tolist()));self.assertAlmostEqual(max(item["distance"] for item in listed),1,delta=.05)

    def test_another_member_follows_the_frame_that_a_profile_is_given(self):
        vertices,triangles=walls([self.L]);context=reference(vertices,triangles,.05);section=sections(context,"as drawn",[5.03])
        side=inspect(context,{"id":"r0"},{"kind":"select","triangle_ids":[0,1]})["payload"];lean=np.array([0,.001,1])/math.hypot(.001,1)
        result=fit(context,[section,side],families=["profile","plane"],constraints=[{"kind":"perpendicular","members":[section["id"],side["id"]]},{"kind":"fixed","parameter":"normal","value":lean.tolist(),"evidence_ref":section["id"]}])
        self.assertEqual(result["status"],"ok",result["diagnostics"]);profile,plane=result["payload"][0]["members"]
        np.testing.assert_allclose(profile["geometry"]["normal"],lean,atol=1e-12);self.assertAlmostEqual(np.dot(plane["geometry"]["normal"],lean),0,places=9);self.assertAlmostEqual(profile["fit_report"]["sampled_maximum"],.014,places=6)


if __name__=="__main__":unittest.main()
