-- ReplicatedStorage/Shared/Config/Paint (ModuleScript)
-- Tunables for the paint system. Shared by client and server so both sides
-- build identical grids.

return {
	-- Visual resolution of the EditableImage on each surface. 8 px/stud gives
	-- smooth splat edges; 4 looks blurry/stair-stepped up close but uses 1/4 of
	-- the memory. Memory per surface = width * height * PixelsPerStud^2 * 4 bytes.
	PixelsPerStud = 8,

	-- Gameplay resolution of the ownership grid (coarser than the visuals).
	CellsPerStud = 1,

	-- EditableImage hard limit (per Roblox docs: max 1024x1024).
	-- Surfaces bigger than MaxImageSize / PixelsPerStud studs (128 at 8 px/stud)
	-- get a lower pixel density and a warning; split them in the map instead.
	MaxImageSize = 1024,

	-- Client-side cap on the total EditableImage pixels for the whole map.
	-- Surfaces past this budget use the low-res tile fallback.
	-- 4,194,304 px = 4 full 1024x1024 images (~16 MB of RGBA).
	MaxTotalPixels = 4 * 1024 * 1024,

	-- Quarter turns applied to the SurfaceGui canvas on Top / Bottom faces.
	-- Roblox doesn't document their orientation, so this was set by testing
	-- in Studio (1 = correct). If it ever breaks, press O in the prototype to
	-- cycle 0-3 and put the value that works here.
	TopFaceRotation = 1,
	BottomFaceRotation = 0,

	-- "Mesh": ink is real 3D geometry, lit by the engine (moving highlights,
	-- reflections, material texture, no pixels). Falls back to "Image" per
	-- surface if EditableMesh isn't available.
	-- "Image": flat EditableImage with baked shading (Look below).
	Renderer = "Mesh",

	Mesh = {
		-- Outline detail. Triangles for the same paint: 4 -> ~2.7x, 2 -> 1x,
		-- 1 -> ~0.3x (blobby, loses the paint look). Only recently painted chunks
		-- hold editable memory (see FreezeAfterSeconds), so this mostly sets how
		-- much each actively painted chunk costs, not the whole map.
		SamplesPerStud = 2,
		-- Chunk size. Smaller = less editable memory per hot chunk and faster
		-- rebuilds, but more MeshParts.
		ChunkStuds = 16,
		-- Chunks that haven't been painted for this long are frozen: their
		-- EditableMesh becomes read-only content and stops counting against the
		-- device's editable memory budget. Painting them again thaws them.
		FreezeAfterSeconds = 1,
		EdgeSoftness = 1, -- samples of blur: how rounded edges and blobs are
		Thickness = 0.2, -- studs: height of the ink bead
		Lift = 0.02, -- studs above the surface (avoids z-fighting)
		Material = "SmoothPlastic", -- any Enum.Material name
		MaterialVariant = "", -- name of a MaterialVariant in MaterialService, e.g. "Ink"
		Reflectance = 0.12, -- sky reflections, 0..1
		StudsPerTile = 4, -- UV scale for material textures
		RebuildMsPerFrame = 4, -- time budget for rebuilding chunks each frame
	},

	-- Image renderer look (client only, see Paint/InkShader). Lighting is baked
	-- into the paint image: raised rims, highlights, a drop shadow.
	-- Wobble and Droplets also shape splats in the Mesh renderer.
	Look = {
		EdgeSoftness = 3, -- px: width of the rounded rim (at 8 px/stud, 3 = ~0.4 stud)
		Bump = 3, -- how steep the rim looks
		Specular = 1, -- highlight strength
		Shininess = 16, -- higher = smaller, sharper highlights
		RimDarken = 0.25, -- darker outer rim, 0 = off
		ShadowPixels = 2, -- drop shadow offset
		ShadowStrength = 0.35, -- 0 = no shadow
		Wobble = 0.22, -- irregular splat edges, 0 = perfect circles
		Droplets = true, -- small drops around splats
	},

	-- Max pixels re-shaded per frame across all surfaces. Bigger paint bursts
	-- spread over several frames instead of causing a hitch. Measured outside
	-- Roblox: ~0.4 ms per 1000 px interpreted, ~0.1 ms with native codegen.
	-- One 3-stud splat at 8 px/stud is ~5000 px.
	ShadePixelsPerFrame = 20000,

	-- Set true to force the tile fallback everywhere (for testing it).
	ForceFallbackRenderer = false,

	-- CollectionService tags and attributes (see spec section 4.1).
	PaintableTag = "Paintable",
	ScoringTag = "Scoring",
	SurfaceIdAttribute = "SurfaceId",
	PaintFaceAttribute = "PaintFace",
	DefaultPaintFace = "Top",

	-- PaintGrid.getCellAt: how far above a paint face (studs) a point can be
	-- and still count as "standing on" it, and how far below (inside the part).
	SurfaceMaxHeight = 4,
	SurfaceMinHeight = -0.5,
}
