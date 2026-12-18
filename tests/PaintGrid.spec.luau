-- Tests for src/shared/PaintGrid.lua. Run with: tests/run.sh
-- (mocks.luau is prepended to this file by run.sh)

local PaintGrid = require("./PaintGrid")
local Teams = require("./Config/Teams")

local passed, failed = 0, 0
local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then
		passed += 1
	else
		failed += 1
		print("FAIL " .. name .. ": " .. tostring(err))
	end
end
local function eq(a, b, msg)
	if a ~= b then error(`{msg or "values differ"}: expected {tostring(b)}, got {tostring(a)}`, 2) end
end
local function near(a, b, msg)
	if math.abs(a - b) > 1e-6 then error(`{msg or "values differ"}: expected {b}, got {a}`, 2) end
end
local function countsMatch(surface)
	local recount = PaintGrid.recount(surface)
	for team, n in surface.counts do
		eq(recount[team] or 0, n, `count for team {team}`)
	end
end

-- 96 x 96 floor centered at (0, 0.5, 0), top face at y = 1.
local floorPart = makePart("Floor", Vector3.new(96, 1, 96), CFrame.new(0, 0.5, 0),
	{ SurfaceId = "Floor_A1", PaintFace = "Top" }, { "Paintable", "Scoring" })
-- 40 x 16 wall, front face at z = 29.
local wallPart = makePart("Wall", Vector3.new(40, 16, 2), CFrame.new(0, 9, 30),
	{ SurfaceId = "Wall_A1", PaintFace = "Front" }, { "Paintable" })

local floor = PaintGrid.register(floorPart)
local wall = PaintGrid.register(wallPart)

test("surface dimensions", function()
	eq(floor.cellsX, 96); eq(floor.cellsY, 96)
	eq(floor.imageW, 768); eq(floor.imageH, 768)
	eq(wall.cellsX, 40); eq(wall.cellsY, 16)
	eq(wall.scoring, false); eq(floor.scoring, true)
	eq(floor.counts[0], 96 * 96)
end)

test("worldToUV / uvToWorld round trip", function()
	for _, s in { floor, wall } do
		for _, uv in { { 0.1, 0.2 }, { 0.5, 0.5 }, { 0.93, 0.07 } } do
			local p = PaintGrid.uvToWorld(s, uv[1], uv[2])
			local u, v, h = PaintGrid.worldToUV(s, p)
			near(u, uv[1], "u"); near(v, uv[2], "v"); near(h, 0, "height")
		end
	end
end)

test("face center maps to uv 0.5 and height is measured from the face", function()
	local u, v, h = PaintGrid.worldToUV(floor, Vector3.new(0, 3, 0))
	near(u, 0.5); near(v, 0.5); near(h, 2)
	local wu, wv, wh = PaintGrid.worldToUV(wall, Vector3.new(0, 9, 29))
	near(wu, 0.5); near(wv, 0.5); near(wh, 0)
end)

test("wall: higher world Y means smaller v (image top is up)", function()
	local _, vLow = PaintGrid.worldToUV(wall, Vector3.new(0, 2, 29))
	local _, vHigh = PaintGrid.worldToUV(wall, Vector3.new(0, 16, 29))
	assert(vHigh < vLow, "v should decrease going up")
end)

test("worldToCell bounds", function()
	local x, y = PaintGrid.worldToCell(floor, Vector3.new(0, 1, 0))
	eq(x, 48); eq(y, 48)
	local nx = PaintGrid.worldToCell(floor, Vector3.new(60, 1, 0))
	eq(nx, nil, "off-surface returns nil")
end)

test("cellToPixel gives the cell center", function()
	local px, py = PaintGrid.cellToPixel(floor, 0, 0)
	near(px, 4); near(py, 4) -- 8 px/stud, 1 cell/stud
end)

