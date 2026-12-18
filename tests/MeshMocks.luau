-- Simulated Roblox pieces for testing MeshInk outside Roblox: an AssetService
-- with a hard EditableMesh budget, async calls that yield until the next
-- simulated frame, task.spawn on coroutines, and a controllable clock.
-- Shared between MeshInk and its test (the CLI caches modules by path).

local M = {}

M.now = 0
M.budget = 6 -- max live EditableMeshes
M.live = 0
M.maxLive = 0
M.created = 0
M.warnings = {}

local pending = {} -- suspended coroutines, resumed on step()

function M.clock()
	return M.now
end

local function yieldFrame()
	coroutine.yield()
end

-- Runs every suspended task once (one simulated frame of async progress).
function M.step()
	local batch = pending
	pending = {}
	for _, co in batch do
		local ok, err = coroutine.resume(co)
		if not ok then
			error("task errored: " .. tostring(err))
		end
		if coroutine.status(co) == "suspended" then
			table.insert(pending, co)
		end
	end
end

function M.pendingCount()
	return #pending
end

M.task = {
	spawn = function(fn, ...)
		local co = coroutine.create(fn)
		local ok, err = coroutine.resume(co, ...)
		if not ok then
			error("task errored: " .. tostring(err))
		end
		if coroutine.status(co) == "suspended" then
			table.insert(pending, co)
		end
		return co
	end,
}

-- EditableMesh
local Mesh = {}
Mesh.__index = Mesh
function Mesh.new()
	M.live += 1
	M.created += 1
	M.maxLive = math.max(M.maxLive, M.live)
	return setmetatable({ nextId = 0, faces = 0, destroyed = false, kind = "EditableMesh" }, Mesh)
end
function Mesh:Clear()
	assert(not self.destroyed, "Clear on destroyed mesh")
	self.faces = 0
end
function Mesh:BatchAdd(attr, data)
	assert(not self.destroyed, "BatchAdd on destroyed mesh")
	local ids = table.create(#data)
	for i = 1, #data do
		self.nextId += 1
		ids[i] = self.nextId
	end
	if attr == "MeshAttribute.Face" then
		self.faces += #data
	end
	return ids
end
function Mesh:BatchSetVertexFaceAttributes(a, b, c)
	assert(#a == #b and #b == #c)
end
function Mesh:Destroy()
	if not self.destroyed then
		self.destroyed = true
		M.live -= 1
	end
end

-- What a MeshPart shows: the live mesh, or a frozen snapshot of face count.
local function facesOf(content)
	if content.opaque then
		return content.faces
	end
	assert(not content.obj.destroyed, "part shows a destroyed EditableMesh")
	return content.obj.faces
end
M.facesOf = facesOf

local Part = {}
Part.__index = Part
function Part:ApplyMesh(other)
	assert(not self.destroyed, "ApplyMesh on destroyed part")
	self.content = other.content
end
function Part:Destroy()
	self.destroyed = true
	self.Parent = nil
end

M.AssetService = {
	CreateEditableMesh = function(_)
		if M.live >= M.budget then
			return nil
		end
		return Mesh.new()
	end,
	CreateMeshPartAsync = function(_, content, _options)
		yieldFrame()
		if not content.opaque then
			assert(not content.obj.destroyed, "CreateMeshPartAsync on destroyed mesh")
		end
		return setmetatable({ content = content, destroyed = false }, Part)
	end,
	CreateDataModelContentAsync = function(_, content)
		yieldFrame()
		assert(not content.obj.destroyed, "freeze of destroyed mesh")
		return "CreateContentResult.Success", { opaque = true, faces = content.obj.faces }
	end,
}

M.Content = {
	fromObject = function(obj)
		return { obj = obj }
	end,
}

local workspace = { kind = "Workspace" }
M.game = {
	GetService = function(_, name)
		if name == "AssetService" then
			return M.AssetService
		end
		return { kind = name, WaitForChild = function(self, child) return { kind = child } end }
	end,
}
M.Workspace = workspace

M.Instance = {
	new = function(className)
		return { ClassName = className }
	end,
}

-- Enum.X.Y -> "X.Y"
M.Enum = setmetatable({}, {
	__index = function(t, k)
		local sub = setmetatable({}, {
			__index = function(s, kk)
				local v = k .. "." .. kk
				rawset(s, kk, v)
				return v
			end,
		})
		rawset(t, k, sub)
		return sub
	end,
})

M.Vector2 = { new = function(x, y) return { X = x, Y = y } end }

M.warn = function(...)
	table.insert(M.warnings, table.concat({ ... }, " "))
end

return M
