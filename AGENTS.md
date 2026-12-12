# LAD project instructions

## General

- Don't update this file unless explicity asked to do so.
- LAD supports Apple Silicon (`arm64`) only. Build, package and test that architecture exclusively; do not add support for other architectures.
- This project is in early development. There is no need for backward compatibility with prior revisions of the software. This remains true as long as this instruction is in this file. When the software is more mature, this instruction will be replaced with an instruction to ensure backward compatibility between software revisions.
- When working on a feature, don't change ancillary items that are not directly related to the feature. If in doubt, ask.
- Don't babble in documents. Only update documents with information that is pertinent to the long term understanding of LAD's architecture and codebase.
- Identify the actual invariant before “fixing” a race. Not every possible ordering is a bug.
- Do not put internal protocol or build-profile terminology or descriptions into the UI or the top README.md.
- When restarting LAD, do not save open designs. Files are autosaved already.
- Do not byline commits with co-authorship claims. Don't talk about it.
- When asked to make a change, make the change in a new temporary workspace, and commit the change to the current branch when done.
- Code must compile cleanly without errors or warnings.

## Naming

- Use **Project** internally for a LAD document and its state and lifecycle. Apply this consistently to source filenames, types, data structures, functions, properties, variables, tests, preference keys, and scene/restoration identifiers. Do not introduce interchangeable `Design` names for these concepts.
- Use **Design** in all app-owned UI referring to the same document or CAD artifact, including menus, labels, dialogs, help, accessibility text, progress, status, and errors. Translate internal Project terminology at the UI boundary rather than exposing internal names directly.
- This naming rule does not rename externally owned SDK/API identifiers, externally required file/schema/protocol names, user-authored content, or the ordinary verb “design.” Existing app-owned identifiers and persisted keys are not exceptions. Keep the `.lad` suffix and the top-level `project.json` filename.

## UI

- Don't state with labels or prompts the default/obvious/expected behavior in the UI.
- Keep viewport mouse and keyboard control instructions in the dedicated nonmodal LAD Help window, opened from Help → LAD Help (⌘?). Reuse one help window, keep it out of Project state and session restoration, and support normal native close/reopen behavior. Settings contains configuration rather than the viewport controls guide.
- All LAD branding icons (application, project documents, and the iCloud folder badge) must use the single logo rendered by `Scripts/make-icon.swift`: the `cube.transparent.fill` symbol with light weight in the `Palette.accent` gold. Do not use an alternate cube or letter emblem. The application icon places the logo on a graphite rounded square that fills the macOS app icon grid, so macOS never adds its gray backdrop; never replace the icon at runtime. Design files keep the bare logo, and the iCloud folder badge draws it on the system folder.
- Let macOS supply `.lad` file icons from the app's document-type registration; never write per-document custom-icon metadata. For the ordinary iCloud LAD folder, apply the custom icon only when Finder's persistent custom-icon flag is absent, preserving existing user icons across launches. Serialize this folder-only AppKit work on the main actor after file coordination, without blocking autosave.

## UI verification

- A UI change is not done until you have looked at it. Render the changed surface to an image in a temporary test and view it. A clean build and passing tests say nothing about what the user sees.
- Render the surface as it ships: in its real window or pane, with its real insets, scroll view, appearance and representative content. A component that is right on its own can be wrong in its host.
- Exercise every interaction the change touches (select, drag, scroll, resize, find, hover, focus, appearance changes). Capture what the window keeps afterwards, not only a fresh full redraw, which hides partial-redraw bugs.
- Check the extremes: narrowest and widest sizes, empty and very long content, and every kind of content the surface can show.
- Back each UI fix with a test that draws and checks pixels at known positions, using sentinel colors rather than reference images. Confirm the test fails without the fix.

## Design file context

- CadQuery/OCP Python programs are the only design-construction interface. Do not reintroduce feature-node graph generation, schema fields, validation, or execution. Programs assign their final geometry to `result`.
- Never inline source or design file contents in a Codex prompt. This includes attached files, historical source snapshots, and the current model's saved program.
- Send file references and brief metadata instead.
