-- Prepended to MeshInk.lua for tests (after mocks.luau).
local __m = require("./MeshMocks")
local game, task, Content, Instance, Enum, Vector2, warn = __m.game, __m.task, __m.Content, __m.Instance, __m.Enum, __m.Vector2, __m.warn
local os = { clock = __m.clock }
CFrame.fromMatrix = function(pos) return CFrame.new(pos.X, pos.Y, pos.Z) end
