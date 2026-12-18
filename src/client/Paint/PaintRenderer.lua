-- StarterPlayer/StarterPlayerScripts/Paint/PaintRenderer (ModuleScript)
--
-- Client-only visuals for paint. Three modes per surface, best first:
--   mesh     : real 3D ink geometry (MeshInk), lit by the engine. Used when
--              Config/Paint.Renderer = "Mesh" and EditableMesh works here.
--   image    : one EditableImage per surface with baked shading (InkShader),
--              shown through a SurfaceGui + ImageLabel on the PaintFace.
--   fallback : colored tiles, one per ownership cell.
-- Each image surface also keeps a per-pixel team mask; splats are stamped into
-- the mask and InkShader turns the changed area into glossy ink a few frames
-- at most later (re-shading is spread over frames, see ShadePixelsPerFrame).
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
local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local PaintGrid = require(Shared:WaitForChild("PaintGrid"))
local PaintConfig = require(Shared.Config:WaitForChild("Paint"))
local Teams = require(Shared.Config:WaitForChild("Teams"))
local InkShader = require(script.Parent:WaitForChild("InkShader"))
local MeshInk = require(script.Parent:WaitForChild("MeshInk"))

type Surface = PaintGrid.Surface

type View = {
	surface: Surface,
	gui: SurfaceGui,
	mode: "mesh" | "image" | "fallback",
	-- mesh mode
	meshState: MeshInk.State?,
	-- image mode
	image: EditableImage?,
	pixelsPerStud: number,
	mask: buffer?, -- u8 team id per pixel
	shadeParams: InkShader.Params?,
	dirty: { number }?, -- {x0, y0, x1, y1} still to re-shade, inclusive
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

local look = PaintConfig.Look
local influence = InkShader.influenceRadius(look)
local pendingPixels = 0
local lastShadeMs = 0

-- Team colors as 0..255 bytes, for the shader.
local teamBytes = {}
for _, teamId in Teams.List do
	local c = Teams.getColor(teamId)
	teamBytes[teamId] = { math.floor(c.R * 255), math.floor(c.G * 255), math.floor(c.B * 255) }
end

-- The sun's direction in the surface's image space (x right, y down, z out).
-- Faces turned away from the sun still get a gentle light from the front.
local function lightForSurface(surface: Surface): { number }
	local cf = surface.part.CFrame
	local sun = Lighting:GetSunDirection()
	if sun.Y < 0.2 then
		sun = Vector3.new(-0.4, 0.8, -0.45).Unit -- night / low sun: a fixed key light
	end
	local lx = sun:Dot(cf:VectorToWorldSpace(surface.uAxis))
	local ly = sun:Dot(cf:VectorToWorldSpace(surface.vAxis))
	local lz = math.max(0.45, sun:Dot(cf:VectorToWorldSpace(surface.normal)))
	local len = math.sqrt(lx * lx + ly * ly + lz * lz)
	return { lx / len, ly / len, lz / len }
end

-- Adds a pixel rect to a view's re-shade queue (merged into one rect).
local function markDirty(view: View, x0: number, y0: number, x1: number, y1: number)
	local surface = view.surface
	x0, y0 = math.max(0, x0), math.max(0, y0)
	x1, y1 = math.min(surface.imageW - 1, x1), math.min(surface.imageH - 1, y1)
	if x1 < x0 or y1 < y0 then
		return
	end
	local d = view.dirty
	if d then
		view.dirty = { math.min(d[1], x0), math.min(d[2], y0), math.max(d[3], x1), math.max(d[4], y1) }
	else
		view.dirty = { x0, y0, x1, y1 }
	end
end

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
-- Used for the grid debug overlay.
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
	if view.mode == "fallback" or view.debugImage then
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

-- Re-shades queued rects, top rows first, within the per-frame pixel budget.
local function processShading()
	local budget = PaintConfig.ShadePixelsPerFrame
	local t0 = os.clock()
	local pending = 0
	for _, view in views do
		local d = view.dirty
		if d and view.image and view.mask and view.shadeParams then
			local width = d[3] - d[1] + 1
			if budget > 0 then
				local rows = math.max(1, budget // width)
				local bandEnd = math.min(d[4], d[2] + rows - 1)
				local surface = view.surface
				local pixels = InkShader.shade(view.mask, surface.imageW, surface.imageH, d[1], d[2], d[3], bandEnd, view.shadeParams)
				view.image:WritePixelsBuffer(Vector2.new(d[1], d[2]), Vector2.new(width, bandEnd - d[2] + 1), pixels)
				budget -= width * (bandEnd - d[2] + 1)
				if bandEnd >= d[4] then
					view.dirty = nil
				else
					d[2] = bandEnd + 1
				end
			end
			local left = view.dirty
			if left then
				pending += (left[3] - left[1] + 1) * (left[4] - left[2] + 1)
			end
		end
	end
	pendingPixels = pending
	if budget < PaintConfig.ShadePixelsPerFrame then
		lastShadeMs = (os.clock() - t0) * 1000
	end
end

RunService.Heartbeat:Connect(function()
	processShading()
	MeshInk.process()

	-- Debug overlays update at most once per frame, however many splats land.
	if gridDebugVisible then
		for _, view in views do
			if view.debugDirty then
				refreshDebugOverlay(view)
			end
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
		meshState = nil,
		image = nil,
		pixelsPerStud = PaintGrid.studsToPixels(surface, 1),
		mask = nil,
		shadeParams = nil,
		dirty = nil,
		tiles = nil,
		debugImage = nil,
		debugLabel = nil,
		debugDirty = false,
	}

	local meshState: MeshInk.State? = nil
	if PaintConfig.Renderer == "Mesh" and not PaintConfig.ForceFallbackRenderer then
		meshState = MeshInk.create(surface)
	end

	local pixelCount = surface.imageW * surface.imageH
	local image: EditableImage? = nil
	if meshState then
		view.mode = "mesh"
		view.meshState = meshState
	elseif not PaintConfig.ForceFallbackRenderer then
		if imagePixels + pixelCount > PaintConfig.MaxTotalPixels then
			warn(
				`PaintRenderer: pixel budget reached ({imagePixels + pixelCount} > {PaintConfig.MaxTotalPixels}), `
					.. `"{surface.id}" uses tile fallback`
			)
		else
			image = tryCreateEditableImage(surface.imageW, surface.imageH)
		end
	end

	if meshState then
		-- nothing else to set up; meshes are created as ink arrives
	elseif image then
		clearImage(image)
		makeImageLabel(gui, image, 1)
		view.mode = "image"
		view.image = image
		view.mask = buffer.create(surface.imageW * surface.imageH)
		view.shadeParams = { look = look, colors = teamBytes, light = lightForSurface(surface) }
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
	if view.meshState then
		MeshInk.destroy(view.meshState)
	end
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

	if view.meshState then
		MeshInk.splat(view.meshState, u, v, radiusStuds, team)
	elseif view.mode == "image" then
		local px, py = PaintGrid.uvToPixel(surface, u, v)
		local x0, y0, x1, y1 = InkShader.stamp(
			view.mask :: buffer,
			surface.imageW,
			surface.imageH,
			px,
			py,
			radiusStuds * view.pixelsPerStud,
			team,
			look
		)
		if x0 then
			markDirty(view, x0 - influence, y0 - influence, x1 + influence, y1 + influence)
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
	if view.meshState then
		MeshInk.clear(view.meshState)
	elseif view.image then
		clearImage(view.image)
		buffer.fill(view.mask :: buffer, 0, 0)
		view.dirty = nil
	elseif view.tiles then
		for _, tile in view.tiles do
			tile.Visible = false
		end
	end
	view.debugDirty = true
end

-- Rebuilds the visuals from the ownership grid alone, e.g. after a full
-- resync / late-join snapshot. Shapes follow the grid cells (the shader's rim
-- softens the blocks a bit); splat details like droplets are lost.
function PaintRenderer.redrawFromGrid(surface: Surface)
	local view = views[surface]
	if not view then
		return
	end
	if view.meshState then
		MeshInk.loadFromGrid(view.meshState)
	elseif view.image then
		local w, h = surface.imageW, surface.imageH
		local mask = view.mask :: buffer
		local cells, cellsX, cellsY = surface.cells, surface.cellsX, surface.cellsY
		for py = 0, h - 1 do
			local cellRow = math.min(cellsY - 1, (py + 0.5) * cellsY // h) * cellsX
			local row = py * w
			for px = 0, w - 1 do
				local cellX = math.min(cellsX - 1, (px + 0.5) * cellsX // w)
				buffer.writeu8(mask, row + px, buffer.readu8(cells, cellRow + cellX))
			end
		end
		markDirty(view, 0, 0, w - 1, h - 1)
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
	local meshCount, imageCount, fallbackCount = 0, 0, 0
	for _, view in views do
		if view.mode == "mesh" then
			meshCount += 1
		elseif view.mode == "image" then
			imageCount += 1
		else
			fallbackCount += 1
		end
	end
	return {
		mesh = MeshInk.getStats(),
		meshSurfaces = meshCount,
		imageSurfaces = imageCount,
		fallbackSurfaces = fallbackCount,
		imagePixels = imagePixels,
		debugPixels = debugPixels,
		maxPixels = PaintConfig.MaxTotalPixels,
		pendingShadePixels = pendingPixels,
		lastShadeMs = lastShadeMs,
	}
end

return PaintRenderer
