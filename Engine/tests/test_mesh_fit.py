"""Fitted analytic alternatives, joint hard relationships and profile evidence."""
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

    def test_profiles_and_extrusions_require_observed_sections_and_preserve_open_traces(self):
        c=ctx(*cylinder_wall());e=evidence(c,{"kind":"section","planes":[{"origin":[0,0,z],"normal":[0,0,1]} for z in (2,8)]})
        result=fit(c,[e],families=["profile","extrusion"])
        self.assertIn(result["status"],("ok","partial"),result)
        profile=next(x for x in result["payload"] if x["family"]=="profile")["members"][0]["geometry"]
        self.assertTrue(profile["loops"][0]["closed"])
        self.assertTrue(all(segment["kind"]=="arc" for segment in profile["loops"][0]["segments"]))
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
