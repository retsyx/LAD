# CAD worker

The app passes a complete Python CadQuery/OCP program to a local worker.
The worker builds exact B-rep geometry and generates a preview, deferring STEP
serialization until export. Programs expose the installed CadQuery and
OpenCascade APIs, including advanced curves, surfaces, sweeps, lofts,
transformations, text, assemblies, and direct OCP geometry operations.

Original external STEP assets are staged privately as
`source.step`. A Python request may specify `sourceAsset: "source.step"`; the
worker then preloads the exact geometry as the CadQuery Shape `imported_model`.
Other asset paths and symlinked/nonregular assets are rejected. LAD stores the
original STEP bytes in the project, strips them from Codex prompts, and carries
the asset into subsequent script revisions. A minimal imported model program is
`result = imported_model`.

For development, `Scripts/setup.sh` prepares the pinned standalone Python and
CAD payload under `.build/cad-runtime/arm64`. The app
provisions its own versioned runtime under `~/Library/Application Support/LAD/Runtimes`
from that payload and does not depend on the checkout. Tests, and LAD started with
`swift run`, install theirs in `.build/cad-runtime/installed` instead.

Provisioning compiles every Python module of the private installed runtime to
bytecode once, except the packages' own tests, and checks that CadQuery builds a
solid. An interrupted run continues at the next start, and existing installs with
an older warmup marker are completed offline. Ordinary CAD workers read that
bytecode but never write any, so a module without it is compiled again at every
start of a worker. Bytecode is not included in the downloadable payload.

Each process holds a shared lock on its runtime's `.in-use` file and refreshes
its `.last-used` marker. After the current runtime is ready, a low-priority pass
removes superseded runtimes except the most recently used previous one, so
alternating between two app builds does not reinstall either. A runtime any
running process holds is never removed. Removal renames under the installation
lock and deletes afterward; the next installation finishes an interrupted one.

```sh
.build/cad-runtime/arm64/expanded/python/bin/python3 Engine/worker.py \
  --request Examples/mounting-bracket.json \
  --output /tmp/lad-bracket --threads 8 --defer-step
.build/cad-runtime/arm64/expanded/python/bin/python3 -m unittest discover -s Engine/tests -v
```

Every accepted design passes exact native curve-on-surface and closed-solid
checks, then a temporary STEP export/reimport must preserve the closed solids and
each part's volume, surface area, analytic bounds and centroid. A build runs these
checks before returning its preview or, with `--verify-later`, leaves them to a
`verify` request (see below). The imported verification geometry never replaces
the native build.
With `--defer-step`, builds remove the verification STEP and write `result.json`
and a private session `model.brep`, with no retained STEP file. The native BREP excludes triangulations and
normals; it is temporary worker IPC, never a project asset. Once the app has
decoded a build, it deletes everything in the scratch folder except `model.brep`
(and `model.step` when present). It keeps display data in memory for the few most
recently displayed revisions; older ones load from the app's local viewport
geometry cache or replay their program when shown again. Cache keys cover the
program's replay inputs and the runtime; each entry records the bundled engine
that displayed it, and another engine's entry is displayed again by a `remesh`
request (see below) instead of a replay. An export request containing
`{"operation":"export","brepAsset":"source.brep"}` converts a privately staged
native solid to STEP without rerunning the model or tessellating it again. Its
optional `names` tree of the design, folders and parts becomes the file's assembly.
Repeated app exports reuse the exact STEP bytes in memory.

A program may read `lad.print`, which is true only when the worker builds the
design's 3D printing version (`"print": true` in the build request, which is part
of the validation hash). The preview reports `printVersion` when the program read
it; otherwise its ordinary geometry also serves for printing. Assembly metadata
`lad_print_down` pins a part's outward bed-facing world direction, inherited by
descendants and reported per solid as `printDown`. The app requires a printing
version to keep the ordinary build's physical parts and solid ownership, and
validates it before accepting an agent design.

`lad.checking` is true only in builds that check a design while it is made
(`"checking": true` in the build request): the agent's tool builds and the app's
validation of the design an agent delivers. It is false when the app displays a
saved design, so checks of design intent that need Booleans, distance queries or
volume integrals guard later changes without slowing every display. Such checks
only raise; geometry never depends on the flag, so it is not part of the
validation hash.

A `{"operation":"print_orient","brepAsset":"source.brep"}` request orients the
requested native solids of a printing version, returning for each a rigid
world-space delta from its built pose and its exact oriented bounds. A pinned
direction replaces the search. Otherwise a bounded orientation search combines
planar normals, rotational and inertia axes, the supplied pose and sphere
directions. It ranks overhangs using trimmed planar areas and area-weighted
native curved-surface normals, and verifies bed contact against whole-solid
analytic bounds. When a stable planar base exists, overhang minimization is
restricted to those poses: the volume centroid must project inside the support
hull of actual contact boundaries. Parts without one retain the unrestricted
search. An in-plane quarter turn keeps each footprint wider than deep. Matching
translated instances share orientation work within a request. No tessellation
occurs and the live design is unchanged.

