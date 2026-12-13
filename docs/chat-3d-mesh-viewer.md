# On-Demand 3D Mesh Viewer

Provider Hub Desktop includes a native, local 3D mesh viewer (`Source/ChatMeshViewer.swift`) so you can inspect 3D exports and `visual-verify` geometry studies directly from Chat and Code sessions without copying assets into chat history, Blackboard attachments, or model context.

## Supported formats

- **glTF 2.0**: binary `.glb` and JSON `.gltf` (embedded `data:` URIs or external `.bin` and texture files confined to the asset's folder)
- **Wavefront**: `.obj` (including quad/n-gon faces and `.mtl` materials via ModelIO)
- **Universal Scene Description**: `.usdz`, `.usd`, `.usda`, `.usdc`
- **Manufacturing / scan meshes**: `.stl` and `.ply`
- **SceneKit / Collada**: `.dae` and `.scn`

Assets larger than 256 MB or `.gltf` files referencing paths outside their own directory (parent traversal, symlinks escaping the asset folder, or remote URLs) are refused cleanly before decoding.

## Opening a mesh

- **Transcript file links**: Click any Markdown link or path to a supported 3D file in a message (for example `[hull.glb](hull.glb)` or `.checks/lessons/01_problem.obj`).
- **Changed-file rows**: Click **Preview 3D** beside **Reveal** on tool-call `changedFiles` rows and collective turn-change summaries (`ChatTurnChangesRow`).
- **Attachment chips**: Supported 3D files display a `cube` glyph and open in the 3D viewer when clicked.
- **Live iteration**: Keep the floating viewer window open while the transcript streams; click **Reload** after an agent re-exports an asset, or drag/open another local 3D file onto the viewer.

Opening or reloading a file reads it in place on disk and never mutates the source asset or sends bytes to a provider.

## Diagnostic modes & topology HUD

The viewer's modes mirror `visual-verify` inspection passes:

- **Lit**: Physically based materials under neutral 3-point studio lighting and a soft studio environment map (synthesizing display normals automatically when an export omits vertex normals while keeping `Normals —` in the HUD).
- **Clay**: Neutral matte studio clay to judge primary silhouette, bevel highlights, boolean junctions, and unintended flats or dents without texture distraction.
- **Normals**: World-space RGB normal map (`[-1, 1] → [0, 1]`) to spot normal skew, hard/smooth splits, and flipped patches.
- **UV Checker**: High-contrast 16×16 procedural checker grid to inspect texel density and stretching; geometries without texture coordinates render in solid amber/yellow (`UVs —`).
- **Overlays & cameras**: Toggle **Wire** (rendered triangle wireframe), **Bounds** (world-space AABB), **Cull** (single-sided backface culling to expose inside-out faces), and snap between **Iso**, **Front**, **Right**, and **Top** views with proportional near/far clip planes for micro props through kilometre-scale scenes.

The bottom HUD reports format, byte size, mesh/primitive/material counts, triangle and vertex totals (plus welded unique vertex count), normal and UV presence, world dimensions/diagonal/AABB bounds, and an edge-incidence topology audit (`Watertight` status, connected shells, open boundary edges, non-manifold edges, winding reversals, and zero-area degenerate triangles).

## Checking a rig

Use the 3D viewer to inspect the exported surface. To check the skeleton and the controls that move it, run `vv rig character.blend --out .checks/rig` with a version of `visual-verify` that includes `rig`. Open `.checks/rig` in **Inspector → Evidence**. Select **Rig** in the sheet menu to compare the skeleton views when provided. The inspector reads only the report and selected image.

Search for `RIG_` or a bone name. To isolate `shin.L` from similarly named bones such as `shin.L.001`, right-click a finding and choose **Filter by this subject**. Choose **Filter by this code** to compare the same check across bones. You can narrow either result with text search. Click the filter's × to remove it.

An export can pass its skeleton checks without proving the original IK, constraints or drivers work. Evidence flags this distinction for GLB, glTF and FBX. Check the source rig and scrub through both sides of a bend, especially near full extension. If the report lists a sampling gap, resolve it before treating the run as complete.

See [`docs/chat.md`](chat.md) for the **Evidence** inspector tab (`visual-verify` `report.json` and contact sheets) and [`docs/chat-image-inspection.md`](chat-image-inspection.md) for bounded `view_image` agent crops.