test("paintCircle changes the right number of cells and keeps counts", function()
	PaintGrid.clearSurface(floor)
	-- radius 2 around a cell center: cells whose centers are within 2 -> 13 cells
	local changed = PaintGrid.paintCircle(floor, 10.5, 10.5, 2, Teams.A)
	eq(changed, 13)
	eq(floor.counts[Teams.A], 13)
	eq(floor.counts[0], 96 * 96 - 13)
	-- repainting the same spot changes nothing
	eq(PaintGrid.paintCircle(floor, 10.5, 10.5, 2, Teams.A), 0)
	-- overpaint with B: all 13 flip
	eq(PaintGrid.paintCircle(floor, 10.5, 10.5, 2, Teams.B), 13)
	eq(floor.counts[Teams.A], 0); eq(floor.counts[Teams.B], 13)
	countsMatch(floor)
end)

test("tiny splat still claims its center cell", function()
	PaintGrid.clearSurface(floor)
	eq(PaintGrid.paintCircle(floor, 5.1, 5.1, 0.1, Teams.A), 1)
	eq(PaintGrid.getCell(floor, 5, 5), Teams.A)
end)

test("splats at the edge are clipped, not wrapped", function()
	PaintGrid.clearSurface(floor)
	PaintGrid.paintCircle(floor, 0, 0, 3, Teams.A)
	eq(PaintGrid.getCell(floor, 95, 0), 0, "no wrap to the right edge")
	eq(PaintGrid.getCell(floor, 0, 95), 0, "no wrap to the bottom edge")
	PaintGrid.paintCircle(floor, 96, 96, 3, Teams.B)
	countsMatch(floor)
end)

test("random splats: counters always match a full recount", function()
	PaintGrid.clearSurface(floor)
	PaintGrid.clearSurface(wall)
	math.randomseed(1234)
	for _ = 1, 2000 do
		local s = if math.random() < 0.7 then floor else wall
		local team = math.random(0, 2)
		PaintGrid.paintUV(s, math.random() * 1.2 - 0.1, math.random() * 1.2 - 0.1, math.random() * 6, team)
	end
	countsMatch(floor); countsMatch(wall)
end)

test("countCoverage only counts Scoring surfaces by default", function()
	PaintGrid.clearSurface(floor)
	PaintGrid.clearSurface(wall)
	PaintGrid.paintCircle(floor, 50, 50, 5, Teams.A)
	PaintGrid.paintCircle(wall, 20, 8, 5, Teams.B)
	local counts, total = PaintGrid.countCoverage()
	eq(total, 96 * 96)
	eq(counts[Teams.A], floor.counts[Teams.A])
	eq(counts[Teams.B], 0)
	local all, allTotal = PaintGrid.countCoverage(false)
	eq(allTotal, 96 * 96 + 40 * 16)
	eq(all[Teams.B], wall.counts[Teams.B])
end)

test("paintAtWorld paints under the given position; getCellAt reads it back", function()
	PaintGrid.clearSurface(floor)
	local changed, u, v = PaintGrid.paintAtWorld(floor, Vector3.new(-20, 1, 15), 2, Teams.B)
	assert(changed > 0)
	local team, surface, x, y = PaintGrid.getCellAt(Vector3.new(-20, 3, 15)) -- standing 2 studs above
	eq(team, Teams.B); eq(surface, floor)
	local ex, ey = PaintGrid.worldToCell(floor, Vector3.new(-20, 1, 15))
	eq(x, ex); eq(y, ey)
	eq(PaintGrid.getCellAt(Vector3.new(-20, 10, 15)), nil, "too high above the floor")
	eq(PaintGrid.getCellAt(Vector3.new(200, 1, 0)), nil, "off the map")
end)

test("getCellAt finds wall paint", function()
	PaintGrid.clearSurface(wall)
	PaintGrid.paintAtWorld(wall, Vector3.new(5, 10, 29), 2, Teams.A)
	local team, surface = PaintGrid.getCellAt(Vector3.new(5, 10, 28))
	eq(team, Teams.A); eq(surface, wall)
end)

test("isPaintFaceNormal", function()
	assert(PaintGrid.isPaintFaceNormal(floor, Vector3.new(0, 1, 0)))
	assert(not PaintGrid.isPaintFaceNormal(floor, Vector3.new(0, -1, 0)))
	assert(PaintGrid.isPaintFaceNormal(wall, Vector3.new(0, 0, -1)))
	assert(not PaintGrid.isPaintFaceNormal(wall, Vector3.new(0, 0, 1)))
end)

