"""Evidence query behavior, physical source identity and clipped provenance."""
import copy
import hashlib
import json
import math
from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from mesh_fit import fit
from mesh_inspect import inspect
from worker import _shape_measurements


def context(vertices,triangles):
    source={"vertices":vertices,"triangles":triangles}
    return {"id":"ctx-test","source_hash":hashlib.sha256(json.dumps(source).encode()).hexdigest(),**source,"units":"mm","max_deviation":.03,"source_kind":"cad_tessellation"}


def box_context():
    vertices=[[x,y,z] for x,y,z in [(0,0,0),(2,0,0),(2,2,0),(0,2,0),(0,0,2),(2,0,2),(2,2,2),(0,2,2)]]
    triangles=[[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
    return context(vertices,triangles)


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

    def test_growth_stops_at_sharp_edges_and_shrink_zero_preserves_selection(self):
        c=box_context();grown=inspect(c,self.revision,{"kind":"grow","seed":{"source_triangle":0},"max_geodesic_distance":100,"barriers":["sharp_feature"]})
        self.assertEqual(grown["payload"]["source_selection"]["triangle_ids"],[0,1])
        self.assertTrue(grown["payload"]["stopped_barriers"])
        record=grown["payload"]
        shrunk=inspect(c,self.revision,{"kind":"shrink","evidence_ref":record["id"],"distance":0},lambda _:record)
        self.assertEqual(shrunk["payload"]["source_selection"],record["source_selection"])

    def test_nonmanifold_crossing_and_degenerate_geometry_are_reported(self):
        c=context([[0,0,0],[1,0,0],[0,1,0],[0,-1,0],[0,0,1],[2,0,0]],[[0,1,2],[1,0,3],[0,1,4],[0,1,5]])
        result=inspect(c,self.revision,{"kind":"grow","seed":{"source_triangle":0},"max_geodesic_distance":100})
        self.assertEqual(result["payload"]["source_selection"]["triangle_ids"],[0])
        self.assertTrue(any(x["reason"]=="nonmanifold_ambiguity" for x in result["payload"]["stopped_barriers"]))
        all_evidence=inspect(c,self.revision,{"kind":"select","scope":"all"})["payload"]
        self.assertEqual(all_evidence["quality_flags"]["degenerate_triangle_ids"],[3])
        self.assertEqual(len(c["triangles"]),4)

    def test_nearest_ray_hit_is_not_first_triangle(self):
        c=context([[0,0,10],[2,0,10],[0,2,10],[0,0,2],[2,0,2],[0,2,2]],[[0,1,2],[3,4,5]])
        result=inspect(c,self.revision,{"kind":"select","ray":{"origin":[.2,.2,0],"direction":[0,0,1]}})
        self.assertEqual(result["payload"]["hit"]["triangle_id"],1)
        self.assertAlmostEqual(result["payload"]["hit"]["distance"],2)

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
        measured=inspect({**c,"measure_shape":_shape_measurements},revision,{"kind":"measure","source":"cad"})
        self.assertAlmostEqual(measured["payload"]["cad_measurements"]["volume"],8)
        self.assertAlmostEqual(measured["payload"]["cad_measurements"]["area"],24)
        self.assertEqual(measured["payload"]["cad_measurements"]["centroid"],list(shape.Center().toTuple()))
        self.assertAlmostEqual(shape.Volume(),8)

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
