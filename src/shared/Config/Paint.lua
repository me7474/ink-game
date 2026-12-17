-- ReplicatedStorage/Shared/Config/Paint (ModuleScript)
-- Tunables for the paint system. Shared by client and server so both sides
-- build identical grids.

return {
	-- Visual resolution of the EditableImage on each surface.
	PixelsPerStud = 4,

	-- Gameplay resolution of the ownership grid (coarser than the visuals).
	CellsPerStud = 1,

	-- EditableImage hard limit (per Roblox docs: max 1024x1024).
	-- Surfaces bigger than MaxImageSize / PixelsPerStud studs (256 at 4 px/stud)
	-- get a lower pixel density and a warning; split them in the map instead.
	MaxImageSize = 1024,

	-- Client-side cap on the total EditableImage pixels for the whole map.
	-- Surfaces past this budget use the low-res tile fallback.
	-- 4,194,304 px = 4 full 1024x1024 images (~16 MB of RGBA).
	MaxTotalPixels = 4 * 1024 * 1024,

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
