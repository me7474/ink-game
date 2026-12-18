# Ink Turf Shooter (working title)

Roblox team shooter where you paint the map in your team's ink. The full design is in the project spec.

**Current milestone: 1, paint prototype (single player).**

## Files

| Path in repo | Goes in Studio | Type |
|---|---|---|
| `src/shared/Config/Teams.lua` | `ReplicatedStorage/Shared/Config/Teams` | ModuleScript |
| `src/shared/Config/Paint.lua` | `ReplicatedStorage/Shared/Config/Paint` | ModuleScript |
| `src/shared/PaintGrid.lua` | `ReplicatedStorage/Shared/PaintGrid` | ModuleScript |
| `src/client/Paint/PaintRenderer.lua` | `StarterPlayer/StarterPlayerScripts/Paint/PaintRenderer` | ModuleScript |
| `src/client/Paint/InkShader.lua` | `StarterPlayer/StarterPlayerScripts/Paint/InkShader` | ModuleScript |
| `src/client/Paint/InkMesher.lua` | `StarterPlayer/StarterPlayerScripts/Paint/InkMesher` | ModuleScript |
| `src/client/Paint/MeshInk.lua` | `StarterPlayer/StarterPlayerScripts/Paint/MeshInk` | ModuleScript |
| `assets/textures/*.png` | upload to Roblox (see "3D ink") | images |
| `src/client/Paint/PaintPrototype.client.lua` | `StarterPlayer/StarterPlayerScripts/Paint/PaintPrototype` | LocalScript |
| `tools/CreatePaintTestArea.lua` | paste into the Command Bar | (not a script) |
| `tests/` | not used in Studio | Luau CLI tests |

`Shared`, `Config` and `Paint` are plain Folders.

### What each part does

- **PaintGrid** (shared): the ownership grid. One `buffer` of `uint8` per surface (0 = neutral, 1 = team A, 2 = team B). It converts world position ↔ uv ↔ cell ↔ pixel and keeps per-team cell counts up to date as cells change, so reading coverage never loops over cells. It provides the spec's API: `worldToCell`, `cellToPixel`, `paintCircle`, `getCellAt`, `countCoverage`. From Milestone 2 the server runs the same module.
- **PaintRenderer** (client): one `EditableImage` per surface, shown with a `SurfaceGui` and an `ImageLabel` on the paint face. If an image can't be created, that surface falls back to colored tiles, one per grid cell. It also has a debug overlay that draws the ownership grid on top of the paint.
- **MeshInk** and **InkMesher** (client): the default renderer. Ink is real 3D geometry, lit by the engine (see "3D ink" below).
- **InkShader** (client): the image renderer's look. It is also used to stamp splat shapes for the mesh renderer.
- **PaintPrototype** (client): the Milestone 1 driver. It handles click-to-paint and the coverage overlay. Milestone 2 replaces it with networked paint.

## Setup

### Option A: Rojo
1. Install Rojo 7 and the Rojo Studio plugin.
2. Run `rojo serve` in this folder, then click **Connect** in the Studio plugin.

### Option B: Studio only
Create the folders and scripts from the table above. Use the matching types: a `.client.lua` file is a LocalScript, a plain `.lua` file is a ModuleScript. Name each one without the extension, then paste in its contents.

### Both options
1. Open a Baseplate place. Paste all of `tools/CreatePaintTestArea.lua` into **View → Command Bar** and press Enter. This creates `Workspace.PaintTest` with:
   - a 96×96 floor (`Paintable` + `Scoring`, `PaintFace = Top`)
   - a 40×16 wall (`Paintable` only, `PaintFace = Front`)
   - a spawn
2. Turn on EditableImage: **Game Settings → Security → Allow Mesh / Image APIs**. You need to save the place to Roblox first. Roblox's docs say published games need this setting. If images fail in Studio, turn it on there too. When the API is blocked, the game still runs: every surface shows tiles instead, and the overlay reports them as "fallback".

## How to test (Play Solo)

Press **Play** (F5). A stats panel appears in the top-left.

| Input | Action |
|---|---|
| Hold left mouse | Paint where you point |
| `Q` | Switch team |
| `[` / `]` | Brush smaller / bigger |
| `G` | Toggle the ownership-grid overlay |
| `P` | Splat storm: 200 random splats, with the time printed to Output |
| `R` | Reset all paint |
| `O` | Turn the floor image a quarter turn (calibration, clears floor paint) |

