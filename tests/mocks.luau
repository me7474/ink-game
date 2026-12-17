-- Minimal stand-ins for the Roblox types PaintGrid touches, so its math can be
-- tested with the standalone Luau CLI. Only what the code under test needs.

local Vector3 = {}
Vector3.__index = Vector3
function Vector3.new(x, y, z)
	return setmetatable({ X = x or 0, Y = y or 0, Z = z or 0 }, Vector3)
end
function Vector3.__add(a, b) return Vector3.new(a.X + b.X, a.Y + b.Y, a.Z + b.Z) end
function Vector3.__sub(a, b) return Vector3.new(a.X - b.X, a.Y - b.Y, a.Z - b.Z) end
function Vector3.__mul(a, b)
	if type(a) == "number" then a, b = b, a end
	return Vector3.new(a.X * b, a.Y * b, a.Z * b)
end
function Vector3.__unm(a) return Vector3.new(-a.X, -a.Y, -a.Z) end
function Vector3.Dot(a, b) return a.X * b.X + a.Y * b.Y + a.Z * b.Z end
Vector3.zero = Vector3.new(0, 0, 0)

-- CFrame as position + rotation matrix columns (right, up, back).
local CFrame = {}
CFrame.__index = CFrame
function CFrame.new(x, y, z)
	return setmetatable({
		Position = Vector3.new(x, y, z),
		R = Vector3.new(1, 0, 0), U = Vector3.new(0, 1, 0), B = Vector3.new(0, 0, 1),
	}, CFrame)
end
-- Rotation about Y by 90 degrees (the only rotation the tests need).
function CFrame.yaw90(x, y, z)
	local cf = CFrame.new(x, y, z)
	cf.R = Vector3.new(0, 0, -1)
	cf.B = Vector3.new(1, 0, 0)
	return cf
end
function CFrame:VectorToWorldSpace(v) return self.R * v.X + self.U * v.Y + self.B * v.Z end
function CFrame:VectorToObjectSpace(v) return Vector3.new(self.R:Dot(v), self.U:Dot(v), self.B:Dot(v)) end
function CFrame:PointToWorldSpace(p) return self.Position + self:VectorToWorldSpace(p) end
function CFrame:PointToObjectSpace(p) return self:VectorToObjectSpace(p - self.Position) end

local Color3 = {}
function Color3.fromRGB(r, g, b) return { R = r / 255, G = g / 255, B = b / 255 } end
function Color3.new(r, g, b) return { R = r, G = g, B = b } end

local function makePart(name, size, cframe, attributes, tags)
	return {
		Name = name,
		Size = size,
		CFrame = cframe,
		GetAttribute = function(_, key) return attributes[key] end,
		HasTag = function(_, tag) return table.find(tags, tag) ~= nil end,
		GetFullName = function() return "Workspace." .. name end,
	}
end

local function warn(...) end -- keep test output quiet
