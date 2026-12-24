"""Comparison keeps edit feedback separate from whole reconstruction approval."""
from pathlib import Path
import hashlib
import math
import sys
import time
import unittest
from unittest import mock
import numpy as np
import cadquery as cq
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import mesh_compare
from mesh_compare import compare,check_requirements,audit_body,geometry_digest
from mesh_bounds import verify
from worker import _shape_measurements


def context_for(shape,delta=.03,explicit=True):
    vertices,triangles=shape.copy(mesh=False).tessellate(.03,.35)
    points=np.asarray([p.toTuple() for p in vertices]);indices=np.asarray(triangles,int)
    digest=hashlib.sha256(points.tobytes()+indices.tobytes()).hexdigest()
    return {'id':'context-'+digest[:16],'source_hash':digest,'units':'mm','vertices':points.tolist(),'triangles':indices.tolist(),'max_deviation':delta,'measure_shape':_shape_measurements,'policy':{'reference_interpretation':{'material':'oriented_closed_boundary','nesting':'single_component'}} if explicit else {}}


def target(shape,context,**values):
    return {'id':'revision-1','shape':shape,'geometry_hash':geometry_digest(shape),'representation':{'status':'reconstructed_brep','method':'typed_cad_construction','source_hash':context['source_hash'],'operations':[{'operation':'compact_native_feature'}]},**values}


def cylinder_reference(count=24):
    ring=np.asarray([[math.cos(2*math.pi*i/count),math.sin(2*math.pi*i/count),0] for i in range(count)])
    faces=[]
    for i in range(count):
        a,b=ring[i],ring[(i+1)%count];c,d=a+[0,0,2],b+[0,0,2]
        faces.extend([[a,b,d],[a,d,c],[[0,0,0],b,a],[[0,0,2],c,d]])
    vertices=np.asarray(faces).reshape(-1,3)
    return {'id':'coarse-cylinder','source_hash':'coarse-cylinder-source','units':'mm','vertices':vertices.tolist(),'triangles':np.arange(len(vertices)).reshape(-1,3).tolist(),'max_deviation':.03,'measure_shape':_shape_measurements,'policy':{'reference_interpretation':{'material':'oriented_closed_boundary','nesting':'single_component'}}}


