"""Exercise immutable iterative calls through the real worker file boundary."""
import copy
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

import numpy as np

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from agent_server import TOOLS,INSTRUCTIONS
from mesh_tools import open_reference,read_asset,_dependencies
from worker import run


def box_mesh():
    return {"vertices":[[0,0,0],[2,0,0],[2,3,0],[0,3,0],[0,0,4],[2,0,4],[2,3,4],[0,3,4]],
            "triangles":[[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]}


def dimpled_plate():
    """A 100 x 60 x 10 plate, and on its top a spherical dimple of 695 triangles, 4 in radius and 1 deep at (62, 37)."""
    sphere=8.5;angle=2*np.pi/139
    def point(ring,k):
        radius=4*ring/3;return [62+radius*np.cos(k*angle),37+radius*np.sin(k*angle),10+np.sqrt(sphere**2-16)-np.sqrt(sphere**2-radius**2)]
    dimple=[]
    for ring in range(3):
        for k in range(139):
            dimple.append([point(ring,k),point(ring+1,k),point(ring+1,k+1)])
            if ring:dimple.append([point(ring,k),point(ring+1,k+1),point(ring,k+1)])
    box=box_mesh();sides=np.asarray(box["vertices"],float)[box["triangles"]]*[50,20,2.5]
    return np.concatenate((dimple,sides)),len(dimple)


class WorkerCalls:
    """Stage each call like the app: a context travels with the binary
    reference geometry its open_reference call published."""
    def __init__(self,root):self.root=Path(root);self.index=0;self.references={}
    def call(self,operation,options=None,**assets):
        folder=self.root/str(self.index);self.index+=1;folder.mkdir()
        request={"operation":"mesh_"+operation,"options":options or {}}
        for key,value in assets.items():
            suffix=".stl" if key=="sourceAsset" and isinstance(value,bytes) else ".json"
            filename=key+suffix
            (folder/filename).write_bytes(value if isinstance(value,bytes) else json.dumps(value).encode())
            request[key]=filename
        context=assets.get("contextAsset")
        if isinstance(context,dict) and context.get("id") in self.references:
            (folder/"reference.npz").write_bytes(self.references[context["id"]].read_bytes())
            request["referenceAsset"]="reference.npz"
        path=folder/"request.json";path.write_text(json.dumps(request))
        metadata=run(path,folder,2,defer_step=True)
        record=json.loads((folder/"mesh-record.json").read_text())
        if operation=="open_reference" and record.get("status")=="ok":
            self.references[record["payload"]["context"]["id"]]=folder/"mesh-reference.npz"
        return metadata,record,folder


class IterativeMeshToolTests(unittest.TestCase):
    def test_joint_fit_cad_pins_are_checked_inside_evidence_dependencies(self):
        context={"id":"ctx","source_hash":"original"};current={"id":"r2","geometry_hash":"g2"}
        mesh_only={"context_ref":"ctx","source_hash":"original","based_on_revision":None,
                   "dependencies":{"evidence_dependencies":[{"source_hash":"original","context_ref":"ctx"}]}}
        _dependencies(mesh_only,context,current)
        cad_fit=copy.deepcopy(mesh_only)
        cad_fit["dependencies"]["evidence_dependencies"][0]["cad_revision"]="r1"
        with self.assertRaisesRegex(ValueError,"another revision"):_dependencies(cad_fit,context,current)
        cad_fit=copy.deepcopy(mesh_only);cad_fit["based_on_revision"]="r1"
        with self.assertRaisesRegex(ValueError,"another revision"):_dependencies(cad_fit,context,current)

    def test_discovery_replaces_old_pipeline_and_defines_all_services(self):
        names={item[0] for item in TOOLS}
        expected={"lad_mesh_"+name for name in ["open_reference","inspect","fit","try_edit","compare","commit","undo","redo","branch","set_delivery","export_step"]}
        self.assertTrue(expected<=names)
        self.assertFalse({"lad_mesh_analyze","lad_mesh_propose","lad_mesh_evaluate","lad_mesh_assemble"}&names)
        self.assertIn("completion obligations",INSTRUCTIONS)
        self.assertIn("meshAPIHelpPath",INSTRUCTIONS)

    def test_geometry_file_admission_keeps_large_ascii_references_and_rejects_oversize_files(self):
        # Sparse files exercise admission without allocating or reading their
        # contents. ASCII STL can exceed the old 128 MB cap within the triangle
        # budget; the worker shares the app's 512 MB geometry-file ceiling.
        with tempfile.TemporaryDirectory() as directory:
            path=Path(directory)/"source.stl"
            with path.open("wb") as stream:stream.truncate(128_000_001)
            self.assertEqual(read_asset(directory,"source.stl"),path)
            # Earlier in-process worker calls can already have installed their
            # hard 512 MB file limit. Exercise oversize admission through stat
            # metadata without trying to exceed that process-wide limit.
            info=list(path.lstat());info[6]=512_000_001
            with mock.patch.object(Path,"lstat",return_value=os.stat_result(info)):
                with self.assertRaisesRegex(ValueError,"bounded regular private files"):
                    read_asset(directory,"source.stl")

    def test_unit_normalization_preserves_source_and_bounds_rounding(self):
        from fractions import Fraction
        with tempfile.TemporaryDirectory() as directory:
            path=Path(directory)/"source.json";path.write_text(json.dumps(box_mesh()))
            original=path.read_bytes()
            context,r0=open_reference(path,units="in",max_deviation=.01)
            self.assertEqual(context["units"],"mm")
            self.assertEqual(context["source_units"],"in")
            self.assertEqual(context["original_vertices"].tolist(),box_mesh()["vertices"])
            for before,after in zip(box_mesh()["vertices"],context["vertices"]):
                exact=[Fraction(v)*Fraction(127,5) for v in before]
                error=sum(float(abs(Fraction.from_float(a)-b))**2 for a,b in zip(after,exact))**.5
                self.assertLessEqual(error,context["conversion_arithmetic_margin"])
            self.assertLessEqual(Fraction.from_float(context["max_deviation"]),Fraction.from_float(.01)*Fraction(127,5))
            self.assertEqual(r0["body_ids"],[])
            self.assertIsNone(r0["geometry_hash"])
            self.assertEqual(path.read_bytes(),original)

    def test_worker_keeps_immutable_evidence_and_body_free_construction(self):
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            metadata,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh())
            self.assertEqual(opened["status"],"ok",opened)
            self.assertNotIn('"vertices": [',json.dumps(metadata))
            context=opened["payload"]["context"];revision=opened["payload"]["revision"]
            before=copy.deepcopy(context)
            _,inspected,_=calls.call("inspect",contextAsset=context,revisionAsset=revision,queryAsset={"kind":"section","scope":"all","plane":{"origin":[0,0,2],"normal":[0,0,1]}})
            self.assertIn(inspected["status"],["ok","partial"])
            self.assertTrue(inspected["payload"]["sections"])
            _,preview,folder=calls.call("try_edit",contextAsset=context,revisionAsset=revision,editAsset={"kind":"construction","operation":"add","construction_id":"axis-main","tool":{"family":"axis","geometry":{"origin":[1,1.5,0],"direction":[0,0,1]}}})
            self.assertIsNotNone(preview["payload"],preview)
            self.assertTrue(preview["payload"]["commit_eligible"],preview)
            self.assertEqual(preview["payload"]["body_ids"],[])
            self.assertEqual(preview["payload"]["quick_comparison"]["after"]["acceptance"],"not_evaluated")
            self.assertFalse((folder/"model.brep").exists())
            self.assertEqual(context,before)

    def test_evidence_unknown_in_the_task_is_explained(self):
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh())
            for query in ({"kind":"measure","evidence_ref":"evidence-missing"},{"kind":"grow","seed":"evidence-missing"},
                          {"kind":"combine","selections":["all","evidence-missing"]},{"kind":"discrepancies","scope":"evidence-missing"}):
                with self.subTest(query=query):
                    _,refused,_=calls.call("inspect",contextAsset=opened["payload"]["context"],revisionAsset=opened["payload"]["revision"],queryAsset=query,evidenceAsset=[])
                    problem,=refused["diagnostics"];self.assertEqual((refused["status"],problem["code"]),("error","UNKNOWN_EVIDENCE"))
                    self.assertIn('This task has no evidence "evidence-missing"',problem["message"]);self.assertIn("lad_mesh_inspect",problem["message"])

    def reconstruction(self,calls,faces,shape,directory):
        """The assets of a query on a mesh and a CAD revision of it."""
        _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},
                              sourceAsset={"vertices":np.reshape(faces,(-1,3)).tolist(),"triangles":np.arange(3*len(faces)).reshape(-1,3).tolist()})
        path=Path(directory)/"cad.brep";shape.exportBrep(str(path));brep=path.read_bytes()
        revision={**opened["payload"]["revision"],"id":"r1","body_ids":["body-main"],"geometry_hash":hashlib.sha256(brep).hexdigest()}
        return {"contextAsset":opened["payload"]["context"],"revisionAsset":revision,"brepAsset":brep}

    def test_discrepancies_of_a_region_are_measured_there_however_it_is_named(self):
        import cadquery as cq
        faces,count=dimpled_plate();self.assertEqual(count,695)
        turn=np.array([[2,-1,2],[2,2,-1],[-1,2,2]])/3;shift=np.array([310.5,-95.25,40])
        location=cq.Location(cq.Plane(origin=tuple(shift),xDir=tuple(turn[:,0]),normal=tuple(turn[:,2])))
        plate=cq.Workplane().box(100,60,10,centered=False).val();bounds={"min":[57.9,32.9,8.9],"max":[66.1,41.1,9.9999]}
        for mesh,shape,turned in ((faces,plate,False),((faces@turn.T+shift).astype(np.float32).astype(float),plate.located(location),True)):
            with tempfile.TemporaryDirectory() as directory:
                calls=WorkerCalls(directory);assets=self.reconstruction(calls,mesh,shape,directory)
                def ask(query,*evidence):return calls.call("inspect",**assets,queryAsset=query,evidenceAsset=list(evidence))[1]
                dimple=ask({"kind":"select","triangle_ids":list(range(count))})["payload"]
                # The same dimple as one of two regions, beside the bottom of the plate.
                both=ask({"kind":"select","triangle_ids":list(range(count+2))})["payload"];self.assertEqual([len(region["triangle_ids"]) for region in both["regions"]],[count,2])
                part={"evidence_ref":both["id"],"region_ids":[both["regions"][0]["region_id"]]}
                regions=[{"scope":part},{"selection":{"evidence_ref":dimple["id"]}},{"scope":dimple["id"]},{"evidence_ref":dimple["id"]},{"scope":{"triangle_ids":list(range(count))}}]
                if not turned:regions+=[{"scope":{"bounds":bounds}},{"box":bounds},{"box":bounds,"normal":{"direction":[0,0,1],"angle":1}}]
                for region in regions:
                    with self.subTest(turned=turned,region=list(region)):
                        found=ask({"kind":"discrepancies",**region},dimple,both)["payload"]
                        # The preview takes 256 samples, and all of the dimple is more than 0.03 deep but 3% of it at the rim.
                        self.assertGreater(len(found["source_selection"]["triangle_ids"]),245);self.assertLess(max(found["source_selection"]["triangle_ids"]),count)
                        self.assertEqual(found["completeness"]["unprocessed_triangle_count"],count-256)
                samples=[]
                for scope in ({"evidence_ref":dimple["id"]},part):
                    _,compared,_=calls.call("compare",options={"scope":scope},**assets,evidenceAsset=[dimple,both]);found=compared["payload"]["source_samples"]
                    self.assertGreaterEqual(len(found),256);samples+=found
                for row in samples:
                    # The nearest CAD is the top of the plate, so the distance is the depth.
                    position=np.asarray(row["position"]);depth=10-(position-shift)@turn[:,2] if turned else 10-position[2]
                    self.assertLess(row["triangle_id"],count);self.assertAlmostEqual(row["distance"],depth,places=4)

    def test_discrepancies_of_a_clipped_region_leave_out_the_rest_of_its_triangles(self):
        import cadquery as cq
        # The CAD misses the top 2 mm where x > 5. The two triangles on top reach over both halves.
        box=box_mesh();faces=np.asarray(box["vertices"],float)[box["triangles"]]*[5,10/3,2.5]
        step=cq.Workplane().box(10,10,10,centered=False).cut(cq.Workplane().box(5,10,2,centered=False).translate((5,0,8))).val()
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory);assets=self.reconstruction(calls,faces,step,directory)
            def ask(low,high):return calls.call("inspect",**assets,queryAsset={"kind":"discrepancies","box":{"min":[low,1,9.5],"max":[high,9,10.5],"mode":"clip"}})[1]
            self.assertFalse(ask(1,4.9)["payload"]["selection"]["source_members"])
            missing=ask(7.5,9)["payload"]
            self.assertEqual(missing["source_selection"]["triangle_ids"],[2,3]);self.assertAlmostEqual(missing["measurements"]["area"],1.5*8)
            nothing=ask(20,30);self.assertEqual((nothing["status"],nothing["diagnostics"][0]["code"]),("ok","EMPTY_SELECTION"))

    def test_refused_edits_say_what_is_wrong(self):
        # The code and message are all that reaches the agent.
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh())
            context=opened["payload"]["context"];revision=opened["payload"]["revision"]
            for tool,code,message in [
                    ({"fit_candidate":"fit-unknown"},"STALE_DEPENDENCY","operation 0: create: tool.fit_candidate must be the id of a candidate that lad_mesh_fit returned for this reference"),
                    ({"family":"sphere","geometry":{"center":[0,0,0]}},"INVALID_EDIT","operation 0: create: tool.geometry.radius is missing; it must be a positive number")]:
                _,record,_=calls.call("try_edit",contextAsset=context,revisionAsset=revision,fitsAsset=[],editAsset={"kind":"body","operation":"create","tool":tool})
                self.assertEqual(record["status"],"error")
                self.assertEqual([(item["code"],item["message"]) for item in record["diagnostics"]],[(code,message)])
            # The lines are those of the program that the agent wrote.
            start=b'"""A plate.\x0c"""\nimport cadquery as cq\n'
            for program,message in ((start+b"result = cq.Workplane().box(1, 1, size)\n","Python design at line 3: NameError: name 'size' is not defined"),
                                    (start,"Python design: NameError: name 'result' is not defined")):
                _,record,_=calls.call("try_edit",contextAsset=context,revisionAsset=revision,editAsset={"kind":"body","operation":"program_replace"},programAsset=program)
                self.assertEqual([(item["code"],item["message"]) for item in record["diagnostics"]],[("INVALID_BODY",message)])
                self.assertNotIn("program_lines",record["payload"])

    def test_reference_geometry_travels_once_as_binary_arrays(self):
        import struct
        mesh=box_mesh()
        stl=bytearray(80)+struct.pack("<I",len(mesh["triangles"]))
        for triangle in mesh["triangles"]:
            stl+=struct.pack("<12fH",0,0,0,*[value for index in triangle for value in mesh["vertices"][index]],0)
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            _,opened,folder=calls.call("open_reference",options={"units":"cm","max_deviation":.01},sourceAsset=bytes(stl))
            self.assertEqual(opened["status"],"ok",opened)
            context=opened["payload"]["context"]
            for key in ("vertices","triangles","original_vertices"):self.assertNotIn(key,context)
            self.assertEqual(context["geometry"]["triangle_count"],12)
            self.assertEqual(context["geometry"]["vertex_count"],36,"Binary STL facets keep their own corners")
            with np.load(folder/"mesh-reference.npz",allow_pickle=False) as arrays:
                self.assertEqual(set(arrays.files),{"vertices","triangles","original_vertices"})
                np.testing.assert_array_equal(arrays["original_vertices"][:3],[mesh["vertices"][i] for i in mesh["triangles"][0]])
                np.testing.assert_allclose(arrays["vertices"],arrays["original_vertices"]*10)
            # Later calls read the staged binary reference, never the JSON context.
            _,inspected,_=calls.call("inspect",contextAsset=context,revisionAsset=opened["payload"]["revision"],
                                     queryAsset={"kind":"select","source_triangles":[0,1]})
            self.assertIn(inspected["status"],["ok","partial"],inspected)

    def test_edits_from_one_revision_reuse_its_base_comparison(self):
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh())
            context=opened["payload"]["context"];revision=opened["payload"]["revision"]
            edit={"kind":"construction","operation":"add","construction_id":"axis-main","tool":{"family":"axis","geometry":{"origin":[1,1.5,0],"direction":[0,0,1]}}}
            _,first,_=calls.call("try_edit",contextAsset=context,revisionAsset=revision,editAsset=edit)
            base=first["payload"]["base_comparison"]
            self.assertEqual(first["payload"]["quick_comparison"]["before_comparison_id"],base["comparison_id"])
            self.assertEqual(first["payload"]["quick_comparison"]["cache_reuse"],"base comparison computed")
            _,second,_=calls.call("try_edit",contextAsset=context,revisionAsset=revision,editAsset=edit,baseComparisonAsset=base)
            self.assertNotIn("base_comparison",second["payload"])
            self.assertEqual(second["payload"]["quick_comparison"]["before_comparison_id"],base["comparison_id"])
            self.assertEqual(second["payload"]["quick_comparison"]["cache_reuse"],"base comparison reused")
            # A report that does not match the base revision is recomputed.
            altered=dict(base,model_ref="another-revision")
            _,third,_=calls.call("try_edit",contextAsset=context,revisionAsset=revision,editAsset=edit,baseComparisonAsset=altered)
            self.assertEqual(third["payload"]["quick_comparison"]["cache_reuse"],"base comparison computed")
            coverage=base["geometry"]["mesh_to_cad"]["coverage"]
            self.assertNotIn("unprocessed_triangle_ids",coverage)
            self.assertEqual(sum(last-first+1 for first,last in coverage["unprocessed_triangle_ranges"]),coverage["unprocessed_triangle_count"])

    def test_a_failure_names_its_operation_and_body_and_the_line_of_the_program_that_the_agent_has(self):
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh())
            context=opened["payload"]["context"];empty=(opened["payload"]["revision"],{})
            def attempt(state,edit,program=None):
                metadata,record,folder=calls.call("try_edit",contextAsset=context,revisionAsset=state[0],editAsset=edit,**state[1],**({"programAsset":program} if program else {}))
                self.assertEqual(metadata["diagnostics"],record["diagnostics"])
                self.assertNotIn(directory,json.dumps(record["diagnostics"]))
                made={key:value for key,value in (record["payload"] or {}).items() if key not in ("quick_comparison","base_revision","commit_eligible","state")}
                return (record["diagnostics"] or [{"code":None,"message":None}])[0],({**made,"id":"r1"},{"brepAsset":(folder/"model.brep").read_bytes()} if (folder/"model.brep").exists() else {})
            def refused(state,edit,code,message,program=None):
                issue,_=attempt(state,edit,program);self.assertEqual((issue["code"],issue["message"]),(code,message))
            box=lambda *size:{"family":"box","geometry":{"size":[*size]}}
            create={"kind":"body","operation":"create","tool":box(2,3,4)}
            hole={"kind":"body","operation":"cut","target_body":"body-main","feature_id":"hole","tool":{"family":"cylinder","geometry":{"origin":[1,1,0],"axis":[0,0,1],"radius":{"parameter":"bore","value":.5}},"extent":{"mode":"through_all"}}}
            one="operation must produce one closed physical solid; automatic split rebinding is unavailable"
            # The steps of this edit have no line in a program that the agent has.
            refused(empty,{"operation":"group","edits":[create,hole,{**create,"operation":"cut","target_body":"body-main"}]},"INVALID_BODY",f"Python design: ValueError: operation 2: cut body-main: [INVALID_BODY] body-main: {one}")
            _,drilled=attempt(empty,{"operation":"group","edits":[create,hole]})
            update=lambda **values:{"kind":"body","operation":"update_parameters","values":values}
            step="    raise ValueError('operation 1: cut body-main (hole)'";line=1+next(index for index,text in enumerate(drilled[0]["script"].split("\n")) if text.startswith(step))
            refused(drilled,update(bore=9),"INVALID_BODY",f"Python design at line {line} of the revision's program: ValueError: operation 1: cut body-main (hole): [INVALID_BODY] body-main: {one}")
            # The lines of a new program are those of the file, and later those of the revision's program.
            replace={"kind":"body","operation":"program_replace"}
            own=b'"""A plate."""\n_lad_recon_parameters = {"width": 2}\nwidth = _lad_recon_parameters["width"]\nif width > 5:\n    raise ValueError("too wide")\nresult = cq.Workplane().box(width, 3, 4)\n'
            refused(empty,replace,"INVALID_BODY","Python design at line 5: ValueError: too wide",own.replace(b": 2}",b": 6}"))
            _,authored=attempt(empty,replace,own)
            line=1+authored[0]["script"].split("\n").index('    raise ValueError("too wide")');self.assertGreater(line,5)
            refused(authored,update(width=6),"INVALID_BODY",f"Python design at line {line} of the revision's program: ValueError: too wide")
            refused(empty,replace,"INVALID_PROGRAM","programPath: line 6 uses importStep, but a reconstruction program must construct its geometry directly and replay without generated geometry or external files",
                    own.replace(b"cq.Workplane().box(width, 3, 4)",b"cq.importers.importStep('part.step')"))
            refused(empty,replace,"INVALID_PROGRAM","programPath: line 3 is not UTF-8 text",own.replace(b"width = ",b"# gr\xf6\xdfe\nwidth = ",1))
            two={**replace,"body_ids":["plate","pin"],"body_bindings":{"plate":"result","pin":"width"}}
            refused(empty,two,"INVALID_BODY","Python design: ValueError: [INVALID_BODY] pin: expected a CadQuery/OCP shape",own)

    def test_a_requirement_that_is_not_mandatory_is_reported_and_decides_nothing(self):
        # The part is one body of 24 mm3, so the first two fail.
        two={"id":"two","kind":"body_count","count":2};heavy={"id":"heavy","kind":"volume","minimum":30};one={"id":"one","kind":"body_count","count":1}
        optional=lambda record:{**record,"mandatory":False}
        create={"kind":"body","operation":"create","tool":{"family":"box","geometry":{"size":[2,3,4]}}}
        interpretation={"reference_interpretation":{"material":"oriented_closed_boundary","nesting":"single_component"}}
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            def outcome(policy,edit):
                _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh(),policyAsset={**interpretation,**policy})
                context=opened["payload"]["context"]
                _,record,folder=calls.call("try_edit",contextAsset=context,revisionAsset=opened["payload"]["revision"],editAsset={**create,**edit})
                preview=record["payload"];checks=[(item["id"],item["status"]) for key in ("active_invariant_checks","constraint_checks","completion_progress") for item in preview[key]]
                revision={**{key:value for key,value in preview.items() if key not in ("quick_comparison","base_revision","commit_eligible","state")},"id":"r1"}
                _,compared,_=calls.call("compare",options={"quality":"final"},contextAsset=context,revisionAsset=revision,brepAsset=(folder/"model.brep").read_bytes())
                return (preview["commit_eligible"],preview["state"],record["status"],compared["payload"]["acceptance"]),checks
            kept,refused=(True,"ready","ok","pass"),(False,"incomplete","partial","fail")
            failed=[("two","fail"),("heavy","fail")]
            for policy,edit,expected,checks in [
                    ({},{"active_invariants":[optional(two)],"constraints":[optional(heavy)]},kept,failed),
                    ({"active_invariants":[optional(two)]},{"constraints":[one,optional(heavy)]},kept,[("two","fail"),("one","pass"),("heavy","fail")]),
                    ({"requirement_definitions":{"two":optional(two)}},{"active_invariants":["two"]},kept,failed[:1]),
                    ({},{"active_invariants":[optional(two)],"constraints":[heavy]},refused,failed),
                    ({},{"active_invariants":[{**two,"mandatory":True}],"constraints":[optional(heavy)]},refused,failed),
                    ({"active_invariants":[two]},{},refused,failed[:1])]:
                with self.subTest(policy=policy,edit=edit):self.assertEqual(outcome(policy,edit),(expected,checks))

    def test_a_record_of_another_revision_is_named_with_the_operation_that_uses_it(self):
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh())
            context=opened["payload"]["context"];revision=opened["payload"]["revision"]
            box={"kind":"body","operation":"create","tool":{"family":"box","geometry":{"size":[2,3,4]}}}
            cut={"kind":"body","operation":"cut","target_body":"body-main","tool":{"fit_candidate":"fit-2","extent":{"mode":"through_all"}}}
            fit=lambda name,made_from:{"id":name,"based_on_revision":made_from,"members":[{"id":"wall","family":"cylinder","geometry":{"origin":[1,1,0],"axis":[0,0,1],"radius":.5}}]}
            fits=[fit("fit-1",None),fit("fit-2","revision-old")];advice=" was made from the CAD of another revision. Inspect this revision instead, and fit what that returns"
            group={"operation":"group","edits":[box,{**cut,"tool":{**cut["tool"],"fit_candidate":"fit-1"}},cut]}
            _,record,_=calls.call("try_edit",contextAsset=context,revisionAsset=revision,fitsAsset=fits,editAsset=group)
            self.assertEqual([(item["code"],item["message"]) for item in record["diagnostics"]],[("STALE_DEPENDENCY","operation 2: cut: fit-2"+advice)])
            evidence=[{"id":"evidence-1"},{"id":"evidence-2","cad_revision":"revision-old"}]
            _,record,_=calls.call("fit",contextAsset=context,revisionAsset=revision,evidenceAsset=evidence)
            self.assertEqual([(item["code"],item["message"]) for item in record["diagnostics"]],[("STALE_DEPENDENCY","evidence-2"+advice)])

    def test_an_error_without_words_of_its_own_is_never_empty(self):
        import mesh_tools
        from OCP.Standard import Standard_Failure
        for error,message in ((StopIteration(),"LAD could not finish this step: StopIteration"),(KeyError("axis"),"LAD could not finish this step: KeyError: 'axis'"),
                              (Standard_Failure(),"LAD could not finish this step: Standard_Failure"),(ValueError(),"LAD could not finish this step: ValueError"),
                              (ValueError("The mesh is open"),"The mesh is open")):
            with self.subTest(message),tempfile.TemporaryDirectory() as directory,mock.patch.object(mesh_tools,"execute",side_effect=error):
                metadata,record,_=WorkerCalls(directory).call("compare")
                self.assertEqual([record["status"],*[(item["code"],item["message"]) for item in record["diagnostics"]]],["error",("INVALID_REQUEST",message)])
                self.assertEqual(metadata,record)

    def test_authored_program_replacement_commits_and_supports_later_edits(self):
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            policy={"reference_interpretation":{"material":"oriented_closed_boundary","nesting":"single_component"}}
            _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh(),policyAsset=policy)
            context=opened["payload"]["context"];empty=opened["payload"]["revision"]
            replace={"kind":"body","operation":"program_replace"}
            def attempt(revision,edit,program=None,brep=None):
                assets={"programAsset":program} if program else {}
                if brep:assets["brepAsset"]=brep
                metadata,record,folder=calls.call("try_edit",contextAsset=context,revisionAsset=revision,editAsset=edit,**assets)
                self.assertNotIn("import cadquery",json.dumps(metadata),"Tool text never carries program source")
                return record["payload"],(folder/"model.brep").read_bytes()
            def commit(preview,identity):
                self.assertTrue(preview["commit_eligible"],preview["representation_checks"])
                return {**{key:value for key,value in preview.items() if key not in ("quick_comparison","base_revision","commit_eligible","state")},"id":identity}
            def accepted(revision,brep):
                _,compared,_=calls.call("compare",options={"quality":"final"},contextAsset=context,revisionAsset=revision,brepAsset=brep)
                return compared["payload"]["acceptance"]
            half=b"import cadquery as cq\nresult = cq.Workplane('XY').rect(2, 3, centered=False).extrude(2)\n"
            preview,brep=attempt(empty,replace,half)
            first=commit(preview,"r1")
            self.assertEqual(first["authored_program"],half.decode())
            self.assertEqual(accepted(first,brep),"fail")
            # A typed edit keeps judging the authored part of the program.
            preview,taller=attempt(first,{"kind":"body","operation":"fuse","target_body":"body-main",
                "tool":{"family":"box","geometry":{"origin":[0,0,2],"size":[2,3,{"parameter":"top","value":2}]}}},brep=brep)
            second=commit(preview,"r2")
            self.assertEqual(second["representation"]["method"],"authored_program")
            self.assertEqual(second["authored_program"],half.decode())
            preview,_=attempt(second,{"kind":"body","operation":"update_parameters","values":{"top":1}},brep=taller)
            self.assertTrue(preview["commit_eligible"],preview["representation_checks"])
            # So does a complete replacement, which discards the earlier source
            # and may use all of CadQuery and OCP.
            preview,whole=attempt(second,replace,b"""import cadquery as cq
from OCP.BRepPrimAPI import BRepPrimAPI_MakeBox
lower = cq.Shape.cast(BRepPrimAPI_MakeBox(2., 3., 1.).Shape())
upper = cq.Solid.extrudeLinear(cq.Wire.makePolygon([(0, 0, 1), (2, 0, 1), (2, 3, 1), (0, 3, 1)], close=True), [], cq.Vector(0, 0, 3))
result = cq.Assembly().add(cq.Workplane().add(lower).union(cq.Workplane().add(upper)))
""",taller)
            third=commit(preview,"r3")
            self.assertEqual(accepted(third,whole),"pass")
            faces=("import cadquery as cq\nv = %r\nresult = cq.Workplane('XY').box(2, 3, 4, centered=False)\n"%box_mesh()["vertices"]
                   +"result = cq.Solid.makeSolid(cq.Shell.makeShell([cq.Face.makeFromWires(cq.Wire.makePolygon([cq.Vector(*v[i]) for i in t], close=True)) for t in %r]))\n"%box_mesh()["triangles"]).encode()
            for wrapped in (faces,faces.replace(b"cq.Wire.makePolygon([cq.Vector(*v[i]) for i in t], close=True)",b"_lad_recon_wire({'points': [v[i] for i in t]}, cq.Plane.XY())")):
                preview,facets=attempt(third,replace,wrapped,whole)
                self.assertEqual(preview["representation_checks"][0]["status"],"inconclusive")
                self.assertFalse(preview["commit_eligible"])
                self.assertEqual(accepted({**preview,"id":"p4"},facets),"inconclusive")

    def test_an_edited_copy_of_a_generated_program_commits_and_supports_later_edits(self):
        policy={"reference_interpretation":{"material":"oriented_closed_boundary","nesting":"single_component"}}
        replace={"kind":"body","operation":"program_replace"}
        with tempfile.TemporaryDirectory() as directory:
            def task(name):
                """Every edit is committed. A new task knows nothing of an earlier one."""
                (Path(directory)/name).mkdir();calls=WorkerCalls(Path(directory)/name)
                _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh(),policyAsset=policy)
                context,state=opened["payload"]["context"],{"revision":opened["payload"]["revision"],"assets":{}}
                def commit(edit,program=None):
                    _,record,folder=calls.call("try_edit",contextAsset=context,revisionAsset=state["revision"],editAsset=edit,**state["assets"],**({"programAsset":program.encode()} if program else {}))
                    preview=record["payload"];self.assertTrue(preview["commit_eligible"],(record["diagnostics"],preview.get("representation_checks")))
                    state["revision"]={**{key:value for key,value in preview.items() if key not in ("quick_comparison","base_revision","commit_eligible","state")},"id":f"r{calls.index}"}
                    state["assets"]={"brepAsset":(folder/"model.brep").read_bytes()}
                    return preview["script"]
                def accepted():
                    _,compared,_=calls.call("compare",options={"quality":"final"},contextAsset=context,revisionAsset=state["revision"],**state["assets"])
                    return compared["payload"]["acceptance"]
                return commit,accepted
            commit,accepted=task("first")
            program=commit({"kind":"body","operation":"create","tool":{"family":"box","geometry":{"size":[2,{"parameter":"depth","value":1},{"parameter":"height","value":2}]}}})
            program=commit(replace,program.replace("'depth': 1.0","'depth': 3"))
            self.assertEqual(accepted(),"fail")
            program=commit({"kind":"body","operation":"update_parameters","values":{"height":1}})
            program=commit({"kind":"body","operation":"fuse","target_body":"body-main","tool":{"family":"box","geometry":{"origin":[0,0,1],"size":[2,{"parameter":"depth"},{"parameter":"rest","value":3}]}}})
            self.assertEqual(accepted(),"pass")
            commit,accepted=task("second")
            program=commit(replace,program.replace("'rest': 3.0","'rest': 1"));self.assertEqual(accepted(),"fail")
            program=commit({"kind":"body","operation":"update_parameters","values":{"rest":3}});self.assertEqual(accepted(),"pass")
            commit(replace,program);self.assertEqual(accepted(),"pass")

    def test_a_mesh_drawn_on_a_part_does_not_change_whether_it_fits_its_bounds(self):
        ball=b"import cadquery as cq\nresult = cq.Workplane().sphere(20)\n"
        policy={"active_invariants":[{"id":"envelope","kind":"bounds","minimum":[-20]*3,"maximum":[20]*3}]}
        for name,program in {"drawn by the preview":ball,"drawn by the program":ball+b"result.val().mesh(3, 1)\n"}.items():
            with self.subTest(mesh=name),tempfile.TemporaryDirectory() as directory:
                calls=WorkerCalls(directory)
                _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh(),policyAsset=policy)
                _,tried,_=calls.call("try_edit",contextAsset=opened["payload"]["context"],revisionAsset=opened["payload"]["revision"],
                                     editAsset={"kind":"body","operation":"program_replace"},programAsset=program)
                checks=tried["payload"]["active_invariant_checks"]+tried["payload"]["quick_comparison"]["after"]["feature_checks"]["active_invariants"]
                self.assertEqual([check["status"] for check in checks],["pass","pass"],checks)

    def test_a_design_of_many_flat_faces_is_committed_through_typed_edits(self):
        """Three prisms with 16 sides leave 42 faces, which look like the facets of a ball."""
        outline=[[5*math.cos(math.pi*(i+.5)/8),5*math.sin(math.pi*(i+.5)/8)] for i in range(16)]
        frames=([0,0,1],[1,0,0]),([1,0,0],[0,1,0]),([0,1,0],[0,0,1])
        program="import cadquery as cq\nresult = None\nfor normal, x in %r:\n    plane = cq.Plane([-6*v for v in normal], x, normal)\n    prism = cq.Workplane(plane).polyline(%r).close().extrude(12)\n    result = result.intersect(prism) if result else prism\n"%(frames,outline)
        built={};exec(program,built);points,triangles=built["result"].val().copy(mesh=False).tessellate(.1,.5)
        mesh={"vertices":[point.toTuple() for point in points],"triangles":[list(row) for row in triangles]}
        typed={"operation":"group","edits":[{"kind":"body","operation":"intersect" if index else "create","target_body":"body-main",
            "tool":{"family":"extrusion","extent":{"mode":"depth","depth":12},"geometry":{"origin":[-6*v for v in normal],"normal":normal,"x_direction":x,
            "loops":[{"points":outline,"closed":True}]}}} for index,(normal,x) in enumerate(frames)]}
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=mesh,
                                  policyAsset={"reference_interpretation":{"material":"oriented_closed_boundary","nesting":"single_component"}})
            context,empty=opened["payload"]["context"],opened["payload"]["revision"]
            _,record,_=calls.call("try_edit",contextAsset=context,revisionAsset=empty,editAsset={"kind":"body","operation":"program_replace"},programAsset=program.encode())
            self.assertFalse(record["payload"]["commit_eligible"])
            self.assertIn("build it with typed edits",record["payload"]["representation_checks"][0]["reason"])
            _,record,folder=calls.call("try_edit",contextAsset=context,revisionAsset=empty,editAsset=typed);preview=record["payload"]
            self.assertTrue(preview["commit_eligible"],preview["representation_checks"])
            revision={**{key:value for key,value in preview.items() if key not in ("quick_comparison","base_revision","commit_eligible","state")},"id":"r1"}
            _,compared,_=calls.call("compare",options={"quality":"final"},contextAsset=context,revisionAsset=revision,brepAsset=(folder/"model.brep").read_bytes())
            self.assertEqual(compared["payload"]["acceptance"],"pass",compared["payload"]["representation_checks"])

    def test_an_edit_whose_edges_miss_their_faces_is_not_eligible(self):
        program=b"""from OCP.BRep import BRep_Builder, BRep_Tool
from OCP.gp import gp_Vec2d
result = cq.Workplane('XY').box(2, 3, 4, centered=False).val()
face = result.Faces()[0]
edge = face.Edges()[0]
trim = BRep_Tool.CurveOnSurface_s(edge.wrapped, face.wrapped, 0., 0.)
BRep_Builder().UpdateEdge(edge.wrapped, trim.Translated(gp_Vec2d(.5, 0)), face.wrapped, .6)
for vertex in edge.Vertices(): BRep_Builder().UpdateVertex(vertex.wrapped, .6)
"""
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh())
            _,record,_=calls.call("try_edit",contextAsset=opened["payload"]["context"],revisionAsset=opened["payload"]["revision"],
                                  editAsset={"kind":"body","operation":"program_replace"},programAsset=program)
            self.assertEqual(record["payload"]["state"],"failed")
            self.assertFalse(record["payload"]["commit_eligible"])
            self.assertIn("The boundary of solid[0] is broken",json.dumps(record["diagnostics"]))

    def accepted_part(self,calls,program):
        """The assets for exporting an accepted reconstruction of a program's own mesh."""
        import cadquery as cq
        scope={"cq":cq};exec(program,scope)
        vertices,triangles=scope["result"].val().copy(mesh=False).tessellate(.03,.3)
        policy={"reference_interpretation":{"material":"oriented_closed_boundary","nesting":"single_component"}}
        _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.3},policyAsset=policy,
                              sourceAsset={"vertices":[point.toTuple() for point in vertices],"triangles":[list(triangle) for triangle in triangles]})
        context=opened["payload"]["context"]
        _,edited,folder=calls.call("try_edit",contextAsset=context,revisionAsset=opened["payload"]["revision"],
                                   editAsset={"kind":"body","operation":"program_replace"},programAsset=("import cadquery as cq\n"+program).encode())
        revision={**{key:value for key,value in edited["payload"].items() if key not in ("quick_comparison","base_revision","commit_eligible","state")},"id":"r1"}
        assets={"contextAsset":context,"revisionAsset":revision,"brepAsset":(folder/"model.brep").read_bytes()}
        _,compared,_=calls.call("compare",options={"quality":"final"},**assets)
        self.assertEqual(compared["payload"]["acceptance"],"pass",compared["payload"]["geometry"].get("verification_issues"))
        return {**assets,"comparisonAsset":compared["payload"]}

    def test_accepted_parts_that_are_not_boxes_export_a_checked_step(self):
        import cadquery as cq
        turned=".rotate((0,0,0),(1,2,3),37)\n"
        for name,program in {"filleted":"result = cq.Workplane().box(8,6,4).edges('|Z').fillet(1)\n",
                             "turned and filleted":"result = cq.Workplane().box(8,6,4).edges('|Z').fillet(1)"+turned,
                             "slanted":"result = cq.Workplane().polyline([(0,0),(8.3,.7),(7.1,4.9),(-1.3,3.7)]).close().extrude(3)\n",
                             # STEP reads the round mouth of a cross bore back as a periodic curve.
                             "cross bore":"result = cq.Workplane().circle(3).extrude(6).cut(cq.Workplane('XZ',origin=(0,0,3)).circle(1).extrude(20,both=True))\n",
                             "cut cone":"result = cq.Workplane(cq.Solid.makeCone(3,1.5,4)).cut(cq.Workplane().box(10,10,2).translate((0,0,4)).rotate((0,0,0),(1,0,0),12))\n"}.items():
            with self.subTest(part=name),tempfile.TemporaryDirectory() as directory:
                calls=WorkerCalls(directory)
                assets=self.accepted_part(calls,program)
                metadata,exported,folder=calls.call("export_step",**assets)
                self.assertEqual(exported["status"],"ok",exported["diagnostics"])
                self.assertTrue(metadata["step_available"])
                self.assertEqual(exported["payload"]["step_sha256"],hashlib.sha256((folder/"export.step").read_bytes()).hexdigest())
                scope={"cq":cq};exec(program,scope)
                self.assertAlmostEqual(cq.importers.importStep(str(folder/"export.step")).val().Volume(),scope["result"].val().Volume(),places=4)

    def test_a_refused_export_keeps_no_file_and_says_why(self):
        import cadquery as cq
        import mesh_bounds
        import worker
        def another_part(shape,path,cadquery,stats,colors=None,names=None):
            worker.write_step([cq.Solid.makeBox(2,3,4.4)],path,cadquery)
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            assets=self.accepted_part(calls,"result = cq.Workplane().box(2,3,4,centered=False)\n")
            for code,patch,reason in (
                    ("STEP_READBACK_DIFFERS",mock.patch.object(worker,"write_verified_step",another_part),"about 0.4 mm from the result"),
                    ("STEP_READBACK_INCONCLUSIVE",mock.patch.object(mesh_bounds,"_Face",side_effect=mesh_bounds._Unsupported("This surface has no bound")),"This surface has no bound")):
                with self.subTest(code=code),patch:
                    metadata,refused,folder=calls.call("export_step",**assets)
                    self.assertEqual(refused["status"],"partial")
                    self.assertFalse(refused["payload"]["exported"])
                    self.assertFalse(metadata["step_available"])
                    self.assertEqual(list(folder.glob("*.step")),[])
                    diagnostic,=metadata["diagnostics"]
                    self.assertEqual(diagnostic["code"],code)
                    self.assertIn(reason,diagnostic["message"])
                    self.assertTrue(diagnostic["suggested_actions"])

    def test_script_worker_runs_mesh_tools_without_loading_itself_again(self):
        # Run as a script, the worker module is __main__. A mesh edit must use
        # that module's CAD pipeline rather than import worker.py again as a
        # second copy with its own module-level state.
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03},sourceAsset=box_mesh())
            self.assertEqual(opened["status"],"ok",opened)
            context=opened["payload"]["context"]
            folder=Path(directory)/"script";folder.mkdir()
            request={"operation":"mesh_try_edit","options":{},"referenceAsset":"reference.npz"}
            for key,value in {"contextAsset":context,"revisionAsset":opened["payload"]["revision"],
                              "editAsset":{"kind":"body","operation":"create","body_id":"body-main",
                                           "tool":{"family":"box","geometry":{"origin":[0,0,0],"size":[2,3,4]}}}}.items():
                (folder/(key+".json")).write_text(json.dumps(value));request[key]=key+".json"
            (folder/"reference.npz").write_bytes(calls.references[context["id"]].read_bytes())
            (folder/"request.json").write_text(json.dumps(request))
            # -X importtime reports every module the process imports by name.
            process=subprocess.run([sys.executable,"-X","importtime",str(Path(__file__).resolve().parents[1]/"worker.py"),
                                    "--request",str(folder/"request.json"),"--output",str(folder),"--threads","1","--defer-step"],
                                   capture_output=True,text=True,timeout=300)
            self.assertEqual(process.returncode,0,process.stderr[-4000:])
            imported={line.rsplit("|",1)[1].strip() for line in process.stderr.splitlines() if line.startswith("import time:")}
            self.assertTrue("mesh_tools" in imported,"The request did not reach the mesh tools")
            self.assertFalse("worker" in imported,"Mesh tools imported a second copy of worker.py")
            result=json.loads((folder/"mesh-result.json").read_text())
            self.assertTrue(result["native_preview"],result)

    def test_a_native_call_that_outlasts_the_deadline_still_leaves_a_report(self):
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03,},sourceAsset=box_mesh())
            context=opened["payload"]["context"]
            _,edited,folder=calls.call("try_edit",contextAsset=context,revisionAsset=opened["payload"]["revision"],
                                       editAsset={"kind":"body","operation":"create","body_id":"body-main","tool":{"family":"box","geometry":{"origin":[0,0,0],"size":[2,3,4]}}})
            revision=edited["payload"];(folder/"stored.brep").write_bytes((folder/"model.brep").read_bytes())
            accepted={"acceptance":"pass","geometry_hash":revision["geometry_hash"],"source_hash":context["source_hash"]}
            staged={"contextAsset":context,"revisionAsset":revision,"comparisonAsset":accepted}
            for key,value in staged.items():(folder/(key+".json")).write_text(json.dumps(value))
            (folder/"reference.npz").write_bytes(calls.references[context["id"]].read_bytes())
            # Like the CAD kernel, a call through PyDLL keeps the interpreter
            # to itself, so nothing written in Python could end it.
            program="""
import ctypes, json, sys, time
from pathlib import Path
sys.path.insert(0, sys.argv[1])
# Loaded before the deadline is set, the libraries' seconds of loading do not
# count against the little time the operation gets.
import cadquery, mesh_compare, mesh_edits, mesh_fit, mesh_inspect, mesh_tools, worker
place, function = sys.argv[4].split(".")
def never_returns(*arguments, **options):
    ctypes.PyDLL(None).sleep(600)
setattr({"mesh_compare": mesh_compare, "worker": worker}[place], function, never_returns)
request = json.loads(Path(sys.argv[2]).read_text())
request["deadline"] = time.monotonic() + mesh_tools.LAST_SECONDS + 4
Path(sys.argv[2]).write_text(json.dumps(request))
worker.run(Path(sys.argv[2]), Path(sys.argv[3]), 1, defer_step=True)
sys.exit(7)
"""
            def interrupted(operation,options,call):
                output=Path(tempfile.mkdtemp(dir=directory));request=folder/"request.json"
                request.write_text(json.dumps({"operation":operation,"options":options,"referenceAsset":"reference.npz","brepAsset":"stored.brep",**{key:key+".json" for key in staged}}))
                began=time.monotonic()
                process=subprocess.run([sys.executable,"-c",program,str(Path(__file__).resolve().parents[1]),str(request),str(output),call],capture_output=True,text=True,timeout=300)
                self.assertEqual(process.returncode,0,process.stderr[-4000:])
                self.assertLess(time.monotonic()-began,120)
                self.assertFalse(list(output.glob("*.new")))
                return json.loads((output/"mesh-record.json").read_text()),json.loads((output/"mesh-result.json").read_text())
            record,metadata=interrupted("mesh_compare",{"quality":"final"},"mesh_compare.audit_body")
            self.assertEqual(record["payload"]["acceptance"],"inconclusive")
            self.assertEqual(record["payload"]["geometry"]["verification_issues"][0]["code"],"TIME_LIMIT")
            self.assertEqual(metadata["payload"]["comparison_id"],record["payload"]["comparison_id"])
            self.assertIn({"kind":"native_self_interference","status":"inconclusive","reason":"Time ran out before this check finished"},record["payload"]["validity_checks"])
            record,metadata=interrupted("mesh_export_step",{},"mesh_compare.audit_body")
            self.assertEqual((record["status"],record["payload"]["exported"],metadata["step_available"]),("partial",False,False))
            self.assertEqual(record["payload"]["readback_comparison"]["acceptance"],"inconclusive")
            for operation,call in (("mesh_export_step","worker.write_verified_step"),("mesh_compare","mesh_compare._cad_samples")):
                record,metadata=interrupted(operation,{},call)
                self.assertEqual((record["status"],record["payload"],metadata["step_available"]),("error",None,False))
                self.assertEqual(record["diagnostics"][0]["code"],"TIME_LIMIT")
                self.assertIn("nothing from it was kept",record["diagnostics"][0]["message"])

    def test_deadlines_come_from_the_clock_of_the_app(self):
        # It stands still while the Mac sleeps, when nothing can be computed.
        before=time.clock_gettime_ns(time.CLOCK_UPTIME_RAW);now=time.monotonic_ns();after=time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)
        self.assertLessEqual(before-1000,now);self.assertLessEqual(now,after+1000)

    def test_a_finished_operation_no_longer_ends_its_process(self):
        program="""
import sys, time
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import mesh_tools
with mesh_tools._Results(Path(sys.argv[2]), time.monotonic() + mesh_tools.LAST_SECONDS + 1) as results:
    results.interim(mesh_tools.envelope({}, None))
time.sleep(2)
sys.exit(7)
"""
        with tempfile.TemporaryDirectory() as directory:
            process=subprocess.run([sys.executable,"-c",program,str(Path(__file__).resolve().parents[1]),directory],timeout=300)
            self.assertEqual(process.returncode,7)
            path=Path(directory)/"request.json"
            for deadline in ("soon",True,float("nan")):
                path.write_text(json.dumps({"operation":"mesh_compare","deadline":deadline}))
                self.assertEqual(run(path,Path(directory),1,True)["status"],"error")

    def test_invalid_input_is_structured_without_delivered_geometry(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory);path=root/"request.json"
            path.write_text(json.dumps({"operation":"mesh_open_reference","sourceAsset":"../source.stl","options":{"units":"mm","max_deviation":.1}}))
            result=run(path,root,1,True)
            self.assertEqual(result["status"],"error")
            self.assertIsNone(result["payload"])
            self.assertFalse((root/"model.brep").exists())
            (root/"file.json").write_text("{}")
            (root/"link.json").symlink_to(root/"file.json")
            with self.assertRaises(ValueError):read_asset(root,"link.json")

    def test_private_dense_stl_can_start_from_local_sphere_evidence(self):
        supplied=os.environ.get("LAD_MESH_HOLDER_STL")
        if not supplied:self.skipTest("Set LAD_MESH_HOLDER_STL for the private original-source workflow")
        source=Path(supplied);original=source.read_bytes();digest=hashlib.sha256(original).hexdigest()
        with tempfile.TemporaryDirectory() as directory:
            calls=WorkerCalls(directory)
            _,opened,_=calls.call("open_reference",options={"units":"mm","max_deviation":.03,"source_kind":"cad_tessellation"},sourceAsset=original)
            self.assertEqual(opened["status"],"ok",opened)
            context=opened["payload"]["context"];revision=opened["payload"]["revision"]
            self.assertGreater(len(context["triangles"]),12_000)
            vertices=np.asarray(context["vertices"]);triangles=np.asarray(context["triangles"])
            selected=np.flatnonzero(np.max(np.abs(np.linalg.norm(vertices[triangles],axis=2)-50),axis=1)<1e-4).tolist()
            self.assertGreater(len(selected),100)
            _,inspected,_=calls.call("inspect",contextAsset=context,revisionAsset=revision,queryAsset={"kind":"select","source_triangles":selected})
            self.assertIn(inspected["status"],["ok","partial"],inspected)
            _,fitted,_=calls.call("fit",options={"families":["sphere"]},contextAsset=context,revisionAsset=revision,evidenceAsset=[inspected["payload"]])
            self.assertTrue(fitted["payload"],fitted)
            candidate=fitted["payload"][0]
            _,preview,_=calls.call("try_edit",contextAsset=context,revisionAsset=revision,fitsAsset=[candidate],
                                 editAsset={"kind":"body","operation":"create","target_body":"outer-sphere","tool":{"fit_candidate":candidate["id"]}})
            self.assertIsNotNone(preview["payload"],preview)
            self.assertTrue(preview["payload"]["commit_eligible"],preview)
            self.assertEqual(preview["payload"]["quick_comparison"]["after"]["acceptance"],"not_evaluated")
        self.assertEqual(hashlib.sha256(source.read_bytes()).hexdigest(),digest)


if __name__=="__main__":unittest.main()
