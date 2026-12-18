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
| `src/client/Paint/PaintPrototype.client.lua` | `StarterPlayer/StarterPlayerScripts/Paint/PaintPrototype` | LocalScript |
| `tools/CreatePaintTestArea.lua` | paste into the Command Bar | (not a script) |
| `tests/` | not used in Studio | Luau CLI tests |

`Shared`, `Config` and `Paint` are plain Folders.

### What each part does

- **PaintGrid** (shared): the ownership grid. One `buffer` of `uint8` per surface (0 = neutral, 1 = team A, 2 = team B). It converts world position ↔ uv ↔ cell ↔ pixel and keeps per-team cell counts up to date as cells change, so reading coverage never loops over cells. It provides the spec's API: `worldToCell`, `cellToPixel`, `paintCircle`, `getCellAt`, `countCoverage`. From Milestone 2 the server runs the same module.
- **PaintRenderer** (client): one `EditableImage` per surface, shown with a `SurfaceGui` and an `ImageLabel` on the paint face. If an image can't be created, that surface falls back to colored tiles, one per grid cell. It also has a debug overlay that draws the ownership grid on top of the paint.
- **InkShader** (client): makes the paint look like thick, glossy ink (see "Ink look" below).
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

This uses the standalone [Luau CLI](https://github.com/luau-lang/luau/releases) and small mocks of `Vector3` and `CFrame` to test PaintGrid's math: coordinate round-trips, circle painting, count bookkeeping against a full recount, edge clipping, coverage filtering and `getCellAt`. It also tests InkShader: flat ink keeps the exact team color, lit rims are brighter, the shadow falls on the right side, splat shapes are deterministic, and shading part of a surface matches shading all of it.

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

## Ink look

Roblox doesn't let game scripts set `SurfaceAppearance` normal or roughness maps at runtime: those properties are `PluginSecurity`. So paint can't have real reflections. Instead, `InkShader` bakes the lighting into the paint image:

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
- `PaintRenderer` is a ModuleScript rather than a LocalScript, so other client scripts can call it. The prototype LocalScript drives it for now; Milestone 2's networking will too.
