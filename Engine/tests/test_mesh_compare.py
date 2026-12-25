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
from worker import _shape_measurements,exact_bounds


def context_for(shape,delta=.03,explicit=True):
    vertices,triangles=shape.copy(mesh=False).tessellate(.03,.35)
    points=np.asarray([p.toTuple() for p in vertices]);indices=np.asarray(triangles,int)
    digest=hashlib.sha256(points.tobytes()+indices.tobytes()).hexdigest()
    return {'id':'context-'+digest[:16],'source_hash':digest,'units':'mm','vertices':points.tolist(),'triangles':indices.tolist(),'max_deviation':delta,'measure_shape':_shape_measurements,'measure_bounds':exact_bounds,'policy':{'reference_interpretation':{'material':'oriented_closed_boundary','nesting':'single_component'}} if explicit else {}}


def target(shape,context,**values):
    return {'id':'revision-1','shape':shape,'geometry_hash':geometry_digest(shape),'representation':{'status':'reconstructed_brep','method':'typed_cad_construction','source_hash':context['source_hash'],'operations':[{'operation':'compact_native_feature'}]},**values}


def cylinder_reference(count=24):
    ring=np.asarray([[math.cos(2*math.pi*i/count),math.sin(2*math.pi*i/count),0] for i in range(count)])
    faces=[]
    for i in range(count):
        a,b=ring[i],ring[(i+1)%count];c,d=a+[0,0,2],b+[0,0,2]
        faces.extend([[a,b,d],[a,d,c],[[0,0,0],b,a],[[0,0,2],c,d]])
    vertices=np.asarray(faces).reshape(-1,3)
    return {'id':'coarse-cylinder','source_hash':'coarse-cylinder-source','units':'mm','vertices':vertices.tolist(),'triangles':np.arange(len(vertices)).reshape(-1,3).tolist(),'max_deviation':.03,'measure_shape':_shape_measurements,'measure_bounds':exact_bounds,'policy':{'reference_interpretation':{'material':'oriented_closed_boundary','nesting':'single_component'}}}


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

    def test_bounds_are_those_of_the_surfaces_whatever_mesh_or_tolerance_the_part_carries(self):
        from OCP.ShapeFix import ShapeFix_ShapeTolerance
        turns=(cq.Location(),cq.Location(cq.Vector(12.5,-7,33),cq.Vector(1,2,3),40),cq.Location(cq.Vector(-100,50,3),cq.Vector(3,-1,1),77))
        # How far each part reaches from its middle along an axis of the space, by the cosine between that axis and its own.
        parts={'ball':(cq.Solid.makeSphere(20,cq.Vector(),cq.Vector(0,0,1),-90,90),lambda cosine:np.full(3,20.)),
               'torus':(cq.Solid.makeTorus(20,4),lambda cosine:20*np.sqrt(1-cosine**2)+4),
               'cylinder':(cq.Solid.makeCylinder(10,30,cq.Vector(0,0,-15)),lambda cosine:10*np.sqrt(1-cosine**2)+15*abs(cosine))}
        for name,(part,reach) in parts.items():
            for turn,location in enumerate(turns):
                middle,tip=(np.asarray(cq.Vertex.makeVertex(0,0,z).moved(location).toTuple()) for z in (0,1));reached=reach(tip-middle)
                for state in ('exact','meshed','loose'):
                    with self.subTest(part=name,turn=turn,state=state):
                        shape=part.moved(location).copy(mesh=False)
                        if state=='meshed':shape.mesh(3,1)
                        if state=='loose':ShapeFix_ShapeTolerance().SetTolerance(shape.wrapped,.01)
                        context=context_for(cq.Solid.makeBox(1,1,1))
                        verdict=lambda reached:check_requirements(context,{'shape':shape},[{'id':'e','kind':'bounds','minimum':(middle-reached).tolist(),'maximum':(middle+reached).tolist()}])[0]
                        fits=verdict(reached);self.assertEqual(fits['status'],'pass',fits)
                        np.testing.assert_allclose([fits['observed']['minimum'],fits['observed']['maximum']],[middle-reached,middle+reached],rtol=0,atol=2e-8)
                        self.assertEqual(verdict(reached-1e-5)['status'],'fail')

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

    def test_a_bore_through_one_wall_opens_on_both_sides_of_it_whatever_lies_beyond(self):
        def box(size,*corner):return cq.Solid.makeBox(*size,cq.Vector(*corner))
        def drill(shape,low,high,radius=3):return shape.cut(cq.Solid.makeCylinder(radius,high-low,cq.Vector(0,0,low)))
        def across(shape,radius):return shape.cut(cq.Solid.makeCylinder(radius,40,cq.Vector(-20,0,20),cq.Vector(1,0,0)))
        # Legs at 0 to 3 and 10 to 13, a block 40 high, and a closed case with walls of 3.
        bracket=box((30,30,3),-15,-15,0).fuse(box((30,30,3),-15,-15,10),box((30,5,13),-15,-15,0)).clean()
        block=box((30,30,40),-15,-15,0);case=box((40,40,20),-20,-20,0).cut(box((34,34,14),-17,-17,3));skin=cq.Solid.makeCylinder(3,.001,cq.Vector(0,0,1))
        blind=drill(block,20,41);tip=blind.cut(cq.Solid.makeCone(3,0,1.8,cq.Vector(0,0,20),cq.Vector(0,0,-1)));ball=blind.cut(cq.Solid.makeSphere(3,cq.Vector(0,0,20),cq.Vector(0,0,1),-90,90))
        beside=box((30,30,3),-15,-15,0).fuse(box((30,30,3),-15,-15,10),box((30,12,13),-15,-15,0)).clean()
        cases=[("one leg",drill(bracket,-1,4),"pass",[0,3],[3,0],[1,2]),("the other leg",drill(bracket,9,14),"pass",[10,13]),("both legs",drill(bracket,-1,14),"pass",[0,3],[10,13],None),
               ("the whole part",drill(bracket,-1,4),"fail",None),("a range beyond the wall",drill(bracket,-1,4),"fail",[-2,6],[0,3.1]),("beside the base",drill(beside,-1,4),"pass",[0,3]),
               ("a case",drill(case,-1,4),"pass",[0,3]),("another body",cq.Compound.makeCompound([drill(bracket.cut(box((40,40,20),-20,-20,5)),-1,4),box((9,9,9),-4,-4,4)]),"pass",[0,3]),
               ("a skin of 0.01",drill(bracket,-1,2.99),"fail",[0,3],[0,2.98],[1,2]),("a skin inside",drill(bracket,-1,4).fuse(skin).clean(),"fail",[0,3],[0,1],[1.1,3]),
               ("a body in front",cq.Compound.makeCompound([drill(bracket,-1,4),box((9,9,2),-4,-4,3)]),"fail",[0,3]),
               ("a flat bottom",blind,"fail",[20,40],[25,35]),("a drilled tip",tip,"fail",[20,40],[25,35]),("a round bottom",ball,"fail",[20,40],[25,35]),
               ("a counterbore",drill(drill(block,-1,20),20,41,5),"pass",[0,20]),("a narrower end",drill(blind,-1,21,1),"pass",[20,40]),
               ("a smaller hole across",across(drill(block,-1,41),2),"pass",[0,15],[25,40],None),("over a hole across",across(drill(block,-1,41),2),"inconclusive",[0,40],[15,21]),
               ("beyond one leg, the other cut",drill(bracket,-1,14).cut(box((4,2,9),0,-1,8)),"fail",[0,5]),
               ("into a larger hole",across(blind,5),"pass",[26,40]),("blind beyond a larger hole",across(drill(block,10,41),5),"fail",[10,14]),
               ("blind beyond a smaller hole",across(drill(block,10,41),2),"fail",[10,15],[25,40]),("a small hole at the tip",across(tip,1),"fail",[22,40])]
        turned=cq.Location(cq.Vector(12.5,-7,33),cq.Vector(1,2,3),40)
        for name,shape,expected,*ranges in cases:
            for turn,sense in ((cq.Location(),1),(turned,1),(turned,-1)):
                (origin,along),part=[np.asarray(cq.Vertex.makeVertex(0,0,z).moved(turn).toTuple()) for z in (0,1)],shape.moved(turn)
                for interval in ranges:
                    for radius,tolerance in ((3,1e-6),(3.03,.05)):
                        with self.subTest(name=name,interval=interval,turned=turn is turned,sense=sense,tolerance=tolerance):
                            record={'id':'bore','kind':'through_bore','origin':origin.tolist(),'axis':(sense*(along-origin)).tolist(),'radius':radius,'tolerance':tolerance}
                            if interval:record['axial_range']=[sense*value for value in interval]
                            check,=check_requirements({},{'shape':part},[record])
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

    def audited(self,program,reference=None,**values):
        """The audit of a program and the comparison of what it builds, with its own mesh unless another is given."""
        space={'triangles':np.reshape(reference['vertices'],(-1,3,3)).tolist() if reference else None};exec(program,space);result=space['result']
        shape=result.toCompound() if isinstance(result,cq.Assembly) else result.val() if isinstance(result,cq.Workplane) else result
        context=reference or context_for(shape);item=target(shape,context,authored_program=program);item['representation']['method']='authored_program'
        report=compare(context,item,**values);return report['representation_checks'][0],report

    def test_circular_facet_replay_is_not_approved(self):
        context=cylinder_reference();ring=[[math.cos(2*math.pi*i/24),math.sin(2*math.pi*i/24)] for i in range(24)]
        faceted=cq.Workplane('XY').polyline(ring).close().extrude(2).val()
        result=compare(context,target(faceted,context),quality='final')
        self.assertEqual(result['acceptance'],'inconclusive')
        check=self.circular(result);self.assertEqual(check['status'],'inconclusive')
        self.assertEqual(len(check['suspect_supports'][0]['candidate_planar_strip_faces']),24)
        self.assertAlmostEqual(check['suspect_supports'][0]['distance_from_circle'],1-math.cos(math.pi/24),places=6)
        self.assertIn('"polygon_sides":[24]',check['reason']);self.assertIn('build the round surface',check['reason'])
        # Bounds would cost time and could not make it pass.
        self.assertEqual(result['geometry']['verification_issues'][0]['code'],'NOT_MEASURED')
        self.assertIn('circular_tessellation_replay',result['geometry']['verification_issues'][0]['explanation'])
        self.assertIsNone(result['geometry']['symmetric']['upper_bound'])
        # Declared as intended, it is an ordinary prism.
        context['policy']['compare_policy']={'polygon_sides':[6,24]}
        self.assertEqual(compare(context,target(faceted,context),quality='final')['acceptance'],'pass')
        for wrong in (24,[2],[24.],[True],['24'],list(range(3,68))):
            context['policy']['compare_policy']={'polygon_sides':wrong}
            with self.subTest(polygon_sides=wrong),self.assertRaisesRegex(ValueError,'polygon_sides'):compare(context,target(faceted,context))

    @staticmethod
    def circular(report):return next(c for c in report['representation_checks'] if c['kind']=='circular_tessellation_replay')

    def test_flat_sides_farther_from_their_circle_than_the_allowance_are_no_facets(self):
        def ring(angles,radius):return cq.Workplane().polyline([(radius*math.cos(a),radius*math.sin(a)) for a in angles]).close()
        def polygon(count,radius):return ring([2*math.pi*i/count for i in range(count)],radius)
        turned=lambda part:part.val().located(cq.Location(cq.Vector(7,-3,11),cq.Vector(1,2,3),37))
        block=lambda size,chamfer:turned(cq.Workplane().box(size,size,10).edges('|Z').chamfer(chamfer))
        sagitta=lambda count,radius:radius*(1-math.cos(math.pi/count))
        # A round surface through these corners, or halfway to the middles of many sides, could not pass.
        for name,part in {'octagonal bar':turned(polygon(8,10).extrude(30)),'octagon, just outside':turned(polygon(8,.103/sagitta(8,1)).extrude(5)),
                          'dodecagon, just outside':turned(polygon(12,.103/sagitta(12,1)).extrude(5)),'chamfered block':block(40,5),'slightly chamfered block':block(40,.2),
                          'sixteen sides, just outside':turned(polygon(16,.206/sagitta(16,1)).extrude(5)),
                          'octagonal hole':turned(cq.Workplane().box(60,40,6).cut(polygon(8,5).extrude(20,both=True)))}.items():
            with self.subTest(name):
                context=context_for(part,.1);report=compare(context,target(part,context),quality='final')
                self.assertEqual(self.circular(report)['status'],'pass',self.circular(report));self.assertEqual(report['acceptance'],'pass')
        # Two flats of a bar do not make its other sides less round.
        flats=[side*math.pi+angle for side in (0,1) for angle in np.linspace(.4,math.pi-.4,20)]
        for name,part in {'round bar in 64 facets':turned(polygon(64,20).extrude(30)),'in 200 facets':turned(polygon(200,20).extrude(5)),
                          'octagon, just inside':turned(polygon(8,.097/sagitta(8,1)).extrude(5)),'sixteen sides, just inside':turned(polygon(16,.194/sagitta(16,1)).extrude(5)),
                          'facets with two flats':turned(ring(flats,10).extrude(20)),
                          'faceted hole':turned(cq.Workplane().box(60,40,6).cut(polygon(32,5).extrude(20,both=True)))}.items():
            with self.subTest(name):
                context=context_for(part,.1);report=compare(context,target(part,context),quality='final')
                self.assertEqual(self.circular(report)['status'],'inconclusive');self.assertEqual(report['acceptance'],'inconclusive')

    def test_a_final_comparison_fails_as_soon_as_a_distance_beyond_the_allowance_is_proven(self):
        def ring(tube):return cq.Solid.makeTorus(20,tube,cq.Vector(1,2,3),cq.Vector(1,2,2))
        shape=ring(5);context=context_for(shape,.2)
        for off,acceptance in ((.02,'pass'),(.25,'fail'),(-.25,'fail')):
            with self.subTest(off=off),mock.patch.object(mesh_compare,'_protected_checks',wraps=mesh_compare._protected_checks) as edges:
                report=compare(context,target(ring(5+off),context),quality='final');geometry=report['geometry']
                self.assertEqual(report['acceptance'],acceptance,geometry['verification_issues']);self.assertEqual(geometry['symmetric']['decision'],acceptance)
                self.assertEqual(edges.called,acceptance=='pass')
                if acceptance=='pass':continue
                issue,=geometry['verification_issues'];self.assertEqual(issue['code'],'DEVIATION')
                direction,other=(geometry[key] for key in (('mesh_to_cad','cad_to_mesh') if issue['side']=='source' else ('cad_to_mesh','mesh_to_cad')))
                self.assertGreater(direction['lower_bound'],.2);self.assertEqual(geometry['symmetric']['lower_bound'],direction['lower_bound'])
                self.assertLessEqual(direction['lower_bound'],issue['distance']);self.assertLess(issue['distance'],direction['sampled_max']+1e-6)
                self.assertEqual(other['lower_bound'],0);self.assertEqual((direction['guarantee'],other['guarantee']),('partial_bounds','unavailable'))

    def test_samples_beyond_the_allowance_that_cannot_be_proven_decide_nothing(self):
        shape=cq.Solid.makeBox(2,3,4);context=context_for(shape,.03);item=target(shape,context)
        far=mesh_compare._suspects
        def exaggerated(report,refs,allowance):
            for key in ('mesh_to_cad','cad_to_mesh'):
                for sample in report['geometry'][key]['samples']:sample['distance']=1.
            found=far(report,refs,allowance);self.assertEqual([side for side,*_ in found],['source']*3+['result']*3);return found
        with mock.patch.object(mesh_compare,'_suspects',exaggerated):
            self.assertEqual(compare(context,item,quality='final')['acceptance'],'pass')

    def test_ordinary_programs_pass_the_audit_whatever_calls_they_make(self):
        faces="result=cq.Solid.makeSolid(cq.Shell.makeShell([cq.Face.makeFromWires(cq.Wire.makePolygon([cq.Vector(*v[i]) for i in f],close=True)) for f in loops]))\n"
        for name,program in {
            'primitives':"body=cq.Workplane('XY').rect(2,3).extrude(4)\nfor x in (0,.5): body=body.cut(cq.Solid.makeCylinder(.1,4,cq.Vector(x,0,0)))\nresult=body\n",
            'assembly':"result=cq.Assembly().add(cq.Workplane().box(9,5,2)).add(cq.Workplane().circle(1).extrude(2),loc=cq.Location(cq.Vector(0,0,4)))\n",
            'set':"seen=set();result=cq.Workplane().box(9,5,2)\nfor x in (-2,2,2):\n    if x not in seen: result=result.cut(cq.Workplane().center(x,0).circle(.5).extrude(3,both=True))\n    seen.add(x)\n",
            'workplane add':"result=cq.Workplane().add(cq.Workplane().box(9,5,2).val()).union(cq.Workplane().circle(1).extrude(3))\n",
            'sketch':"result=cq.Workplane().placeSketch(cq.Sketch().rect(9,5).vertices().fillet(1).reset().push([(2,0)]).circle(1,mode='s')).extrude(2)\n",
            'OCP':"from OCP.BRepPrimAPI import BRepPrimAPI_MakeBox\nresult=cq.Shape.cast(BRepPrimAPI_MakeBox(2.,3.,4.).Shape())\n",
            'solid constructor':"result=cq.Solid.extrudeLinear(cq.Wire.makePolygon([(0,0,0),(9,0,0),(9,2,0),(2,2,0),(2,5,0),(0,5,0)],close=True),[],cq.Vector(0,0,3))\n",
            'looked up':"result=getattr(cq.Workplane(),'box')(2,3,4)\n",
            'gear':"import math\nresult=cq.Workplane().polyline([((9+(i%4>1))*math.cos(math.pi*i/48),(9+(i%4>1))*math.sin(math.pi*i/48)) for i in range(96)]).close().extrude(3)\n",
            'pyramid':"result=cq.Workplane().polygon(8,10).extrude(2,taper=60)\n",
            # Real flat faces may well be built one by one.
            'gusset':"v=[(0,0,0),(9,0,0),(0,8,0),(0,0,3),(9,0,3),(0,8,3)];loops=[(0,2,1),(3,4,5),(0,1,4,3),(1,2,5,4),(2,0,3,5)]\n"+faces,
            'tetrahedron':"v=[(0,0,0),(9,0,0),(0,8,0),(2,2,7)];loops=[(0,2,1),(0,1,3),(1,2,3),(2,0,3)]\n"+faces}.items():
            with self.subTest(name):
                audit,_=self.audited("import cadquery as cq\n"+program);self.assertEqual(audit['status'],'pass',audit)

    def test_a_copy_of_the_facets_is_noticed_however_the_program_makes_it(self):
        def soup(points,triangles):
            vertices=np.asarray(points,np.float32).astype(float)[np.asarray(triangles)].reshape(-1,3);digest=hashlib.sha256(vertices.tobytes()).hexdigest()
            return {**cylinder_reference(),'id':'context-'+digest[:16],'source_hash':digest,'vertices':vertices.tolist(),'triangles':np.arange(len(vertices)).reshape(-1,3).tolist()}
        def turned(points):
            # Neither the axes nor the origin mean anything to the audit.
            axis=np.asarray([1,2,3])/math.sqrt(14);points=np.asarray(points,float);angle=.7
            return points*math.cos(angle)+np.cross(axis,points)*math.sin(angle)+np.outer(points@axis,axis)*(1-math.cos(angle))+[31.7,-12.3,55.1]
        corners=[(x,y,z) for z in (0,4) for x,y in ((0,0),(2,0),(2,3),(0,3))];sides=[(0,3,2,1),(4,5,6,7),*((i,(i+1)%4,(i+1)%4+4,i+4) for i in range(4))]
        box=soup(turned(corners),[t for a,b,c,d in sides for t in ((a,b,c),(a,c,d))])
        # A ball of 16 x 8 patches, whose four-sided ones are flat.
        ball=[(0,0,-5),*((5*math.sin(math.pi*j/8)*math.cos(math.pi*i/8),5*math.sin(math.pi*j/8)*math.sin(math.pi*i/8),-5*math.cos(math.pi*j/8)) for j in range(1,8) for i in range(16)),(0,0,5)]
        at=lambda j,i:1+16*(j-1)+i%16
        patches=[t for i in range(16) for t in ((0,at(1,i+1),at(1,i)),(113,at(7,i),at(7,i+1)),*(t for j in range(1,7) for t in ((at(j,i),at(j,i+1),at(j+1,i+1)),(at(j,i),at(j+1,i+1),at(j+1,i)))))]
        ball=soup(turned(ball),patches)
        loop="import cadquery as cq\nfaces=[]\nfor t in triangles: faces.append(cq.Face.makeFromWires(cq.Wire.makePolygon([cq.Vector(*p) for p in t],close=True)))\n"
        solid="result=cq.Solid.makeSolid(cq.Shell.makeShell(faces))\n"
        native="""import cadquery as cq
from OCP.BRepBuilderAPI import BRepBuilderAPI_MakePolygon as Polygon,BRepBuilderAPI_MakeFace as Face,BRepBuilderAPI_Sewing as Sew
from OCP.gp import gp_Pnt
sew=Sew(2e-3)
for t in triangles:
    p=Polygon()
    for q in t: p.Add(gp_Pnt(*(round(c,3) for c in q)))
    p.Close();sew.Add(Face(p.Wire()).Face())
sew.Perform();result=cq.Solid.makeSolid(cq.Shape.cast(sew.SewedShape()))
"""
        pieces="""import cadquery as cq
middle=cq.Vector(*[sum(p[k] for t in triangles for p in t)/len(triangles)/3 for k in range(3)]);parts=[]
for t in triangles:
    v=[*(cq.Vector(*p) for p in t),middle]
    parts.append(cq.Solid.makeSolid(cq.Shell.makeShell([cq.Face.makeFromWires(cq.Wire.makePolygon([v[i] for i in f],close=True)) for f in ((0,1,2),(1,0,3),(2,1,3),(0,2,3))])))
result=parts[0].fuse(*parts[1:])
"""
        curved="""import cadquery as cq
faces=[]
for t in triangles:
    v=[cq.Vector(*p) for p in t];faces.append(cq.Face.makeNSidedSurface([cq.Edge.makeSpline([a,(a+b)*.5,b]) for a,b in zip(v,v[1:]+v[:1])],[]))
"""
        for name,program,reference,count in (('triangles',loop+solid,box,12),('triangles of a ball',loop+solid,ball,224),('OCP, rounded',native,ball,224),('looked up',loop.replace('cq.Face.makeFromWires',"getattr(cq.Face,'make'+'FromWires')")+solid,box,12),
                                             ('func',"import cadquery as cq\nfrom cadquery.func import face,polygon,shell,solid as body\nresult=body(shell(*[face(polygon(*t)) for t in triangles]))\n",ball,224),
                                             ('merged into patches',loop+solid+"result=result.clean()\n",ball,80),('a piece for each',pieces,box,12),('spline triangles',curved+solid,ball,224)):
            with self.subTest(name):
                audit,_=self.audited(program,reference);self.assertEqual(audit['status'],'inconclusive',audit)
                self.assertGreaterEqual(audit['repeated_facet_count'],count);self.assertIn('repeat flat facets of the reference',audit['reason'])
        self.assertNotEqual(self.audited(loop+solid,box,quality='final')[1]['acceptance'],'pass')

    def test_an_audited_program_exists_and_leaves_the_names_of_lad_alone(self):
        shape=cq.Solid.makeBox(2,3,4);context=context_for(shape);body="import cadquery as cq\nresult=cq.Workplane().box(2,3,4)\n"
        def audit(authored):
            item=target(shape,context,authored_program=authored,script=body);item['representation']['method']='authored_program'
            return compare(context,item)['representation_checks'][0]
        self.assertEqual(audit(body)['status'],'pass')
        for missing in (None,'','# nothing\n','def broken(:\n'):
            with self.subTest(missing=missing):self.assertEqual(audit(missing)['status'],'inconclusive')
        # Later typed edits would build with a helper that the program replaced, or with other values than they give.
        for source,name in (("def _lad_recon_box(*size): return None\n",'_lad_recon_box'),("wire=_lad_recon_wire\n",'_lad_recon_wire'),("wire=globals()['_lad_recon_wire']\n",'_lad_recon_wire'),
                            ("import math as _lad_recon_axis\n",'_lad_recon_axis'),("_lad_recon_parameters['width']=3\n",'_lad_recon_parameters'),("_lad_recon_parameters: dict={}\n",'_lad_recon_parameters'),
                            ("_lad_recon_parameters.update(width=3)\n",'_lad_recon_parameters'),("class _lad_recon_one: pass\n",'_lad_recon_one')):
            with self.subTest(source=source):
                check=audit(body+source);self.assertEqual(check['status'],'inconclusive');self.assertIn('a program can call but not change: '+name+'.',check['reason'])
        # What LAD's own programs do with them changes nothing.
        import inspect,mesh_edits
        typed=mesh_edits.compile_edit(context,{'state':{'body_ids':[]}},{'operation':'group','edits':[{'kind':'body','operation':operation,'target_body':'body-main','tool':{'family':'box','geometry':{'size':[{'parameter':'width','value':2},3,4]}}} for operation in ('create','fuse')]})
        for source in (typed['script'].split('_lad_recon_bodies = {}\n')[1],inspect.getsource(mesh_edits._lad_recon_axis),'"""Calls _lad_recon_box."""\n'+body):
            with self.subTest(source=source):self.assertEqual(audit(source)['status'],'pass',audit(source))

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
            with mock.patch('time.monotonic',lambda:float(next(seconds))):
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
        late=compare(context,item,quality='final',deadline=time.monotonic()-1)
        self.assertEqual({check['kind']:check['status'] for check in late['validity_checks']}['native_self_interference'],'pass')
        self.assertTrue(all(sample['distance'] is None for sample in late['source_samples']))
        self.assertEqual(late['geometry']['mesh_to_cad']['continuous_coverage'],{'complete':False,'processed_cells':0})

    def test_an_unfinished_source_audit_is_not_reported_as_intersections(self):
        def finding(corners,**budgets):
            # An allowance so wide that the distances alone fail nothing.
            context=context_for(cq.Solid.makeBox(2,3,4),5);box=np.asarray(context['vertices']);triangles=np.asarray(context['triangles'])
            context['vertices']=np.concatenate([box+corner for corner in corners]).tolist()
            context['triangles']=np.concatenate([triangles+index*len(box) for index in range(len(corners))]).tolist()
            context['source_hash']=repr(corners);context['policy']['compare_policy']={'source_audit':budgets}
            report=compare(context,target(cq.Solid.makeBox(2,3,4),context),quality='final')
            audit=report['reference_assumptions']['source_audit']['intersection_audit']
            return audit,next(check for check in report['validity_checks'] if check['kind']=='reference_material_interpretation')
        audit,check=finding([[0,0,0]])
        self.assertEqual((audit['status'],check['status']),('complete','pass'))
        audit,limited=finding([[0,0,0]],max_candidate_pairs=5)
        self.assertEqual((audit['reason'],audit['pairs'],limited['status']),('candidate_pair_budget',[],'inconclusive'))
        self.assertRegex(limited['reason'],'not fully checked.*limit.*found none')
        for budgets,status in (({},'complete'),({'max_issues':1},'incomplete')):
            audit,crossing=finding([[0,0,0],[1,1,1]],**budgets)
            self.assertEqual((audit['status'],crossing['status']),(status,'inconclusive'));self.assertTrue(audit['pairs'])
            self.assertRegex(crossing['reason'],'intersects itself')
            self.assertNotIn('not fully',crossing['reason'])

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

    def test_large_triangles_are_sampled_all_over_and_the_same_way_every_time(self):
        plate=cq.Workplane().box(100,60,10,centered=False);boss=plate.faces('>Z').workplane().center(-20,5).circle(6).extrude(12).val()
        grid=np.stack(np.meshgrid(np.arange(1,100,2),np.arange(1,60,2)),axis=-1).reshape(-1,2)
        for name,shape,free in (('plate',plate.val(),np.full(len(grid),True)),('finely drawn boss',boss,np.hypot(grid[:,0]-30,grid[:,1]-35)>7)):
            with self.subTest(name):
                context=context_for(shape);report=compare(context,target(shape,context))
                # Discs of 0.4 of this radius around 256 places have the area of the surface.
                reach=2.5*math.sqrt(sum(face.Area() for face in shape.Faces())/256/math.pi)
                for rows in (report['source_samples'],report['geometry']['cad_to_mesh']['samples']):
                    positions=np.asarray([row['position'] for row in rows]);self.assertGreaterEqual(len(rows),256)
                    self.assertGreaterEqual(len(np.unique(positions.round(6),axis=0)),256);self.assertEqual(len({row['id'] for row in rows}),len(rows))
                    for height in (0,10):
                        there=positions[np.abs(positions[:,2]-height)<1e-6][:,:2];apart=np.linalg.norm(grid[free][:,None]-there[None],axis=2).min(axis=1)
                        self.assertLess(apart.max(),reach)
                self.assertEqual(compare(context,target(shape,context))['source_samples'],report['source_samples'])

    def test_a_shallow_pocket_in_a_large_face_is_found_wherever_it_is(self):
        plate=cq.Workplane().box(100,60,10,centered=False).cut(cq.Workplane('XY',origin=(88,48,0)).circle(5).extrude(20)).val();context=context_for(plate,.05)
        for x in range(12,76,9):
            for y in (12,30,48):
                with self.subTest(x=x,y=y):
                    direction=compare(context,target(plate.cut(cq.Solid.makeCylinder(9,.5,cq.Vector(x,y,9.5))),context))['geometry']['mesh_to_cad']
                    self.assertTrue(direction['residual_regions']);self.assertLessEqual(direction['sampled_max'],.5+1e-6)

    def test_the_mean_deviation_of_a_coarse_cylinder_is_the_exact_one(self):
        context=cylinder_reference();report=compare(context,target(cq.Solid.makeCylinder(1,2),context))
        # 24 flat sides 2 high, between two flat ends. Their middle is cos(pi/24) from the axis.
        near,half=math.cos(math.pi/24),math.sin(math.pi/24);across=(np.arange(100000)+.5)/100000*half
        side=np.mean((1-np.hypot(near,across))**2);areas=np.asarray([24*2*half*2,2*24*near*half])
        self.assertAlmostEqual(report['geometry']['mesh_to_cad']['area_weighted_rms']/math.sqrt(side*areas[0]/areas.sum()),1,delta=.03)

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
