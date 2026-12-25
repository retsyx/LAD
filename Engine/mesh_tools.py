"""File boundary for task-scoped iterative reconstruction.

Trusted handles and branch transactions live in the native task session. Every
worker receives immutable copies, executes in the ordinary CAD sandbox, and
returns new records. Intermediate validity is independent of final agreement.
"""
from __future__ import annotations

import ast
import copy
from fractions import Fraction
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import sys
import time
import uuid

from mesh_files import read_stl
from mesh_reference import canonical, canonical_digest, geometry_digest

VERSION = "iterative-mesh-1"
# Seconds before the app's deadline at which a final comparison stops measuring,
# and at which the process ends even inside a native call.
FINISHING_SECONDS, LAST_SECONDS = 45, 10
MAX_FILE = 512_000_000  # Match the app's geometry-file admission limit.
MAX_SOURCE_TRIANGLES = 1_000_000
# Reference coordinates travel once, as binary arrays beside the context; the
# context JSON keeps only metadata and the geometry's identity.
REFERENCE_ASSET = "mesh-reference.npz"
REFERENCE_ARRAYS = ("vertices", "triangles", "original_vertices")
UNIT_RATIOS = {"mm":(1,1), "cm":(10,1), "m":(1000,1), "um":(1,1000),
               "µm":(1,1000), "in":(127,5), "inch":(127,5), "ft":(1524,5)}


def identity(prefix, value):
    return prefix + "-" + canonical_digest(value)


def read_asset(directory, name, maximum=MAX_FILE):
    if not isinstance(name,str) or not name or Path(name).name != name:
        raise ValueError("A private worker asset name is required")
    path=Path(directory)/name
    info=path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 0 < info.st_size <= maximum:
        raise ValueError("Worker assets must be bounded regular private files")
    return path


def read_json(directory,name,maximum=MAX_FILE):
    return json.loads(read_asset(directory,name,maximum).read_text())


def diagnostic(code,message,**details):
    return {"code":code,"severity":"error","message":message,
            "related_entity_refs":[],"evidence_refs":[],"recoverable":True,
            "suggested_actions":[],**details}


def envelope(context,payload,status="ok",diagnostics=(),dependencies=()):
    return {"status":status,"payload":payload,"diagnostics":list(diagnostics),
            "provenance":{"context_ref":context.get("id"),"source_hash":context.get("source_hash"),
                          "dependency_revisions":list(dependencies),"parameters":{},
                          "algorithm_versions":{"toolbox":VERSION},
                          "numerical_policy":"represented binary64; estimates and conservative bounds distinguished"}}


def _json_rows(data,name,limit,row,low,high,whole=False):
    """A list of the mesh JSON as an array with three numbers in each row. `row` says what belongs there."""
    import numpy as np
    rows=data[name]
    if not isinstance(rows,list) or not 0<len(rows)<=limit:raise ValueError(f"The mesh JSON's {name} must be a list of 1 to {limit:,} {name}")
    try:
        found=np.asarray(rows,dtype=None if whole else float)
        if found.shape[1:]==(3,) and found.dtype.kind in ("iu" if whole else "f") and ((found>=low)&(found<=high)).all():return found
    except (TypeError,ValueError,OverflowError):pass
    def right(item):return isinstance(item,list) and len(item)==3 and all(type(value) in ((int,) if whole else (int,float)) and low<=value<=high for value in item)
    wrong=next((index for index,item in enumerate(rows) if not right(item)),0)
    raise ValueError(f"The mesh JSON's {name}[{wrong}] must be {row}")


