"""Evidence query behavior, physical source identity and clipped provenance."""
import copy
import hashlib
import json
import math
from pathlib import Path
import sys
import unittest
from unittest import mock

import numpy as np

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import mesh_inspect
from mesh_fit import fit
from mesh_inspect import inspect
from worker import _shape_measurements,exact_bounds


def context(vertices,triangles):
    source={"vertices":vertices,"triangles":triangles}
    return {"id":"ctx-test","source_hash":hashlib.sha256(json.dumps(source).encode()).hexdigest(),**source,"units":"mm","max_deviation":.03,"source_kind":"cad_tessellation"}


def box_context():
    vertices=[[x,y,z] for x,y,z in [(0,0,0),(2,0,0),(2,2,0),(0,2,0),(0,0,2),(2,0,2),(2,2,2),(0,2,2)]]
    triangles=[[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
    return context(vertices,triangles)


# Every kind of query, with what it needs besides a region and what leaves the region as it is.
QUERIES={"select":{},"grow":{"distance":0},"shrink":{"distance":0},"measure":{},"partition":{},"recognize":{"families":["plane"]},
         "section":{"plane":{"origin":[0,0,1],"normal":[0,0,1]}},"discrepancies":{}}


def region_forms(record):
    """Every way to name the two triangles 2 and 3 on top of box_context's box, or only triangle 2."""
    top={"min":[0,0,2],"max":[2,2,2],"mode":"inside"};both=[2,3]
    return [(record["id"],both),([2,3],both),(record,both),(record["selection"],both),
            ({"evidence_ref":record["id"]},both),({"evidence_id":record["id"]},both),({"evidenceID":record["id"]},both),({"evidence_ref":record},both),
            ({"triangle_ids":[3,2,2]},both),({"source_triangles":[2,3]},both),({"source_selection":{"triangle_ids":[2,3]}},both),
            ({"source_members":[{"triangle_id":2},{"triangle_id":3}]},both),
            ({"box":top},both),({"bounds":top},both),({"predicate":{"kind":"box",**top}},both),({"kind":"box",**top},both),
            ({"kind":"select","box":top},both),({"normal":{"direction":[0,0,1],"oriented":True}},both),
            ({"normal":[0,0,1],"box":{"min":[0,0,1],"max":[2,2,3]}},both),({"triangle_ids":[0,2,3,5],"normal":[0,0,1],"box":top},both),
            ({"evidence_ref":record["id"],"scope":"all"},both),({"selection":{"triangle_ids":[1,2,3]},"scope":{"triangle_ids":[2,3,4]}},both),
            (2,[2]),({"source_triangle":2},[2]),({"triangle_ids":2},[2]),({"evidence_ref":record["id"],"triangle_ids":[2,7]},[2]),
            ({"ray":{"origin":[1.5,.5,5],"direction":[0,0,-1]}},[2]),({"point":[1.5,.5,2.1],"radius":.5},[2]),
            ({"ray":{"origin":[1.5,.5,5],"direction":[0,0,-1]},"normal":[0,0,1]},[2])]


def cylinder_wall(radius,height,count):
    ring=[[radius*math.cos(2*math.pi*i/count),radius*math.sin(2*math.pi*i/count)] for i in range(count)]
    return np.array([[[*a,0],[*b,top],[*c,height]] for a,b in zip(ring,ring[1:]+ring[:1]) for b,top,c in ((b,0,b),(b,height,a))],float)


def poses(faces):
    """A mesh as modeled, and turned, moved far away, small, large and rounded like an STL."""
    turn=np.array([[1,0,0],[0,math.cos(.4),-math.sin(.4)],[0,math.sin(.4),math.cos(.4)]])@np.array([[2,-1,2],[2,2,-1],[-1,2,2]])/3
    for size in (1,.01,200):
        for matrix in (np.eye(3),turn):
            for shift in (np.zeros(3),np.array([310.7,-95.3,1204.9])*size):
                moved=size*faces@matrix.T+shift
                for rounded in (moved,moved.astype(np.float32).astype(float)):yield context(rounded.reshape(-1,3).tolist(),np.arange(3*len(faces)).reshape(-1,3).tolist()),rounded,matrix[:,2],size


def beyond(faces,axis,height):
    """The area and corners of the triangles' parts above a height, one edge at a time."""
    area=0.;corners=[]
    for face in faces:
        part=[]
        for a,b in zip(face,np.roll(face,-1,axis=0)):
            if a[axis]>=height:part.append(a)
            if (a[axis]>height)!=(b[axis]>height):part.append(a+(height-a[axis])/(b[axis]-a[axis])*(b-a))
        for a,b in zip(part[1:],part[2:]):area+=np.linalg.norm(np.cross(a-part[0],b-part[0]))/2
        if len(part)>2:corners+=part
    return area,np.array(corners)


class InspectTests(unittest.TestCase):
    def setUp(self):self.revision={"id":"r0"};self.records={}

    def ask(self,c,query):
        result=inspect(c,self.revision,query,self.records.__getitem__);self.assertEqual(result["status"],"ok",result["diagnostics"])
        self.records[result["payload"]["id"]]=result["payload"]
        return result["payload"]

    def test_empty_revision_source_evidence_is_immutable_and_revision_independent(self):
        c=box_context();before=copy.deepcopy(c);q={"kind":"select","triangle_ids":[0,1]}
        first=inspect(c,self.revision,q);self.assertEqual(first["status"],"ok")
        later=inspect(c,{"id":"r8","_shape":"not accessed by source query"},q)
        self.assertEqual(first["payload"]["id"],later["payload"]["id"])
        self.assertEqual(c,before);self.assertIsNone(first["payload"]["cad_revision"])
        self.assertEqual(first["payload"]["measurements"]["area"],4)

    def test_box_clipping_preserves_original_ids_and_set_algebra_area(self):
        c=context([[0,0,0],[2,0,0],[2,2,0],[0,2,0]],[[0,1,2],[0,2,3]])
        whole=inspect(c,self.revision,{"kind":"select","scope":"all"})["payload"]
        quarter=inspect(c,self.revision,{"kind":"select","box":{"min":[0,0,0],"max":[1,1,0],"mode":"clip"}})["payload"]
        self.assertAlmostEqual(quarter["measurements"]["area"],1)
        self.assertEqual(quarter["source_selection"]["triangle_ids"],[0,1])
        self.assertTrue(all("barycentric_polygons" in member for member in quarter["selection"]["source_members"]))
        records={whole["id"]:whole,quarter["id"]:quarter}
        for operation,area in [("union",4),("intersection",1),("difference",3),("symmetric_difference",3)]:
            result=inspect(c,self.revision,{"kind":"combine","selections":[whole["id"],quarter["id"]],"operation":operation},records.__getitem__)
            self.assertEqual(result["status"],"ok",result)
            self.assertAlmostEqual(result["payload"]["measurements"]["area"],area)

    def test_subtracting_a_clipped_selection_leaves_nothing_along_the_edges_of_the_removed_part(self):
        # Rounding used to leave strips without area there: a 12 mm wall without
        # its lower 5 mm was still measured, and fitted, as 12 mm long.
        for c,faces,axis,size in poses(cylinder_wall(5,12,24)):
            low,high=faces.min(axis=(0,1)),faces.max(axis=(0,1));whole=self.ask(c,{"kind":"select","scope":"all"})
            for share in (.31,5/12,.77):
                height=float(low[2]+share*(high[2]-low[2]));area,corners=beyond(faces,2,height)
                box={"min":(low-size).tolist(),"max":[*(high[:2]+size).tolist(),height],"mode":"clip"}
                lower=self.ask(c,{"kind":"select","box":box})
                upper=self.ask(c,{"kind":"combine","selections":[whole["id"],lower["id"]],"operation":"difference"})
                with self.subTest(size=size,axis=axis,low=low,share=share):
                    scale=float(np.linalg.norm(high-low));bounds=upper["measurements"]["bounds"]
                    self.assertAlmostEqual(upper["measurements"]["area"]/area,1,places=11)
                    np.testing.assert_allclose([bounds["min"],bounds["max"]],[corners.min(axis=0),corners.max(axis=0)],rtol=0,atol=1e-10*scale)
                    self.assertFalse(self.ask(c,{"kind":"combine","selections":[lower["id"],upper["id"]],"operation":"intersection"})["selection"]["source_members"])
            # Clipped corners lie on the facets, up to 0.043 inside a radius of 5.
            fitted=fit({**c,"max_deviation":.1*size},[upper],families=["cylinder"])["payload"][0]["members"][0]
            interval=fitted["observed_extent"]["axial_interval"];direction=np.asarray(fitted["geometry"]["axis"])
            self.assertAlmostEqual((interval[1]-interval[0])/float(np.ptp(corners@direction)),1,places=6)

    def test_repeated_set_operations_lose_no_area_and_keep_thin_parts(self):
        for c,faces,_,size in poses(cylinder_wall(5,12,8)):
            low,high=faces.min(axis=(0,1)),faces.max(axis=(0,1));middle=(low+high)/2;height=float(middle[2])
            def clipped(bottom,top):return self.ask(c,{"kind":"select","box":{"min":[*(low[:2]-size).tolist(),bottom],"max":[*(high[:2]+size).tolist(),top],"mode":"clip"}})["id"]
            def combined(first,second,operation):return self.ask(c,{"kind":"combine","selections":[first,second],"operation":operation})
            whole=self.ask(c,{"kind":"select","scope":"all"});area=whole["measurements"]["area"]
            lower=clipped(float(low[2]-size),height);corner=self.ask(c,{"kind":"select","box":{"min":(low-size).tolist(),"max":middle.tolist(),"mode":"clip"}})["id"]
            with self.subTest(size=size,low=low):
                current=whole["id"]
                for _ in range(4):
                    for cutter in (lower,corner):
                        rest,common=combined(current,cutter,"difference"),combined(current,cutter,"intersection")
                        current=combined(rest["id"],common["id"],"union")
                        self.assertAlmostEqual(rest["measurements"]["area"]+common["measurements"]["area"],area,delta=1e-12*area)
                        self.assertAlmostEqual(current["measurements"]["area"],area,delta=1e-12*area);current=current["id"]
                # A strip far thinner than any real feature, but not than rounding.
                thin=height+2e-9*float(high[2]-low[2]);expected=beyond(faces,2,height)[0]-beyond(faces,2,thin)[0]
                strip=combined(clipped(float(low[2]-size),thin),lower,"difference")["measurements"]
                self.assertAlmostEqual(strip["area"]/expected,1,delta=1e-4)
                self.assertGreater(strip["bounds"]["max"][0]-strip["bounds"]["min"][0],size)

    def test_every_query_answers_for_the_region_it_names_wherever_it_names_it(self):
        c=box_context();record=self.ask(c,{"kind":"select","triangle_ids":[2,3]})
        for kind,options in QUERIES.items():
            for form,expected in region_forms(record):
                places=[{"selection":form},{"scope":form},{"selection":form,"scope":"all"}]
                if isinstance(form,dict) and not {"source_hash","kind","source_members"}&set(form):places.append(form)
                if kind in ("grow","shrink"):places+=[{"seed":form},{"seed":form,"scope":"all"}]
                for place in places:
                    with self.subTest(kind=kind,place=place):
                        result=inspect(c,self.revision,{"kind":kind,**options,**place},self.records.__getitem__)
                        self.assertIn(result["status"],("ok","partial"),result["diagnostics"]);payload=result["payload"]
                        self.assertEqual(payload["source_selection"]["triangle_ids"],expected)
                        self.assertAlmostEqual(payload["measurements"]["area"],2*len(expected))
                        self.assertEqual(payload["measurements"]["bounds"]["min"][2],2)
            if kind not in ("select","grow","shrink"):
                for whole in ({},{"scope":"all"},{"selection":"all"},{"selection":{"scope":"all"}}):
                    self.assertAlmostEqual(inspect(c,self.revision,{"kind":kind,**options,**whole})["payload"]["measurements"]["area"],24)
        for form,expected in region_forms(record):
            for name in ("selections","evidence_refs"):
                with self.subTest(kind="combine",form=form):
                    self.assertEqual(self.ask(c,{"kind":"combine",name:[form]})["source_selection"]["triangle_ids"],expected)
                    rest=self.ask(c,{"kind":"combine",name:["all",form],"operation":"difference"})
                    self.assertEqual(rest["source_selection"]["triangle_ids"],[i for i in range(12) if i not in expected])

    def test_a_clipped_region_stays_clipped_and_is_shared_exactly(self):
        c=box_context();corner={"min":[0,0,0],"max":[1,1,3],"mode":"clip"};record=self.ask(c,{"kind":"select","box":corner})
        self.assertAlmostEqual(record["measurements"]["area"],1+1+2+2)
        for region in ({"box":corner},{"bounds":corner},{"evidence_ref":record["id"]},{"selection":record["selection"]}):
            for facing in ({"normal":[0,0,1]},{"triangle_ids":[0,1,2,3]}):
                with self.subTest(region=region,facing=facing):
                    self.assertAlmostEqual(self.ask(c,{"kind":"measure",**region,**facing})["measurements"]["area"],2)
                    self.assertAlmostEqual(self.ask(c,{"kind":"measure","selection":region,"scope":facing})["measurements"]["area"],2)

    def test_a_region_without_triangles_is_a_complete_answer_that_says_so(self):
        c=box_context();nothing={"box":{"min":[5,5,5],"max":[6,6,6]}}
        none=self.ask(c,{"kind":"select",**nothing})
        for kind,options in QUERIES.items():
            for region in (nothing,{"scope":nothing},{"triangle_ids":[]},{"selection":none["id"]},{"ray":{"origin":[9,9,9],"direction":[1,0,0]}},
                           {"triangle_ids":[0,1],"normal":[1,0,0]}):
                with self.subTest(kind=kind,region=region):
                    result=inspect(c,self.revision,{"kind":kind,**options,**region},self.records.__getitem__);payload=result["payload"]
                    self.assertEqual((result["status"],payload["completeness"]["complete"],payload["measurements"]["area"]),("ok",True,0),result["diagnostics"])
                    self.assertEqual([(d["code"],d["severity"]) for d in result["diagnostics"]],[("EMPTY_SELECTION","info")])
                    self.assertIsNone(payload["hit"])
        self.assertEqual(self.ask(c,{"kind":"partition","triangle_ids":[],"separator":{"origin":[0,0,0],"normal":[0,0,1]}})["regions"],[])
        left=inspect(c,self.revision,{"kind":"combine","selections":["all","all"],"operation":"difference"})
        self.assertEqual((left["status"],left["diagnostics"][0]["code"]),("ok","EMPTY_SELECTION"))

    def test_a_region_that_is_not_understood_is_refused_by_name(self):
        c=box_context();record=self.ask(c,{"kind":"select","triangle_ids":[2,3]})
        other=self.ask({**c,"id":"ctx-another"},{"kind":"select","triangle_ids":[2,4]})
        older=self.ask({**c,"source_hash":"older"},{"kind":"select","triangle_ids":[2,5]})
        cad=inspect(c,{"id":"r1","body_ids":["body-main"]},{"kind":"select","cad_entities":["body-main"]})["payload"];self.records[cad["id"]]=cad
        box={"min":[0,0,0],"max":[1,1,1]}
        wrong=[({"evidence_ref":"evidence-missing"},"UNKNOWN_EVIDENCE",'no evidence "evidence-missing"'),({"scope":"top face"},"UNKNOWN_EVIDENCE","triangle_ids"),
               ({"scope":other["id"]},"STALE_REFERENCE","different"),({"scope":older["id"]},"STALE_REFERENCE","different"),({"scope":cad["id"]},"INVALID_SELECTION","CAD"),
               ({"scope":{}},"INVALID_SELECTION","triangle_ids"),({"scope":None},"INVALID_SELECTION","triangle_ids"),({"scope":True},"INVALID_SELECTION","triangle_ids"),({"scope":1.5},"INVALID_SELECTION","triangle_ids"),
               ({"scope":{"faces":[1]}},"INVALID_SELECTION",'"faces"'),({"faces":[1]},"INVALID_SELECTION",'"faces"'),({"box":box,"region_id":"region-1"},"INVALID_SELECTION",'"region_id"'),
               ({"triangle_ids":[12]},"INVALID_SELECTION","0 to 11"),({"triangle_ids":[True]},"INVALID_SELECTION","0 to 11"),({"triangle_ids":None},"INVALID_SELECTION","0 to 11"),({"scope":[record["id"]]},"INVALID_SELECTION","0 to 11"),
               ({"box":[0,0,0]},"INVALID_SELECTION","min, max, mode"),({"box":{**box,"clip":True}},"INVALID_SELECTION",'"clip"'),({"box":{"min":[0,0,0]}},"INVALID_QUERY","maximum"),({"box":{**box,"mode":"cut"}},"INVALID_QUERY","mode"),
               ({"normal":{"angle":.1}},"INVALID_QUERY","direction"),({"normal":{"direction":[0,0,1],"tolerance":.1}},"INVALID_SELECTION",'"tolerance"'),({"normal":{"direction":[0,0,1],"angle":10}},"INVALID_QUERY","radians"),
               ({"ray":[0,0,1]},"INVALID_SELECTION","origin"),({"point":[0,0,0]},"INVALID_QUERY","radius"),({"radius":1},"INVALID_SELECTION","point"),
               ({"source_members":[2]},"INVALID_SELECTION","source_members")]
        for kind,options in QUERIES.items():
            for region,code,word in wrong:
                with self.subTest(kind=kind,region=region):self.refused(c,{"kind":kind,**options,**region},code,word)
        for query,word in (({"kind":"select"},"region"),({"kind":"grow"},"region"),({"kind":"shrink","distance":1},"region"),
                           ({"kind":"grow","seed":[2],"scope":[3]},'"scope"'),({"kind":"measure","seed":[2]},'"seed"'),
                           ({"kind":"combine","selections":[[2]],"box":box},'"box"'),({"kind":"combine","selections":[[2],{"faces":[1]}]},'"faces"'),
                           ({"kind":"select","cad_entities":["body-main"],"box":box},'"box"')):
            with self.subTest(query=query):self.refused(c,query,"INVALID_SELECTION",word)
        for query,word in (({"kind":"combine","selections":[[2]],"evidence_refs":[[3]]},"evidence_refs"),({"kind":"combine","selections":[[2],[3]],"operation":"subtract"},"difference"),
                           ({"kind":"combine"},"selections"),({"kind":"measure","source":"CAD"},"cad")):
            with self.subTest(query=query):self.refused(c,query,"INVALID_QUERY",word)

    def test_a_region_of_an_evidence_record_is_named_by_its_id(self):
        # A cube with edges of 2, cut at x = 0.5.
        c=box_context();record=self.ask(c,{"kind":"partition","separator":{"origin":[.5,0,0],"normal":[1,0,0]}})
        self.records[record["id"]]=record;sides={round(region["measurements"]["area"],9):region for region in record["regions"]};self.assertEqual(set(sides),{8,16})
        ids=[side["region_id"] for side in sides.values()]
        for area,side in sides.items():
            named={"evidence_ref":record["id"],"region_ids":[side["region_id"]]}
            for query in ({"kind":"select",**named},{"kind":"measure","scope":named},{"kind":"grow","seed":named,"max_geodesic_distance":0},{"kind":"combine","selections":[named]}):
                with self.subTest(area=area,query=query):
                    found=self.ask(c,query);self.assertAlmostEqual(found["measurements"]["area"],area)
                    self.assertEqual(found["selection"]["source_members"],side["source_members"])
        both=self.ask(c,{"kind":"select","evidence_ref":record["id"],"region_ids":ids+ids[:1]});self.assertAlmostEqual(both["measurements"]["area"],24)
        front=self.ask(c,{"kind":"select","evidence_ref":record["id"],"region_ids":[sides[16]["region_id"]],"normal":{"direction":[1,0,0],"oriented":True}})
        self.assertAlmostEqual(front["measurements"]["area"],4)
        self.refused(c,{"kind":"measure","evidence_ref":record["id"],"region_ids":["region-gone"]},"INVALID_SELECTION",'no region "region-gone"; it has '+", ".join(region["region_id"] for region in record["regions"]))
        self.refused(c,{"kind":"measure","evidence_ref":"evidence-gone","region_ids":ids},"UNKNOWN_EVIDENCE","evidence-gone")
        for wrong in ({"region_ids":ids},{"evidence_ref":record["id"],"region_ids":[]},{"evidence_ref":record["id"],"region_ids":ids[0]},{"evidence_ref":record["id"],"region_ids":[1]},{"evidence_ref":record["id"],"region_ids":None},{"evidence_ref":"all","region_ids":ids},{"evidence_ref":record,"region_ids":ids}):
            with self.subTest(wrong=wrong):self.refused(c,{"kind":"measure","scope":wrong},"INVALID_SELECTION","region_ids is a list of regions of the evidence whose ID is in evidence_ref beside it")

    def test_a_value_of_the_wrong_type_is_answered_with_the_field_and_what_belongs_there(self):
        c=box_context();record=self.ask(c,{"kind":"select","box":{"min":[0,0,0],"max":[1,1,2],"mode":"clip"}});plane={"origin":[0,0,1],"normal":[0,0,1],"x_direction":[1,0,0]}
        copied={key:record[key] for key in ("source_hash","context_ref","selection","source_selection")}
        regions={"box":{"min":[0,0,0],"max":[2,2,1],"mode":"clip"},"normal":{"direction":[0,0,1],"angle":.1,"oriented":True},"ray":{"origin":[1,.5,5],"direction":[0,0,-1]},
                 "point":[1,.5,2.1],"radius":.5,"triangle_ids":[0,2],"evidence_ref":record["id"],"region_ids":[record["regions"][0]["region_id"]],"source_members":record["selection"]["source_members"][:1]}
        apart=[{key:regions[key]} for key in ("box","normal","ray","triangle_ids","source_members","evidence_ref")]+[{"point":regions["point"],"radius":.5},{"evidence_ref":record["id"],"region_ids":regions["region_ids"]}]
        queries=[{"kind":"select","scope":region} for region in (*apart,copied,{"kind":"box",**regions["box"]},{"predicate":apart[1]})]
        queries+=[{"kind":"partition","separator":plane},{"kind":"section","plane":plane,"source":"both"},{"kind":"section","planes":[plane]},{"kind":"measure","source":"reference","limit":12},
                  {"kind":"grow","seed":[2],"distance":1,"barriers":["boundary"],"sharp_angle":1,"coherence":{"normal_change":1,"plane":plane,"distance":1}},{"kind":"shrink","scope":[2,3],"max_geodesic_distance":0},
                  {"kind":"combine","selections":[[2],[3]],"operation":"union"},{"kind":"discrepancies","minimum_residual":0},{"kind":"recognize","families":["plane"],"recognition_triangle_budget":9},{"kind":"select","cad_entities":["body-main"]}]
        def changed(value):
            """The value with something else in each place in turn, and the names that lead there."""
            for wrong in (3,-1,1.5,10**400,"x",None,True,[],{},[1],["x"],[[1]],[None],{"a":1},[{}],[[["1","0","0"]]*3]):yield [],wrong
            for key,item in value.items() if isinstance(value,dict) else enumerate(value) if isinstance(value,list) else ():
                for path,other in changed(item):
                    copied=copy.copy(value);copied[key]=other;yield [key,*path],copied
        raw=[];known=mesh_inspect.diagnostic;asked=0
        def noted(code,message,**details):
            error=sys.exc_info()[1]
            if error is not None and not isinstance(error,mesh_inspect.EvidenceError):raw.append((query,error))
            return known(code,message,**details)
        import cadquery as cq
        revision={"id":"r1","body_ids":["body-main"],"_shape":cq.Solid.makeBox(2,2,2)}
        with mock.patch.object(mesh_inspect,"diagnostic",noted):
            for query in [query for valid in queries for _,query in changed(valid)]:
                result=inspect(c,revision,query,self.records.__getitem__,compare=lambda _:{"source_samples":[]});asked+=1
                self.assertIn(result["status"],("ok","partial","error"))
        self.assertEqual(raw,[]);self.assertGreater(asked,2000)
        bare={"origin":[0,0,1]}
        for query,word in (({"kind":"partition","separator":[0,0,1]},"separator must be an object with origin and normal"),({"kind":"partition","separator":bare},"separator normal"),({"kind":"partition","separator":{}},"separator origin"),
                           ({"kind":"section"},"plane"),({"kind":"section","plane":bare},"section plane normal"),({"kind":"section","source":"cad","plane":bare},"section plane normal"),({"kind":"section","plane":{**plane,"x_direction":1}},"x_direction"),
                           ({"kind":"section","planes":plane},"planes must be a list"),({"kind":"grow","seed":[2],"barriers":"boundary"},"barriers must be a list"),({"kind":"grow","seed":[2],"barriers":[["boundary"]]},"barriers must be a list"),
                           ({"kind":"grow","seed":[2],"coherence":{"plane":bare}},"coherence plane normal"),({"kind":"grow","seed":[2],"coherence":{"normal_change":"1"}},"normal_change"),
                           ({"kind":"grow","seed":[2],"coherence":[1]},"coherence must be an object with normal_change"),({"kind":"grow","seed":[2],"coherence":{"angle":1}},'"angle"'),
                           ({"kind":"recognize","families":[["plane"]]},"families must be"),({"kind":"measure","limit":"all"},"limit must be"),({"kind":"select","normal":{"direction":[0,0,1],"oriented":"no"}},"oriented must be true or false")):
            with self.subTest(query=query):self.refused(c,query,"INVALID_QUERY",word)
        for query,word in (({"kind":"select","selection":{**copied,"selection":[2]}},"selection"),
                           ({"kind":"select","source_members":[{"triangle_id":0,"barycentric_polygons":[["a"]]}]},"three nonnegative weights"),({"kind":"select","source_members":[{"triangle_id":0,"barycentric_polygons":[]}]},"barycentric_polygons")):
            with self.subTest(query=query):self.refused(c,query,"INVALID_SELECTION",word)

    def refused(self,c,query,code,word):
        result=inspect(c,{"id":"r1","body_ids":["body-main"]},query,self.records.__getitem__)
        self.assertEqual((result["status"],result["payload"]),("error",None),query);problem,=result["diagnostics"]
        self.assertEqual(problem["code"],code,problem["message"]);self.assertIn(word,problem["message"])

    def test_growth_stops_at_sharp_edges_and_shrink_zero_preserves_selection(self):
        c=box_context();grown=inspect(c,self.revision,{"kind":"grow","seed":{"source_triangle":0},"max_geodesic_distance":100,"barriers":["sharp_feature"]})
        self.assertEqual(grown["payload"]["source_selection"]["triangle_ids"],[0,1])
        self.assertTrue(grown["payload"]["stopped_barriers"])
        record=grown["payload"]
        shrunk=inspect(c,self.revision,{"kind":"shrink","evidence_ref":record["id"],"distance":0},lambda _:record)
        self.assertEqual(shrunk["payload"]["source_selection"],record["source_selection"])

    def test_region_boundaries_visit_only_their_own_edges(self):
        # A sheet of 30 x 30 squares with holes, and fins that stand on some of its edges.
        side=31;vertices=[[i,j,0] for i in range(side) for j in range(side)]+[[i,1.5,1] for i in range(side)]
        squares=[(i,j) for i in range(side-1) for j in range(side-1) if (i*7+j*3)%11]
        corners=lambda i,j:(i*side+j,(i+1)*side+j,(i+1)*side+j+1,i*side+j+1)
        triangles=[[a,b,c] for i,j in squares for a,b,c,_ in (corners(i,j),)]+[[a,c,d] for i,j in squares for a,_,c,d in (corners(i,j),)]
        triangles+=[[i*side,side*side+i,i*side+1] for i in range(0,side,3)]
        selected=[tid for tid in range(len(triangles)) if (tid*tid*tid+5*tid)%13<3]
        c=context(vertices,triangles);regions=inspect(c,self.revision,{"kind":"select","triangle_ids":selected})["payload"]["regions"]
        # Every edge of the mesh in the order in which its triangles first name it.
        uses={}
        for tid,(a,b,c_) in enumerate(triangles):
            for edge in ((a,b),(b,c_),(c_,a)):uses.setdefault(tuple(sorted(edge)),[]).append(tid)
        self.assertGreater(len(regions),100)
        for region in regions:
            expected=[]
            for edge,tids in uses.items():
                owners=[tid for tid in tids if tid in region["triangle_ids"]]
                if owners and not len(tids)==len(owners)==2:
                    expected.append({"edge_vertices":list(edge),"triangle_ids":owners,"kind":{1:"source_boundary",2:"selection_boundary"}.get(len(tids),"nonmanifold")})
            self.assertEqual(region["boundary"],expected)
        self.assertEqual({edge["kind"] for region in regions for edge in region["boundary"]},{"source_boundary","selection_boundary","nonmanifold"})
        # The work follows the size of the region, not that of the mesh.
        class Counted(dict):
            visited=0
            def __getitem__(self,key):self.visited+=1;return super().__getitem__(key)
            def items(self):self.visited+=len(self);return super().items()
        analysis=mesh_inspect._analysis(c);edges=Counted(analysis["edges"])
        for region in regions:mesh_inspect._boundary({**analysis,"edges":edges},set(region["triangle_ids"]))
        self.assertLessEqual(edges.visited,2*3*len(selected))

    def test_nonmanifold_crossing_and_degenerate_geometry_are_reported(self):
        c=context([[0,0,0],[1,0,0],[0,1,0],[0,-1,0],[0,0,1],[2,0,0]],[[0,1,2],[1,0,3],[0,1,4],[0,1,5]])
        result=inspect(c,self.revision,{"kind":"grow","seed":{"source_triangle":0},"max_geodesic_distance":100})
        self.assertEqual(result["payload"]["source_selection"]["triangle_ids"],[0])
        self.assertTrue(any(x["reason"]=="nonmanifold_ambiguity" for x in result["payload"]["stopped_barriers"]))
        all_evidence=inspect(c,self.revision,{"kind":"select","scope":"all"})["payload"]
        self.assertEqual(all_evidence["quality_flags"]["degenerate_triangle_ids"],[3])
        self.assertEqual(len(c["triangles"]),4)

    def test_growth_crosses_an_edge_of_three_triangles_only_if_that_is_no_barrier(self):
        # Two halves of a sheet and a fin on the edge between them, 2/3 and sqrt(2)/3 from the first half.
        c=context([[0,0,0],[1,0,0],[0,1,0],[0,-1,0],[0,0,1]],[[0,1,2],[1,0,3],[0,1,4]])
        def reached(distance,*barriers):
            grown=self.ask(c,{"kind":"grow","seed":[0],"distance":distance,**({"barriers":list(barriers)} if barriers else {})})
            return grown["source_selection"]["triangle_ids"],{stop["reason"] for stop in grown["stopped_barriers"]}
        ambiguous,sharp,border="nonmanifold_ambiguity","sharp_feature","source_boundary"
        self.assertEqual(reached(9),([0],{ambiguous,border}));self.assertEqual(reached(9,"nonmanifold"),([0],{ambiguous}))
        self.assertEqual(reached(9,"boundary","sharp_feature"),([0,1],{sharp,border}));self.assertEqual(reached(.5,"sharp_feature"),([0],{sharp}))
        self.assertEqual(reached(.5,"boundary"),([0,2],{border}));self.assertEqual(reached(.6,"boundary"),([0,2],{border}))
        self.assertEqual(reached(.7,"boundary"),([0,1,2],{border}))
        # A stop names the vertices of its edge as the reference does.
        stops=self.ask(c,{"kind":"grow","seed":[0]})["stopped_barriers"]
        self.assertEqual({(stop["reason"],*sorted(stop["edge"])) for stop in stops},{(ambiguous,0,1),(border,1,2),(border,0,2)})
        # Two boxes that share an edge, which ends a surface only as a barrier.
        box=box_context();far=np.array(box["vertices"])+[2,2,0];c=context(box["vertices"]+far.tolist(),box["triangles"]+(np.array(box["triangles"])+8).tolist())
        grow=lambda *barriers:len(self.ask(c,{"kind":"grow","seed":[0],"barriers":list(barriers)})["source_selection"]["triangle_ids"])
        self.assertEqual((grow("nonmanifold"),grow("boundary")),(12,24))
        shrink=lambda *barriers:len(self.ask(c,{"kind":"shrink","scope":"all","distance":1e-6,"barriers":list(barriers)})["source_selection"]["triangle_ids"])
        self.assertEqual((shrink("nonmanifold"),shrink("boundary")),(20,24))

    def test_a_face_in_the_plane_of_a_partition_is_in_one_part_with_the_faces_around_it(self):
        box=box_context();triangles=np.array(box["triangles"])
        # The cube, turned inside out, with triangles without area on the diagonals of its sides, and in several poses.
        filler=[[0,8,2],[4,9,6]];middles=[[1,1,0],[1,1,2]]
        split=[[0,8,3],[8,2,3],[0,2,1],[4,5,6],[4,9,7],[9,6,7],*box["triangles"][4:],*filler]
        for name,faces in (("cube",triangles),("inside out",triangles[:,::-1]),("filled",np.array(split))):
            for case in range(8):
                rng=np.random.default_rng(case);turn=np.linalg.qr(rng.normal(size=(3,3)))[0] if case else np.eye(3);turn*=np.linalg.det(turn);size=(1,.01,200)[case%3]
                points=size*(np.array(box["vertices"]+middles)@turn.T+rng.uniform(-9,9,3)*(case>0))
                if case%2:points=points.astype(np.float32).astype(float)
                c={**context(points.tolist(),faces.tolist()),"max_deviation":.001*size};corners=points[faces]
                area=float(np.linalg.norm(np.cross(corners[:,1]-corners[:,0],corners[:,2]-corners[:,0]),axis=1).sum()/2)
                for axis in range(3):
                    for at in (0,2):
                        for sign in (1,-1):
                            corner=points[next(i for i in range(8) if box["vertices"][i][axis]==at)]
                            plane={"origin":corner.tolist(),"normal":(sign*turn[:,axis]).tolist()}
                            with self.subTest(mesh=name,case=case,axis=axis,at=at,sign=sign):
                                region,=self.ask(c,{"kind":"partition","separator":plane})["regions"]
                                self.assertEqual(region["triangle_ids"],list(range(len(faces))));self.assertAlmostEqual(region["measurements"]["area"]/area,1,places=12)

    def test_a_face_that_joins_both_parts_of_a_partition_goes_to_the_side_behind_it(self):
        # Steps along x, two units deep in y: the profile (0,0) (3,0) (3,1) (2,1) (2,2) (1,2) (1,3) (0,3) in x and z, area 6.
        profile=[(0,0),(3,0),(3,1),(2,1),(2,2),(1,2),(1,3),(0,3)];n=len(profile)
        vertices=[[x,y,z] for y in (0,2) for x,z in profile];cap=[[0,1,2],[0,2,3],[0,3,4],[0,4,5],[0,5,6],[0,6,7]]
        triangles=cap+[[a+n,c+n,b+n] for a,b,c in cap]+[t for i in range(n) for j in ((i+1)%n,) for t in ([i,i+n,j+n],[i,j+n,j])]
        c=context(vertices,triangles);whole=np.arange(len(triangles));flat=lambda i:whole[2*len(cap)+2*i:][:2].tolist()
        # Below each height: the bottom, both ends of the profile up to there, the outer wall, risers and treads.
        for height,below in ((1,6+2*3+2*1+2*1+2*1),(2,6+2*5+2*2+2*2+2*2),(3,6+2*6+2*3+2*3+2*3),(0,0)):
            for sign in (1,-1):
                parts=self.ask(c,{"kind":"partition","separator":{"origin":[7,7,height],"normal":[0,0,sign]}})["regions"]
                areas=[part["measurements"]["area"] for part in parts];self.assertAlmostEqual(sum(areas),36)
                expected=[area for area in (36-below,below)[::sign] if area]
                with self.subTest(height=height,sign=sign):np.testing.assert_allclose(areas,expected)
        # Of a selection, only what is selected counts: a tread goes with its riser, or without anything beside it to the side behind it.
        tread,riser,wall=flat(2),flat(3),flat(7)
        for sign in (1,-1):
            divide=lambda selection:[part["triangle_ids"] for part in self.ask(c,{"kind":"partition","selection":selection,"separator":{"origin":[0,0,1],"normal":[0,0,sign]}})["regions"]]
            self.assertEqual(divide(tread+riser),[tread+riser]);self.assertEqual(divide(tread+wall),[wall,tread+wall][::sign])

    def test_a_part_partitioned_again_at_the_same_plane_stays_whole(self):
        for case in range(12):
            rng=np.random.default_rng(case);turn=np.linalg.qr(rng.normal(size=(3,3)))[0];turn*=np.linalg.det(turn);box=box_context()
            points=np.array(box["vertices"])@turn.T+rng.uniform(-90,90,3);c=context(points.tolist(),box["triangles"])
            height=rng.uniform(.2,1.8);along=turn@[rng.uniform(0,2),rng.uniform(0,2),height]+points[0]-turn@box["vertices"][0]
            plane={"origin":along.tolist(),"normal":turn[:,2].tolist()}
            upper,lower=self.ask(c,{"kind":"partition","separator":plane})["regions"]
            for part,area in ((upper,4+8*(2-height)),(lower,4+8*height)):
                again=self.ask(c,{"kind":"partition","selection":{"source_members":part["source_members"]},"separator":plane})["regions"]
                with self.subTest(case=case,area=area):self.assertEqual(len(again),1);self.assertAlmostEqual(again[0]["measurements"]["area"],area)

    def test_nearest_ray_hit_is_not_first_triangle(self):
        c=context([[0,0,10],[2,0,10],[0,2,10],[0,0,2],[2,0,2],[0,2,2]],[[0,1,2],[3,4,5]])
        result=inspect(c,self.revision,{"kind":"select","ray":{"origin":[.2,.2,0],"direction":[0,0,1]}})
        self.assertEqual(result["payload"]["hit"]["triangle_id"],1)
        self.assertAlmostEqual(result["payload"]["hit"]["distance"],2)

    def test_a_ray_at_an_edge_or_corner_hits_a_triangle_there_and_one_beside_the_part_does_not(self):
        # A pyramid on a prism, both with fans of narrow triangles. The part is convex, so a ray from
        # outside hits it first where it is aimed, and passes a corner on the far side of a tangent plane.
        ring=[(math.cos(a),1.7*math.sin(a)) for a in np.linspace(0,2*math.pi,17)[:-1]];n=len(ring)
        solid=np.array([[*p,0] for p in ring]+[[*p,2] for p in ring]+[[.3,.2,0],[.3,.2,3]])
        triangles=np.array([t for i in range(n) for j in ((i+1)%n,) for t in ([2*n,j,i],[2*n+1,n+i,n+j],[i,j,n+j],[i,n+j,n+i])])
        for case in range(12):
            rng=np.random.default_rng(case);turn=np.linalg.qr(rng.normal(size=(3,3)))[0]
            turn*=np.linalg.det(turn);size=(1,.01,200)[case%3];points=size*(solid@turn.T+rng.uniform(-1,1,3)*(0,5,900)[case%4%3])
            c=context(points.tolist(),triangles.tolist());faces=points[triangles];reach=float(np.abs(points).max())
            for face in faces:
                normal=np.cross(face[1]-face[0],face[2]-face[0]);normal/=np.linalg.norm(normal);share=rng.uniform(.1,.9)
                for aim in (face[0],face[1]*share+face[2]*(1-share),(face[0]+face[2])/2,face.mean(axis=0)):
                    direction=normal*.3+(lambda d:d/np.linalg.norm(d))(rng.normal(size=3))*.2;direction/=-np.linalg.norm(direction)
                    away=size*rng.choice([1,40]);origin=aim-away*direction
                    hit=self.ask(c,{"kind":"select","ray":{"origin":origin.tolist(),"direction":direction.tolist()}})["hit"]
                    self.assertIsNotNone(hit);self.assertAlmostEqual(hit["distance"]/away,1,delta=1e-9*max(reach,away)/size)
                    weights=np.array(hit["barycentric"]);self.assertTrue(weights.min()>=0 and abs(weights.sum()-1)<1e-15*8,weights)
                    np.testing.assert_allclose(weights@faces[hit["triangle_id"]],aim,rtol=0,atol=1e-9*max(reach,away))
            for _ in range(40):
                direction,outward=np.linalg.qr(rng.normal(size=(3,2)))[0].T;corner=points[(points@outward).argmax()]
                beside=corner+1e-9*max(reach,size)*outward-3*size*direction
                self.assertIsNone(inspect(c,self.revision,{"kind":"select","ray":{"origin":beside.tolist(),"direction":direction.tolist()}})["payload"]["hit"])

    def test_a_ray_that_starts_on_the_surface_or_runs_along_a_wall_hits_where_it_touches(self):
        turn=np.linalg.qr(np.random.default_rng(3).normal(size=(3,3)))[0];turn*=np.linalg.det(turn);box=box_context()
        points=np.array(box["vertices"])@turn.T;c=context(points.tolist(),box["triangles"])
        at=lambda origin,direction:self.ask(c,{"kind":"select","ray":{"origin":(turn@origin).tolist(),"direction":(turn@direction).tolist()}})["hit"]
        for x in np.linspace(.1,1.9,40):
            self.assertAlmostEqual(at([x,.7,2],[0,0,-1])["distance"],0)
            # Down along the wall at y=0, whose upper edge it meets first.
            hit=at([x,0,5],[0,0,-1]);self.assertAlmostEqual(hit["distance"],3)
            np.testing.assert_allclose(turn.T@hit["position"],[x,0,2],atol=1e-12)

    def test_sections_keep_closed_open_coplanar_and_contacts_distinct(self):
        c=box_context()
        middle=inspect(c,self.revision,{"kind":"section","plane":{"origin":[0,0,1],"normal":[0,0,1]}})["payload"]["sections"][0]
        self.assertEqual(len(middle["curves"]),1);self.assertTrue(middle["curves"][0]["closed"])
        bottom=inspect(c,self.revision,{"kind":"section","plane":{"origin":[0,0,0],"normal":[0,0,1]}})["payload"]["sections"][0]
        self.assertEqual(len(bottom["coplanar_regions"]),2)
        self.assertEqual(len(bottom["curves"]),1);self.assertTrue(bottom["curves"][0]["closed"])
        sheet=context([[0,0,0],[2,0,0],[0,2,0]],[[0,1,2]])
        open_section=inspect(sheet,self.revision,{"kind":"section","plane":{"origin":[.5,0,0],"normal":[1,0,0]}})["payload"]["sections"][0]
        self.assertFalse(open_section["curves"][0]["closed"])
        tangent=inspect(sheet,self.revision,{"kind":"section","plane":{"origin":[0,0,0],"normal":[1,1,0]}})["payload"]["sections"][0]
        self.assertEqual(len(tangent["points"]),1);self.assertFalse(tangent["curves"])

    def test_native_cad_section_and_measure_do_not_move_or_rebuild_geometry(self):
        import cadquery as cq
        c=box_context();shape=cq.Solid.makeBox(2,2,2);revision={"id":"r1","_shape":shape}
        result=inspect(c,revision,{"kind":"section","source":"both","plane":{"origin":[0,0,1],"normal":[0,0,1]}})
        self.assertEqual(result["status"],"ok",result)
        self.assertTrue(result["payload"]["sections"][1]["curves"])
        measured=inspect({**c,"measure_shape":_shape_measurements,"measure_bounds":exact_bounds},revision,{"kind":"measure","source":"cad"})
        self.assertAlmostEqual(measured["payload"]["cad_measurements"]["volume"],8)
        self.assertAlmostEqual(measured["payload"]["cad_measurements"]["area"],24)
        self.assertEqual(measured["payload"]["cad_measurements"]["centroid"],list(shape.Center().toTuple()))
        self.assertAlmostEqual(shape.Volume(),8)
        # A coarse mesh left on the part doesn't change its extents.
        ball=cq.Solid.makeSphere(20,cq.Vector(),cq.Vector(0,0,1),-90,90).rotate(cq.Vector(),cq.Vector(1,2,3),40);ball.mesh(3,1)
        measured=inspect({**c,"measure_shape":_shape_measurements,"measure_bounds":exact_bounds},{"id":"r1","_shape":ball},{"kind":"measure","source":"cad"})["payload"]["cad_measurements"]["bounds"]
        np.testing.assert_allclose([measured["min"],measured["max"]],[[-20]*3,[20]*3],rtol=0,atol=2e-8)

    def test_cad_section_measures_a_flat_ellipse(self):
        import cadquery as cq
        # A plane through a cylinder of radius 2 at a slope of 7:1.
        revision={"id":"r1","_shape":cq.Solid.makeCylinder(2,60,cq.Vector(0,0,-30))}
        result=inspect(box_context(),revision,{"kind":"section","source":"cad","plane":{"origin":[0,0,0],"normal":[-7,0,1]}})
        curve,=result["payload"]["sections"][0]["curves"]
        # The midpoint rule around an ellipse of semiaxes 2√50 and 2 converges geometrically.
        angles=[2*math.pi*(step+.5)/4_000 for step in range(4_000)]
        self.assertEqual(curve["geometry_type"],"ELLIPSE")
        self.assertAlmostEqual(curve["length"],sum(math.hypot(math.sqrt(200)*math.sin(a),2*math.cos(a)) for a in angles)*2*math.pi/4_000,places=7)

    def test_unavailable_cad_stale_handles_and_limits_are_explicit(self):
        c=box_context();empty=inspect(c,self.revision,{"kind":"discrepancies"})
        self.assertEqual(empty["status"],"partial");self.assertEqual(len(empty["payload"]["source_selection"]["triangle_ids"]),12)
        bounded=inspect(c,self.revision,{"kind":"select","scope":"all","limit":2})
        self.assertFalse(bounded["payload"]["completeness"]["complete"])
        self.assertEqual(bounded["payload"]["completeness"]["unprocessed_triangle_count"],10)
        record=inspect(c,self.revision,{"kind":"select","scope":"all"})["payload"]
        record["source_hash"]="changed"
        stale=inspect(c,self.revision,{"kind":"measure","selection":{"evidence_ref":"old"}},lambda _:record)
        self.assertEqual(stale["status"],"error");self.assertEqual(stale["diagnostics"][0]["code"],"STALE_REFERENCE")

    def test_cad_selection_uses_declared_semantics_without_native_face_index_aliases(self):
        import cadquery as cq
        c=box_context();revision={"id":"r2","_shape":cq.Solid.makeBox(2,2,2),"state":{"body_ids":["body-main"],"features":{},"constructions":{}}}
        selected=inspect(c,revision,{"kind":"select","cad_entities":["body-main"]})
        self.assertEqual(selected["status"],"ok",selected)
        self.assertEqual(selected["payload"]["selection"]["cad_members"][0]["entity_ref"],"body-main")
        unknown=inspect(c,revision,{"kind":"select","cad_entities":["body:main"]})
        self.assertEqual(unknown["status"],"error")


if __name__=="__main__":unittest.main()
