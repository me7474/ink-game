-- StarterPlayer/StarterPlayerScripts/Paint/PaintRenderer (ModuleScript)
--
-- Client-only visuals for paint. One EditableImage per paintable surface,
-- shown through a SurfaceGui + ImageLabel on the surface's PaintFace.
--
-- If an EditableImage can't be created (device memory budget exhausted,
-- API disabled for the experience, or our own MaxTotalPixels cap reached), the
-- surface falls back to a grid of colored Frames, one per ownership cell, so
-- the game stays playable.
--
-- Call order matters for the fallback: update the PaintGrid first, then call
-- drawSplat, because fallback tiles copy their color from the grid.
--
-- Roblox note: only one displayed EditableImage is uploaded to the GPU per
-- frame, so painting N surfaces in one frame takes N frames to show up fully.
-- Fewer, larger floor parts (up to the 1024px limit) reduce this lag.

local AssetService = game:GetService("AssetService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local PaintGrid = require(Shared:WaitForChild("PaintGrid"))
local PaintConfig = require(Shared.Config:WaitForChild("Paint"))
local Teams = require(Shared.Config:WaitForChild("Teams"))

type Surface = PaintGrid.Surface

type View = {
	surface: Surface,
	gui: SurfaceGui,
	mode: "image" | "fallback",
	-- image mode
	image: EditableImage?,
	pixelsPerStud: number,
	-- fallback mode
	tiles: { [number]: Frame }?,
	-- grid debug overlay
	debugImage: EditableImage?,
	debugLabel: ImageLabel?,
	debugDirty: boolean,
}

local PaintRenderer = {}

local views: { [Surface]: View } = {}
local imagePixels = 0
local debugPixels = 0
local gridDebugVisible = false

local CLEAR = Color3.new(0, 0, 0)

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

local function tryCreateEditableImage(width: number, height: number): EditableImage?
	local ok, result = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(width, height) })
	end)
	if not ok then
		warn(`PaintRenderer: CreateEditableImage({width}x{height}) errored: {result}`)
		return nil
	end
	-- Returns nil when the device's editable memory budget is used up.
	return result
end

local function makeSurfaceGui(surface: Surface): SurfaceGui
	local gui = Instance.new("SurfaceGui")
	gui.Name = "PaintSurface_" .. surface.id
	gui.Face = Enum.NormalId[surface.face]
	gui.Adornee = surface.part
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = Vector2.new(surface.imageW, surface.imageH)
	gui.LightInfluence = 1 -- shade the ink like the part underneath
	gui.Active = false -- never swallow clicks meant for painting
	gui.ResetOnSpawn = false
	gui.ClipsDescendants = true
	return gui
end

local function makeImageLabel(parent: Instance, image: EditableImage, zIndex: number): ImageLabel
	local label = Instance.new("ImageLabel")
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.BorderSizePixel = 0
	label.ZIndex = zIndex
	label.ImageContent = Content.fromObject(image)
	label.Parent = parent
	return label
end

local function clearImage(image: EditableImage)
	-- Overwrite with fully transparent pixels.
	image:DrawRectangle(Vector2.zero, image.Size, CLEAR, 1, Enum.ImageCombineType.Overwrite)
end

-- Fallback: make the tile for one cell match the grid.
local function syncTile(view: View, x: number, y: number)
	local surface = view.surface
	local tiles = view.tiles :: { [number]: Frame }
	local index = y * surface.cellsX + x
	local team = buffer.readu8(surface.cells, index)
	local tile = tiles[index]

	if team == Teams.Neutral then
		if tile then
			tile.Visible = false
		end
		return
	end

	if not tile then
		local newTile = Instance.new("Frame")
		newTile.BorderSizePixel = 0
		newTile.Size = UDim2.fromScale(1 / surface.cellsX, 1 / surface.cellsY)
		newTile.Position = UDim2.fromScale(x / surface.cellsX, y / surface.cellsY)
		newTile.Parent = view.gui
		tiles[index] = newTile
		tile = newTile
	end
	tile.BackgroundColor3 = Teams.getColor(team)
	tile.Visible = true
end

local function syncTilesInRect(view: View, x0: number, y0: number, x1: number, y1: number)
	local surface = view.surface
	x0, y0 = math.max(0, x0), math.max(0, y0)
	x1, y1 = math.min(surface.cellsX - 1, x1), math.min(surface.cellsY - 1, y1)
	for y = y0, y1 do
		for x = x0, x1 do
			syncTile(view, x, y)
		end
	end