def _mesh(path,data):
    import numpy as np
    if path.suffix.lower()==".json":
        try:data=json.loads(data.decode("utf-8"))
        except json.JSONDecodeError as error:raise ValueError(f"The mesh JSON cannot be read at line {error.lineno}, column {error.colno}") from None
        except UnicodeDecodeError as error:raise ValueError(f"The mesh JSON is not UTF-8 text at byte {error.start}") from None
        if not isinstance(data,dict) or set(data)!={"vertices","triangles"}:
            raise ValueError("The mesh JSON must be an object with vertices and triangles, and nothing else")
        largest=sys.float_info.max
        vertices=_json_rows(data,"vertices",3*MAX_SOURCE_TRIANGLES,"three finite numbers [x, y, z]",-largest,largest)
        last=len(vertices)-1
        triangles=_json_rows(data,"triangles",MAX_SOURCE_TRIANGLES,f"three indices of vertices, from 0 to {last}",0,last,whole=True).astype(np.int64)
    elif path.suffix.lower()==".stl":
        vertices=read_stl(data,maximum=MAX_SOURCE_TRIANGLES).reshape(-1,3)
        triangles=np.arange(len(vertices),dtype=np.int64).reshape(-1,3)
    else:raise ValueError("Open an STL or indexed triangle JSON reference")
    return vertices,triangles


def _check_policy(policy):
    """Refuse what no later step could use. A reference keeps its policy, so this is the last time to correct it."""
    from mesh_compare import _settings,requirement_definitions
    from mesh_edits import check_requirement_record
    from mesh_fit import _fit_policy
    from mesh_inspect import _fields,_query_policy
    lists=("completion_obligations","active_invariants");shared="requirement_definitions"
    _fields(policy,"The policy",("reference_interpretation",*lists,shared,"fit_policy","query_policy","compare_policy"),"INVALID_POLICY")
    interpretation=_fields(policy.get("reference_interpretation",{}),"reference_interpretation",("material","nesting"),"INVALID_POLICY")
    for key,known in (("material",("oriented_closed_boundary","unknown")),("nesting",("single_component","explicit"))):
        optional=not interpretation or key=="nesting" and interpretation["material"]=="unknown"
        if interpretation.get(key) not in (*known,*[None]*optional):raise ValueError(f"reference_interpretation.{key} must be {' or '.join(known)}")
    records=policy.get(shared,{});named=records.items() if isinstance(records,dict) else enumerate(records) if isinstance(records,list) else [(0,None)]
    for place,record in named:
        if not isinstance(record,dict) or isinstance(records,list) and not isinstance(record.get("id"),str):raise ValueError(f"{shared} must be an object with the records by ID, or a list of records with an id")
        check_requirement_record(record,f"{shared}[{json.dumps(place)}]")
    for key in lists:
        records=policy.get(key,[])
        if not isinstance(records,list) or len(records)>256:raise ValueError(f"{key} must be a list of at most 256 requirements")
        for index,record in enumerate(records):check_requirement_record(record,f"{key}[{index}]",requirement_definitions({"policy":policy}))
    for check in (_fit_policy,_query_policy,_settings):check({"policy":policy})