The app caches orientations per oriented geometry for the session and packs
them on Z=0 with 50 mm clearance (`PrintLayout`). The 3D printing version view
shows the printing version in built coordinates; the 3D printing layout view
orients and packs every part of the displayed geometry (the design or its
printing version) once, and hiding parts never repacks. Exports for 3D
printing always use the printing version, pack only the exported parts and
send the resulting placements as `solidTransforms`, so with both views on the
display and exports share geometry, orientations and the packing rule.
Switching between the design and its printing version keeps feature
selections: unchanged features correspond by exact native geometry, a changed
feature by its unique nearby replacement (`CADFeatureCorrespondence`), and
switching back restores the original selection.
Individual-part export batches the selected native solids in the same worker,
then publishes one complete folder with filenames from the current parts tree.
Approved replacement atomically swaps in that complete folder after staging,
including removal of obsolete outputs.
Placement is shared across those files, retaining the combined bed layout.
Both export options are remembered as app-wide preferences.

Preview extraction uses explicit indexed access to OpenCascade topology maps.
This avoids the repeated native exception overhead of Python sequence iteration
on per-face maps, while retaining CadQuery's subshape order, orientations,
locations and degenerate-edge filtering. The installed CadQuery API and saved
construction programs are unchanged.

Each meshing pass reads every face's native mesh, then accepts faces with no
inward cell and complete trim coverage in one array pass over all of them. Only
the remaining faces take per-face retriangulation and coverage repair, in their
original order with the same limits and errors, so the preview is identical to
auditing each face separately.

Exact area/volume and centroid queries share one native integral. OpenCascade
applies one fixed rule across a whole face, which can miss the area inside a
closed spline of many spans by a tenth. A face on a surface of several spans,
or trimmed by curves of several, is therefore integrated span by span
(`_has_spans`, `_face_integrals`), to about 1e-7 of its area. Report
`_shape_measurements`, not CadQuery's `Volume()`, `Area()` or `Center()`, so
that all numbers agree. Part bounds are computed once from analytic geometry
and reused for whole-design bounds and meshing deflection. Final validation
hands its statistics directly to the matching preview through a consumed,
build-local object; no measurements are cached on mutable shapes or retained
across builds. Edge lengths are integrated to 1e-8 mm, where CadQuery's
`Length()` applies one fixed rule that misses flat ellipses and sharply bent
splines, and a face's perimeter is the sum of its edges' lengths. A seam that
the preview hides (`_smooth_seam`) bounds nothing, so it does not count, and a
whole sphere or torus has no perimeter. One that it shows, because the face
meets itself there at an angle, counts for both sides.

Without `--defer-step`, the standalone CLI still writes `model.step` and
`result.json`. The preview JSON contains six bounding-box coordinates, volume
(mm³), area (mm²), solid/face counts, topology metadata, build duration, the
configured thread count, CAD runtime versions, and the expected absolute STEP
path. Deferred builds also include the native solid path. Display arrays travel
separately in `mesh.bin`, described by the JSON's `meshBuffers`: one
little-endian section each for vertex positions, normals and edge segment
endpoints (Float32), triangle indices (UInt32), and per-triangle and
per-segment owners (Int32). Float32 matches the attributes the app uploads to
the GPU, and the app copies each section straight into its packed array.
Errors exit nonzero and write an actionable description to stderr.

`triangleSolids` maps every triangle to a zero-based solid index, and
`edgeSolids` maps each analytic edge segment to the same index space. Edges are
sampled per owner, including shared boundaries, so hiding one body removes all
of its faces and edges while retaining visible neighbors. A fused body is one
selectable solid; disconnected unions and patterns contain several. Visibility
affects only the preview; STEP always contains the complete model.

`parts` is a recursive array of `{id, name, solidIndices, children}` nodes.
Body leaves use `children: null` and own one body in `solidIndices`; folders use
a `children` array and empty `solidIndices`. Empty arrays therefore identify
empty folders rather than leaves. An Assembly with its own body and child parts
gets a separate body leaf so every physical body has an individual tree row.
A folder's full body set is the union of every descendant's indices. All final
bodies have exactly one leaf owner. Named
CadQuery Assembly nodes retain their hierarchy and labels, and nested locations
are applied identically to the mesh and exact STEP export. A named multi-solid
compound, such as an imported PCB, becomes a folder containing individually
selectable generic body nodes. Non-Assembly results use Part 1, Part 2, etc.

For persistent identities, assign a unique string `metadata={"lad_id":"..."}`
to each Assembly node and retain it across refinements and folder changes.
These become the part IDs, including existing user-created folder IDs. Without
explicit metadata, a globally unique supplied node name becomes `name:<name>`;
duplicate names use a qualified `path:` ID excluding the outer root, and the
outer container uses `root`.
CadQuery-generated UUID names are treated as unnamed. Generic bodies inside a
named compound use a `body:` ID based on that folder's ID and local body ordinal;
unnamed non-Assembly bodies use `solid/<index>`. Explicit IDs therefore preserve
custom placements through renames, reordering and reparenting; generic body
identity is limited by the source solid ordering. A generated ID that collides
with an explicit ID receives a `generated:` prefix. Repeated explicit IDs are
rejected instead of silently assigning the user's layout to the wrong part.

A part or joint name has at most 160 characters, and an ID at most 1,024 bytes
of UTF-8. Both hold one line of visible text: no control or format characters
but joiners, direction marks and the tags of flag emoji. A part can be inside at
most 32 subassemblies, and a design has at most 8,192 parts and subassemblies.
The worker checks this where it reads the assembly, and its errors name the
part; the app holds what it saves to the same rule (`PartNaming.swift`). Both
are tested against `tests/part-name-cases.json`. Names and IDs are put in
Unicode's composed form (NFC), since Swift takes canonically equivalent strings
for equal. A generated ID that would be too long ends in its SHA-256 digest
instead.

