-- ReplicatedStorage/Shared/PaintGrid (ModuleScript)
--
-- Ownership grid for paintable surfaces. Pure gameplay data, no rendering.
-- The same module runs on the server (source of truth, from Milestone 2) and
-- on every client (local copy for swim checks and drawing), so all the math
-- that turns a world position into a cell or a pixel lives here.
--
-- Coordinate spaces for one surface:
--   world  : Vector3 in the workspace
--   uv     : 0..1 across the paint face. u = image left->right, v = image top->bottom
--   cell   : integer x in [0, cellsX-1], y in [0, cellsY-1]   (ownership grid)
--   pixel  : 0..imageW, 0..imageH                              (EditableImage)
-- Paint events carry uv, so grid and image both derive from the same numbers.

local Config = script.Parent:WaitForChild("Config")
local PaintConfig = require(Config:WaitForChild("Paint"))
local Teams = require(Config:WaitForChild("Teams"))

local PaintGrid = {}

export type Surface = {
	id: string,
	part: BasePart,
	face: string,
	scoring: boolean,
	normal: Vector3, -- outward face normal, part-local
	uAxis: Vector3, -- part-local direction of increasing u (image x)
	vAxis: Vector3, -- part-local direction of increasing v (image y)
	sizeU: number, -- face width in studs
	sizeV: number, -- face height in studs
	halfDepth: number, -- distance from part center to the face
	cellsX: number,
	cellsY: number,
	cells: buffer, -- uint8 per cell, row-major: index = y * cellsX + x
	counts: { [number]: number }, -- team id -> number of cells (0 = neutral)
	totalCells: number,
	imageW: number,
	imageH: number,
}