class IterativeComparisonTests(unittest.TestCase):
    def test_preview_and_local_final_can_never_pass(self):
        shape=cq.Solid.makeBox(2,3,4);context=context_for(shape);item=target(shape,context)
        preview=compare(context,item)
        self.assertEqual(preview['acceptance'],'not_evaluated')
        self.assertIsNone(preview['geometry']['mesh_to_cad']['upper_bound'])
        self.assertTrue(any(min(s['barycentric'])>0 for s in preview['source_samples']))
        local=compare(context,item,scope={'triangle_ids':[0]},quality='final')
        self.assertEqual(local['acceptance'],'not_evaluated')
        self.assertIsNone(local['geometry']['cad_to_mesh']['sampled_max'])
        self.assertTrue(local['scope_unknown']['reverse_domain_unspecified'])
        reverse=compare(context,item,scope={"cad_face_refs":["revision-1/face/1"]},quality="final")
        self.assertEqual(reverse["acceptance"],"not_evaluated")
        self.assertFalse(reverse["source_samples"])
        self.assertTrue(reverse["geometry"]["cad_to_mesh"]["samples"])
        with self.assertRaises(ValueError):compare(context,item,scope={"cad_face_refs":["stale/face/1"]})

    def test_a_scope_names_its_region_like_a_query_and_is_compared_only_there(self):
        shape=cq.Solid.makeBox(2,3,4);context=context_for(shape);item=target(shape,context);faces=np.asarray(context['vertices'])[np.asarray(context['triangles'])]
        top=[i for i,face in enumerate(faces) if (face[:,2]==4).all()];bounds={'min':[-1,-1,4],'max':[3,4,5],'mode':'inside'}
        record={'id':'evidence-top','source_hash':context['source_hash'],'context_ref':context['id'],'selection':{'source_members':[{'triangle_id':i} for i in top]}}
        samples=lambda scope:compare(context,item,scope=scope,resolve_evidence={'evidence-top':record}.get)['source_samples'];expected=samples({'triangle_ids':top})
        self.assertEqual({row['triangle_id'] for row in expected},set(top))
        for scope in ('evidence-top',{'evidence_ref':'evidence-top'},{'box':bounds},{'bounds':bounds},{'normal':{'direction':[0,0,1],'oriented':True}},{'box':{**bounds,'mode':'clip'}}):
            with self.subTest(scope=scope):self.assertEqual(samples(scope),expected)
        # A clipped part has all of the samples, by area.
        clipped=[row for row in samples({'box':{'min':[0,0,1],'max':[.5,3,4],'mode':'clip'}}) if row['area_weight']]
        positions=np.asarray([row['position'] for row in clipped]);self.assertLessEqual(positions[:,0].max(),.5);self.assertGreaterEqual(positions[:,2].min(),1)
        self.assertAlmostEqual(sum(row['area_weight'] for row in clipped),.5*3+2*.5*3+3*3)
        wall=[row for row,position in zip(clipped,positions) if position[0]==0];self.assertAlmostEqual(len(wall)/len(clipped),9/13.5,delta=.05)

    def test_a_scope_that_names_nothing_or_is_not_understood_says_so(self):
        shape=cq.Solid.makeBox(2,3,4);context=context_for(shape);item=target(shape,context)
        empty=compare(context,item,scope={'box':{'min':[8,8,8],'max':[9,9,9]}})
        self.assertFalse(empty['source_samples']);self.assertIn('nothing was compared',empty['limitations'][0])
        self.assertFalse(compare(context,item,scope={'triangle_ids':[0]})['limitations'])
        for scope,word in (({'region_ids':['a']},'region_ids'),({'faces':[1]},'faces'),({},'triangle_ids'),(None,'triangle_ids'),('evidence-gone','evidence-gone'),({'triangle_ids':[0],'cad_faces':['x']},'cad_faces')):
            with self.subTest(scope=scope),self.assertRaisesRegex(ValueError,word):compare(context,item,scope=scope,resolve_evidence={}.get)
        with self.assertRaisesRegex(ValueError,'cannot be looked up'):compare(context,item,scope='evidence-gone')

    def test_empty_cad_has_unavailable_distances_and_final_body_failure(self):
        context=context_for(cq.Solid.makeBox(2,3,4))
        preview=compare(context,{'shape':None,'id':'r0'})
        self.assertIsNone(preview['geometry']['mesh_to_cad']['sampled_max'])
        self.assertTrue(preview['geometry']['discrepancies'])
        self.assertTrue(all(s['distance'] is None for s in preview['source_samples']))
        self.assertEqual(compare(context,{'shape':None},quality='final')['acceptance'],'fail')

    def test_volume_requirement_measures_many_spanned_splines_exactly(self):
        ring=[(math.cos(math.pi*i/18)*(20+1.5*math.cos(math.pi*i/3)),math.sin(math.pi*i/18)*(20+1.5*math.cos(math.pi*i/3))) for i in range(36)]
        shape=cq.Workplane('XY').spline(ring,periodic=True).close().extrude(5).val();context=context_for(cq.Solid.makeBox(1,1,1))
        curve=next(e for e in shape.Edges() if e.geomType()=='BSPLINE');first,last=curve.bounds()
        points=np.asarray([curve.positionAt(first+(last-first)*i/20000,mode='parameter').toTuple() for i in range(20000)]);after=np.roll(points,-1,axis=0)
        volume=abs((points[:,0]*after[:,1]-after[:,0]*points[:,1]).sum())/2*5
        result=check_requirements(context,target(shape,context),[{'id':'volume','kind':'volume','minimum':volume*(1-1e-5),'maximum':volume*(1+1e-5)}])[0]
        self.assertEqual(result['status'],'pass',(result,volume))

    def test_positive_box_and_step_readback_have_full_bounded_pass(self):
        import tempfile
        shape=cq.Solid.makeBox(2,3,4);context=context_for(shape)
        context['policy']['completion_obligations']=[{'id':'volume','kind':'volume','minimum':23.9,'maximum':24.1}]
        result=compare(context,target(shape,context),quality='final')
        self.assertEqual(result['acceptance'],'pass',result)
        self.assertTrue(result['scope_completed']['whole_continuous_cover'])
        self.assertLessEqual(result['geometry']['symmetric']['upper_bound'],.03)
        with tempfile.TemporaryDirectory() as folder:
            path=Path(folder)/'part.step';cq.exporters.export(shape,str(path));reimported=cq.importers.importStep(str(path)).val()
            readback=compare(context,target(reimported,context,id='readback'),quality='final')
            self.assertEqual(readback['acceptance'],'pass',readback)

    def test_positive_cylinder_bounds_nonzero_chord_interiors(self):
        context=cylinder_reference();shape=cq.Solid.makeCylinder(1,2)
        result=compare(context,target(shape,context),quality='final')
        self.assertEqual(result['acceptance'],'pass',result)
        known=1-math.cos(math.pi/24)
        self.assertGreater(result['geometry']['mesh_to_cad']['sampled_max'],known*.5)
        for key in ['mesh_to_cad','cad_to_mesh']:
            self.assertEqual(result['geometry'][key]['guarantee'],'bounded')
            self.assertGreaterEqual(result['geometry'][key]['upper_bound'],known)
            self.assertLessEqual(result['geometry'][key]['upper_bound'],.03)

    def test_trimmed_bore_and_required_through_path_are_actual_exposed_geometry(self):
        shape=cq.Solid.makeBox(6,8,3).cut(cq.Solid.makeCylinder(1,3,cq.Vector(3,4,0)));context=context_for(shape,.15)
        obligation={'id':'bore','kind':'bore','origin':[3,4,0],'axis':[0,0,1],'radius':1,'axial_range':[0,3],'through':True,'tolerance':1e-6}
        context['policy']['completion_obligations']=[obligation]
        result=compare(context,target(shape,context),quality='final')
        self.assertEqual(result['acceptance'],'pass',result)
        self.assertTrue(all(s['distance']<.03 for s in result['source_samples']))
        wrong=cq.Solid.makeBox(6,8,3);checks=check_requirements(context,target(wrong,context),[obligation])
        self.assertEqual(checks[0]['status'],'fail')

    def test_a_bore_drawn_as_several_arcs_is_one_wall_unless_something_is_cut_out_of_it(self):
        def cut(angles,low=0,high=10):
            at=lambda degrees:cq.Vector(3*math.cos(math.radians(degrees)),3*math.sin(math.radians(degrees)),low)
            ends=[*angles,angles[0]+360]
            return cq.Solid.extrudeLinear(cq.Wire.assembleEdges([cq.Edge.makeThreePointArc(at(a),at((a+b)/2),at(b)) for a,b in zip(ends,ends[1:])]),[],cq.Vector(0,0,high-low))
        plate=cq.Solid.makeBox(20,20,10,cq.Vector(-10,-10,0));bar=lambda *corner:cq.Solid.makeBox(4,2,30,cq.Vector(*corner))
        twice=plate.cut(cut([0,180]));round_=plate.cut(cq.Solid.makeCylinder(3,10))
        cases=[("two arcs",twice,"pass"),("uneven arcs",plate.cut(cut([10,40,190])),"pass"),("differently divided below and above",plate.cut(cut([0,180],0,4)).cut(cut([10,40,190],4,10)),"pass"),
               ("keyway",round_.cut(bar(0,-1,-5)),"inconclusive"),("keyway beside two arcs",twice.cut(bar(0,-1,-5)),"inconclusive"),
               ("notch at one end",round_.cut(bar(0,-1,8)),"inconclusive"),("half a wall",plate.cut(cut([0,180]).intersect(cq.Solid.makeBox(20,20,10,cq.Vector(-10,0,0)))),"inconclusive")]
        for name,shape,expected in cases:
            for rotated in (False,True):
                with self.subTest(name=name,rotated=rotated):
                    axis=cq.Vector(0,0,1)
                    if rotated:shape,axis=[value.rotate(cq.Vector(),cq.Vector(1,2,3),40) for value in (shape,cq.Vertex.makeVertex(0,0,1))];axis=cq.Vector(*axis.toTuple())
                    check,=check_requirements({},target(shape,{'source_hash':''}),[{'id':'bore','kind':'through_bore','origin':[0,0,0],'axis':list(axis.toTuple()),'radius':3,'axial_range':[0,10],'tolerance':1e-6}])
                    self.assertEqual(check['status'],expected,check)

    def test_unbuilt_small_bore_does_not_block_base_but_fails_final_completion(self):
        base=cq.Solid.makeBox(6,8,3);drilled=base.cut(cq.Solid.makeCylinder(.05,3,cq.Vector(3,4,0)));context=context_for(drilled,.5)
        context['policy']['completion_obligations']=[{'id':'tiny-bore','kind':'bore','origin':[3,4,0],'axis':[0,0,1],'radius':.05,'through':True}]
        self.assertEqual(audit_body(base)['status'],'pass')
        preview=compare(context,target(base,context))
        self.assertEqual(preview['acceptance'],'not_evaluated')
        self.assertEqual(preview['feature_checks']['completion_obligations'][0]['status'],'fail')
        final=compare(context,target(base,context),quality='final')
        self.assertEqual(final['acceptance'],'fail')

    def test_authored_triangle_loop_and_circular_facet_replay_are_not_approved(self):
        box=cq.Solid.makeBox(2,3,4);context=context_for(box)
        item=target(box,context,authored_program='import cadquery as cq\nfaces=[]\nfor triangle in triangles:\n    faces.append(cq.Face.makeFromWires(cq.Wire.makePolygon(triangle,close=True)))\n')
        item['representation']['method']='authored_program'
        self.assertNotEqual(compare(context,item,quality='final')['acceptance'],'pass')
        context=cylinder_reference();ring=[[math.cos(2*math.pi*i/24),math.sin(2*math.pi*i/24)] for i in range(24)]
        faceted=cq.Workplane('XY').polyline(ring).close().extrude(2).val()
        result=compare(context,target(faceted,context),quality='final')
        self.assertNotEqual(result['acceptance'],'pass')
        self.assertEqual(next(c for c in result['representation_checks'] if c['kind']=='circular_tessellation_replay')['status'],'inconclusive')

    def test_representation_audit_reads_the_authored_source_and_not_the_generated_program(self):
        box=cq.Solid.makeBox(2,3,4);context=context_for(box)
        def status(authored):
            item=target(box,context,authored_program=authored,script='helper = [cq.Wire.makePolygon(p) for p in loops]\n')
            item['representation']['method']='authored_program'
            return compare(context,item)['representation_checks'][0]
        for source in ("result = cq.Workplane('XY').box(2, 3, 4)\n",
                       "body = cq.Workplane('XY').rect(2, 3).extrude(4)\nfor x in (0, 1):\n    body = body.cut(cq.Solid.makeCylinder(.1, 4, cq.Vector(x, 0, 0)))\nresult = body\n",
                       "solid = cq.Workplane('XY').rect(2, 3).workplane(offset=4).rect(1, 2).loft()\nresult = solid.shell(-.1).edges('|Z').chamfer(.1)\n"):
            self.assertEqual(status(source)['status'],'pass',source)
        facets="tris = [((0, 0, 0), (1, 0, 0), (0, 1, 0))]\nbase = cq.Workplane('XY').box(1, 1, 1)\n"
        for source in ("result = cq.Solid.makeSolid(cq.Shell.makeShell([cq.Face.makeFromWires(cq.Wire.makePolygon(t)) for t in tris]))\n",
                       "make, faces = cq.Face.makeFromWires, []\nfor t in tris: faces.append(make(edges(t)))\nresult = sew(faces)\n",
                       "result = sew(map(cq.Wire.makePolygon, tris))\n",
                       "from cadquery.func import face, polygon, shell, solid as body\nresult = body(shell(*[face(polygon(*t)) for t in tris]))\n",
                       "result = cq.func.solid(cq.func.shell(*[cq.func.face(cq.func.polygon(*t)) for t in tris]))\n",
                       "from OCP.BRepBuilderAPI import BRepBuilderAPI_Sewing as Sew\nresult = Sew()\n",
                       "import OCP.BRepBuilderAPI as api\nresult = api.BRepBuilderAPI_Sewing()\n",
                       "result = cq.occ_impl.shapes.BRepBuilderAPI_Sewing()\n",
                       "result = getattr(cq.Solid, 'make' + 'Solid')(tris)\n",
                       "exec('result = cq.Solid.make' + 'Solid(tris)')\n",
                       # LAD's own helpers turn point loops into faces as well.
                       "result = [_lad_recon_extrude({'loops': [{'points': t}]}, (0, 0, 1), {'mode': 'depth', 'depth': 1}) for t in tris]\n",
                       "wire = _lad_recon_wire\nresult = sew(wire({'points': t}, cq.Plane.XY()) for t in tris)\n",
                       "result = globals()['_lad_recon_wire']({'points': tris[0]}, cq.Plane.XY())\n",
                       "def _lad_recon_box(*size): return replay(tris)\n"):
            check=status(facets+source)
            self.assertEqual(check['status'],'inconclusive',source)
        self.assertIn('makePolygon',status(facets+'wire = cq.Wire.makePolygon(tris[0])\n')['reason'])
        for missing in (None,'','def broken(:\n'):self.assertEqual(status(missing)['status'],'inconclusive')

    def test_genuine_small_polyhedral_profile_can_pass(self):
        shape=cq.Workplane('XY').polyline([[0,0],[3,0],[1,2]]).close().extrude(2).val();context=context_for(shape)
        self.assertEqual(compare(context,target(shape,context),quality='final')['acceptance'],'pass')

    def test_missing_interpretation_conversion_margin_and_budget_are_inconclusive(self):
        shape=cq.Solid.makeBox(2,3,4);context=context_for(shape,explicit=False)
        self.assertEqual(compare(context,target(shape,context),quality='final')['acceptance'],'inconclusive')
        context=context_for(shape);context['policy']['compare_policy']={'final_max_cells':1}
        self.assertEqual(compare(context,target(shape,context),quality='final')['acceptance'],'inconclusive')
        context=context_for(shape,.001);context['conversion_arithmetic_margin']=.002
        self.assertEqual(compare(context,target(shape,context),quality='final')['acceptance'],'inconclusive')
        context['policy']['compare_policy']={'ignored_budget':1}
        with self.assertRaises(ValueError):compare(context,target(shape,context))

    def test_a_final_comparison_out_of_time_reports_what_it_has(self):
        shape=cq.Workplane('XY').box(20,14,6).faces('>Z').workplane().hole(5).val();context=context_for(shape,.1);item=target(shape,context)
        complete=compare(context,item,quality='final')
        self.assertEqual(complete['acceptance'],'pass')
        finished=set()
        for limit in [0,100,200,300,400,*range(450,1200,40)]:
            # Each look at the clock takes a second, wherever it happens.
            seconds=iter(range(10**9));interim=[]
            mesh_compare._reference(context)._audit=None
            with mock.patch('time.time',lambda:float(next(seconds))):
                report=compare(context,item,quality='final',deadline=float(limit),interim=interim.append)
            if limit==0:
                self.assertEqual(report['reference_assumptions']['source_audit']['intersection_audit']['reason'],'time_limit')
                # What there was no time for is not remembered as the answer.
                self.assertEqual(compare(context,item,quality='final')['acceptance'],'pass')
            # What would stand if a native check never returned looks the same.
            for unfinished in interim+([] if report['acceptance']=='pass' else [report]):
                self.assertEqual(unfinished['acceptance'],'inconclusive')
                self.assertEqual(unfinished['geometry']['verification_issues'][0]['code'],'TIME_LIMIT')
                self.assertRegex(unfinished['geometry']['verification_issues'][0]['explanation'],'^Time ran out .*neither accepts nor rejects')
                self.assertLessEqual(set(unfinished),set(complete))
                self.assertTrue(unfinished['comparison_id'])
            self.assertEqual(len(interim),2)
            finished|={check['kind'] for check in report['validity_checks']+report['representation_checks'] if check['status']=='pass'}
            if report['acceptance']=='pass':break
        self.assertEqual(report['acceptance'],'pass')
        self.assertLessEqual({'native_self_interference','reference_material_interpretation','observed_sharp_features','circular_tessellation_replay'},finished)
        late=compare(context,item,quality='final',deadline=time.time()-1)
        self.assertEqual({check['kind']:check['status'] for check in late['validity_checks']}['native_self_interference'],'pass')
        self.assertTrue(all(sample['distance'] is None for sample in late['source_samples']))
        self.assertEqual(late['geometry']['mesh_to_cad']['continuous_coverage'],{'complete':False,'processed_cells':0})

    def test_source_topology_is_audited_before_working_unit_rounding(self):
        shape=cq.Solid.makeBox(2,3,4);context=context_for(shape)
        context["original_vertices"]=(np.asarray(context["vertices"])/10).tolist()
        context["source_units"]="cm";context["source_transform"]={"scale":10}
        context["source_hash"]="original-cm-"+context["source_hash"]
        context["conversion_arithmetic_margin"]=1e-12
        result=compare(context,target(shape,context),quality="final")
        self.assertEqual(result["acceptance"],"pass",result)
        audit=result["reference_assumptions"]["source_audit"]
        self.assertIn("original represented",audit["predicates_frame"])
        self.assertTrue(audit["working_incidence_preserved"])

    def test_invalid_intermediate_and_unknown_semantic_reference_are_explicit(self):
        shape=cq.Solid.makeBox(2,3,4);context=context_for(shape);face=shape.Faces()[0]
        report=compare(context,target(face,context))
        self.assertEqual(report['acceptance'],'not_evaluated')
        self.assertEqual(audit_body(face)['status'],'fail')
        self.assertEqual(compare(context,target(face,context),quality='final')['acceptance'],'fail')
        self.assertEqual(check_requirements(context,target(shape,context),['unknown-feature'])[0]['status'],'inconclusive')
        self.assertEqual(check_requirements(context,target(shape,context),[{"kind":"volume","minimum":float("nan")}])[0]["status"],"inconclusive")
        cylinder=cq.Solid.makeCylinder(1,2)
        invalid_axis={"kind":"cylinder","origin":[0,0,0],"axis":[1e308,0,0],"radius":1}
        self.assertEqual(check_requirements(context,target(cylinder,context),[invalid_axis])[0]["status"],"fail")

    def test_source_samples_are_paired_and_comparison_does_not_mesh_the_original(self):
        from OCP.BRep import BRep_Tool
        from OCP.TopLoc import TopLoc_Location
        shape=cq.Solid.makeBox(2,3,4);context=context_for(shape);original=shape.copy(mesh=False)
        before=[BRep_Tool.Triangulation_s(f.wrapped,TopLoc_Location()) is None for f in original.Faces()]
        a=compare(context,target(cq.Solid.makeBox(2,3,2),context,id='before'))
        b=compare(context,target(original,context,id='after'))
        self.assertEqual([s['id'] for s in a['source_samples']],[s['id'] for s in b['source_samples']])
        self.assertGreater(a['geometry']['mesh_to_cad']['area_weighted_rms'],b['geometry']['mesh_to_cad']['area_weighted_rms'])
        self.assertEqual(before,[BRep_Tool.Triangulation_s(f.wrapped,TopLoc_Location()) is None for f in original.Faces()])

    def test_interior_rational_bulge_is_not_certified_from_matching_corners(self):
        from OCP.Geom import Geom_BezierSurface
        from OCP.TColgp import TColgp_Array2OfPnt
        from OCP.gp import gp_Pnt
        from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeFace
        poles=TColgp_Array2OfPnt(1,3,1,3)
        for i in range(1,4):
            for j in range(1,4):poles.SetValue(i,j,gp_Pnt(i-1,j-1,1 if i==j==2 else 0))
        face=cq.Face(BRepBuilderAPI_MakeFace(Geom_BezierSurface(poles),1e-9).Face())
        mesh=np.asarray([[[0,0,0],[2,0,0],[2,2,0]],[[0,0,0],[2,2,0],[0,2,0]]],float)
        self.assertFalse(verify(mesh,face,.01,max_cells=300)['accepted'])


if __name__=='__main__':unittest.main()
