# Iterative LAD mesh toolbox

The reference, evidence, fits, previews and revisions belong to this agent task.
All CAD construction remains complete editable CadQuery/OCP Python. A private
reconstruction commit does not replace the design window. Return the reviewed
complete program through LAD's normal final CAD response when appropriate.

## Start and iterate

`lad_mesh_open_reference(path, units, maxDeviation, sourceKind="unknown", policyPath?)`
opens an STL or `{vertices:[[x,y,z],...], triangles:[[i,j,k],...]}` JSON file in
the workspace. It returns `contextID`, empty `revisionID` and `branchID`.
Source units are explicit (`mm`, `cm`, `m`, `um`, `in`, `ft`). The returned
context declares working coordinates in **millimeters**, with the original axes
and origin. All subsequent queries, fits, edit dimensions and residuals use mm.
Original bytes, triangle order, coordinates and unit provenance are preserved.
Final bounds include coordinate-conversion error and never enlarge the supplied
physical allowance. Source normals are recomputed from triangle coordinates.

1. `lad_mesh_inspect(contextID, revisionID, queryPath)` creates reusable evidence.
2. `lad_mesh_fit(contextID, revisionID, evidenceIDs, families="auto", constraintsPath?)`
   returns alternative geometric explanations with stable candidate/member IDs.
3. `lad_mesh_try_edit(contextID, revisionID, editPath, programPath?)` stages an
   explicit construction and gives automatic before/after preview comparison.
   `quick_comparison.after` reports the edited state; `before_comparison_id`
   names the base revision's preview report, computed once and reused for
   later edits of that revision.
4. Inspect and render the returned ordinary `artifactID`, then use
   `lad_mesh_commit(contextID, previewID, expectedRevisionID)` to keep an eligible
   intermediate body. Continue with the returned revision and new evidence.
5. `lad_mesh_compare(contextID, targetID, scope="all", quality="final")` requests
   reconstruction acceptance. Only full final `acceptance="pass"` establishes it.

`lad_mesh_undo` and `lad_mesh_redo` move the private branch cursor; optional
`expectedRevisionID` detects a race. `lad_mesh_branch(contextID, revisionID)`
creates and selects another private branch. Exact historical revisions remain
addressable; a stale preview cannot commit against a different branch tip.

Completed reconstruction delivery requires a full accepted comparison of the
exact committed program. If further reconstruction is infeasible, the agent
can keep a valid intermediate result with
`lad_mesh_set_delivery(contextID, revisionID, mode="intermediate", reason, unresolved)`.
`reason` explains why work stopped and `unresolved` is a nonempty list of remaining
features or checks. This choice applies only to that exact committed revision;
the saved design summary discloses the intermediate result. It does not establish
source agreement or authorize checked STEP export. `mode="verified"` removes
the intermediate choice and restores the accepted-comparison requirement.

The four algorithms return a common `status` (`ok`, `partial`, `no_result`,
`error`), `payload`, diagnostics and provenance. Full records are in `recordPath`;
large arrays and source/program contents are omitted from tool text. Read those
files when planning. Editable copies do not mutate trusted handles. Input
errors are MCP errors; useful geometric failures remain `partial` results.

A task keeps a limited amount of records. LAD makes room by removing the oldest
`recordPath` files and releasing the evidence, fits, previews and comparisons
used longest ago. It keeps references, revisions and accepted comparisons, and
releases what a revision was built from last. A call that names a released
record says so. Repeating an inspection or a fit gives the same ID again, and
its record file; an edit gives a new preview.

## Inspection queries

Write the typed query to a workspace JSON file. Examples:

```json
{"kind":"select","box":{"min":[0,0,0],"max":[20,20,5],"mode":"clip"},"normal":{"direction":[0,0,1],"angle":0.1}}
{"kind":"measure","evidence_ref":"evidence-..."}
{"kind":"combine","operation":"difference","selections":["evidence-...",{"triangle_ids":[0,1,2]}]}
{"kind":"grow","seed":{"triangle_ids":[4182]},"max_geodesic_distance":8,"barriers":["boundary","nonmanifold","sharp_feature"]}
{"kind":"section","source":"reference","plane":{"origin":[0,0,10],"normal":[0,0,1]}}
{"kind":"discrepancies","freshness":"refresh_or_partial"}
{"kind":"recognize","families":["torus","helical_sweep","rounded_rectangle_extrusion","concentric_spherical_shell"]}
```

A query covers the whole part, or the region it names at its top level or as
`selection` or `scope`: an evidence ID or `evidence_ref`, `triangle_ids`, `box`
(`mode` is `intersects`, `inside` or `clip`, which cuts triangles at the box),
`normal` (`angle` in radians; `oriented` for one direction only), `ray` with
`origin` and `direction`, or `point` with `radius`. Several select what they have
in common. `combine` takes a list of regions: `union`, `intersection`,
`difference` or `symmetric_difference`. CAD measurements and sections always
cover the whole CAD. The `scope` of `lad_mesh_compare` takes the same forms.