end

-- Writes the ownership grid into an RGBA buffer, scaled to width x height.
-- Used for the debug overlay (1:1) and for redrawing from a snapshot.
local function gridToPixels(surface: Surface, width: number, height: number, alpha: number, darken: number): buffer
	local pixels = buffer.create(width * height * 4)
	local cells, cellsX, cellsY = surface.cells, surface.cellsX, surface.cellsY

	-- Precompute team colors as bytes.
	local rgb = {}
	for _, teamId in Teams.List do
		local c = Teams.getColor(teamId)
		rgb[teamId] = {
			math.floor(c.R * 255 * darken),
			math.floor(c.G * 255 * darken),
			math.floor(c.B * 255 * darken),
		}
	end

	-- Column -> cell x lookup, so the inner loop is just reads/writes.
	local cellXForColumn = table.create(width)
	for px = 0, width - 1 do
		cellXForColumn[px + 1] = math.min(cellsX - 1, math.floor((px + 0.5) * cellsX / width))
	end

	for py = 0, height - 1 do
		local cellRow = math.min(cellsY - 1, math.floor((py + 0.5) * cellsY / height)) * cellsX
		local offset = py * width * 4
		for px = 0, width - 1 do
			local team = buffer.readu8(cells, cellRow + cellXForColumn[px + 1])
			local color = rgb[team]
			if color then
				local o = offset + px * 4
				buffer.writeu8(pixels, o, color[1])
				buffer.writeu8(pixels, o + 1, color[2])
				buffer.writeu8(pixels, o + 2, color[3])
				buffer.writeu8(pixels, o + 3, alpha)
			end
			-- Neutral stays 0,0,0,0 (transparent).
		end
	end
	return pixels
end

--------------------------------------------------------------------------------
-- Grid debug overlay: a cellsX x cellsY image drawn on top of the paint with
-- nearest-neighbor scaling, so you can see exactly which cells the server
-- would count. Created only while visible.
--------------------------------------------------------------------------------

local function createDebugOverlay(view: View)
	if view.mode ~= "image" or view.debugImage then
		return
	end
	local surface = view.surface
	local image = tryCreateEditableImage(surface.cellsX, surface.cellsY)
	if not image then
		return
	end
	local label = makeImageLabel(view.gui, image, 2)
	label.ResampleMode = Enum.ResamplerMode.Pixelated
	label.ImageTransparency = 0.25
	view.debugImage = image
	view.debugLabel = label
	view.debugDirty = true
	debugPixels += surface.cellsX * surface.cellsY
end

local function destroyDebugOverlay(view: View)
	if view.debugLabel then
		view.debugLabel:Destroy()
		view.debugLabel = nil
	end
	if view.debugImage then
		debugPixels -= view.surface.cellsX * view.surface.cellsY
		view.debugImage:Destroy()
		view.debugImage = nil
	end
end

local function refreshDebugOverlay(view: View)
	local image = view.debugImage
	if not image then
		return
	end
	local surface = view.surface
	local pixels = gridToPixels(surface, surface.cellsX, surface.cellsY, 220, 0.45)
	image:WritePixelsBuffer(Vector2.zero, Vector2.new(surface.cellsX, surface.cellsY), pixels)
	view.debugDirty = false
end

-- Debug overlays update at most once per frame, however many splats land.
RunService.Heartbeat:Connect(function()
	if not gridDebugVisible then
		return
	end
	for _, view in views do
		if view.debugDirty then
			refreshDebugOverlay(view)
		end
	end
end)

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------

