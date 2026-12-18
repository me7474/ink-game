-- StarterPlayer/StarterPlayerScripts/Paint/MeshInk (ModuleScript)
--
-- 3D ink renderer for one surface. Ink is real geometry (EditableMesh ->
-- MeshPart) sitting just above the surface, so the engine lights it: specular
-- highlights and sky reflections that move with the camera, shadows, the
-- material's surface texture, and edges that stay smooth at any distance.
--
-- Layout: the surface's mask (one u8 team id per sample, MeshConfig
-- SamplesPerStud) is split into square chunks. Each chunk has one MeshPart per
-- team, created the first time that team's ink reaches the chunk. When paint
-- lands, the chunks it touches are queued and rebuilt by InkMesher within a
-- per-frame time budget.
--
-- Engine notes (from the EditableMesh docs): visual edits show immediately
-- without re-creating the MeshPart; limits are 60,000 vertices and 20,000
-- triangles per mesh; editable memory on clients has a device budget, and
-- creation fails (nil / error) when it runs out. To stay inside that budget
-- on a fully painted map, idle chunks are frozen (see ChunkMesh below).

local AssetService = game:GetService("AssetService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local PaintGrid = require(Shared:WaitForChild("PaintGrid"))
local PaintConfig = require(Shared.Config:WaitForChild("Paint"))
local Teams = require(Shared.Config:WaitForChild("Teams"))
local InkShader = require(script.Parent:WaitForChild("InkShader"))
local InkMesher = require(script.Parent:WaitForChild("InkMesher"))

type Surface = PaintGrid.Surface

local MeshConfig = PaintConfig.Mesh

-- Splat shape for the mask. Droplets are at least 2 samples wide, which at low
-- sample densities is a chunky blob, so they're off below 2 samples per stud.
local stampLook = table.clone(PaintConfig.Look)
if MeshConfig.SamplesPerStud < 2 then
	stampLook.Droplets = false
end
local MAX_TRIANGLES = 19900 -- engine limit is 20,000; leave room for the anchors

-- A chunk's mesh for one team is either:
--   hot    : has an EditableMesh (uses the device's editable memory budget),
--            needed while paint is landing on it
--   frozen : the EditableMesh was turned into read-only content
--            (CreateDataModelContentAsync) and destroyed; shows the same
--            geometry but costs no editable budget
-- Chunks freeze after FreezeAfterSeconds without edits, and right away when
-- the budget runs out. Painting a frozen chunk builds a fresh EditableMesh
-- from the mask (the mask is the source of truth), so nothing is read back.
export type ChunkMesh = {
	team: number,
	mesh: EditableMesh?, -- nil while frozen
	part: MeshPart?, -- nil until the first CreateMeshPartAsync finishes
	triangles: number,
	gen: number, -- bumped on every write; a freeze started before a write is dropped
	lastEdit: number,
	busy: boolean, -- an async link or freeze is in flight
	dead: boolean,
}

export type State = {
	surface: Surface,
	mask: buffer,
	w: number, -- samples
	h: number,
	chunkCells: number,
	chunksX: number,
	chunksY: number,
	meshes: { [number]: { [number]: ChunkMesh } }, -- chunkIndex -> team -> mesh
	dirty: { [number]: boolean },
	dirtyQueue: { number },
}

local MeshInk = {}

local states: { [State]: true } = {}
local folder: Folder? = nil
local lastRebuildMs = 0
local totalTriangles = 0
local totalMeshes = 0
local hotMeshes = 0
local pressureUntil = 0 -- while now < this, freeze idle chunks aggressively
local budgetWarned = false
local freezeFailures = 0
local lastFreezeScan = 0

local function getFolder(): Folder
	if folder and folder.Parent then
		return folder
	end
	local f = Instance.new("Folder")
	f.Name = "InkMeshes"
	f.Parent = Workspace
	folder = f
	return f
end

local function mesherOptions(state: State)
	return {
		sizeU = state.surface.sizeU,
		sizeV = state.surface.sizeV,
		edgeSoftness = MeshConfig.EdgeSoftness,
		thickness = MeshConfig.Thickness,
		studsPerTile = MeshConfig.StudsPerTile,
		maxTriangles = MAX_TRIANGLES,
	}
end

-- Chunk bounds in cells and in surface studs.
local function chunkCells(state: State, index: number): (number, number, number, number)
	local cx = index % state.chunksX
	local cy = index // state.chunksX
	local i0 = cx * state.chunkCells
	local j0 = cy * state.chunkCells
	local i1 = math.min(i0 + state.chunkCells, state.w - 1)
	local j1 = math.min(j0 + state.chunkCells, state.h - 1)
	return i0, j0, i1, j1
end

-- Chunk box in surface studs: u range, v range (node centers), and center.
local function chunkBox(state: State, index: number): (number, number, number, number)
	local i0, j0, i1, j1 = chunkCells(state, index)
	local du = state.surface.sizeU / state.w
	local dv = state.surface.sizeV / state.h
	return (i0 + 0.5) * du, (j0 + 0.5) * dv, (i1 + 0.5) * du, (j1 + 0.5) * dv
end

-- Tiny downward-facing triangles at two opposite corners of the chunk's box.
-- They keep the mesh bounds identical on every rebuild (so the MeshPart's size
-- and placement never drift) and are too small to see, and face away from view.
local ANCHOR = 0.001
local function anchorTriangles(halfU: number, halfH: number, halfV: number): ({ Vector3 }, { { number } })
	local verts = {
		Vector3.new(-halfU, -halfH, -halfV),
		Vector3.new(-halfU + ANCHOR, -halfH, -halfV),
		Vector3.new(-halfU, -halfH, -halfV + ANCHOR),
		Vector3.new(halfU, halfH, halfV),
		Vector3.new(halfU - ANCHOR, halfH, halfV),
		Vector3.new(halfU, halfH, halfV - ANCHOR),
	}
	-- Wound to face -Y (down).
	return verts, { { 1, 2, 3 }, { 4, 5, 6 } }
end

local function partCFrame(state: State, index: number): CFrame
	local surface = state.surface
	local u0, v0, u1, v1 = chunkBox(state, index)
	local cu, cv = (u0 + u1) / 2, (v0 + v1) / 2
	local cf = surface.part.CFrame
	local uW = cf:VectorToWorldSpace(surface.uAxis)
	local vW = cf:VectorToWorldSpace(surface.vAxis)
	local nW = cf:VectorToWorldSpace(surface.normal)
	local origin = PaintGrid.uvToWorld(surface, cu / surface.sizeU, cv / surface.sizeV)
	local pos = origin + nW * (MeshConfig.Lift + MeshConfig.Thickness / 2)
	-- Mesh-local X = u, Y = surface normal, Z = v. (u, n, v) is right-handed.
	return CFrame.fromMatrix(pos, uW, nW, vW)
end

local EMPTY_GEOMETRY: InkMesher.Geometry = {
	vertexCount = 0,
	triangleCount = 0,
	positions = {},
	normals = {},
	uvs = {},
	triangles = {},
	truncated = false,
}

local MESH_PART_OPTIONS = {
	CollisionFidelity = Enum.CollisionFidelity.Box,
	RenderFidelity = Enum.RenderFidelity.Precise,
}

-- Writes geometry (in surface studs) into a hot chunk's EditableMesh.
local function writeMesh(state: State, index: number, chunk: ChunkMesh, geo: InkMesher.Geometry)
	local mesh = chunk.mesh :: EditableMesh
	local u0, v0, u1, v1 = chunkBox(state, index)
	local cu, cv = (u0 + u1) / 2, (v0 + v1) / 2
	local halfH = MeshConfig.Thickness / 2

	mesh:Clear()

	local anchorVerts, anchorFaces = anchorTriangles((u1 - u0) / 2, halfH, (v1 - v0) / 2)
	local n = geo.vertexCount
	local verts = table.create(n + #anchorVerts)
	local normals = table.create(n)
	local uvs = table.create(n)
	local P, N, UV = geo.positions, geo.normals, geo.uvs
	for v = 1, n do
		local p = v * 3
		verts[v] = Vector3.new(P[p - 2] - cu, P[p - 1] - halfH, P[p] - cv)
		normals[v] = Vector3.new(N[p - 2], N[p - 1], N[p])
		uvs[v] = Vector2.new(UV[v * 2 - 1], UV[v * 2])
	end
	for k, av in anchorVerts do
		verts[n + k] = av
	end

	local vIds = mesh:BatchAdd(Enum.MeshAttribute.Vertex, verts)

	local triCount = geo.triangleCount
	local faces = table.create(triCount + #anchorFaces)
	local T = geo.triangles
	for t = 1, triCount do
		local o = t * 3
		faces[t] = { vIds[T[o - 2]], vIds[T[o - 1]], vIds[T[o]] }
	end
	for k, af in anchorFaces do
		faces[triCount + k] = { vIds[n + af[1]], vIds[n + af[2]], vIds[n + af[3]] }
	end
	local fIds = mesh:BatchAdd(Enum.MeshAttribute.Face, faces)

	if triCount > 0 then
		-- Explicit normals (from the global height field, so chunk borders match)
		-- and UVs (in studs / StudsPerTile, so material textures tile evenly).
		local nIds = mesh:BatchAdd(Enum.MeshAttribute.Normal, normals)
		local uvIds = mesh:BatchAdd(Enum.MeshAttribute.UV, uvs)
		local cornerVerts = table.create(triCount * 3)
		local cornerFaces = table.create(triCount * 3)
		local cornerNormals = table.create(triCount * 3)
		local cornerUVs = table.create(triCount * 3)
		for t = 1, triCount do
			local fid = fIds[t]
			for c = 0, 2 do
				local v = T[t * 3 - 2 + c]
				local k = t * 3 - 2 + c
				cornerVerts[k] = vIds[v]
				cornerFaces[k] = fid
				cornerNormals[k] = nIds[v]
				cornerUVs[k] = uvIds[v]
			end
		end
		mesh:BatchSetVertexFaceAttributes(cornerVerts, cornerFaces, cornerNormals)
		mesh:BatchSetVertexFaceAttributes(cornerVerts, cornerFaces, cornerUVs)
	end

	totalTriangles += triCount - chunk.triangles
	chunk.triangles = triCount
	chunk.gen += 1
	chunk.lastEdit = os.clock()
end

-- Creates an EditableMesh, or returns nil when the device budget is full (and
-- starts freezing idle chunks to make room).
local function newEditableMesh(): EditableMesh?
	local ok, mesh = pcall(function()
		return AssetService:CreateEditableMesh()
	end)
	if ok and mesh then
		hotMeshes += 1
		return mesh
	end
	pressureUntil = os.clock() + 1
	if not budgetWarned then
		budgetWarned = true
		warn(`MeshInk: editable mesh budget full ({if ok then "nil" else mesh}); freezing idle ink to make room`)
	end
	return nil
end

local function setupPart(state: State, index: number, team: number, part: MeshPart)
	part.Name = `Ink_{state.surface.id}_{index}_{team}`
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false -- paint raycasts must hit the real surface
	part.CanTouch = false
	part.CastShadow = false
	part.Massless = true
	part.Color = Teams.getColor(team)
	local okMaterial, material = pcall(function()
		return (Enum.Material :: any)[MeshConfig.Material]
	end)
	part.Material = if okMaterial and material then material else Enum.Material.SmoothPlastic
	if MeshConfig.MaterialVariant ~= "" then
		part.MaterialVariant = MeshConfig.MaterialVariant
	end
	part.Reflectance = MeshConfig.Reflectance
	part.CFrame = partCFrame(state, index)
	part.Parent = getFolder()
end

-- Links a chunk's (new) EditableMesh to its MeshPart: creates the part the
-- first time, otherwise swaps the mesh in with ApplyMesh. Async.
local function linkMesh(state: State, index: number, chunk: ChunkMesh, mesh: EditableMesh)
	chunk.busy = true
	task.spawn(function()
		local ok, temp = pcall(function()
			return AssetService:CreateMeshPartAsync(Content.fromObject(mesh), MESH_PART_OPTIONS)
		end)
		chunk.busy = false
		if not ok or not temp then
			if not chunk.dead then
				warn(`MeshInk: CreateMeshPartAsync failed on "{state.surface.id}": {temp}`)
			end
			return
		end
		if chunk.dead or not states[state] or chunk.mesh ~= mesh then
			temp:Destroy() -- superseded while we waited
			return
		end
		if chunk.part then
			chunk.part:ApplyMesh(temp)
			temp:Destroy()
		else
			setupPart(state, index, chunk.team, temp)
			chunk.part = temp
		end
	end)
end

-- Turns a hot chunk's mesh into read-only content and frees the EditableMesh.
local function freezeChunk(chunk: ChunkMesh)
	local mesh = chunk.mesh :: EditableMesh
	local gen = chunk.gen
	chunk.busy = true
	task.spawn(function()
		local ok, result, content = pcall(function()
			return AssetService:CreateDataModelContentAsync(Content.fromObject(mesh))
		end)
		if not ok or result ~= Enum.CreateContentResult.Success then
			chunk.busy = false
			chunk.lastEdit = os.clock() -- wait before trying this chunk again
			freezeFailures += 1
			if freezeFailures == 1 then
				warn(`MeshInk: couldn't freeze ink ({if ok then tostring(result) else result}); it stays editable`)
			end
			return
		end
		local okPart, temp = pcall(function()
			return AssetService:CreateMeshPartAsync(content, MESH_PART_OPTIONS)
		end)
		chunk.busy = false
		if not okPart or not temp then
			return
		end
		if chunk.dead or chunk.mesh ~= mesh or chunk.gen ~= gen or not chunk.part then
			temp:Destroy() -- painted again while we waited: stay hot
			return
		end
		chunk.part:ApplyMesh(temp)
		temp:Destroy()
		mesh:Destroy()
		chunk.mesh = nil
		hotMeshes -= 1
	end)
end

local function destroyChunk(chunk: ChunkMesh)
	chunk.dead = true
	totalTriangles -= chunk.triangles
	totalMeshes -= 1
	if chunk.part then
		chunk.part:Destroy()
		chunk.part = nil
	end
	if chunk.mesh then
		chunk.mesh:Destroy()
		chunk.mesh = nil
		hotMeshes -= 1
	end
end

-- Rebuilds every team's mesh in a chunk. Returns false if it couldn't get an
-- EditableMesh (budget full); the caller retries later.
local function rebuildChunk(state: State, index: number): boolean
	local i0, j0, i1, j1 = chunkCells(state, index)
	local opts = mesherOptions(state)
	for _, team in Teams.List do
		local geo = InkMesher.buildChunk(state.mask, state.w, state.h, i0, j0, i1, j1, team, opts)
		local byTeam: { [number]: ChunkMesh }? = state.meshes[index]
		local chunk: ChunkMesh? = if byTeam then byTeam[team] else nil

		if geo.triangleCount == 0 then
			if chunk and byTeam then
				-- No ink left: free everything.
				destroyChunk(chunk)
				byTeam[team] = nil
			end
		else
			if not chunk then
				local mesh = newEditableMesh()
				if not mesh then
					return false
				end
				local newChunk: ChunkMesh = {
					team = team,
					mesh = mesh,
					part = nil,
					triangles = 0,
					gen = 0,
					lastEdit = os.clock(),
					busy = false,
					dead = false,
				}
				totalMeshes += 1
				-- Anchors first, so the part's bounds are final when it's created.
				writeMesh(state, index, newChunk, EMPTY_GEOMETRY)
				linkMesh(state, index, newChunk, mesh)
				local teams = byTeam or {}
				state.meshes[index] = teams
				teams[team] = newChunk
				chunk = newChunk
			elseif not chunk.mesh then
				-- Frozen: thaw with a fresh EditableMesh built from the mask.
				local mesh = newEditableMesh()
				if not mesh then
					return false
				end
				chunk.mesh = mesh
				writeMesh(state, index, chunk, EMPTY_GEOMETRY)
				linkMesh(state, index, chunk, mesh)
			end
			writeMesh(state, index, chunk :: ChunkMesh, geo)
		end

		if geo.truncated then
			warn(`MeshInk: chunk {index} of "{state.surface.id}" hit the triangle limit; lower SamplesPerStud or ChunkStuds`)
		end
	end
	return true
end

local function queueChunk(state: State, index: number)
	if not state.dirty[index] then
		state.dirty[index] = true
		table.insert(state.dirtyQueue, index)
	end
end

-- Queues every chunk touched by a sample-space rect (inclusive).
local function queueRect(state: State, x0: number, y0: number, x1: number, y1: number)
	-- A changed sample affects coverage within EdgeSoftness, gradients one node
	-- further, and cells touch nodes on both sides.
	local pad = math.floor(MeshConfig.EdgeSoftness) + 2
	local c = state.chunkCells
	local cx0 = math.max(0, (x0 - pad) // c)
	local cy0 = math.max(0, (y0 - pad) // c)
	local cx1 = math.min(state.chunksX - 1, (x1 + pad) // c)
	local cy1 = math.min(state.chunksY - 1, (y1 + pad) // c)
	for cy = cy0, cy1 do
		for cx = cx0, cx1 do
			queueChunk(state, cy * state.chunksX + cx)
		end
	end
end

--------------------------------------------------------------------------------
-- Public API (used by PaintRenderer)
--------------------------------------------------------------------------------

-- Returns a mesh state for the surface, or nil if EditableMesh isn't usable
-- here (then the caller should use the image renderer).
function MeshInk.create(surface: Surface): State?
	-- Probe: can this client create editable meshes at all?
	local ok, probe = pcall(function()
		return AssetService:CreateEditableMesh()
	end)
	if not ok or not probe then
		warn(`MeshInk: EditableMesh unavailable ({if ok then "memory budget" else probe}); "{surface.id}" uses the image renderer`)
		return nil
	end
	probe:Destroy()

	local sps = MeshConfig.SamplesPerStud
	local w = math.max(2, math.round(surface.sizeU * sps))
	local h = math.max(2, math.round(surface.sizeV * sps))
	local chunkCellCount = math.max(4, math.round(MeshConfig.ChunkStuds * sps))
	local state: State = {
		surface = surface,
		mask = buffer.create(w * h),
		w = w,
		h = h,
		chunkCells = chunkCellCount,
		chunksX = math.ceil((w - 1) / chunkCellCount),
		chunksY = math.ceil((h - 1) / chunkCellCount),
		meshes = {},
		dirty = {},
		dirtyQueue = {},
	}
	states[state] = true
	return state
end

function MeshInk.destroy(state: State)
	states[state] = nil
	for _, byTeam in state.meshes do
		for _, chunk in byTeam do
			destroyChunk(chunk)
		end
	end
	table.clear(state.meshes)
end

-- (u, v) in 0..1, radius in studs.
function MeshInk.splat(state: State, u: number, v: number, radiusStuds: number, team: number)
	local sps = 0.5 * (state.w / state.surface.sizeU + state.h / state.surface.sizeV)
	local r = radiusStuds * sps
	if team ~= 0 then
		r += InkMesher.stampPadding(r, MeshConfig.EdgeSoftness)
	end
	local x0, y0, x1, y1 = InkShader.stamp(state.mask, state.w, state.h, u * state.w, v * state.h, r, team, stampLook)
	if x0 then
		queueRect(state, x0, y0, x1, y1)
	end
end

function MeshInk.clear(state: State)
	buffer.fill(state.mask, 0, 0)
	for index in state.meshes do
		queueChunk(state, index)
	end
end

-- Rebuilds the mask from the ownership grid (resync / late join).
function MeshInk.loadFromGrid(state: State)
	local surface = state.surface
	local w, h = state.w, state.h
	local cells, cellsX, cellsY = surface.cells, surface.cellsX, surface.cellsY
	for y = 0, h - 1 do
		local cellRow = math.min(cellsY - 1, (y + 0.5) * cellsY // h) * cellsX
		for x = 0, w - 1 do
			local cellX = math.min(cellsX - 1, (x + 0.5) * cellsX // w)
			buffer.writeu8(state.mask, y * w + x, buffer.readu8(cells, cellRow + cellX))
		end
	end
	queueRect(state, 0, 0, w - 1, h - 1)
end

-- Freezes hot chunks that haven't been painted for a while. Scans a few times
-- a second. Under budget pressure it freezes anything idle for 0.1 s, even
-- chunks waiting in the rebuild queue: otherwise the queue can deadlock, with
-- every editable mesh held by queued chunks while the chunk at the front waits
-- for one. A frozen chunk keeps showing its last geometry and thaws when its
-- rebuild comes up.
local function freezeIdleChunks()
	local now = os.clock()
	local pressure = now < pressureUntil
	if not pressure and now - lastFreezeScan < 0.25 then
		return
	end
	lastFreezeScan = now
	local idleFor = if pressure then 0.1 else MeshConfig.FreezeAfterSeconds
	local limit = if pressure then 64 else 8 -- freezes started per scan
	local started = 0
	for state in states do
		for index, byTeam in state.meshes do
			if pressure or not state.dirty[index] then
				for _, chunk in byTeam do
					if chunk.mesh and chunk.part and not chunk.busy and now - chunk.lastEdit >= idleFor then
						freezeChunk(chunk)
						started += 1
						if started >= limit then
							return
						end
					end
				end
			end
		end
	end
end

-- Rebuilds queued chunks across all surfaces until the frame budget is used,
-- then freezes idle ones.
function MeshInk.process()
	local budget = MeshConfig.RebuildMsPerFrame / 1000
	local t0 = os.clock()
	local didWork = false
	for state in states do
		local queue = state.dirtyQueue
		local attempts = #queue -- each queued chunk at most once per frame
		while attempts > 0 and #queue > 0 and os.clock() - t0 < budget do
			attempts -= 1
			local index = table.remove(queue, 1)
			state.dirty[index] = nil
			didWork = true
			if not rebuildChunk(state, index) then
				-- Out of editable budget: back of the queue, so chunks that already
				-- have meshes can still update while freezing makes room.
				state.dirty[index] = true
				table.insert(queue, index)
			end
		end
	end
	if didWork then
		lastRebuildMs = (os.clock() - t0) * 1000
	end
	freezeIdleChunks()
end

function MeshInk.getStats()
	local queued = 0
	for state in states do
		queued += #state.dirtyQueue
	end
	return {
		meshes = totalMeshes,
		hot = hotMeshes,
		frozen = totalMeshes - hotMeshes,
		triangles = totalTriangles,
		queuedChunks = queued,
		lastRebuildMs = lastRebuildMs,
		freezeFailures = freezeFailures,
	}
end

return MeshInk
