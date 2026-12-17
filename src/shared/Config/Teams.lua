-- ReplicatedStorage/Shared/Config/Teams (ModuleScript)
-- Team ids and colors. Ids are what gets stored in the paint grid buffers,
-- so they must fit in a uint8 and 0 must stay "neutral".
-- Names and colors are placeholders until the final art direction is chosen.

local Teams = {}

Teams.Neutral = 0
Teams.A = 1
Teams.B = 2

-- Every playable team id, in order. Code that loops over teams uses this.
Teams.List = { Teams.A, Teams.B }

Teams.Info = {
	[Teams.A] = {
		Name = "Magenta",
		Color = Color3.fromRGB(236, 38, 143),
	},
	[Teams.B] = {
		Name = "Teal",
		Color = Color3.fromRGB(0, 196, 170),
	},
}

function Teams.getName(teamId: number): string
	if teamId == Teams.Neutral then
		return "Neutral"
	end
	local info = Teams.Info[teamId]
	return if info then info.Name else ("Team " .. tostring(teamId))
end

function Teams.getColor(teamId: number): Color3
	local info = Teams.Info[teamId]
	return if info then info.Color else Color3.new(1, 1, 1)
end

return Teams