def open_reference(path,*,units,max_deviation,source_kind="unknown",policy=None):
    import numpy as np
    if units not in UNIT_RATIOS:raise ValueError("Declare supported source units: mm, cm, m, um, in or ft")
    if isinstance(max_deviation,bool) or not isinstance(max_deviation,(int,float)) or not math.isfinite(max_deviation) or max_deviation<0:
        raise ValueError("Maximum deviation must be finite and nonnegative")
    if source_kind not in {"unknown","cad_tessellation","scan"}:raise ValueError("Invalid source kind")
    policy=copy.deepcopy({} if policy is None else policy);_check_policy(policy)
    data=path.read_bytes()
    vertices,triangles=_mesh(path,data)
    n,d=UNIT_RATIOS[units];factor=n/d
    normalized=vertices*factor
    if not np.isfinite(normalized).all() or np.max(np.abs(normalized))>1_000_000:
        raise ValueError("Reference exceeds the working coordinate limit")
    # Bound conversion of the original represented coordinates to working mm.
    # The final oracle adds this margin; the rounded analysis mesh is never
    # silently substituted for the exact physical unit transform.
    conversion_error=0.
    if (n,d)!=(1,1):
        factor_error=math.nextafter(float(abs(Fraction.from_float(factor)-Fraction(n,d))),math.inf)
        coordinate_errors=[]
        for axis in range(3):
            magnitude=float(np.max(np.abs(vertices[:,axis])))
            physical=float(np.max(np.abs(normalized[:,axis])))
            product_error=math.nextafter(magnitude*factor_error,math.inf)
            coordinate_errors.append(math.nextafter(product_error+math.ulp(physical),math.inf))
        squared=0.
        for error in coordinate_errors:squared=math.nextafter(squared+math.nextafter(error*error,math.inf),math.inf)
        conversion_error=math.nextafter(math.sqrt(squared),math.inf)
    exact_allowance=Fraction.from_float(float(max_deviation))*Fraction(n,d)
    allowance=float(exact_allowance)
    if not math.isfinite(allowance):raise ValueError("Deviation exceeds the working range")
    if Fraction.from_float(allowance)>exact_allowance:allowance=math.nextafter(allowance,-math.inf)
    source_hash=hashlib.sha256(data).hexdigest()
    context={"source_hash":source_hash,"units":"mm","source_units":units,
             "max_deviation":allowance,"source_max_deviation":float(max_deviation),
             "source_kind":source_kind,
             "geometry":{"vertex_count":len(normalized),"triangle_count":len(triangles),
                         "digest":geometry_digest(normalized,triangles),"original_vertices":(n,d)!=(1,1)},
             "source_transform":{"scale_ratio":[n,d],"working_frame":"original axes and origin in millimeters"},
             "conversion_arithmetic_margin":conversion_error,"policy":policy,
             "bounds":{"min":normalized.min(axis=0).tolist(),"max":normalized.max(axis=0).tolist(),
                       "diagonal":float(np.linalg.norm(normalized.max(axis=0)-normalized.min(axis=0)))},
             "algorithm_version":VERSION,"completion_obligations":policy.get("completion_obligations",[]),
             "active_invariants":policy.get("active_invariants",[])}
    for key in ("fit_policy","query_policy","compare_policy"):context[key]=policy.get(key,{})
    context["id"]=identity("context",context)
    # The returned context carries the arrays in memory; publishing moves them
    # into the binary reference asset.
    context["vertices"]=normalized;context["triangles"]=triangles
    if (n,d)!=(1,1):context["original_vertices"]=vertices
    revision={"id":identity("revision",{"context":context["id"],"empty":True}),"context_ref":context["id"],
              "source_hash":source_hash,"script":None,"body_ids":[],"constructions":{},"parameter_bindings":{},
              "constraints":[],"active_invariants":copy.deepcopy(context["active_invariants"]),
              "completion_obligations":copy.deepcopy(context["completion_obligations"]),
              "geometry_hash":None,"dependencies":[],"representation":{"status":"empty"}}
    return context,revision


def write_reference(context,output):
    """Move a context's arrays into the binary reference asset; return metadata."""
    import numpy as np
    arrays={"vertices":np.ascontiguousarray(context["vertices"],dtype=np.float64),
            "triangles":np.ascontiguousarray(context["triangles"],dtype=np.int32)}
    if "original_vertices" in context:arrays["original_vertices"]=np.ascontiguousarray(context["original_vertices"],dtype=np.float64)
    with (Path(output)/REFERENCE_ASSET).open("wb") as stream:np.savez(stream,**arrays)
    return {key:value for key,value in context.items() if key not in REFERENCE_ARRAYS}


def attach_reference(context,directory,name):
    """Load the staged binary reference into an in-memory context."""
    import numpy as np
    geometry=context.get("geometry")
    if not isinstance(geometry,dict):raise ValueError("The reference context has no geometry record")
    with np.load(read_asset(directory,name),allow_pickle=False) as arrays:
        names=set(arrays.files)
        expected={"vertices","triangles"}|({"original_vertices"} if geometry.get("original_vertices") else set())
        if names!=expected:raise ValueError("The reference geometry file is invalid")
        vertices=np.asarray(arrays["vertices"],dtype=np.float64)
        triangles=np.asarray(arrays["triangles"])
        original=np.asarray(arrays["original_vertices"],dtype=np.float64) if "original_vertices" in names else None
    if triangles.dtype.kind not in "iu":raise ValueError("The reference triangle indices are invalid")
    triangles=triangles.astype(np.int64)
    if (geometry.get("vertex_count")!=len(vertices) or geometry.get("triangle_count")!=len(triangles)
            or geometry.get("digest")!=geometry_digest(vertices,triangles)):
        raise ValueError("The reference geometry does not match its context")
    context.update(vertices=vertices,triangles=triangles)
    if original is not None:context["original_vertices"]=original
    return context