Moving assemblies attach a `lad_motion` dictionary to the final root
`cq.Assembly.metadata`. Its `grounded` array contains physical leaf part IDs;
`connectors` contains `{id, part, origin, xAxis, zAxis}` frames; and `joints`
contains `{id, name, type, parent, child, position, limits?}` records. `parent`
and `child` reference connector IDs. Connector origins and unit perpendicular
X/Z axes use the final built geometry's world coordinates, including all nested
Assembly locations. Omitted axes default to world X and Z. The implied Y axis is Z × X. Joint IDs and connector IDs
are unique within their respective lists. Groups cannot act as physical bodies.

Joint types are `fixed`, `revolute` and `slider`. A zero-position mate aligns
its connector frames; a revolute position rotates about the parent connector's
Z axis in degrees, and a slider position translates along that axis in mm.
`position` defaults to zero, and optional `[lower, upper]` limits must contain
it. A position less than 1e-6 past a limit is at it, in the worker and the app:
rounding in limits and ratios and the closure tolerance leave that much.
Fixed joints accept only zero position and no limits. Frames need not
coincide in the construction pose. Closed loops and multiple grounded parts
are allowed, with at least one grounded physical part in each connected joint
component. Definitions are bounded to 1,024 connectors and 256 joints.
Optional `couplings` contain `{id, type, driver, follower, ...}` records that
make the follower joint's coordinate a function of its movable driver joint. A
`linear` coupling sets follower = `ratio` × driver + `offset` (nonzero ratio,
offset default zero). A `table` coupling interpolates linearly between
`samples` `[[driver, follower], ...]` with strictly increasing driver values.
With a positive `period`, samples span at most one period from the first driver
sample, the relation repeats every period, and each period adds `advance`
(default zero) to the follower; a last sample at first + period must equal the
first follower value + advance. Without a period, the driver's limits must lie
within the sample range. Each joint follows at most one coupling, chains are
acyclic, and definitions are bounded to 256 couplings, 4,096 samples each and
65,536 in total. Followers are not free solver variables: the worker derives
their normalized `position`, rejecting a contradicting authored one, and the
app resolves them from their drivers before limit checks, closure and grabs.
Both implementations are tested against the golden cases in
`tests/assembly-coupling-cases.json`.
Closed loops and grabs act on each follower's independent root driver. Pose
requests cannot drive a follower directly; supplied follower coordinates are
recomputed.

The nearest closure of a distant position can be another configuration of the
same linkage, such as its mirror image, and passes every closure check. So
`AssemblyMotion.move` takes the pose to move from and follows a closed mechanism
to the requested positions in steps; every request to move joints goes through
it. `AssemblyMotion.solve` takes a whole pose, such as a saved one, and closes
it where it is. Never pass it a pose with one joint changed.

The worker validates and normalizes this metadata as preview `assemblyMotion`;
the native app solves the rigid poses without rebuilding construction geometry.
Definitions remain part of the complete saved Python program, while poses and
derived display/topology data remain separate from the native construction.

Viewport grabs cache the picked point, camera projection and joint graph for
the gesture. Inverse solving runs off the main actor and accepts poses only
after joint closure validation. One background worker coalesces pointer targets;
release drains the final target, while cancellation retains the last accepted
pose. Only the resulting joint coordinates enter the revision's saved state.

Native export and measurement requests accept optional
`solidTransforms: [{solid, matrix}]`. Each matrix is a row-major 4×4 proper rigid
world-space delta from the built pose, acting on column vectors, with translation
at indices 3, 7 and 11. Omitted solids retain their built pose. These requests
preserve native subshape identities and do not replay programs or tessellate.
A measurement request
with this field returns sparse `topology` for its selected features and parts,
including exact transformed analytic bounds and world-space coordinates,
centroids and directions. It accepts up to 8,192 features, retains pair metrics
and `closestPoints` for exactly two selections, and otherwise returns empty
`metrics`. Without `solidTransforms`, measurement retains its two-item distance
contract.

Runtime, export, measurement and clearance requests go to one long-lived
`worker.py --serve` process per app engine, which reads one JSON request line
(request file, output folder, thread count) at a time on stdin and answers with
one JSON line on stdout. It loads CadQuery once and keeps the two most recently
read solids, keyed by the app-supplied `nativeIdentity` (the build's unique
`model.brep` path). A solid marked `validatedNative` was validated when built and
is checked only for closed solids when read again. The serving process refuses
generated programs, which always run in their own sandboxed process. Because the
solids it reads were written by those programs, it runs under the same sandbox
profile with `OUTPUT` set to its own scratch root, which holds its scratch
folder and a folder per request. The app stages each solid there as an APFS
clone, stops the server after two idle minutes, and stops it when a canceled
request is still running two seconds later. A request fails, and the next one
starts a fresh server, after one hour (the longest an agent waits for a tool) or
when the server uses more than a build's memory limit.

Preview builds usually run in a sandboxed worker started before they are
requested. `worker.py --await-build <fifo> --output <folder>` loads CadQuery,
then reads one line with a build's options (`threads`, `deferStep`,
`verifyLater`, `validatedHash`) from the private FIFO the app created in that
build folder, after the app has staged `request.json` there. The app keeps the
FIFO open from before the worker starts until it ends, so the worker must not
read to its end. Each process still runs exactly one program under the same
sandbox profile, launched and reaped by its own thread. The app prepares the
next worker when a build finishes or the agent calls `lad_runtime`, and stops an
unused one after five minutes.

