-- Command-bar script (not a game script).
-- Paste this whole file into Studio's Command Bar (View > Command Bar) and
-- press Enter. It builds a small test area in Workspace.PaintTest:
--   * Floor_A1  96 x 96 floor, paints on Top, counts for score (Scoring)
--   * Wall_A1   40 x 16 wall,  paints on Front, does NOT count for score
--   * a SpawnLocation at the south edge, facing the wall
-- Running it again replaces the old PaintTest folder. Ctrl+Z undoes it.

local CollectionService = game:GetService("CollectionService")
local ChangeHistoryService = game:GetService("ChangeHistoryService")

local recording = ChangeHistoryService:TryBeginRecording("Create paint test area")

local old = workspace:FindFirstChild("PaintTest")
if old then
	old:Destroy()
end

local folder = Instance.new("Folder")
folder.Name = "PaintTest"

local function makePart(props)
	local part = Instance.new("Part")
	part.Anchored = true
	part.Material = Enum.Material.SmoothPlastic
	part.Color = Color3.fromRGB(163, 162, 165)
	part.TopSurface = Enum.SurfaceType.Smooth
	part.BottomSurface = Enum.SurfaceType.Smooth
	for key, value in props do
		part[key] = value
	end
	part.Parent = folder
	return part
end

local floor = makePart({
	Name = "Floor_A1",
	Size = Vector3.new(96, 1, 96),
	Position = Vector3.new(0, 0.5, 0),
})
CollectionService:AddTag(floor, "Paintable")
CollectionService:AddTag(floor, "Scoring")
floor:SetAttribute("SurfaceId", "Floor_A1")
floor:SetAttribute("PaintFace", "Top")

-- Wall on the north side. Its Front face (-Z) looks back toward the spawn.
local wall = makePart({
	Name = "Wall_A1",
	Size = Vector3.new(40, 16, 2),
	Position = Vector3.new(0, 1 + 8, 30),
})
CollectionService:AddTag(wall, "Paintable")
wall:SetAttribute("SurfaceId", "Wall_A1")
wall:SetAttribute("PaintFace", "Front")

local spawn = Instance.new("SpawnLocation")
spawn.Name = "TestSpawn"
spawn.Anchored = true
spawn.Size = Vector3.new(6, 1, 6)
spawn.CFrame = CFrame.new(0, 1.5, -40) -- default orientation faces -Z; players turn to look
spawn.Neutral = true
spawn.Parent = folder

folder.Parent = workspace

if recording then
	ChangeHistoryService:FinishRecording(recording, Enum.FinishRecordingOperation.Commit)
end
print("PaintTest area created: Floor_A1 (Top, Scoring) and Wall_A1 (Front)")