def _base_comparison(directory,spec,context,revision):
    """A stored preview comparison of the unchanged base revision, if supplied.

    Comparisons sample deterministically, so a matching report equals a fresh
    one and later edits of the same revision need not recompute it. The
    trusted session re-encodes records, so identity fields, not a hash of the
    report, establish the match.
    """
    if not spec.get("baseComparisonAsset"):return None
    base=read_json(directory,spec["baseComparisonAsset"])
    if (base.get("model_ref")!=revision["id"] or base.get("context_revision")!=context["id"]
            or base.get("source_hash")!=context["source_hash"] or base.get("geometry_hash")!=revision.get("geometry_hash")
            or base.get("quality_requested")!="preview" or base.get("scope_requested")!="all"
            or not isinstance(base.get("comparison_id"),str)):
        return None
    return base


def _target(revision,directory,spec):
    import cadquery as cq
    target=copy.deepcopy(revision)
    target["shape"]=None
    if spec.get("brepAsset"):
        path=read_asset(directory,spec["brepAsset"])
        if hashlib.sha256(path.read_bytes()).hexdigest()!=revision.get("geometry_hash"):
            raise ValueError("Native geometry does not match the immutable revision")
        target["shape"]=cq.Shape.importBrep(str(path))
    elif revision.get("body_ids"):
        raise ValueError("Native geometry is unavailable for this revision")
    target["state"]={key:copy.deepcopy(revision.get(key)) for key in ("body_ids","constraints","active_invariants","completion_obligations","constructions")}
    return target


def _self_contained(script,numbers):
    """Refuse a program that reads geometry instead of building it. `numbers` are those of its lines for the agent."""
    from mesh_edits import EditError
    found=[]
    forbidden={"imported_assets","imported_model","open","importBrep","importStep","importShape","Read_s","Read","read","read_text","read_bytes"}
    for node in ast.walk(ast.parse(script)):
        if isinstance(node,ast.Name) and node.id in forbidden:found.append((node.lineno,node.id))
        elif isinstance(node,ast.Attribute) and node.attr in forbidden|{"importers"}:found.append((node.end_lineno,node.attr))
    if found:
        line,name=min(found)
        raise EditError("INVALID_PROGRAM",f"programPath: line {numbers[line-1]} uses {name}, but a reconstruction program must construct its geometry directly and replay without generated geometry or external files")


def _dependencies(record,context,revision):
    """Refuse evidence or a fit that describes another mesh, or the CAD of another revision."""
    from mesh_edits import EditError
    if record.get("context_ref",context["id"])!=context["id"] or record.get("source_hash",context["source_hash"])!=context["source_hash"]:
        raise ValueError("Source-dependent record belongs to another context")
    def validate(value):
        if isinstance(value,list):
            for item in value:validate(item)
        elif isinstance(value,dict):
            for key,item in value.items():
                if key in {"revision_id","cad_revision","based_on_revision"} and item and item!=revision["id"]:
                    raise EditError("STALE_DEPENDENCY",f"{record.get('id','The record')} was made from the CAD of another revision. Inspect this revision instead, and fit what that returns")
                if key=="source_hash" and item!=context["source_hash"]:raise ValueError("Source dependency changed")
                if key in {"context_ref","context_revision"} and item and item!=context["id"]:raise ValueError("Context dependency changed")
                if key=="geometry_hash" and item and item!=revision.get("geometry_hash"):raise ValueError("Native geometry dependency changed")
                validate(item)
    validate(record.get("dependencies",{}))
    validate({"based_on_revision":record.get("based_on_revision"),"cad_revision":record.get("cad_revision")})