Recognition is optional. It searches the selected source for bounded regional
explanations rather than constructing or unioning a proposed solid. Each result
retains its supporting original triangle IDs, observed support, sampled residuals
and unresolved material decisions. Feed this evidence to `lad_mesh_fit`, then
choose one returned candidate/member explicitly. A recognized thread or rounded
port can become an additive or subtractive tool only through an explicit edit.
Unprocessed, clipped or unexplained triangles remain reported as unknown; a
recognized patch never certifies the complete reference.
In a record's `fit_report`, `source_vertex_maximum` is the deviation at triangle
corners, which lie on the true surface and possibly on others too.
`triangle_centroid_maximum`, given for planes, spheres, cylinders, tori and
concentric shells, is the deviation inside the triangles: expect the chord error
of the tessellation, and distrust a record where it is much larger.
Corners alone never establish a cylinder, sphere or torus. The sides of a square
or hexagon, chamfered or not, and flats cut into a cylinder are planes. The rims
of a bore, cone or straight round edge, or a few uneven bands around an axis, are
not a torus, and two rims are not a sphere. A regular polygon of seven or more
sides cannot be told from a coarse cylinder. Chamfers, countersinks and other
cones stay unknown here; select one and fit a `cone`.
Each cylinder record is one connected wall, measured on its own triangles:
opposed blind holes, coaxial bosses and facing half shells are separate records.
Its `observed_extent` gives the `axial_interval` from the origin along the axis
and the `angular_span`, in radians, that the wall covers. `BUDGET_EXHAUSTED` with
`triangle_ids` names walls among which the search for cylinders stopped at its
limit; select one at a time and fit a `cylinder`.
`recognition_triangle_budget` defaults to 100,000 and may be raised to 1,000,000;
it bounds the inspected original triangles without decimating them. Full records
are under `recognition_records`, provisional partitions under `recognized_regions`,
and unknown IDs under `recognition_unknown_triangle_ids`. Unsupported recognition
families return diagnostics. Ordinary selection and fitting do not start regional
recognition implicitly.

Selections retain original triangle IDs and barycentric clipping provenance.
`grow`/`shrink` use physical distances and explicit barriers. `partition` and
`combine` preserve connectivity and evidence references. Sections retain open
chains, isolated contacts, branches and coplanar areas; they never silently close
a sketch. `measure` gives area, bounds, centroid and conditioning. An empty CAD
revision supports source inspection normally; distances to absent CAD are null.
Discrepancies refresh against the exact requested revision and expose unknown
or unprocessed scope. A truncated result does not mark omitted regions explained.
Processed and unprocessed source triangles are reported as counts plus inclusive
`[first, last]` triangle ID ranges.

For the outline of a flat face, section a selection of that face alone in its
fitted plane. A flat region lies in a plane if all of it is within `maxDeviation`;
`coplanar_deviation` gives its distance. Where walls are selected too, only
triangles in the plane to 32-bit accuracy do.

## Fits and material decisions

Each returned `FitCandidate.id` is **one alternative**, not a solid operation.
A joint candidate contains `members[]`; select its explicit `member_id` when
more than one member is present. Geometry, finite observed support, inferred
extension, independent residuals, constraints and conditioning are separate.
Observed extents end where the selection ends; `angular_interval` turns from
`angular_zero_direction` about the axis.

Alternatives come best first; of those that fit about equally well, the simplest
is first. `ALTERNATIVES_OMITTED` counts those beyond `max_candidates`. The corners
of designed flat faces often lie on a cylinder, cone or sphere, as those of any box
do. Such a surface is returned only if the faces between them can be its facets;
otherwise `CORNERS_ONLY` says so. `ambiguous_parameters` contains
`facets_stray_beyond_tolerance` where the facets of a coarse mesh leave the surface
by more than the tolerance, and `arcs_or_straight_sides` where fewer than nine to a
turn could as well be straight sides.

The features of one recognized record are not alternatives to each other, so
`max_candidates` does not cut them: all are returned, or the 256 largest with
`FEATURES_OMITTED`. Of more than 16, the tool text has the IDs, geometry and extents
of the first 64; `recordPath` has the rest.

Fitting a cylinder does not establish whether it is a boss, bore or hollow wall.
That material decision belongs to the edit. Mesh-only fits survive unrelated
CAD edits; CAD-dependent evidence and datums retain their exact dependencies.

Implemented family/constraint capabilities and unsupported requests are reported
explicitly. Hard constraints must be satisfied, never implemented by merely
assigning a large optimization penalty. Sampled local residuals do not certify
the final maximum deviation or explain hidden Boolean operands.

