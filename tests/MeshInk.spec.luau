-- Tests MeshInk's hot/frozen chunk lifecycle against MeshMocks (a fake
-- AssetService with a hard budget of live EditableMeshes and async calls).

local M = require("./MeshMocks")
local MeshInk = require("./MeshInk")

local passed, failed = 0, 0
local current = nil -- state of the running test, destroyed even if it fails
local function test(name, fn)
	local ok, err = pcall(fn)
	if current then
		MeshInk.destroy(current)
		current = nil
	end
	for _ = 1, 5 do M.step() end
	M.maxLive = M.live
	if ok then passed += 1 else failed += 1; print("FAIL " .. name .. ": " .. tostring(err)) end
end

-- 128 x 128 stud floor: at 2 samples/stud and 16-stud chunks, 8 x 8 chunks.
local nextId = 0
local function makeSurface()
	nextId += 1
	local part = makePart("Floor" .. nextId, Vector3.new(128, 1, 128), CFrame.new(0, 0.5, 0), {}, {})
	local surface = PaintGrid.newSurface(part, "Floor" .. nextId, "Top", true)
	return surface
end

local function frame(dt)
	MeshInk.process()
	M.step()
	M.now += dt or 1 / 30
end

-- Every chunk's part must show exactly the latest geometry, and no chunk may
-- be left without a part once things settle.
local function checkDisplayed(state)
	local count = 0
	for index, byTeam in state.meshes do
		for team, chunk in byTeam do
			count += 1
			assert(not chunk.dead, "dead chunk still listed")
			assert(chunk.part, `chunk {index}/{team} has no part`)
			local shown = M.facesOf(chunk.part.content) - 2 -- minus the 2 anchor triangles
			assert(shown == chunk.triangles, `chunk {index}/{team} shows {shown} tris, latest is {chunk.triangles}`)
		end
	end
	return count
end

test("painting a whole floor stays within the budget and everything shows", function()
	M.budget = 6
	local surface = makeSurface()
	local state = MeshInk.create(surface)
	assert(state)
	current = state
	-- Sweep a brush across every chunk, like players painting the whole map.
	for y = 0, 15 do
		for x = 0, 15 do
			MeshInk.splat(state, (x + 0.5) / 16, (y + 0.5) / 16, 5, 1 + (x + y) % 2)
			frame()
		end
	end
	for _ = 1, 120 do frame() end -- settle: 4 s
	assert(M.maxLive <= M.budget, `live meshes peaked at {M.maxLive}`)
	assert(MeshInk.getStats().queuedChunks == 0, "chunks still queued")
	local chunks = checkDisplayed(state)
	assert(chunks >= 64, `only {chunks} chunk meshes`)
	assert(MeshInk.getStats().hot == 0, "idle chunks did not freeze")
	assert(M.pendingCount() == 0, "async tasks still pending")
end)

test("painting a frozen chunk thaws it and shows the new paint", function()
	M.budget = 6
	local state = MeshInk.create(makeSurface())
	current = state
	MeshInk.splat(state, 0.1, 0.1, 3, 1)
	for _ = 1, 90 do frame() end
	assert(MeshInk.getStats().hot == 0, "did not freeze")
	local before = checkDisplayed(state)
	MeshInk.splat(state, 0.12, 0.1, 4, 1)
	for _ = 1, 5 do frame() end
	assert(MeshInk.getStats().hot >= 1, "did not thaw")
	checkDisplayed(state)
	for _ = 1, 90 do frame() end
	assert(MeshInk.getStats().hot == 0, "did not refreeze")
	assert(checkDisplayed(state) >= before) -- the bigger splat may reach a neighbor chunk
end)

test("painting during a freeze keeps the newest paint", function()
	M.budget = 6
	local state = MeshInk.create(makeSurface())
	current = state
	MeshInk.splat(state, 0.5, 0.5, 3, 2)
	for _ = 1, 45 do frame() end -- past FreezeAfterSeconds: a freeze starts
	-- Paint again on the very next frames while the freeze is in flight.
	MeshInk.splat(state, 0.52, 0.5, 6, 2)
	frame(0)
	MeshInk.splat(state, 0.48, 0.52, 6, 2)
	for _ = 1, 120 do frame() end
	checkDisplayed(state)
end)

test("a tiny budget still gets everything drawn eventually", function()
	M.budget = 1
	local state = MeshInk.create(makeSurface())
	current = state
	for i = 0, 7 do
		MeshInk.splat(state, (i + 0.5) / 8, (i + 0.5) / 8, 4, 1)
	end
	for _ = 1, 300 do frame() end
	assert(M.maxLive <= 1 + 0, `live meshes peaked at {M.maxLive}`)
	assert(MeshInk.getStats().queuedChunks == 0, "chunks still queued")
	assert(checkDisplayed(state) >= 8)
end)

test("erasing everything frees all meshes and parts", function()
	M.budget = 6
	local state = MeshInk.create(makeSurface())
	current = state
	for i = 0, 5 do MeshInk.splat(state, (i + 0.5) / 6, 0.5, 5, 1) end
	for _ = 1, 60 do frame() end
	MeshInk.clear(state)
	for _ = 1, 60 do frame() end
	local stats = MeshInk.getStats()
	assert(stats.meshes == 0 and stats.hot == 0 and stats.triangles == 0, `meshes {stats.meshes}, hot {stats.hot}, tris {stats.triangles}`)
	assert(M.live == 0, `{M.live} EditableMeshes leaked`)
end)

test("random painting, erasing and frame timing (fuzz)", function()
	for seed = 1, 4 do
		M.budget = 3 + seed % 3
		local state = MeshInk.create(makeSurface())
		current = state
		local r = seed * 7919
		local function rnd()
			r = (r * 1103515245 + 12345) % 2147483648
			return r / 2147483648
		end
		for _ = 1, 500 do
			local roll = rnd()
			if roll < 0.5 then
				-- mostly local strokes, like players fighting in one area
				MeshInk.splat(state, 0.3 + rnd() * 0.4, 0.3 + rnd() * 0.4, 1 + rnd() * 5, 1 + math.floor(rnd() * 2))
			elseif roll < 0.6 then
				MeshInk.splat(state, rnd(), rnd(), 2 + rnd() * 6, 0) -- erase
			elseif roll < 0.65 then
				MeshInk.splat(state, rnd(), rnd(), 8, 1 + math.floor(rnd() * 2))
			end
			frame(rnd() * 0.15)
			assert(M.live <= M.budget, `live {M.live} > budget {M.budget}`)
		end
		for _ = 1, 200 do frame() end
		assert(MeshInk.getStats().queuedChunks == 0, `seed {seed}: chunks still queued`)
		assert(M.pendingCount() == 0, `seed {seed}: async tasks pending`)
		checkDisplayed(state)
		assert(MeshInk.getStats().hot == 0, `seed {seed}: idle chunks not frozen`)
		MeshInk.destroy(state)
		current = nil
		assert(M.live == 0, `seed {seed}: {M.live} EditableMeshes leaked`)
	end
end)

print(`{passed} passed, {failed} failed`)
if failed > 0 then error("tests failed") end