def _compact(value,depth=0):
    large={"vertices","original_vertices","triangles","triangle_ids","source_members","samples","source_samples","residuals","points","segments","loops",
           "recognition_unknown_triangle_ids","supporting_triangle_ids"}
    if isinstance(value,dict):
        return {key:({"count":len(item),"available_in":"recordPath"} if key in large and isinstance(item,(list,dict)) else _compact(item,depth+1))
                for key,item in value.items() if key not in {"script","program","authored_program","_shape","shape"}}
    if isinstance(value,list):
        result=[_compact(item,depth+1) for item in value[:24]]
        if len(value)>24:result.append({"omitted_count":len(value)-24,"available_in":"recordPath"})
        return result
    return value


def _summary(result):
    """What the agent reads at once. Of many recognized features it is only what tells them apart."""
    features=result.get("payload")
    if not isinstance(features,list) or len(features)<=16:return _compact(result)
    shown=[{"id":item["id"],"members":[{key:member[key] for key in ("id","family","geometry","observed_extent")} for member in item["members"]]} for item in features[:64]]
    listed=[*map(_compact,shown),*[{"omitted_count":len(features)-64,"available_in":"recordPath"}]*(len(features)>64)]
    return {**_compact({key:value for key,value in result.items() if key!="payload"}),"payload":listed}


def _in_known_lines(message,numbers,program):
    """A build error with the line of the program that the agent has, or without one where the line is LAD's own."""
    def known(found):
        place=int(found[1])-1;number=numbers[place] if place<len(numbers) else None
        return f" at line {number}{program}" if number else ""
    return re.sub(r"(?<=^Python design) at line (\d+)",known,message)


def _refused_export(context,verified):
    """Why a STEP file did not pass its own comparison, and what can be done."""
    checks=[*verified["validity_checks"],*verified["representation_checks"],
            *(check for key in ("completion_obligations","active_invariants","constraints")
              for check in verified["feature_checks"][key] if check.get("mandatory",True))]
    reasons=[issue["explanation"] for issue in verified["geometry"].get("verification_issues",[])]
    reasons+=[f"{check['kind']}: {check.get('reason') or check['status']}" for check in checks if check["status"]!="pass"]
    differs=verified["acceptance"]=="fail"
    code,outcome=("STEP_READBACK_DIFFERS","does not match the reference") if differs else (
        "STEP_READBACK_INCONCLUSIVE",f"could not be proven to stay within {context['max_deviation']:g} mm of the reference")
    again="may succeed while the Mac is less busy" if any("Time ran out" in reason for reason in reasons) else "gives the same result"
    actions=[f"Exporting the same revision again {again}. Its accepted comparison still holds, so the design can be delivered without this file.",
             "To export, rebuild the feature named here in another way, then commit, compare and export the new revision."]
    return diagnostic(code,f"No STEP file was kept: read back, it {outcome}. "+"; ".join(reasons),suggested_actions=actions)


def _exit_at(moment):
    """End this process successfully at a time.monotonic(); returns a way not to.

    Native calls hold the interpreter, so neither a Python thread nor a signal
    handler could do it. The system's timer calls _exit by itself.
    """
    import ctypes
    system=ctypes.CDLL(None)
    pointer,number=ctypes.c_void_p,ctypes.c_uint64
    system.dispatch_get_global_queue.restype=system.dispatch_source_create.restype=pointer
    system.dispatch_time.restype=number
    queue=pointer(system.dispatch_get_global_queue(ctypes.c_long(0),ctypes.c_ulong(0)))
    kind=pointer(ctypes.addressof(ctypes.c_char.in_dll(system,"_dispatch_source_type_timer")))
    timer=pointer(system.dispatch_source_create(kind,number(0),number(0),queue))
    start=number(system.dispatch_time(number(0),ctypes.c_int64(max(0,int((moment-time.monotonic())*1e9)))))
    system.dispatch_source_set_timer(timer,start,number(2**64-1),number(0))
    # The handler's only argument is the timer's context: null, so status 0.
    system.dispatch_source_set_event_handler_f(timer,ctypes.cast(system._exit,pointer))
    system.dispatch_resume(timer)
    return lambda:system.dispatch_source_cancel(timer)