The fit registry supports `plane`, `line`, `circle`, `cylinder`, `cone`,
`sphere`, line/arc `profile`, `extrusion` and `revolution`. Optional recognition
adds `torus`, measured `helical_sweep`, `rounded_rectangle_extrusion`, and
`concentric_spherical_shell` alternatives. General sweep, loft and freeform-network
recognition remain unsupported; complete authored programs can still construct
them when their native validity and comparison methods are supported. A small
patch can legitimately return several families and weakly determined parameters.

A profile's `sampled_maximum` is its greatest distance from the section's points
and straight segments. A full circle is one segment,
`{"kind":"circle","center":[x,y],"radius":r}`, alone in its closed loop. The sides
of a triangle, square, pentagon or hexagon are lines. More sides may be a coarsely
meshed arc: when they leave the arc by more than the allowed deviation, the fit is
`partial` and has a candidate with straight sides (up to 12) and one with arcs,
marked `arcs_or_straight_sides`.

An `extrusion` needs two or more parallel sections with the same closed outlines.
They and the source surface between them must keep to the profile within the fitting
tolerance; otherwise `NOT_ONE_EXTRUSION` says by how much they leave it. With
`allow_partial` it is returned all the same and the triangles that differ are in
`unresolved_evidence`.

A `revolution` is fitted to all of the selected surface, without sections. Triangles
that do not turn about its axis, such as those of a flat, a keyway or an off-center
hole, are reported in the same way as `NOT_ONE_REVOLUTION`.

A revolution turns its profile, in radius and height coordinates, counterclockwise
about `axis` by `angle_degrees`. It starts in the half plane of `x_direction`, of
which only the part perpendicular to the axis counts. The default is `[1,0,0]`, or
`[0,1,0]` for an axis near X.

Constraints JSON is an array. A fixed constraint uses `kind:"fixed"`,
`parameter`, `value`, and `member` or `evidence_ref` (the target is optional for
one-member fits). Relationships use `kind:"coaxial" | "parallel" |
"perpendicular" | "equal_radius" | "concentric"` with `members:[id,id]`.
`strength:"hard"` is the default; `"soft"` may specify `weight`. Targets can be
candidate member IDs or the corresponding evidence IDs; a member ID also keeps
that member's family. Families to which a constraint does not apply are passed
over. A malformed constraint is an error; if no fit satisfies the constraints, the
diagnostic names the one that cannot hold and why. Unsupported datum
references and general tangency are diagnosed explicitly. Fixed/equality
relationships use shared or eliminated parameters and independent checks.
Profiles, extrusions and revolutions come from sections: a constraint can check
them, or move another member to them, but never moves them.
Recognized regional alternatives currently support checking existing fixed
parameter values only; the features that have the value are returned. Constraints
that would move/refit specialized geometry, or introduce relationships between
those alternatives, return explicit diagnostics; they never silently change a
measured thread or profile.
Fit recognized records separately from ordinary selections or sections. Mixed
joint regional refinement is diagnosed as unsupported; the separate fitted tools
can still be combined in an atomic edit group.

## Typed edits and complete programs

An edit has `kind: "body" | "construction"` and an `operation`. A body operation
names a stable `target_body`. A tool either names a fitted candidate/member or
supplies a compact explicit family and geometry. Finite extent is an explicit
decision (`observed`, `bounded`, `depth`, or `through_all` where supported).

```json
{"kind":"body","operation":"create","target_body":"body-main","tool":{"family":"box","geometry":{"origin":[0,0,0],"size":[20,20,8]}}}
```

```json
{"kind":"body","operation":"cut","target_body":"body-main","feature_id":"central-bore","tool":{"fit_candidate":"fit-...","member_id":"member-...","extent":{"mode":"through_all"}}}
```

Body operations include `create`, `fuse`, `cut`, `intersect`, `fillet`, explicit
`update_parameters`, and `program_replace`. A `group` with `edits[]` executes
atomically. Construction `add` keeps datums/profiles separately and can commit
with no body. Construction objects never leak into the delivered solid.

Specialized fitted tools use these explicit construction decisions:

- `torus`: choose `extent:{"mode":"full"}` to extend the observed toroidal
  surface to a complete ring torus. Only positive embedded ring radii are supported.
- `rounded_rectangle_extrusion`: use the fitted exact line/arc `profile` and
  choose `observed`, `bounded`, `depth`, or `through_all` extent as for an extrusion.
- `helical_sweep`: choose a finite `observed`, `bounded`, or `depth` extent.
  Profile coordinates are radius and axial phase in millimeters. Pitch,
  handedness and phase remain tied to the fitted origin even when clipping to a
  nonintegral or negative axial interval. Through-all and more than 128 generated
  turns are unsupported.
