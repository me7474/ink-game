-- StarterPlayer/StarterPlayerScripts/Paint/PaintPrototype (LocalScript)
--
-- Milestone 1: single-player paint prototype. Everything runs on the client:
-- click a Paintable surface to paint, the local ownership grid updates, and a
-- debug overlay shows coverage %. In Milestone 2 the grid moves to the server
-- and this script is replaced by the networked weapon/paint client.
--
-- Controls
--   Left mouse (hold) / touch : paint
--   Q                         : switch team
--   [ / ]                     : smaller / bigger brush
--   G                         : toggle ownership-grid overlay
--   P                         : splat storm (200 random splats, perf test)
--   R                         : reset all paint
--   O                         : cycle floor (Top face) image rotation, for calibration

local CollectionService = game:GetService("CollectionService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local PaintGrid = require(Shared:WaitForChild("PaintGrid"))
local PaintConfig = require(Shared.Config:WaitForChild("Paint"))
local Teams = require(Shared.Config:WaitForChild("Teams"))
local PaintRenderer = require(script.Parent:WaitForChild("PaintRenderer"))

local player = Players.LocalPlayer

local PAINTS_PER_SECOND = 20
local MIN_RADIUS, MAX_RADIUS, RADIUS_STEP = 0.5, 12, 0.5
local STORM_SPLATS = 200
local RAY_LENGTH = 1000

local currentTeam = Teams.A
local brushRadius = 3
local mouseHeld = false
local activeTouch: InputObject? = nil
local lastPaintTime = 0
local lastPaintMs = 0
local lastChanged = 0

--------------------------------------------------------------------------------
-- Surface registration
--------------------------------------------------------------------------------

local function onPaintableAdded(instance: Instance)
	if not instance:IsA("BasePart") then
		return
	end
	local surface = PaintGrid.register(instance)
	if surface then
		PaintRenderer.attach(surface)
	end
end

local function onPaintableRemoved(instance: Instance)
	local surface = PaintGrid.getSurfaceForPart(instance)
	if surface then
		PaintRenderer.detach(surface)
		PaintGrid.unregister(instance :: BasePart)
	end
end

CollectionService:GetInstanceAddedSignal(PaintConfig.PaintableTag):Connect(onPaintableAdded)
CollectionService:GetInstanceRemovedSignal(PaintConfig.PaintableTag):Connect(onPaintableRemoved)
for _, instance in CollectionService:GetTagged(PaintConfig.PaintableTag) do
	onPaintableAdded(instance)
end

--------------------------------------------------------------------------------
-- Painting
--------------------------------------------------------------------------------

local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude

local function paintAlongRay(ray: Ray)
	rayParams.FilterDescendantsInstances = if player.Character then { player.Character } else {}
	local result = Workspace:Raycast(ray.Origin, ray.Direction * RAY_LENGTH, rayParams)
	if not result then
		return
	end

	local surface = PaintGrid.getSurfaceForPart(result.Instance)
	if not surface or not PaintGrid.isPaintFaceNormal(surface, result.Normal) then
		return
	end

	local t0 = os.clock()
	-- Grid first, then visuals (the tile fallback reads from the grid).
	local changed, u, v = PaintGrid.paintAtWorld(surface, result.Position, brushRadius, currentTeam)
	PaintRenderer.drawSplat(surface, u, v, brushRadius, currentTeam)
	lastPaintMs = (os.clock() - t0) * 1000
	lastChanged = changed
end

local function splatStorm()
	local surfaces = PaintGrid.getSurfaces()
	if #surfaces == 0 then
		return
	end
	local t0 = os.clock()
	local changed = 0
	for _ = 1, STORM_SPLATS do
		local surface = surfaces[math.random(1, #surfaces)]
		local u, v = math.random(), math.random()
		local radius = 1 + math.random() * 3
		local team = Teams.List[math.random(1, #Teams.List)]
		changed += PaintGrid.paintUV(surface, u, v, radius, team)
		PaintRenderer.drawSplat(surface, u, v, radius, team)
	end
	lastPaintMs = (os.clock() - t0) * 1000
	lastChanged = changed
	print(`[PaintPrototype] splat storm: {STORM_SPLATS} splats in {string.format("%.2f", lastPaintMs)} ms`)
end

local function resetAll()
	for _, surface in PaintGrid.getSurfaces() do
		PaintGrid.clearSurface(surface)
		PaintRenderer.clear(surface)
	end
end

-- Calibration: turn the Top-face canvas a quarter turn and rebuild every floor
-- surface (clears their paint). Press until splats land under the cursor, then
-- copy the printed value into Config/Paint.TopFaceRotation.
local function cycleTopRotation()
	local steps = (PaintGrid.getFaceRotation("Top") + 1) % 4
	PaintGrid.setFaceRotation("Top", steps)

	local parts = {}
	for _, surface in PaintGrid.getSurfaces() do
		if surface.face == "Top" then
			table.insert(parts, surface.part)
		end
	end
	for _, part in parts do
		onPaintableRemoved(part)
		onPaintableAdded(part)
	end
	print(`[PaintPrototype] TopFaceRotation = {steps}  (set this in Config/Paint if splats now land under the cursor)`)
end

local function verifyCounts()
	-- Debug check: the running counters must match a full recount.
	for _, surface in PaintGrid.getSurfaces() do
		local recounted = PaintGrid.recount(surface)
		for team, count in surface.counts do
			if (recounted[team] or 0) ~= count then
				warn(`[PaintPrototype] count mismatch on {surface.id} team {team}: {count} vs {recounted[team]}`)
			end
		end
	end
end

--------------------------------------------------------------------------------
-- Input
--------------------------------------------------------------------------------

UserInputService.InputBegan:Connect(function(input, gameProcessed)
	if UserInputService:GetFocusedTextBox() then
		return
	end

	local inputType = input.UserInputType
	if inputType == Enum.UserInputType.MouseButton1 then
		-- Mouse clicks are handled even if gameProcessed: our UI has no buttons,
		-- and some SurfaceGuis can mark world clicks as processed.
		mouseHeld = true
		lastPaintTime = 0
	elseif inputType == Enum.UserInputType.Touch then
		if not gameProcessed and not activeTouch then -- skip thumbstick/jump
			activeTouch = input
			lastPaintTime = 0
		end
	elseif inputType == Enum.UserInputType.Keyboard and not gameProcessed then
		local key = input.KeyCode
		if key == Enum.KeyCode.Q then
			local index = table.find(Teams.List, currentTeam) or 0
			currentTeam = Teams.List[index % #Teams.List + 1]
		elseif key == Enum.KeyCode.LeftBracket then
			brushRadius = math.max(MIN_RADIUS, brushRadius - RADIUS_STEP)
		elseif key == Enum.KeyCode.RightBracket then
			brushRadius = math.min(MAX_RADIUS, brushRadius + RADIUS_STEP)
		elseif key == Enum.KeyCode.G then
			PaintRenderer.setGridDebugVisible(not PaintRenderer.isGridDebugVisible())
		elseif key == Enum.KeyCode.P then
			splatStorm()
			verifyCounts()
		elseif key == Enum.KeyCode.R then
			resetAll()
		elseif key == Enum.KeyCode.O then
			cycleTopRotation()
		end
	end
end)

UserInputService.InputEnded:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton1 then
		mouseHeld = false
	elseif input == activeTouch then
		activeTouch = nil
	end
end)

RunService.RenderStepped:Connect(function()
	if not mouseHeld and not activeTouch then
		return
	end
	local now = os.clock()
	if now - lastPaintTime < 1 / PAINTS_PER_SECOND then
		return
	end
	lastPaintTime = now

	local camera = Workspace.CurrentCamera
	if activeTouch then
		-- InputObject positions exclude the top bar inset -> ScreenPointToRay.
		local pos = activeTouch.Position
		paintAlongRay(camera:ScreenPointToRay(pos.X, pos.Y))
	else
		-- GetMouseLocation includes the inset -> ViewportPointToRay.
		local pos = UserInputService:GetMouseLocation()
		paintAlongRay(camera:ViewportPointToRay(pos.X, pos.Y))
	end
end)

--------------------------------------------------------------------------------
-- Debug overlay
--------------------------------------------------------------------------------

local screenGui = Instance.new("ScreenGui")
screenGui.Name = "PaintDebug"
screenGui.ResetOnSpawn = false
screenGui.DisplayOrder = 10

local label = Instance.new("TextLabel")
label.Name = "Stats"
label.AnchorPoint = Vector2.new(0, 0)
label.Position = UDim2.fromOffset(12, 12)
label.Size = UDim2.fromOffset(520, 222)
label.BackgroundColor3 = Color3.new(0, 0, 0)
label.BackgroundTransparency = 0.35
label.BorderSizePixel = 0
label.Font = Enum.Font.Code
label.TextSize = 14
label.TextColor3 = Color3.new(1, 1, 1)
label.TextXAlignment = Enum.TextXAlignment.Left
label.TextYAlignment = Enum.TextYAlignment.Top
label.RichText = true
label.Active = false

local padding = Instance.new("UIPadding")
padding.PaddingLeft = UDim.new(0, 8)
padding.PaddingTop = UDim.new(0, 6)
padding.Parent = label

label.Parent = screenGui
screenGui.Parent = player:WaitForChild("PlayerGui")

local function colored(text: string, color: Color3): string
	return `<font color="#{color:ToHex()}">{text}</font>`
end

local function percent(part: number, total: number): string
	if total == 0 then
		return "0.0%"
	end
	return string.format("%.1f%%", part / total * 100)
end

local function formatPixels(n: number): string
	if n >= 1e6 then
		return string.format("%.2fM", n / 1e6)
	end
	return string.format("%.0fk", n / 1e3)
end

local function updateOverlay()
	local counts, total = PaintGrid.countCoverage(true)
	local coverage = {}
	for _, team in Teams.List do
		table.insert(coverage, colored(`{Teams.getName(team)} {percent(counts[team] or 0, total)}`, Teams.getColor(team)))
	end
	table.insert(coverage, `Neutral {percent(counts[Teams.Neutral] or 0, total)}`)

	local stats = PaintRenderer.getStats()
	local lines = {
		"<b>INK PAINT PROTOTYPE</b>",
		`Team: {colored(Teams.getName(currentTeam), Teams.getColor(currentTeam))}   Brush: {brushRadius} studs`,
		`Coverage: {table.concat(coverage, " | ")}`,
		`Scoring cells: {total}`,
		`Surfaces: {stats.meshSurfaces} mesh, {stats.imageSurfaces} image, {stats.fallbackSurfaces} fallback`,
		`Ink meshes: {stats.mesh.hot} editable + {stats.mesh.frozen} frozen, {stats.mesh.triangles} tris`,
		`Mesh rebuild: {string.format("%.2f", stats.mesh.lastRebuildMs)} ms, {stats.mesh.queuedChunks} chunks queued`
			.. (if stats.mesh.freezeFailures > 0 then `, {stats.mesh.freezeFailures} freeze failures` else ""),
		`Pixels: {formatPixels(stats.imagePixels)} / {formatPixels(stats.maxPixels)}`
			.. (if stats.debugPixels > 0 then ` (+{formatPixels(stats.debugPixels)} grid)` else ""),
		`Floor rotation: {PaintGrid.getFaceRotation("Top")} (O to cycle)   Density: {PaintConfig.PixelsPerStud} px/stud`,
		`Last paint: {string.format("%.2f", lastPaintMs)} ms, {lastChanged} cells changed`,
		`Ink shading: {string.format("%.2f", stats.lastShadeMs)} ms/frame, {formatPixels(stats.pendingShadePixels)} px queued`,
		"[LMB] paint [Q] team [ [ / ] ] brush [G] grid [P] storm [R] reset",
	}
	label.Text = table.concat(lines, "\n")
end

task.spawn(function()
	while true do
		updateOverlay()
		task.wait(0.25)
	end
end)