Check these:
1. **Splats land under the cursor** on both the floor and the wall. If they appear mirrored or rotated on the floor, see "Known unknowns" below.
2. **Coverage % changes** as you paint the floor. Painting the wall should *not* change it, because the wall isn't tagged `Scoring`.
3. **The grid matches the visuals.** Press `G`: the darker blocks (grid cells) should sit under the smooth circles.
4. **The counters stay correct.** After `P`, Output shows no "count mismatch" warnings.
5. **Fallback works.** Set `ForceFallbackRenderer = true` in `Config/Paint`, then play again. Painting now shows blocky tiles, and coverage still works.
6. **Performance.** Press `P` a few times. The panel shows the time per paint and the total EditableImage pixels against the budget.

## Running the grid tests (optional, outside Studio)

```bash
tests/run.sh path/to/luau
```

This uses the standalone [Luau CLI](https://github.com/luau-lang/luau/releases) and small mocks of `Vector3` and `CFrame` to test PaintGrid's math: coordinate round-trips, circle painting, count bookkeeping against a full recount, edge clipping, coverage filtering and `getCellAt`. It also tests InkMesher: the outline area matches the splat, triangles face up, rim normals point outward, flat areas are merged, chunk borders match exactly, two teams meet with no gap, and noisy paint stays under the triangle limit. And it tests InkShader: flat ink keeps the exact team color, lit rims are brighter, the shadow falls on the right side, splat shapes are deterministic, and shading part of a surface matches shading all of it.

## Known unknowns

- **Top-face orientation.** Roblox doesn't document which way a SurfaceGui's "up" points on a part's Top face. `TopFaceRotation` in `Config/Paint.lua` (quarter turns, 0 to 3) sets it. Testing in Studio showed **1** is correct. If floor splats ever stop landing under the cursor, press `O` in play until they do, then put the number the overlay shows into the config. Ownership and coverage are unaffected either way; only the picture is.
- Roblox uploads only **one displayed EditableImage per frame**. Painting many surfaces in one frame shows up over several frames. Fewer, larger floor parts (up to 128 studs at 8 px/stud) help.

## Image quality and memory

`PixelsPerStud` in `Config/Paint.lua` sets how sharp the paint looks. It is 8; the spec suggested 4, which looked blurry and stair-stepped up close. Each doubling uses 4× the memory:

| px/stud | Max part side | Memory for a 96×96 floor | Memory for the 150×250 reference arena floor |
|---|---|---|---|
| 4 | 256 studs | 0.6 MB | 2.4 MB |
| 8 | 128 studs | 2.4 MB | 9.6 MB |

`MaxTotalPixels` (4.2M px, about 16 MB) caps the total; surfaces past it fall back to tiles. Phones may need 4 px/stud; that's for the Milestone 9 mobile pass.

## 3D ink (default renderer)

`Config/Paint.Renderer = "Mesh"` draws ink as thin 3D geometry 0.02 studs above each surface. Roblox lights it like any other part, so it gets:
- highlights and sky reflections that move with the camera
- real shadows on the ink
- the material's surface texture
- edges that are smooth at any distance, with no pixels

How it works:
- Splats are stamped into a per-surface mask (2 samples per stud).
- `InkMesher` blurs each team's mask and traces the outline with marching squares, so edges are smooth curves.
- Inside the outline it builds a rounded bead, `Thickness` studs tall. Normals come from the bead's slope, so chunks join without seams. Flat areas are merged into long quads.
- Each surface is split into 16×16-stud chunks, with one `EditableMesh` + `MeshPart` per chunk per team. Chunks touched by paint are rebuilt within `RebuildMsPerFrame`.
- **Only recently painted chunks use editable memory.** A chunk that hasn't changed for `FreezeAfterSeconds` (1 s) is frozen: `AssetService:CreateDataModelContentAsync` turns its mesh into read-only content, `MeshPart:ApplyMesh` swaps that onto the part, and the EditableMesh is destroyed. Painting a frozen chunk builds a fresh EditableMesh from the mask. So the budget depends on how much is being painted at once, not on how much of the map is covered. If the budget does fill up, idle chunks freeze right away and new paint waits a frame or two.
- The ink MeshParts have `CanCollide`, `CanQuery` and `CanTouch` off, so raycasts and movement only ever hit the real surfaces.
- If this client can't create EditableMeshes, each surface falls back to the image renderer, then to tiles.

Settings are in `Config/Paint.Mesh`: sample density, chunk size, edge softness, thickness, material, reflectance, texture scale, time budget.

### Making it look wet: the "Ink" material

The repo has original, seamlessly tiling textures, made by `tools/make_ink_textures.py`:
- `assets/textures/ink_normal.png`: liquid ripples (tangent-space, OpenGL format, which is what Roblox expects)
- `assets/textures/ink_roughness.png`: mostly very smooth

To use them:
1. In Studio, open **View → Asset Manager → Bulk Import** and import both PNGs. Copy their asset IDs.
2. In Explorer, right-click **MaterialService → Insert Object → MaterialVariant**. Set:
   - `Name` = `Ink`
   - `BaseMaterial` = `SmoothPlastic`
   - `NormalMap` = the normal map ID
   - `RoughnessMap` = the roughness map ID
   - `StudsPerTile` = 4
   
   Leave `ColorMap` empty so the team color shows.
3. Set `Config/Paint.Mesh.MaterialVariant = "Ink"`.

This lives in the place file, not in Rojo, so save the place.

For the shiniest result, use **Lighting → Technology = Future** and keep `EnvironmentSpecularScale` at 1.

To preview the geometry outside Studio, run this. It's a rough software render from two angles, not Roblox's lighting:

```bash
INK_MESH_DUMP=1 tests/run.sh path/to/luau | python3 tests/preview_mesh.py mesh.png
```

The freeze/thaw logic is tested in `tests/MeshInk.spec.luau` against a simulated AssetService with a hard mesh budget and async calls. The tests cover:
- painting a whole floor with room for only 6 editable meshes (and with room for 1)
- painting during a freeze
- erasing everything
- a randomized stress run

They check that the budget is never exceeded, every chunk ends up showing its latest paint, idle chunks freeze, and nothing leaks.

### Not verified yet (needs Studio)
- **Freezing on real clients:** the docs describe `CreateDataModelContentAsync` failing when a "server storage budget" is exhausted, and don't say what limits apply on clients. If it fails, the panel shows "freeze failures" and those chunks stay editable.
- **Performance on real clients:** watch the panel's "Ink meshes" line (rebuild ms, queued chunks). One chunk rebuild is a few ms of Luau plus the engine's mesh upload.
- **Mesh bounds:** I keep each mesh's bounds fixed (two tiny hidden triangles at opposite corners) so the MeshPart never rescales when the ink changes. The docs don't say how MeshParts react to bounds changes, so this is a precaution.
- **The normal map needs tangents:** Roblox's docs say normal maps need mesh tangents. If the "Ink" material's ripples don't show, runtime meshes probably don't get them. Then we'd fake ripples in geometry or drop the texture.
- **Editable memory on phones:** each chunk with ink is one EditableMesh. The device budget is unknown, so check during the mobile pass.

## Image renderer look (Renderer = "Image")

This is the fallback when EditableMesh isn't available. Roblox doesn't let game scripts set `SurfaceAppearance` normal or roughness maps at runtime: those properties are `PluginSecurity`. So an image can't have real reflections. Instead, `InkShader` bakes the lighting into the paint image:

- Each image surface keeps a per-pixel team mask. Splats are stamped into it with wobbly edges and a few droplets. Each splat's shape comes from its position, so every client draws it the same way.
- A blur of the mask gives a height field: raised in the middle, sloping down at the edges. The shader lights that with the sun's direction (`Lighting:GetSunDirection()`). The result is highlights on rims facing the sun, darker rims facing away, and a soft drop shadow on the bare floor.
- Flat ink interiors are exactly the team color.
- Re-shading is queued and spread across frames: `ShadePixelsPerFrame` in `Config/Paint`. The panel shows the ms per frame it costs and how many pixels are waiting.

Tune it with `Config/Paint.Look`: rim width, bump, highlight strength and tightness, rim darkening, shadow, edge wobble, droplets. The highlights are baked in, so they don't slide as the camera moves.

To preview the shader outside Studio (writes a PNG):

```bash
INK_PREVIEW=1 tests/run.sh path/to/luau | python3 tests/preview.py ink.png
```

## Changes from the spec layout
- Added `Shared/Config/Paint.lua` to hold paint settings: pixel and cell density, the pixel budget, tag names.
- Default `PixelsPerStud` is 8 instead of the suggested 4 (see above).
- **Ink is rendered as 3D meshes by default** (`Renderer = "Mesh"`), not EditableImage as section 4.2 of the spec says. The EditableImage renderer is kept as the fallback. Approved by the developer for the shiny, camera-reactive look.
- `PaintRenderer` is a ModuleScript rather than a LocalScript, so other client scripts can call it. The prototype LocalScript drives it for now; Milestone 2's networking will too.