-- Creates the visuals for a registered surface. Safe to call twice.
function PaintRenderer.attach(surface: Surface)
	if views[surface] then
		return
	end

	local gui = makeSurfaceGui(surface)
	local view: View = {
		surface = surface,
		gui = gui,
		mode = "fallback",
		image = nil,
		pixelsPerStud = PaintGrid.studsToPixels(surface, 1),
		tiles = nil,
		debugImage = nil,
		debugLabel = nil,
		debugDirty = false,
	}

	local pixelCount = surface.imageW * surface.imageH
	local image: EditableImage? = nil
	if not PaintConfig.ForceFallbackRenderer then
		if imagePixels + pixelCount > PaintConfig.MaxTotalPixels then
			warn(
				`PaintRenderer: pixel budget reached ({imagePixels + pixelCount} > {PaintConfig.MaxTotalPixels}), `
					.. `"{surface.id}" uses tile fallback`
			)
		else
			image = tryCreateEditableImage(surface.imageW, surface.imageH)
		end
	end

	if image then
		clearImage(image)
		makeImageLabel(gui, image, 1)
		view.mode = "image"
		view.image = image
		imagePixels += pixelCount
	else
		view.mode = "fallback"
		view.tiles = {}
		if not PaintConfig.ForceFallbackRenderer then
			warn(`PaintRenderer: no EditableImage for "{surface.id}", using tile fallback`)
		end
	end

	gui.Parent = surface.part
	views[surface] = view

	-- The grid may already have paint (e.g. re-attached after streaming).
	if surface.counts[Teams.Neutral] ~= surface.totalCells then
		PaintRenderer.redrawFromGrid(surface)
	end
	if gridDebugVisible then
		createDebugOverlay(view)
	end
end

function PaintRenderer.detach(surface: Surface)
	local view = views[surface]
	if not view then
		return
	end
	destroyDebugOverlay(view)
	if view.image then
		imagePixels -= surface.imageW * surface.imageH
		view.image:Destroy()
	end
	view.gui:Destroy()
	views[surface] = nil
end

-- Draws one splat. (u, v) in 0..1, radius in studs. Call after the grid has
-- been painted with the same values.
function PaintRenderer.drawSplat(surface: Surface, u: number, v: number, radiusStuds: number, team: number)
	local view = views[surface]
	if not view then
		return
	end

	if view.mode == "image" then
		local image = view.image :: EditableImage
		local px, py = PaintGrid.uvToPixel(surface, u, v)
		local radiusPx = math.max(1, math.round(radiusStuds * view.pixelsPerStud))
		if team == Teams.Neutral then
			-- Erase.
			image:DrawCircle(Vector2.new(px, py), radiusPx, CLEAR, 1, Enum.ImageCombineType.Overwrite)
		else
			-- AlphaBlend so anti-aliased edges blend over existing ink instead of
			-- punching a see-through ring into it.
			image:DrawCircle(Vector2.new(px, py), radiusPx, Teams.getColor(team), 0, Enum.ImageCombineType.AlphaBlend)
		end
	else
		local cx, cy = u * surface.cellsX, v * surface.cellsY
		local r = PaintGrid.studsToCells(surface, radiusStuds) + 1
		syncTilesInRect(view, math.floor(cx - r), math.floor(cy - r), math.floor(cx + r), math.floor(cy + r))
	end

	view.debugDirty = true
end

-- Clears all visible paint on a surface (does not touch the grid).
function PaintRenderer.clear(surface: Surface)
	local view = views[surface]
	if not view then
		return
	end
	if view.image then
		clearImage(view.image)
	elseif view.tiles then
		for _, tile in view.tiles do
			tile.Visible = false
		end
	end
	view.debugDirty = true
end

-- Rebuilds the visuals from the ownership grid alone. Looks blocky (one block
-- per cell) on image surfaces; used after a full resync / late-join snapshot.
function PaintRenderer.redrawFromGrid(surface: Surface)
	local view = views[surface]
	if not view then
		return
	end
	if view.image then
		local w, h = surface.imageW, surface.imageH
		view.image:WritePixelsBuffer(Vector2.zero, Vector2.new(w, h), gridToPixels(surface, w, h, 255, 1))
	elseif view.tiles then
		syncTilesInRect(view, 0, 0, surface.cellsX - 1, surface.cellsY - 1)
	end
	view.debugDirty = true
end

-- Shows/hides the ownership-grid overlay on every image surface.
function PaintRenderer.setGridDebugVisible(visible: boolean)
	gridDebugVisible = visible
	for _, view in views do
		if visible then
			createDebugOverlay(view)
		else
			destroyDebugOverlay(view)
		end
	end
end

function PaintRenderer.isGridDebugVisible(): boolean
	return gridDebugVisible
end

function PaintRenderer.getStats()
	local imageCount, fallbackCount = 0, 0
	for _, view in views do
		if view.mode == "image" then
			imageCount += 1
		else
			fallbackCount += 1
		end
	end
	return {
		imageSurfaces = imageCount,
		fallbackSurfaces = fallbackCount,
		imagePixels = imagePixels,
		debugPixels = debugPixels,
		maxPixels = PaintConfig.MaxTotalPixels,
	}
end

return PaintRenderer