A preview build with `--defer-step --verify-later` skips the exact BRep/shell
checks and STEP roundtrip, still checking closed solids, positive volumes and
limits, and returns `pendingValidationHash` instead of `validatedHash`. A
`{"operation":"verify"}` request then performs exactly those checks on the
build's `model.brep` in a second serving worker, so measurements never wait
behind it; passing earns the pending receipt. Agent candidates and replays whose
saved receipt no longer matches display first, while committing a design,
`lad_validate` and `lad_commit` wait for verification. Verifications run one at
a time: one nobody waits for gives way to a design being accepted, and one stops
once nothing holds its build, because the design was superseded, abandoned or
closed. A failure is a repairable design failure, reported with the agent's next
tool result; a replayed design stays displayed with the reported error.

A `{"operation":"remesh"}` request displays a cached build's validated
`source.brep` without replaying its program. It carries the build request as
`program`, with its imported geometry staged beside it, and the cached build's
validation `receipt`; the worker refuses the solid unless `program` still earns
that receipt, which changes with the program, its inputs, the runtime versions
or `VALIDATION_RULES_VERSION`, and the app then replays the program. The solid
becomes the display's `model.brep`. Part structure, motion and printing state are
the program's, so the app keeps the cached build's. A solid read back from BREP
can mesh and measure differently from the built one in the last bits.

A `clearance` request contains `pairs` (1–8 pairs of two disjoint, nonempty
solid-index groups) and `poses` (1–361 sparse `solidTransforms` lists). For each
pose and pair it returns the exact minimum distance and closest points; a
distance within 1e-6 mm adds the common volume (`overlapVolume`), which
separates contact from interference. OpenCascade's Boolean sometimes leaves out
common solids without an error, mostly those of round parts and of parts
pressed slightly into a matching pocket. `lost_overlap` notices that, and the
volume is then null, as when the Boolean fails. OpenCascade's
extrema solver misses closest points between an edge and a curved face whose
angle runs across 0°, or a cone when the edge is beyond its apex, and then
overstates the distance. `ClosestPoints` finds them, here and for `measure`.
`closestFeatures` names the vertex, edge or face each closest point lies on
(null where OpenCascade reports no support), and an interference adds
`interferenceFeatures`, at most 64 faces per side that the Boolean keeps.
A pair `measure` reports `closestFeatures` the same way.
`lad_check_motion` solves evenly spaced poses of one independent joint natively,
carrying closed-loop continuity from the last reachable pose, sends only the
paired solids' transforms, and reports reachable samples, per-pair minimum
clearance, contact and interference positions, and the joints that moved.

`lad_render` accepts optional `jointPositions` overrides and a `drivingJoint`
whose requested coordinate remains fixed while passive joints satisfy closed
loops. It solves a private pose for that image and returns the effective joint
coordinates without changing the candidate or live design. `lad_inspect` reports
exact native properties at the artifact's current pose, fetching only its
requested page. Summary metadata identifies construction bounds as `builtBounds`
while an assembly is posed; current per-part bounds come from native inspection.
`lad_export_step` writes the built geometry whatever the pose.

For Python programs ending in a Compound, the worker can infer preview
labels from exact `cq.Shape` or single-value `cq.Workplane` aliases left in the
program namespace. Matched final `base`, `lid`, and `pcb`/`board` components get
Case/Base/Lid and PCB folders; other known aliases retain their compound nesting
and names. Generic temporary aliases are ignored. This is optional metadata
only: it neither rewrites the saved program nor converts, relocates, or replaces
the original result used for meshing and STEP export. Ambiguous aliases
retain generic per-solid fallback labels. Explicit named Assemblies remain the
preferred hierarchy contract.

All dimensions are in millimeters, angles in degrees. A design request contains
`units` (`"mm"`) and a required nonempty `script`. The private
`sourceAsset` and `inputAssets` fields may accompany these construction fields. The native
app retains the title, summary, source names and hierarchy intent as document metadata
and strips them before the worker request. The worker ignores a `title` and `summary`.

`inputAssets` is a list of `{id,name,format,path}` records with fixed numbered
private filenames such as `input-000.step`. The worker loads these shapes as
`imported_assets[id]`. STEP and BREP retain their native boundary representation;
closed STL/OBJ meshes are sewn into faceted BRep solids, retaining closed nested
cavities and leaving out triangles without area. Flat OBJ polygons whose corners
miss their plane only by the rounding of the file stay planar faces, or become
triangles where that exceeds the boundary tolerance; `mesh_files.py` tells how
far rounding reaches. Intersecting or touching shells are rejected rather than misclassified
as cavities. These are required recipe inputs, stored once in the design's shared
asset table. Arbitrary paths, links, open/invalid meshes and unsupported kinds
are rejected. This does not allow generated replay programs to read user files.

Inputs are validated once, by the build that imports them into a design
(`validateInputs`, as `lad_import` requests). A design's saved inputs are
trusted: other builds translate them with only the structural solid checks and
the same boundary tolerance validation applies, so programs receive identical
shapes. Mesh conversion still rejects meshes it cannot convert. The program's
result is validated as before.

