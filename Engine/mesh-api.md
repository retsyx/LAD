# Iterative LAD mesh toolbox

The reference, evidence, fits, previews and revisions belong to this agent task.
All CAD construction remains complete editable CadQuery/OCP Python. A private
reconstruction commit does not replace the design window.
Return the reviewed complete program through LAD's normal final CAD response when appropriate.

## Start and iterate

`lad_mesh_open_reference(path, units, maxDeviation, sourceKind="unknown", policyPath?)`
opens an STL or `{vertices:[[x,y,z],...], triangles:[[i,j,k],...]}`
JSON file in the workspace. It returns `contextID`, empty `revisionID` and `branchID`.
Source units are explicit (`mm`, `cm`, `m`, `um`, `in`, `ft`). The returned
context declares working coordinates in **millimeters**, with the original axes
and origin. All subsequent queries, fits, edit dimensions and residuals use mm.
Original bytes, triangle order, coordinates and unit provenance are preserved.
Final bounds include coordinate-conversion error and never enlarge the supplied
physical allowance. Source normals are recomputed from triangle coordinates.

1. `lad_mesh_inspect(contextID, revisionID, queryPath)` creates reusable evidence.
2. `lad_mesh_fit(contextID, revisionID, evidenceIDs, families="auto", constraintsPath?)`
   takes 1 to 32 evidence IDs and returns alternative geometric explanations with
   stable candidate/member IDs.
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
{"kind":"discrepancies","scope":{"evidence_ref":"evidence-...","region_ids":["region-..."]}}
{"kind":"recognize","families":["torus","helical_sweep","rounded_rectangle_extrusion","concentric_spherical_shell"]}
```

A query covers the whole part, or the region it names at its top level or as
`selection` or `scope`: an evidence ID or `evidence_ref` (with `region_ids`, only
those of its `regions`), `triangle_ids`, `box` (`mode` is `intersects`, `inside` or
`clip`, which cuts triangles at the box), `normal` (`angle` in radians; `oriented`
for one direction only), `ray` with `origin` and `direction`, or `point` with
`radius`. Several select what they have in common. `combine` takes a list of 1 to 32
regions: `union`, `intersection`, `difference` or `symmetric_difference`. CAD
measurements and sections always cover the whole CAD. The `scope` of
`lad_mesh_compare` takes the same forms and compares that part of the mesh to the
CAD. Its `cad_face_refs`, a list of CAD faces as reports name them, also compares
those faces to the mesh.

Any query also takes a `limit` of triangles and a `role`, a name for the evidence
in a fit. `grow` and `shrink` take `sharp_angle` in radians and `coherence`, with
`normal_change` in radians or a `plane` and `distance`, `partition` a `separator`
plane, `section` a list of `planes`, `discrepancies` a `minimum_residual`, and
`select` `cad_entities`, a list of body, feature or construction IDs.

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
`grow`/`shrink` use physical distances and stop at the `barriers`, by default the
three above; without `nonmanifold` they cross edges of three or more triangles.
`partition` and `combine` preserve connectivity and evidence references. Sections
retain open chains, isolated contacts, branches and coplanar areas; they never
silently close a sketch. `measure` gives area, bounds, centroid and conditioning.
An empty CAD revision supports source inspection normally; distances to absent CAD
are null.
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
and straight segments. A full circle is one `circle` segment, alone in its closed
loop. The sides of a triangle, square, pentagon or hexagon are lines. More sides
may be a coarsely meshed arc: when they leave the arc by more than the allowed
deviation, the fit is `partial` and has a candidate with straight sides (up to 12)
and one with arcs, marked `arcs_or_straight_sides`.

Of a section, `line` and `circle` explain the curves, all of them together, and the
surface families the selection that was cut. For the circle of one hole or the line
of one side, section a selection of that surface alone; `angular_span` says how much
of the circle was observed. The corners of the mesh decide the fit, as in a profile;
`chord_middle_sampled_maximum` is how far the mesh runs from the circle between them.

An `extrusion` needs two or more parallel sections with the same closed outlines.
They and the source surface between them must keep to the profile within the fitting
tolerance; otherwise `NOT_ONE_EXTRUSION` says by how much they leave it. With
`allow_partial` it is returned all the same and the triangles that differ are in
`unresolved_evidence`.

A `revolution` is fitted to all of the selected surface, without sections. Triangles
that do not turn about its axis, such as those of a flat, a keyway or an off-center
hole, are reported in the same way as `NOT_ONE_REVOLUTION`.

Constraints JSON is an array of up to 128. A fixed constraint uses `kind:"fixed"`,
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
Profiles, extrusions and revolutions come from sections: relationships move the other
member to them. A fixed value gives them another frame, such as an origin elsewhere in
the plane of a profile or the opposite direction of an axis; the outline keeps its
place on the mesh and is measured again. A value that takes it further from the mesh
than the fitting tolerance is refused.
Recognized regional alternatives currently support checking existing fixed
parameter values only; the features that have the value are returned. Constraints
that would move/refit specialized geometry, or introduce relationships between
those alternatives, return explicit diagnostics; they never silently change a
measured thread or profile.
Fit recognized records separately from ordinary selections or sections. Mixed
joint regional refinement is diagnosed as unsupported; the separate fitted tools
can still be combined in an atomic edit group.

## Typed edits and complete programs

The file at `editPath` holds one edit, like each of these lines. Keys that do
nothing at their place are refused.

```json
{"kind":"body","operation":"create","target_body":"body-main","feature_id":"base","tool":{"family":"box","geometry":{"size":[{"parameter":"base-width","value":20,"min":1,"max":40},20,8]}}}
{"kind":"body","operation":"cut","target_body":"body-main","tool":{"fit_candidate":"fit-...","member_id":"member-...","extent":{"mode":"through_all"}}}
{"kind":"body","operation":"fillet","target_body":"body-main","radius":1,"edges":[{"point":[0,0,4],"max_distance":0.01,"adjacent_surfaces":["plane","plane"]}]}
{"kind":"body","operation":"update_parameters","values":{"base-width":22}}
{"kind":"construction","operation":"add","construction_id":"bore-axis","tool":{"family":"line","geometry":{"origin":[10,10,0],"direction":[0,0,1]}}}
{"operation":"group","edits":[{"kind":"body","operation":"create","target_body":"knob","tool":{"family":"cylinder","geometry":{"origin":[40,0,0],"axis":[0,0,1],"radius":5},"extent":{"mode":"depth","depth":4}}},{"kind":"body","operation":"fuse","target_body":"knob","tool":{"family":"sphere","geometry":{"center":[40,0,4],"radius":3}}}]}
{"kind":"body","operation":"program_replace","body_ids":["plate","pin"],"body_bindings":{"plate":"plate_solid","pin":"pin_solid"}}
```

- `create`, `fuse`, `cut` and `intersect` take the same keys and leave one solid
  in `target_body`, by default `body-main` for `create`. `feature_id`, also for
  a `fillet`, is an optional new name.
- Each of a fillet's `edges` finds the only edge within `max_distance` of
  `point`. The optional `adjacent_surfaces` are the surface types of the faces
  on both its sides, such as `plane`, `cylinder` or `bspline`.
- Any number in a tool or fillet can be a parameter, with optional `min`, `max`
  and `"fixed":true`. `{"parameter":"base-width"}` uses it again.
- A `construction` keeps a datum or profile, which needs no body and is never
  part of the delivered solid.
- A `group` applies all of its 1 to 64 edits or none.

A `tool` names a fit, or gives a `family` and a `geometry` with the keys of a
fit's geometry:

```json
{"family":"box","geometry":{"origin":[0,0,0],"x_direction":[1,0,0],"z_direction":[0,0,1],"size":[20,20,8]}}
{"family":"cylinder","geometry":{"origin":[0,0,0],"axis":[0,0,1],"radius":3},"extent":{"mode":"bounded","interval":[-1,5]}}
{"family":"cone","geometry":{"origin":[0,0,0],"axis":[0,0,1],"radius":3,"slope":-0.5},"extent":{"mode":"depth","depth":4,"start":0}}
{"family":"sphere","geometry":{"center":[0,0,0],"radius":3}}
{"family":"torus","geometry":{"center":[0,0,0],"axis":[0,0,1],"major_radius":5,"minor_radius":1},"extent":{"mode":"full"}}
{"family":"concentric_spherical_shell","geometry":{"center":[0,0,0],"outer_radius":5,"inner_radius":4},"material":"between_surfaces"}
{"family":"extrusion","geometry":{"direction":[0,0,1],"profile":{"origin":[0,0,0],"normal":[0,0,1],"x_direction":[1,0,0],"loops":[{"closed":true,"segments":[{"kind":"line","start":[0,0],"end":[10,0]},{"kind":"arc","start":[10,0],"mid":[5,5],"end":[0,0]}]},{"closed":true,"segments":[{"kind":"circle","center":[5,2],"radius":1}]}]}},"extent":{"mode":"depth","depth":5}}
{"family":"revolution","geometry":{"origin":[0,0,0],"axis":[0,0,1],"x_direction":[1,0,0],"profile":{"loops":[{"closed":true,"points":[[0,0],[2,0],[1,3],[0,3]]}]}},"angle_degrees":360}
{"family":"helical_sweep","geometry":{"origin":[0,0,0],"axis":[0,0,1],"x_direction":[1,0,0],"pitch":2,"handedness":"right","phase_degrees":0,"profile":{"loops":[{"closed":true,"points":[[4,0],[5,0.5],[4,1]]}]}},"extent":{"mode":"bounded","interval":[0,6]}}
```

- Optional are `x_direction`, `z_direction`, `normal`, `phase_degrees`, `start`
  and the `origin` of a box or profile, with the defaults shown, and
  `direction`, by default the profile's normal.
- Only the part of an `x_direction` perpendicular to the normal or axis counts.
- `extent` can also be `observed`, the interval of the fit's evidence, or, to cut
  or intersect, `through_all` with an optional `margin`. Positions are measured
  along the axis or direction from the origin.
- A fit also needs the `extent`, `material` or `angle_degrees` of its family,
  which the evidence does not establish.
- A cone has its `radius` at the origin; `slope` is the change per mm of axis.
- The first loop of a profile is the outline and the others are holes, unless
  every loop has a `role`, `outer` or `hole`. A fit with several loops needs one
  for each in the tool: `"loop_roles":["outer","hole"]`. Fits of the families
  `profile` and `rounded_rectangle_extrusion` are extruded.
- A revolution turns its profile, in radius and height coordinates from its
  `origin`, counterclockwise about `axis` by `angle_degrees`. It starts in the
  half plane of `x_direction`, by default `[0,1,0]` for an axis near X.
- A helix turns one polygon in the same coordinates, shorter than its pitch. Its
  phase is tied to the origin for any extent, and it has at most 128 turns.
- `realization` builds a fit as another family with the same keys.

A construction takes no extent. Its families are `line`, `cylinder`, `cone`,
`sphere`, `profile`, also with `"closed":false`, and:

```json
{"family":"plane","geometry":{"origin":[0,0,8],"normal":[0,0,1],"x_direction":[1,0,0]}}
{"family":"circle","geometry":{"center":[10,10,8],"normal":[0,0,1],"radius":3}}
```

`program_replace`, outside a group, takes a **complete** self-contained Python
program from the tool's `programPath`. `body_bindings` gives the variable with
the solid of each of `body_ids`. Omit both for one body, `body-main`, in
`result`. Never inline program source in tool
arguments or import generated BREP/STEP/meshes. Complete program snapshots are
the replay truth; native geometry and previews are temporary task data.
LAD adds its own header with `_lad_recon_*` helpers to the supplied source. That
can also be an edited copy of a revision's program: LAD renews the header there,
takes the parameters from `_lad_recon_parameters`, and finds the bodies without
`body_bindings`. After any replacement, a parameter that the program does not read
and a `feature_id` whose labeled step it does not have are gone. Source can call
the helpers. If it changes one, or uses their names for something else, it stays
`inconclusive`: its preview can be inspected but not committed. So does a result
with six or more faces that repeat flat facets of the reference, whichever calls
build them: triangles that split a flat area, or facets that follow a curved one.
Build the surface or profile that they approximate. A design that really has many
such flat faces, like a cut gem, can be committed when typed edits build it from an
empty revision.

Operations do not silently reduce radii, heal geometry or increase tolerances to
make a preview pass.

## Intermediate validity and final acceptance

Keep these distinct:

- Fit success: selected evidence has a useful geometric explanation.
- Edit success: the staged body passes native, STEP and active-invariant gates.
- Final acceptance: the full exposed boundary and all mandatory requirements
  satisfy the immutable reference contract with defensible continuous bounds.

`completion_obligations` describe required finished features. They may remain
unresolved while building an intermediate solid. `active_invariants` protect
established features and, like `constraints`, must pass each ordinary commit. A
valid base that fills a future bore is normal intermediate progress. Improving
one scalar distance on every step is unnecessary. Every edit or group can add
records to these lists, but not change or remove one:

```json
{"active_invariants":[{"id":"one-body","kind":"body_count","count":1},{"id":"envelope","kind":"bounds","minimum":[0,0,0],"maximum":[20,20,8]},{"id":"material","kind":"volume","minimum":2900,"maximum":3000},{"id":"bore","kind":"through_bore","origin":[10,10,0],"axis":[0,0,1],"radius":3,"tolerance":0.01,"axial_range":[0,8]}]}
```

`cylinder` and `bore` take the keys of `through_bore`. A part may exceed its
`bounds` by a `tolerance`; a `volume` within its `tolerance` of a limit is
`inconclusive`. `origin`, `tolerance`, `axial_range` and each limit of a volume
are optional. The wall of the bore must cover the whole `axial_range`. A
`through_bore` needs a free axis through the whole part, or with an `axial_range`
a bore that opens at both ends of that wall, whatever lies beyond. There are no
other kinds. A record with `"mandatory":false` is checked and reported, but decides
neither a commit nor final acceptance; `name`, `description` and `note` are text. A
string in a list is the ID of a record in the policy's `requirement_definitions`,
an object with the records by ID or a list of them.

The JSON object at `policyPath` can have `completion_obligations` and
`active_invariants`, each a list of up to 256 records, `requirement_definitions`,
`reference_interpretation`, `fit_policy`, `query_policy` and `compare_policy`. It
is checked in full when the reference is opened and cannot be changed later.
Ambiguous material/nesting assumptions prevent final acceptance. They do not
falsely establish that reconstruction is impossible.

For a justified single closed source boundary, the interpretation record is:

```json
{"reference_interpretation":{"material":"oriented_closed_boundary","nesting":"single_component"}}
```

This declares the intended material interpretation; the final audit still checks
closure, orientation, embedding and topology. Explicit disjoint bodies can use
`nesting:"explicit"`. General nested/contacting-shell interpretation remains
inconclusive.

`fit_policy` supports `sample_budget` (16–10000), `max_candidates` (1–16), local
`distance_tolerance` and Boolean `allow_partial`. `query_policy` supports
`max_triangles` and `max_growth_visits` (1–1000000 each) and `max_planes` (1–64).
`compare_policy` supports `preview_samples` (16–2048), `final_max_cells`
(1–2000000), `native_si_face_budget` (1–20000), `feature_pair_budget`
(1–2000000, default 1000000), `sharp_feature_degrees` (between 0 and 180),
`source_audit`, an object with `max_node_pairs`, `max_candidate_pairs`,
`max_exact_pairs` and `max_issues` (1–10000000 each; without them the numbers of
pairs may grow with the source), and optional mandatory
`require_material_difference` (currently unsupported, hence inconclusive).
`polygon_sides`, such as `[8,24]`, declares outlines with so many sides to be
polygons by design. Otherwise flat sides that lie as close to one circle as the
facets of a round surface leave the final check `inconclusive`.
These work/fit controls never change the final source allowance. Returned
diagnostics identify exhausted or unprocessed work.

Preview comparison measures both directions with triangle-interior and exposed
CAD-boundary samples, preserves source provenance and groups residual regions.
Numbers are estimates. Final checking uses conservative continuous enclosures
for supported native surfaces/trims, plus structural, feature and representation
checks. Unsupported enclosures, stale dependencies, exhausted budgets or a step
that runs out of time yield `inconclusive`, with what was established until then.
A point proven farther from the other side than the allowance gives `fail`, with
its place and distance.
Preview and local reports never issue a final pass.

Sharp edges are compared separately, since distances hardly show a small missing
chamfer, an extra groove or a rounded edge. Every mesh edge folded by
`sharp_feature_degrees` (default 30) or more needs a CAD edge within the allowance
whose faces point the same way, and every such CAD edge needs mesh edges. An edge
between two chords of a round CAD surface needs none, so the CAD of a coarsely
drawn hole, ball or cone is simply round. The check names the place and the reason
of each difference. An edge that is off by more than its faces are is
`inconclusive`. `feature_pair_budget` bounds the pairs of nearby mesh and CAD edges.

`lad_mesh_export_step(contextID, revisionID, comparisonID, path?)` requires a
matching full accepted report. It validates solid STEP readback and compares the
readback against the original source under the same allowance. A refused export
keeps no file and gives the reasons in `diagnostics`. An unaccepted
reconstruction artifact cannot bypass this gate through `lad_export_step`.

There is no triangle-per-face, disguised spline-facet, or generated-geometry
import fallback. Keep iterating from localized evidence while useful changes
remain feasible. Report unsupported algorithms and numerical failures precisely;
do not require a lower-resolution source merely because LAD reached a budget.