class _Results:
    """Writes an operation's result, before the app's deadline whatever happens.

    A final comparison stops by itself at `stop`. What nothing can stop is a
    native call: the result written so far stands if one takes too long, and
    the process then ends as if it had finished.
    """

    def __init__(self,output,limit):
        if limit is not None and (isinstance(limit,bool) or not isinstance(limit,(int,float)) or not math.isfinite(limit)):raise ValueError("The deadline must be a time")
        self.output,self.limit,self.cancel=output,limit,None
        self.stop=None if limit is None else limit-FINISHING_SECONDS

    def __enter__(self):return self

    def __exit__(self,*_error):self.release()

    def release(self):
        if self.cancel:self.cancel()
        self.cancel=None

    def interim(self,result):
        """Write what stands if nothing better can be written in time."""
        if self.limit is None:return
        self.write(result)
        self.cancel=_exit_at(self.limit-LAST_SECONDS)

    def write(self,result,*,native_preview=False,program_available=False,step_available=False):
        metadata=_summary(result)
        metadata.update(native_preview=native_preview,program_available=program_available,step_available=step_available)
        # Until both files are whole, and never between the two, the process may end.
        names=("mesh-record.json","mesh-result.json")
        for name,value in zip(names,(result,metadata)):(self.output/(name+".new")).write_bytes(canonical(value))
        self.release()
        for name in names:os.replace(self.output/(name+".new"),self.output/name)
        return metadata


def execute(spec,directory,output,threads=1,*,worker):
    """Create immutable worker records; never advance the native branch tip.

    `worker` is the running worker module, which supplies the CAD build,
    validation and preview pipeline. Never import it here: run as a script it
    is __main__, and importing worker would load a second copy of its state.
    The spec's `deadline` is the time.monotonic() at which the app ends this
    process. Neither goes on while the Mac sleeps.
    """
    output=Path(output);output.mkdir(parents=True,exist_ok=True)
    with _Results(output,spec.get("deadline")) as results:
        results.interim(envelope({},None,"error",[diagnostic("TIME_LIMIT","Time ran out before this step finished, and nothing from it was kept. Ask for less in one step, such as a smaller scope, fewer features or a simpler program.")]))
        return _perform(spec,directory,output,threads,worker,results)