Before the program runs, each build writes `<input>.validated.brep`, a native
copy of every input it imported (`source` for `sourceAsset`, `input-000` and so
on). The app keeps these for the session, keyed by the input's exact bytes,
format and runtime, and stages a copy beside the unchanged original
(`validatedBREP` per input, `sourceValidatedBREP`) so later builds do not
translate that input again. The program could write anything in their place, and
the app's geometry cache shares what later builds make of them between designs,
so the app takes the copies before the program runs. It stages a FIFO, `inputs`,
when it awaits any; the worker opens it once every copy is written, then waits
until the app has moved them away and removed it. A validating build ignores
staged copies. An unreadable copy falls back to the original. Copies are never
saved.

## Agent tool interface

`agent_server.py --workspace <private-task-directory>` is LAD's stdlib-only
stdio MCP adapter. The native app connects it for each Codex invocation and
serves requests through private descriptor-confined filesystem IPC. Its tools
are `lad_runtime`, `lad_request_permission`, `lad_versions`, `lad_version`, `lad_build`, `lad_inspect`,
`lad_get_part_colors`, `lad_set_part_colors`, `lad_get_part_materials`,
`lad_set_part_materials`, `lad_measure`, `lad_validate`,
`lad_render`, `lad_pick`, `lad_demonstrate`, `lad_attach_image`, `lad_library`, `lad_library_add`,
`lad_library_create_folder`, `lad_library_move`, `lad_library_remove`, `lad_check_motion`, `lad_screenshot`,
`lad_export_step` and `lad_import`.