- `concentric_spherical_shell`: choose `material:"between_surfaces"` to construct
  the material between the fitted inner and outer spheres. Recognition alone
  does not establish that this is the intended material.

`program_replace` references a **complete** self-contained workspace Python
program through the tool's `programPath`. Its edit JSON can declare `body_ids`
and explicit body bindings. It enables the full bundled CadQuery/OCP vocabulary
without a feature-node graph interpreter. Never inline program source in tool
arguments or import generated BREP/STEP/meshes. Complete program snapshots are
the replay truth; native geometry and previews are temporary task data.
LAD adds its own `_lad_recon_*` helpers around the supplied source, and the
representation audit judges the supplied source alone. Source that uses those
helpers, imports OCP, looks names up dynamically, or builds faces, shells and
polygon wires directly stays `inconclusive`: its preview can be inspected but
not committed.

Typed dimensions may use explicit bindings such as
`{"parameter":"base-width","value":20,"min":1}`. Later `update_parameters`
with `values:{"base-width":22}` regenerates the complete program and dependent
operations. Fixed bindings remain fixed. Arbitrary programs without bindings
are revised by replacing their complete source.

Semantic body/feature IDs persist in source and metadata. Fillets resolve bounded
geometric anchors and optional adjacent-surface families, never saved native
edge indices. Ambiguous rebinding fails explicitly. Operations do not silently
reduce radii, heal geometry or increase tolerances to make a preview pass.

## Intermediate validity and final acceptance

Keep these distinct:

- Fit success: selected evidence has a useful geometric explanation.
- Edit success: the staged body passes native, STEP and active-invariant gates.
- Final acceptance: the full exposed boundary and all mandatory requirements
  satisfy the immutable reference contract with defensible continuous bounds.

`completion_obligations` describe required finished features. They may remain
unresolved while building an intermediate solid. `active_invariants` protect
established features and must pass each ordinary commit. Omitting a requirement
from an edit cannot disable it. A valid base that fills a future bore is normal
intermediate progress. Improving one scalar distance on every step is unnecessary.

Reference `policyPath` can declare `reference_interpretation`, requirement lists,
and bounded `fit_policy`, `query_policy`, `compare_policy` settings. Unsupported
mandatory predicates or ambiguous material/nesting assumptions prevent final
acceptance. They do not falsely establish that reconstruction is impossible.

For a justified single closed source boundary, the interpretation record is:

```json
{"reference_interpretation":{"material":"oriented_closed_boundary","nesting":"single_component"}}
```

This declares the intended material interpretation; the final audit still checks
closure, orientation, embedding and topology. Explicit disjoint bodies can use
`nesting:"explicit"`. General nested/contacting-shell interpretation remains
inconclusive. Requirement predicates include `body_count` with `count`, `volume`
with `minimum`/`maximum`, bounding-box containment, and exposed `cylinder`, `bore`
or `through_bore` with `origin`, `axis`, `radius`, `tolerance` and optional
`axial_range`. Unknown predicates remain unresolved. Stable string references
can resolve through `requirement_definitions` in the policy.

`fit_policy` supports `sample_budget` (16–10000), `max_candidates` (1–16), local
`distance_tolerance` and Boolean `allow_partial`. `query_policy` supports
`max_triangles`, `max_growth_visits` (1–1000000) and `max_planes` (1–64).
`compare_policy` supports `preview_samples` (16–2048), `final_max_cells`
(1–2000000), `native_si_face_budget` (1–20000), `feature_pair_budget`,
`sharp_feature_degrees`, bounded `source_audit` work and optional mandatory
`require_material_difference` (currently unsupported, hence inconclusive).
These work/fit controls never change the final source allowance. Returned
diagnostics identify exhausted or unprocessed work.

Preview comparison measures both directions with triangle-interior and exposed
CAD-boundary samples, preserves source provenance and groups residual regions.
Numbers are estimates. Final checking uses conservative continuous enclosures
for supported native surfaces/trims, plus structural, feature and representation
checks. Unsupported enclosures, stale dependencies, exhausted budgets or a step
that runs out of time yield `inconclusive`, with what was established until then.
Preview and local reports never issue a final pass.

`lad_mesh_export_step(contextID, revisionID, comparisonID, path?)` requires a
matching full accepted report. It validates solid STEP readback and compares the
readback against the original source under the same allowance. A refused export
keeps no file and gives the reasons in `diagnostics`. An unaccepted
reconstruction artifact cannot bypass this gate through `lad_export_step`.
An explicit intermediate-delivery choice leaves this checked-export gate intact.

There is no triangle-per-face, disguised spline-facet, or generated-geometry
import fallback. Keep iterating from localized evidence while useful changes
remain feasible. Report unsupported algorithms and numerical failures precisely;
do not require a lower-resolution source merely because LAD reached a budget.