test("rotated part: math follows the part's CFrame", function()
	local part = makePart("Rot", Vector3.new(10, 1, 20), CFrame.yaw90(100, 0.5, 0),
		{ SurfaceId = "Rot", PaintFace = "Top" }, {})
	local s = PaintGrid.newSurface(part, "Rot", "Top", false)
	local p = PaintGrid.uvToWorld(s, 0.25, 0.75)
	local u, v, h = PaintGrid.worldToUV(s, p)
	near(u, 0.25); near(v, 0.75); near(h, 0)
end)

test("oversized part is clamped to the image limit", function()
	local big = makePart("Big", Vector3.new(400, 1, 100), CFrame.new(0, 0, 0), {}, {})
	local s = PaintGrid.newSurface(big, "Big", "Top", false)
	-- Which side is "width" depends on TopFaceRotation, so check both ways.
	eq(math.max(s.imageW, s.imageH), 1024)
	eq(math.min(s.imageW, s.imageH), 256)
	eq(s.cellsX * s.cellsY, 400 * 100)
end)

test("duplicate SurfaceId is rejected", function()
	local dup = makePart("Dup", Vector3.new(4, 1, 4), CFrame.new(0, 0, 0), { SurfaceId = "Floor_A1" }, {})
	eq(PaintGrid.register(dup), nil)
end)

test("unregister removes the surface", function()
	local temp = makePart("Temp", Vector3.new(4, 1, 4), CFrame.new(0, 50, 0), { SurfaceId = "Temp" }, {})
	PaintGrid.register(temp)
	eq(#PaintGrid.getSurfaces(), 3)
	PaintGrid.unregister(temp)
	eq(#PaintGrid.getSurfaces(), 2)
	eq(PaintGrid.getSurface("Temp"), nil)
end)

test("face rotations never mirror the image and keep the round trip", function()
	local function cross(a, b)
		return Vector3.new(a.Y * b.Z - a.Z * b.Y, a.Z * b.X - a.X * b.Z, a.X * b.Y - a.Y * b.X)
	end
	local original = PaintGrid.getFaceRotation("Top")
	local seen = {}
	for steps = 0, 3 do
		PaintGrid.setFaceRotation("Top", steps)
		local axes = PaintGrid.FACE_AXES.Top
		local c = cross(axes.u, axes.v)
		near(c:Dot(axes.normal), -1, `u x v must equal -normal at rotation {steps}`)
		seen[`{axes.u.X},{axes.u.Z}`] = true
		local part = makePart("R", Vector3.new(30, 1, 50), CFrame.new(5, 0, 5), {}, {})
		local s = PaintGrid.newSurface(part, "R", "Top", false)
		local p = PaintGrid.uvToWorld(s, 0.2, 0.9)
		local u, v = PaintGrid.worldToUV(s, p)
		near(u, 0.2); near(v, 0.9)
		eq(s.cellsX * s.cellsY, 30 * 50)
	end
	local distinct = 0
	for _ in seen do distinct += 1 end
	eq(distinct, 4, "four distinct orientations")
	PaintGrid.setFaceRotation("Top", 4) -- wraps to 0
	eq(PaintGrid.getFaceRotation("Top"), 0)
	PaintGrid.setFaceRotation("Top", original)
end)

test("rotation 2 is the 180-degree turn of rotation 0", function()
	local original = PaintGrid.getFaceRotation("Top")
	PaintGrid.setFaceRotation("Top", 0)
	local a = PaintGrid.FACE_AXES.Top
	PaintGrid.setFaceRotation("Top", 2)
	local b = PaintGrid.FACE_AXES.Top
	near(a.u:Dot(b.u), -1); near(a.v:Dot(b.v), -1)
	PaintGrid.setFaceRotation("Top", original)
end)

print(`{passed} passed, {failed} failed`)
if failed > 0 then
	error("tests failed")
end