`agent-tools.json` is the canonical CAD tool schema catalog shared by this
adapter and LAD's native external-agent interface. Each tool's `host` object
tells the native app how to authorize, route and audit its calls: the external
capability it requires, image results, permission prompts, recorded source
files, original-reference arguments and assigned export paths; `nativeOnly`
keeps tools such as `lad_demonstrate`, `lad_attach_image` and the library tools out of the external interface, and
`nativeOnlyArguments` keeps arguments such as `lad_render`'s staged
`demonstration` step out of its schema there. Agents
never see it. Descriptions, results and errors are written for LAD's own agent;
`ExternalAgentText` puts those that name its workspace, its response or its own
tools into words that are true for an external agent. When enabled in Settings,
the app also serves MCP Streamable HTTP at `http://127.0.0.1:<port>/mcp`
(default port 47512). The external interface uses per-client credentials,
explicit design/task IDs, an isolated worker per task, binary file uploads,
and opaque task file IDs. `lad_build.programID` refers to an uploaded program;
other file arguments refer to opaque IDs rather than host paths. Authenticated
downloads expose task results without a shared filesystem. See the
[External agents guide](../BUILDING.md#external-agents) for connection and workflow
details.

The iterative `lad_mesh_*` tools keep immutable reference evidence and private
reconstruction revisions. Optional `lad_mesh_inspect` recognition finds supported
surface regions, toroidal blends, measured helical profiles, rounded ports and
concentric spherical surfaces. `lad_mesh_fit` returns alternatives; explicit
`lad_mesh_try_edit` operations compile complete replayable Python programs.
Commits, undo/redo and branches retain useful intermediate bodies without
changing the design window. See [mesh-api.md](mesh-api.md) for schemas and limits.

Normal completed reconstruction delivery checks a full final comparison of the
exact committed recipe. When the agent cannot complete reconstruction, it may
choose `lad_mesh_set_delivery(..., mode="intermediate", reason=..., unresolved=[...])`
for an existing committed revision. The saved summary identifies that result and
its limitations. This choice never establishes source agreement or bypasses the
accepted-comparison and source-checked STEP-readback export gates.

Builds use this worker and the configured CAD runtime. Inspection/measurement
use session topology and native BRep; PNG images use LAD's native Metal renderer
and are returned as MCP image blocks for visual review. Build/export/import
outputs stay in the task workspace until final commit. Stop cancels native work
and releases waiting MCP calls. The built-in Codex adapter does not install a
listener or global MCP configuration. The optional external listener exists
only while enabled in the running app and binds exclusively to 127.0.0.1.
Source files, audit snapshots and geometry input references remain
separate from the bounded initial prompt.

External builds remain speculative until `lad_commit`. Its expected state token
protects newer design state, and its idempotency key is saved with a revision
receipt so retries do not create duplicate revisions. The app reuses the
matching validated native candidate, preserves the existing part-organization
and color rules, and publishes through the same coordinated autosave writer.
External task audits retain the initiating request and public client identity,
with model and effort only when supplied. They do not invent chat messages or
Codex turns. Request text, candidate programs and source snapshots use the
existing shared hash asset table; derived media stays transient.

Failed worker calls publish a bounded `error.json` alongside stderr. Native
validation reports OpenCascade's actual per-entity status codes, the validation
stage, zero-based topology references and available bounds. Edge/face failures
also report their edge tolerance and independently calculated curve-on-surface
discrepancy and witness point when available. References are explicitly scoped
to the candidate or STEP readback; STEP topology must not be treated as feature
IDs in the live design. The app preserves these details in tool errors and the
current request's repair context, with bounded stderr as a fallback. The
message is written for the agent; where it names assembly metadata, the
report's `userMessage` is what the conversation and alerts show instead.

Native and STEP-readback validation apply a 0.0001 mm (10e-5 mm) minimum
tolerance to edges and vertices. Face tolerances, coordinates, topology,
locations and analytic surfaces remain unchanged; larger existing tolerances
are preserved. STEP import requests this precision; export declares the greatest
native tolerance, at least this floor. Translation settings are scoped to each
operation and restored afterwards. Exact BRep, shell and part-integrity checks
remain enabled. Edges read back for verification may have gaps up to the
design's own greatest tolerance plus this one. Linear STEP bounds/centroid
comparisons use at least this tolerance; surface area and volume may differ by
one millionth or, on small and thin parts, by what moving one side of a cube of
the same surface area by the linear tolerance would change.

STEP stores no curves in a surface's parameters, so its readers can misplace
faces on offset and revolved surfaces that close in a point, such as shelled
corners and round pipe bends, and faces along offset splines. When a design's
file reads back wrong, the solids responsible are written again as copies with
splines in place of that geometry, within 0.000001 mm, and verified again.
Exports check solids with such geometry one by one and write the same copies.
The design keeps its exact surfaces. A design that still fails is refused, with
the faces that do not survive a STEP file of their own.

External tools are user-managed. The bundled CAD baseline needs no extra install.
Before an optional download or installation, Codex calls `lad_request_permission`
with a specific operation and reason. The tool returns a decision only; it never
installs or executes anything. After an allowed decision, Codex performs the
operation in an isolated environment inside its task workspace. Each
new proposed operation must query the design's current choice, even after a
previous always-allow or always-deny result. Saved chat/audit decisions are not
grants. The user can change the design's choice at any time, which answers pending
requests; when it no longer allows, a built-in task's network access and its
commands end at once.
Denied/canceled requests authorize nothing; do not rephrase or retry the same operation
without new user direction. The shared runtime, global settings,
original files and paths outside the workspace stay protected. The final CAD
program must replay with bundled dependencies only. Task environments stay in the
workspace of the design's agent session, also after the design closes, and are
removed once LAD drops that session, as after 30 days without use. A design
without a file keeps its workspace only while open. Permission requests and
results use the ordinary tool audit. Codex is instructed
to use `lad_import` only for pre-existing external inputs and faithful conversions
of user sources, never geometry it creates or modifies as part of the design,
including LAD exports or newly authored SDF/mesh outputs. Generated geometry must
remain in the complete replayable CAD program. Required reference geometry and
provenance snapshots can be retained for portable replay and audit; native
preview/STEP/BREP/render outputs remain temporary. See [BUILDING.md](../BUILDING.md)
for the optional Tool Activity pane, which is hidden by default.

OpenCascade can hide a failed shell, fillet or Boolean by raising an edge's or
vertex's own tolerance to the size of the failure, and its checks then pass.
Builds that check a design while it is made therefore measure where such edges
and vertices really are, and refuse gaps above 0.1% of the solid's diagonal,
within 0.1 and 0.25 mm. A great tolerance without a gap is accepted, and a
design may be as loose as its imported parts. Saved designs display unchecked.
The same builds refuse a solid with a face that bounds nothing, such as one left
inside by a split: OpenCascade finds it valid, but STEP cannot hold it. Edges and
vertices left in a solid are accepted.

The final geometry must contain valid nonempty solids and finite positive
volume and area. Geometry is limited to 4,096 solids and bounds
within ±1,000,000 mm. The preview is capped at one million vertices/triangles
and 250,000 analytic edge segments; a design whose usual display mesh is larger
is meshed again more coarsely, and refused only if the coarsest mesh is still too
large. These output limits bound native resource
use; programs can use the full installed CAD API without an operation whitelist.
The app contains each build in a cancellable process.

OpenCascade booleans run with parallel execution enabled. The worker configures
the native OCCT thread pool and explicitly uses OCCT threads, then runs parallel
absolute-deflection BRepMesh meshing. Python itself does not serialize these
native jobs through the GIL. Very small parts may not benefit from extra threads.
A program's Python statements execute in order; an individual native kernel
job may use the configured CPU cores.

After the parallel mesher runs, extraction reads each distinct native
triangulation in one pass through OpenCascade's binary shape writer, which
emits its nodes, UV nodes, triangles and normals exactly as stored; located
instances share that reading. The arrays stay NumPy arrays through to
`mesh.bin`. The per-face audit reads indexed native triangles with
`Poly_Triangulation.Triangle(i).Get()`, avoiding the slow Python sequence
iterator over `Poly_Array1OfTriangle`. Both preserve the same vertices,
face-local boundaries, oriented winding, quality tolerances, and per-solid
ownership.

The first mesh triangulates every face with Watson except three kinds, which are
meshed in the same native model, so edges keep one discretization: large, densely
trimmed surfaces of revolution, large splines and planes with many trim nodes.

Delabella meshes large, densely trimmed spheres, tori and other surfaces of
revolution. Watson triangulates a face's trim nodes before inserting its interior
nodes, and took 1.5 s on one such sphere zone where Delabella took milliseconds.
The symmetric grid cells of these surfaces shade alike under either triangulator.
On twisted splines Delabella's different diagonals steer surface refinement
elsewhere and left some cells visibly worse, so it takes no splines in the first
mesh. Nor does it take planes, on some of which it does not finish, or extrusions,
which it leaves without triangles.

Large B-spline faces trimmed by exactly their parameter rectangle get a structured
mesh, because Watson inserts their many interior nodes one at a time. NumPy
evaluates the surface on a grid of parameter lines inside the rectangle, and a ring
of triangles joins the grid to the native nodes of each edge. A sheared chart that
closes at a seam, as on a helical sweep, is meshed in strips between rows of nodes
shifted along the shear instead, since its grid cells would be slivers. Both are
verified against the exact surface and aim well inside the native deflection and
angle, so that they look no worse. Watson meshes faces with fewer than 60 boundary nodes or 1,000 grid nodes,
located instances, and faces whose structured mesh does not verify. Retries use no
structured meshes.

Planes with at least 4,000 trim nodes, such as perforated plates, are
triangulated in NumPy. Watson's time grows with the square of a plane's
trim nodes and reached a minute for 1,600 holes; Delabella is fast on some hole
layouts and does not finish on others. The NumPy triangulation is constrained
Delaunay over the same edge discretization, takes time about proportional to the
nodes on any layout, and decides orientations exactly. From 1,000 nodes, it also
takes planes on which the chords of nearly touching edges cross, where Watson may
not finish, and every plane that Delabella would mesh in a retry. Edges whose
chords cross first get more nodes, for every face they bound, until they do not.
A plane of any size is triangulated this way where the native mesher's healing
cannot part such chords, as where a hole touches the rim of its face in a point.

A face whose native mesh fails the display audit is meshed again with the next
setting, together with the faces sharing its edges. BRepMesh reuses the meshes of
the faces around that patch and reads the discretization of the edges they share
from them, so the patch meets them without cracks; faces outside it keep their
accepted meshes and are not audited again. If healing still changes a shared
edge, the face's group is remeshed whole: the solids sharing native faces or edges
(located instances and split solids). Other groups keep their first mesh. The
independent Delabella triangulator, with Watson for extrusions, is tried at the
original angle before a finer boundary angle, which multiplies the triangles of
long curved trims. No face may
stay coarser than the setting that passes, so a finer angle or deflection remeshes
the whole group, but a finer angle only once the failed face passes it alone, with
the edges its patch would give it. A face whose first mesh used Delabella or was
structured then tries Watson alone at the original angle.

Some faces fold at every one of these settings: spheres and cones trimmed close
to their pole or apex, and strongly twisted or waved splines. As a last attempt
the group is meshed as at first, and only the faces that still fold are refined
on their exact surface, by splitting the inward facets' interior edges. On
steep, wavy surfaces a few slivers fold however often they are split. Such a
fold is accepted if every repaired cell lies on the surface and the fold is no
wider than the deflection that would display its face alone; the cells around it
cover it.

A solid that touches itself in a point, such as a ball cut flat whose hole
touches the rim of the flat from inside, is displayed as it is. One that touches
itself along a line, such as a plate whose blind hole touches its side, has no
wall there. The kernel often accepts such a solid, and LAD then does too; where it
cannot be meshed or saved, the error names the line and asks for a wall.

## CAD programs

A design's `script` contains at most 200,000 UTF-8 bytes. The script is ordinary
Python, with `cq` (CadQuery), `math`, and `np` (NumPy) already available. It may import any installed modules,
including `OCP`, and use normal functions, classes, loops and the full installed
CAD APIs. There is no restricted operation list or Python AST subset. Define
the final CAD object as the variable `result`:

```python
from OCP.BRepPrimAPI import BRepPrimAPI_MakeBox

# Direct OpenCascade TopoDS shapes are accepted, as are cq.Shape and Workplane.
body = cq.Shape.cast(BRepPrimAPI_MakeBox(20, 12, 6).Shape())
rounded = cq.Workplane("XY").newObject([body]).edges("|Z").fillet(1)
loft = cq.Workplane("XY").circle(3).workplane(offset=8).rect(4, 5).loft()
result = cq.Assembly(rounded, name="body")
result.add(loft, name="loft", loc=cq.Location((30, 0, 0)))
```

CadQuery cleans the result of a Boolean or extrusion by default, merging faces
it split. OpenCascade breaks some solids there, such as a block with a ball's
dimple in its -X side. While a program runs, the worker measures a cleaned solid
whose tolerances grew, and keeps the uncleaned one if its boundary has a gap
(see above); every other clean step is CadQuery's own. Merged spline edges can
still fail the exact checks, whose error then suggests `clean=False`.

OpenCascade's tapered extrusion crashes on some outlines with splines, such as
an airfoil drawn as one closed spline, and fails on most others. Nothing tells
which before it runs, so while a program runs `tapers.py` makes the tapered
extrusions and cuts of such outlines over a set distance: the section at each
height is the outline inset by the height times the tangent of the taper, with
rounded corners where it grows and mitred ones where it shrinks, as
OpenCascade makes them. Tapered cuts of such outlines through a solid or up to
a face are refused by line. Outlines of lines, arcs and ellipses stay with
OpenCascade.

OpenCascade also crashes on text in a font it could not open, which nothing
reports: one without outlines, such as Apple Color Emoji, or any font at a size
of zero. While a program runs, OpenCascade's font and text builder classes, which
CadQuery uses too, check that the font is open and raise an error by line.

The result may be a CadQuery Shape, a Workplane containing shapes, a CadQuery
Assembly, or a raw `OCP.TopoDS.TopoDS_Shape`. Assemblies convert to compounds
with their child and root locations applied and their named hierarchy retained
in preview metadata; disconnected bodies remain separately selectable, and so do the
solids of a CompSolid, which share faces. A group may be empty beside other parts, but
an Assembly part must hold a solid. The final result must contain valid closed solids with
nonzero finite volume. Construction wires and sheet faces can be used while
modeling, but must be converted to solids or excluded from `result` before STEP
export. The same 4,096-solid, bounds and preview limits apply. STL/OBJ imports have
no separate 20,000-face cap; file-size and preview resource limits still apply.

The macOS app starts CAD programs through `sandbox-exec` using `script.sb`.
This denies networking and process creation, allows reads only from the
installed runtime, worker, system libraries/fonts and build directory, and
allows writes only within that build directory. File metadata is visible only
for those paths and their ancestors, and neither symbolic links nor clones can
be created. Other processes, including their arguments and environments, are
hidden. The worker receives a small environment allowlist without ambient API keys. The
interpreter and dependencies come from LAD’s managed runtime, provisioned offline from the bundled payload.
Font construction is supported using installed
system fonts. Runtime paths are provided as profile parameters rather than
embedded user paths.

A program can write anything its worker can, including stderr and the worker's
error report. As it starts the program, the worker therefore leaves a FIFO,
`.program`, which the sandbox lets nothing remove. The app takes a failure for
one of LAD's own installation only while there is none, and otherwise goes by the
worker's `failureKind`: a design's failure can be repaired by changing its
program.

A crash of OpenCascade ends the worker without a report. The app tells it from
the signal macOS reports, unless the app stopped the worker itself, and counts it
as the design's failure once the program has started, or in a verification of its
geometry. Python's `faulthandler` writes the stacks to stderr as the process
crashes, from which the app names the program's line. A worker ended by any other
signal, such as SIGKILL when memory runs out, says nothing about the design.

The native process runner enforces a 10-minute deadline, which doesn't count
time the Mac sleeps, and cancellation with SIGKILL. Mesh operations are told the
deadline: a final comparison stops measuring 45 seconds before it, and 10
seconds before it the process ends with the result written so far, even inside a
native call. The runner also stops a program that writes more than 8 GB, plus
room for each imported input's copy, that adds more than 10,000 entries to its
build directory or makes a folder there the app cannot list, or whose memory
footprint exceeds three quarters of the Mac's physical memory. Writes are
macOS's count for the process, which includes resource forks and files since
deleted or rewritten; the sandbox denies reserving space without writing it.
Real designs write up to about 120 MB, twice what they leave. The app deletes
the directory whatever the program did to its contents: the sandbox keeps the
program from changing the directory's mode, its lease file and access control
lists.

No engine process outlives LAD, whether LAD quits, crashes or is force-quit, and
whatever the program does. `EngineProcessGuard` launches each one through a shell
that forks a watcher outside the sandbox and then becomes the process itself. The
watcher waits on a pipe only LAD holds open and kills the process once it closes.

Python model files, including stderr logs, have a hard 512 MB (512,000,000-byte)
per-file limit. Geometry inputs, STEP verification, exports and native BREP
artifacts share that limit. On completion the app accepts only bounded regular
output files, rejects symbolic links and hardlinks, verifies private native
solid paths and STEP delimiters, and reads only a bounded diagnostic tail on failure.
The sandbox fails closed if its tool or profile is unavailable. Direct CLI
calls execute Python normally; apply equivalent process isolation when using
the worker outside LAD with untrusted scripts.

FeatureScript is not executed by this worker. A FeatureScript import is a
translation into CadQuery/OCP Python, with the original source retained by the
app. A completed source translation must describe its fidelity accurately.

## Tests

Normal geometry tests cover primitives, booleans, profiles, patterns, shells,
fillets, chamfers, transforms, Bezier and nonuniform geometry, lofts, sweeps,
direct OCP, transformed nested assemblies,
multi-solid selection, per-part edge ownership, stable named identities across
reparenting, script diagnostics and actual STEP reimport.
Candidate-validation checks reject sampled-valid curved defects and lossy
STEP conversion before publishing previews, and remove temporary STEP files.
Deferred-export checks ensure native session artifacts omit display triangulations, export never reruns the program
or mesher, and fast mesh extraction matches CadQuery's vertex data and winding.

Opt-in macOS integration tests check text/font construction inside the
real native sandbox and verify denial of external reads/writes, metadata,
symbolic links, sockets and subprocesses. Run these outside another sandbox:

```sh
LAD_RUN_SANDBOX_TESTS=1 .build/cad-runtime/arm64/expanded/python/bin/python3 -m unittest discover -s Engine/tests -v
```

The preview preserves per-face vertex ranges and oriented triangle winding.
SceneKit can smooth normals within a curved face without smoothing sharp CAD
edges. STEP is exported from the exact solid, independently of preview quality.

`requirements.txt` pins the top-level tested engine version. The full tested
Python 3.14 / Apple Silicon environment is in `requirements-lock.txt`. CadQuery
and its dependencies are third-party packages; their licenses remain applicable.

Saved revisions carry one optional `validated_hash` field. The worker computes
SHA-256 over the program, units, ordered input identities/formats, exact required
input bytes, runtime versions, and the worker's explicit `VALIDATION_RULES_VERSION`,
which is bumped only when validation or the geometry it validates changes, so
unrelated worker edits keep saved receipts. Titles, summaries and input
display names are excluded, matching validated candidate reuse at final commit. A matching receipt skips exact BRep/shell checks
and STEP roundtrip validation during replay. Missing or changed hashes require
full validation, which a preview may complete after display; only a successful
build or verification returns a new receipt. This is an
accidental-change detector, not an authenticity mechanism or proof that Python
is deterministic. Replay keeps its process sandbox, solid-only and size limits,
finite analytic measurements, and app-side preview/topology checks. Native
geometry, topology and meshes never enter design files; only the app's local
viewport geometry cache keeps verified copies. No local receipt database is
used. New receipts are autosaved with the revision.