--------------------------------------------------------------------------------
-- Face orientation
--
-- For each face: the outward normal and the part-local directions that match
-- how a SurfaceGui lays its canvas onto that face (u = canvas right, v = canvas
-- down). Side faces follow the rule "canvas up = part +Y, canvas right = your
-- right when looking at the face from outside".
--
-- Top/Bottom: Roblox doesn't document which way "up" points for a SurfaceGui
-- on those faces. The base rows below are then turned by
-- PaintConfig.TopFaceRotation / BottomFaceRotation (quarter turns), which is
-- what you tune if floor splats land rotated or mirrored from the cursor.
-- (The prototype's O key cycles it live.) Ownership math is unaffected either
-- way; only the picture moves.
--------------------------------------------------------------------------------
local BASE_FACE_AXES = {
	Front = { normal = Vector3.new(0, 0, -1), u = Vector3.new(-1, 0, 0), v = Vector3.new(0, -1, 0) },
	Back = { normal = Vector3.new(0, 0, 1), u = Vector3.new(1, 0, 0), v = Vector3.new(0, -1, 0) },
	Right = { normal = Vector3.new(1, 0, 0), u = Vector3.new(0, 0, -1), v = Vector3.new(0, -1, 0) },
	Left = { normal = Vector3.new(-1, 0, 0), u = Vector3.new(0, 0, 1), v = Vector3.new(0, -1, 0) },
	Top = { normal = Vector3.new(0, 1, 0), u = Vector3.new(-1, 0, 0), v = Vector3.new(0, 0, -1) },
	Bottom = { normal = Vector3.new(0, -1, 0), u = Vector3.new(-1, 0, 0), v = Vector3.new(0, 0, 1) },
}

local FACE_AXES = {}
local faceRotations = {}

-- Turns a face's canvas by quarter turns. One step maps (u, v) -> (v, -u),
-- which keeps the image un-mirrored (u x v stays the same).
local function rotateAxes(axes, steps: number)
	local u, v = axes.u, axes.v
	for _ = 1, steps % 4 do
		u, v = v, -u
	end
	return { normal = axes.normal, u = u, v = v }
end

-- Sets a face's canvas rotation (0-3 quarter turns). Only affects surfaces
-- created afterwards; re-register existing ones to apply it.
function PaintGrid.setFaceRotation(faceName: string, steps: number)
	assert(BASE_FACE_AXES[faceName], `PaintGrid: unknown face {faceName}`)
	faceRotations[faceName] = steps % 4
	FACE_AXES[faceName] = rotateAxes(BASE_FACE_AXES[faceName], steps)
end

function PaintGrid.getFaceRotation(faceName: string): number
	return faceRotations[faceName] or 0
end

for faceName in BASE_FACE_AXES do
	PaintGrid.setFaceRotation(faceName, 0)
end
PaintGrid.setFaceRotation("Top", PaintConfig.TopFaceRotation or 0)
PaintGrid.setFaceRotation("Bottom", PaintConfig.BottomFaceRotation or 0)
PaintGrid.FACE_AXES = FACE_AXES

local function absDot(axis: Vector3, size: Vector3): number
	return math.abs(axis.X * size.X + axis.Y * size.Y + axis.Z * size.Z)
end

local function newCounts(totalCells: number): { [number]: number }
	local counts = { [Teams.Neutral] = totalCells }
	for _, teamId in Teams.List do
		counts[teamId] = 0
	end
	return counts
end

--------------------------------------------------------------------------------
-- Construction
--------------------------------------------------------------------------------

-- Builds a surface (grid + geometry) for one face of a part.
-- Does not register it; use PaintGrid.register for tagged parts.
function PaintGrid.newSurface(part: BasePart, id: string, faceName: string, scoring: boolean): Surface
	local axes = FACE_AXES[faceName]
	assert(axes, `PaintGrid: unknown PaintFace "{faceName}" on {part:GetFullName()}`)

	local size = part.Size
	local sizeU = absDot(axes.u, size)
	local sizeV = absDot(axes.v, size)

	-- The small epsilon keeps a 64.0000001-stud part at 64 cells, not 65.
	local cellsPerStud = PaintConfig.CellsPerStud
	local cellsX = math.max(1, math.ceil(sizeU * cellsPerStud - 1e-4))
	local cellsY = math.max(1, math.ceil(sizeV * cellsPerStud - 1e-4))
	local totalCells = cellsX * cellsY

	local maxImage = PaintConfig.MaxImageSize
	local pps = PaintConfig.PixelsPerStud
	local imageW = math.max(1, math.round(sizeU * pps))
	local imageH = math.max(1, math.round(sizeV * pps))
	if imageW > maxImage or imageH > maxImage then
		-- Keep the aspect ratio, lower the density. Maps should split these parts.
		local scale = maxImage / math.max(imageW, imageH)
		imageW = math.clamp(math.floor(imageW * scale), 1, maxImage)
		imageH = math.clamp(math.floor(imageH * scale), 1, maxImage)
		warn(
			`PaintGrid: surface "{id}" is {sizeU}x{sizeV} studs, too big for a {maxImage}px image at `
				.. `{pps} px/stud. Using {imageW}x{imageH}. Split this part (max {maxImage / pps} studs per side).`
		)
	end

	return {
		id = id,
		part = part,
		face = faceName,
		scoring = scoring,
		normal = axes.normal,
		uAxis = axes.u,
		vAxis = axes.v,
		sizeU = sizeU,
		sizeV = sizeV,
		halfDepth = absDot(axes.normal, size) / 2,
		cellsX = cellsX,
		cellsY = cellsY,
		cells = buffer.create(totalCells),
		counts = newCounts(totalCells),
		totalCells = totalCells,
		imageW = imageW,
		imageH = imageH,
	}
end

--------------------------------------------------------------------------------
-- Coordinate conversion
--------------------------------------------------------------------------------

-- World position -> (u, v, heightAboveFace). u/v are NOT clamped, so values
-- outside 0..1 mean the point is off the face.
function PaintGrid.worldToUV(surface: Surface, worldPos: Vector3): (number, number, number)
	local lp = surface.part.CFrame:PointToObjectSpace(worldPos)
	local u = lp:Dot(surface.uAxis) / surface.sizeU + 0.5
	local v = lp:Dot(surface.vAxis) / surface.sizeV + 0.5
	local height = lp:Dot(surface.normal) - surface.halfDepth
	return u, v, height
end

-- (u, v) -> world position on the face. Inverse of worldToUV (height 0).
function PaintGrid.uvToWorld(surface: Surface, u: number, v: number): Vector3
	local lp = surface.uAxis * ((u - 0.5) * surface.sizeU)
		+ surface.vAxis * ((v - 0.5) * surface.sizeV)
		+ surface.normal * surface.halfDepth
	return surface.part.CFrame:PointToWorldSpace(lp)
end

-- Spec API. World position -> cell (x, y), or nil if it's off the face.
function PaintGrid.worldToCell(surface: Surface, worldPos: Vector3): (number?, number?)
	local u, v = PaintGrid.worldToUV(surface, worldPos)
	if u < 0 or u >= 1 or v < 0 or v >= 1 then
		return nil, nil
	end
	return math.floor(u * surface.cellsX), math.floor(v * surface.cellsY)
end

-- Spec API. Cell (x, y) -> pixel (px, py) at the cell's center.
function PaintGrid.cellToPixel(surface: Surface, x: number, y: number): (number, number)
	return (x + 0.5) / surface.cellsX * surface.imageW, (y + 0.5) / surface.cellsY * surface.imageH
end

function PaintGrid.uvToPixel(surface: Surface, u: number, v: number): (number, number)
	return u * surface.imageW, v * surface.imageH
end

-- Studs -> cells and studs -> pixels on this surface. Cells and pixels can be
-- very slightly non-square when a part isn't a whole number of studs, so this
-- averages the two axes.
function PaintGrid.studsToCells(surface: Surface, studs: number): number
	return studs * 0.5 * (surface.cellsX / surface.sizeU + surface.cellsY / surface.sizeV)
end

function PaintGrid.studsToPixels(surface: Surface, studs: number): number
	return studs * 0.5 * (surface.imageW / surface.sizeU + surface.imageH / surface.sizeV)
end

-- True if a world-space normal (e.g. RaycastResult.Normal) points out of the
-- surface's paint face. Used to ignore hits on the other faces of the part.
function PaintGrid.isPaintFaceNormal(surface: Surface, worldNormal: Vector3): boolean
	local worldFaceNormal = surface.part.CFrame:VectorToWorldSpace(surface.normal)
	return worldFaceNormal:Dot(worldNormal) > 0.9
end

--------------------------------------------------------------------------------
-- Cell access and painting
--------------------------------------------------------------------------------

function PaintGrid.getCell(surface: Surface, x: number, y: number): number
	if x < 0 or y < 0 or x >= surface.cellsX or y >= surface.cellsY then
		return Teams.Neutral
	end
	return buffer.readu8(surface.cells, y * surface.cellsX + x)
end

-- Sets one cell, keeping counts in sync. Returns true if it changed.
local function setCellIndex(surface: Surface, index: number, team: number): boolean
	local cells = surface.cells
	local old = buffer.readu8(cells, index)
	if old == team then
		return false
	end
	buffer.writeu8(cells, index, team)
	local counts = surface.counts
	counts[old] -= 1
	counts[team] += 1
	return true
end

-- Spec API. Paints every cell whose center lies within `radius` (in cells) of
-- (cx, cy) (in cells, fractional allowed). The cell containing the center is
-- always painted, so tiny splats still claim something.
-- Returns how many cells changed owner.
function PaintGrid.paintCircle(grid: Surface, cx: number, cy: number, radius: number, team: number): number
	assert(grid.counts[team] ~= nil, `PaintGrid.paintCircle: unknown team {team}`)

	local cellsX, cellsY = grid.cellsX, grid.cellsY
	local x0 = math.max(0, math.floor(cx - radius))
	local x1 = math.min(cellsX - 1, math.floor(cx + radius))
	local y0 = math.max(0, math.floor(cy - radius))
	local y1 = math.min(cellsY - 1, math.floor(cy + radius))
	local r2 = radius * radius
	local changed = 0

	for y = y0, y1 do
		local dy = (y + 0.5) - cy
		local dy2 = dy * dy
		if dy2 <= r2 then
			local row = y * cellsX
			for x = x0, x1 do
				local dx = (x + 0.5) - cx
				if dx * dx + dy2 <= r2 and setCellIndex(grid, row + x, team) then
					changed += 1
				end
			end
		end
	end

	local ccx, ccy = math.floor(cx), math.floor(cy)
	if ccx >= 0 and ccy >= 0 and ccx < cellsX and ccy < cellsY then
		if setCellIndex(grid, ccy * cellsX + ccx, team) then
			changed += 1
		end
	end

	return changed
end

-- Paints a splat given in uv + studs (the format paint events use).
function PaintGrid.paintUV(surface: Surface, u: number, v: number, radiusStuds: number, team: number): number
	return PaintGrid.paintCircle(
		surface,
		u * surface.cellsX,
		v * surface.cellsY,
		PaintGrid.studsToCells(surface, radiusStuds),
		team
	)
end

-- Paints a splat at a world position. Returns (changedCount, u, v) so the
-- caller can hand the same u, v to the renderer / network.
function PaintGrid.paintAtWorld(surface: Surface, worldPos: Vector3, radiusStuds: number, team: number): (number, number, number)
	local u, v = PaintGrid.worldToUV(surface, worldPos)
	return PaintGrid.paintUV(surface, u, v, radiusStuds, team), u, v
end

function PaintGrid.clearSurface(surface: Surface)
	buffer.fill(surface.cells, 0, Teams.Neutral)
	surface.counts = newCounts(surface.totalCells)
end

--------------------------------------------------------------------------------
-- Registry (one per Lua environment: the server has one, each client has one)
--------------------------------------------------------------------------------

local surfacesById: { [string]: Surface } = {}
local surfacesByPart: { [BasePart]: Surface } = {}
local surfaceList: { Surface } = {}

-- Registers a part tagged Paintable. Reads SurfaceId / PaintFace attributes and
-- the Scoring tag. Returns the surface, or nil if the part can't be used.
function PaintGrid.register(part: BasePart): Surface?
	if surfacesByPart[part] then
		return surfacesByPart[part]
	end

	local id = part:GetAttribute(PaintConfig.SurfaceIdAttribute)
	if typeof(id) ~= "string" or id == "" then
		-- The map validator (Milestone 7) assigns these ahead of time. Until then,
		-- the full path is stable on client and server as long as names are unique.
		id = part:GetFullName()
		warn(`PaintGrid: {id} has no SurfaceId attribute, using its path as the id`)
	end
	if surfacesById[id] then
		warn(`PaintGrid: duplicate SurfaceId "{id}" on {part:GetFullName()}, skipping it`)
		return nil
	end

	local faceName = part:GetAttribute(PaintConfig.PaintFaceAttribute)
	if typeof(faceName) ~= "string" or FACE_AXES[faceName] == nil then
		if faceName ~= nil then
			warn(`PaintGrid: bad PaintFace "{tostring(faceName)}" on {part:GetFullName()}, using {PaintConfig.DefaultPaintFace}`)
		end
		faceName = PaintConfig.DefaultPaintFace
	end

	local surface = PaintGrid.newSurface(part, id, faceName, part:HasTag(PaintConfig.ScoringTag))
	surfacesById[id] = surface
	surfacesByPart[part] = surface
	table.insert(surfaceList, surface)
	return surface
end

function PaintGrid.unregister(part: BasePart)
	local surface = surfacesByPart[part]
	if not surface then
		return
	end
	surfacesByPart[part] = nil
	surfacesById[surface.id] = nil
	local index = table.find(surfaceList, surface)
	if index then
		table.remove(surfaceList, index)
	end
end

function PaintGrid.getSurface(id: string): Surface?
	return surfacesById[id]
end

function PaintGrid.getSurfaceForPart(part: Instance): Surface?
	return surfacesByPart[part :: any]
end

-- Read-only list of all registered surfaces. Don't modify it.
function PaintGrid.getSurfaces(): { Surface }
	return surfaceList
end

-- Spec API. Which team owns the paint at a world position (e.g. under a
-- player's feet)? Returns (team, surface, x, y), or nil if no paint face is
-- close enough. When several faces qualify, the closest one wins.
-- Loops over all surfaces: fine for dozens of parts. Add a spatial index if
-- maps grow to hundreds.
function PaintGrid.getCellAt(worldPos: Vector3): (number?, Surface?, number?, number?)
	local best: Surface? = nil
	local bestHeight = math.huge
	local bestU, bestV = 0, 0
	local minH, maxH = PaintConfig.SurfaceMinHeight, PaintConfig.SurfaceMaxHeight

	for _, surface in surfaceList do
		local u, v, height = PaintGrid.worldToUV(surface, worldPos)
		if u >= 0 and u < 1 and v >= 0 and v < 1 and height >= minH and height <= maxH then
			local absHeight = math.abs(height)
			if absHeight < bestHeight then
				best, bestHeight, bestU, bestV = surface, absHeight, u, v
			end
		end
	end

	if not best then
		return nil
	end
	local x = math.floor(bestU * best.cellsX)
	local y = math.floor(bestV * best.cellsY)
	return PaintGrid.getCell(best, x, y), best, x, y
end

-- Spec API. Totals per team across surfaces. By default only surfaces tagged
-- Scoring count (spec 7.4); pass false to include every paintable surface.
-- Returns (counts, totalCells). counts[0] is neutral.
-- Cheap: reads the per-surface counters that paintCircle keeps up to date.
function PaintGrid.countCoverage(scoringOnly: boolean?): ({ [number]: number }, number)
	local onlyScoring = scoringOnly ~= false
	local totals = newCounts(0)
	local totalCells = 0
	for _, surface in surfaceList do
		if surface.scoring or not onlyScoring then
			for teamId, count in surface.counts do
				totals[teamId] = (totals[teamId] or 0) + count
			end
			totalCells += surface.totalCells
		end
	end
	return totals, totalCells
end

-- Slow path: recount from the raw cells. Used by tests and debug checks to
-- prove the running counters are correct.
function PaintGrid.recount(surface: Surface): { [number]: number }
	local counts = newCounts(0)
	local cells = surface.cells
	for i = 0, surface.totalCells - 1 do
		local team = buffer.readu8(cells, i)
		counts[team] = (counts[team] or 0) + 1
	end
	return counts
end

return PaintGrid