def _perform(spec,directory,output,threads,worker,results):
    from mesh_inspect import inspect
    from mesh_fit import fit
    from mesh_compare import compare,check_requirements,audit_body
    from mesh_edits import compile_edit,EditError
    operation=spec.get("operation")
    options=spec.get("options",{})
    if not isinstance(options,dict):raise ValueError("Tool options must be an object")
    context={};native_preview=False;script=None
    if operation=="mesh_open_reference":
        policy=read_json(directory,spec["policyAsset"]) if spec.get("policyAsset") else None
        context,revision=open_reference(read_asset(directory,spec["sourceAsset"]),policy=policy,**options)
        context=write_reference(context,output)
        result=envelope(context,{"context":context,"revision":revision})
    else:
        context=attach_reference(read_json(directory,spec["contextAsset"]),directory,spec.get("referenceAsset"))
        context["measure_shape"],context["measure_bounds"]=worker._shape_measurements,worker.exact_bounds
        revision=read_json(directory,spec["revisionAsset"]) if spec.get("revisionAsset") else {}
        if revision and (revision.get("context_ref")!=context["id"] or revision.get("source_hash")!=context["source_hash"]):
            raise ValueError("Revision belongs to another reference context")
        target=_target(revision,directory,spec) if revision else None
        def evidence_finder():
            """Finds the evidence records staged for a query or a comparison by their ID."""
            return {item["id"]:item for item in read_json(directory,spec["evidenceAsset"])}.get if spec.get("evidenceAsset") else None
        if operation=="mesh_inspect":
            query=read_json(directory,spec["queryAsset"],2_000_000)
            result=inspect(context,{**revision,"_shape":target["shape"]},query,resolve_evidence=evidence_finder(),
                           compare=lambda scope:compare(context,target,scope=scope,quality="preview"))
        elif operation=="mesh_fit":
            evidence=read_json(directory,spec["evidenceAsset"])
            for record in evidence:_dependencies(record,context,revision)
            constraints=read_json(directory,spec["constraintsAsset"]) if spec.get("constraintsAsset") else []
            result=fit(context,evidence,constraints=constraints,**options)
        elif operation=="mesh_compare":
            finished=lambda report:envelope(context,report,dependencies=[revision["id"]])
            result=finished(compare(context,target,**options,resolve_evidence=evidence_finder(),deadline=results.stop,interim=lambda report:results.interim(finished(report))))
        elif operation=="mesh_try_edit":
            edit=read_json(directory,spec["editAsset"],2_000_000)
            if spec.get("programAsset"):
                try:edit["program"]=read_asset(directory,spec["programAsset"],worker.MAX_SCRIPT_BYTES).read_text(encoding="utf-8")
                except UnicodeDecodeError as error:
                    line=error.object.count(b"\n",0,error.start)+1
                    raise EditError("INVALID_PROGRAM",f"programPath: line {line} is not UTF-8 text") from None
            fits=read_json(directory,spec["fitsAsset"]) if spec.get("fitsAsset") else []
            def resolve_fit(ref,*_args):
                record=next((item for item in fits if item["id"]==ref),None)
                if record:_dependencies(record,context,revision)
                return record
            plan=compile_edit(context,revision,edit,resolve_fit=resolve_fit)
            script,numbers=plan.get("script"),plan.pop("program_lines")
            preview={**plan,"base_revision":revision["id"],"context_ref":context["id"],"source_hash":context["source_hash"],
                     "id":"preview-"+uuid.uuid4().hex,
                     "state":"ready","commit_eligible":False,"validity_checks":{},"tolerance_changes":[],
                     "geometry_hash":revision.get("geometry_hash"),"representation":{"status":"reconstructed_brep",
                     "method":"authored_program" if plan["authored_program"] is not None else "typed_cad_construction","source_hash":context["source_hash"]}}
            preview.pop("program",None)
            if script:_self_contained(script,numbers)
            try:
                shape=target["shape"]
                stats={}
                if plan.get("requires_body_validation"):
                    definition={"title":"Reconstruction preview","summary":"Staged iterative CAD edit.","units":"mm","script":script}
                    shape=worker.build_shape(definition,threads,Path(directory),preview_stats=stats)
                    worker.validate_boundary(shape)
                    import tempfile
                    import cadquery as cq
                    with tempfile.TemporaryDirectory(prefix=".mesh-step-",dir=output) as folder:
                        worker.write_verified_step(shape,Path(folder)/"validation.step",cq,stats)
                    preview["validity_checks"]={"status":"valid","native_exact":True,"closed_positive_solids":True,"step_roundtrip":True}
                    preview["body_audit"]=audit_body(shape,face_budget=context.get("compare_policy",{}).get("native_si_face_budget",2048))
                elif shape is None:preview["validity_checks"]={"status":"not_evaluated","reason":"construction-only revision has no body"}
                else:preview["validity_checks"]=revision.get("validity_checks",{"status":"valid"})
                staged={**preview,"shape":shape,"id":"staged","state":plan.get("state",{})}
                requirements=check_requirements(context,staged,preview.get("active_invariants",[]))
                preview["active_invariant_checks"]=requirements
                preview["constraint_checks"]=check_requirements(context,staged,preview.get("constraints",[]))
                preview["completion_progress"]=check_requirements(context,staged,preview.get("completion_obligations",[]))
                # Like final acceptance, a commit does not depend on what is not mandatory.
                preview["commit_eligible"]=(all(item["status"]=="pass" for item in requirements+preview["constraint_checks"] if item["mandatory"])
                                            and preview.get("body_audit",{}).get("status","pass")=="pass")
                if shape is not None and plan.get("requires_body_validation"):
                    display=worker.make_preview(shape,preview_stats=stats)
                    worker.write_brep(shape,output/"model.brep")
                    preview["geometry_hash"]=hashlib.sha256((output/"model.brep").read_bytes()).hexdigest()
                    display.update(stepPath=str((output/"model.step").resolve()),brepPath=str((output/"model.brep").resolve()),runtime=worker.runtime_info(cq),threads=threads,buildSeconds=0)
                    worker.write_preview_result(display,output);native_preview=True
                staged={**preview,"shape":shape,"state":plan.get("state",{})}
                # The base revision's report is stored once by the session and
                # referenced by ID; edits of the same revision reuse it.
                before=_base_comparison(directory,spec,context,revision)
                reused=before is not None
                if not reused:before=compare(context,target,quality="preview");preview["base_comparison"]=before
                preview["quick_comparison"]={"before_comparison_id":before["comparison_id"],"after":compare(context,staged,quality="preview"),
                                              "paired_source_sampling":True,"cache_reuse":"base comparison reused" if reused else "base comparison computed"}
                preview["representation_checks"]=preview["quick_comparison"]["after"]["representation_checks"]
                if shape is not None:
                    preview["commit_eligible"] &= all(check.get("status")=="pass" for check in preview["representation_checks"])
                if not preview["commit_eligible"]:preview["state"]="incomplete"
                result=envelope(context,preview,"ok" if preview["commit_eligible"] else "partial",dependencies=[revision["id"]])
            except (ValueError,RuntimeError) as error:
                preview.update(state="failed",commit_eligible=False,script=None)
                result=envelope(context,preview,"partial",[diagnostic("INVALID_BODY",_in_known_lines(str(error),numbers,"" if "program" in edit else " of the revision's program"))],[revision["id"]])
                script=None
        elif operation=="mesh_export_step":
            comparison=read_json(directory,spec["comparisonAsset"])
            if comparison.get("acceptance")!="pass" or comparison.get("geometry_hash")!=revision.get("geometry_hash") or comparison.get("source_hash")!=context["source_hash"]:
                raise ValueError("Export requires a full accepted comparison for this exact revision")
            import cadquery as cq
            def finished(verified,accepted=False):
                return envelope(context,{"exported":accepted,"revision_id":revision["id"],"source_geometry_hash":revision["geometry_hash"],
                                        "readback_comparison":verified,"step_sha256":hashlib.sha256((output/"export.step").read_bytes()).hexdigest() if accepted else None},
                                "ok" if accepted else "partial",[] if accepted else [_refused_export(context,verified)])
            shape=target["shape"];stats={};worker.validate_shape(shape,preview_stats=stats)
            colors=worker.export_solid_colors(read_json(directory,spec["colorsAsset"]) if spec.get("colorsAsset") else [],len(shape.Solids()))
            names=worker.export_names(read_json(directory,spec["namesAsset"]),len(shape.Solids())) if spec.get("namesAsset") else None
            worker.write_verified_step(shape,output/"export.step",cq,stats,colors=colors,names=names)
            # Every body of the file, with the edge tolerances STEP does not keep.
            restored=worker.import_step(output/"export.step",cq,validate=False)
            worker.apply_geometry_tolerance(restored,worker._greatest_tolerance(shape)+worker.GEOMETRY_TOLERANCE_MM)
            readback={**target,"shape":restored,"id":revision["id"]+"/step-readback","geometry_hash":None}
            verified=compare(context,readback,quality="final",deadline=results.stop,interim=lambda report:results.interim(finished(report)))
            accepted=verified.get("acceptance")=="pass"
            result=finished(verified,accepted)
            if not accepted:(output/"export.step").unlink()
        else:raise ValueError("Unknown iterative mesh operation")
    if script and native_preview:(output/"mesh-program.py").write_text(script)
    return results.write(result,native_preview=native_preview,program_available=bool(script and native_preview),step_available=(output/"export.step").exists())
