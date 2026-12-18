--!native
--!optimize 2
-- StarterPlayer/StarterPlayerScripts/Paint/InkShader (ModuleScript)
--
-- Makes flat paint look like thick, glossy ink. Pure buffer math, no
-- Instances, so it runs (and is tested) outside Roblox too.
--
-- Roblox doesn't let game scripts set SurfaceAppearance normal/roughness maps
-- at runtime (they're PluginSecurity), so real reflections aren't possible on
-- dynamic paint. Instead the lighting is baked into the color image:
--   1. Each surface keeps a per-pixel ownership mask (u8 team id).
--   2. Splats are stamped into the mask with wobbly edges and droplets.
--   3. A box blur of the mask gives a height field: 1 inside the ink,
--      sloping to 0 over `EdgeSoftness` pixels at the edges. Summed-area tables
--      make each blur lookup O(1).
--   4. Normals from the height gradient are lit by a fixed light (the sun):
--      shading and specular highlights on the rims, darker edges, and a soft
--      drop shadow on the bare floor next to the ink.
-- Flat ink interiors come out exactly the team color.

local InkShader = {}

export type Look = {
	EdgeSoftness: number, -- blur radius in pixels: width of the rounded rim
	Bump: number, -- how steep the rim looks
	Specular: number, -- highlight strength, 0..1+
	Shininess: number, -- highlight tightness (higher = smaller, sharper)
	RimDarken: number, -- 0..1, darkens the outer rim
	ShadowPixels: number, -- drop shadow offset in pixels
	ShadowStrength: number, -- 0..1
	Wobble: number, -- 0..~0.4, how irregular splat edges are
	Droplets: boolean, -- small satellite drops around splats
}

export type Params = {
	look: Look,
	-- Team id -> {r, g, b} in 0..255. Team ids missing here render as bare floor.
	colors: { [number]: { number } },
	-- Light direction in image space: x = image right, y = image down,
	-- z = out of the surface. Normalized, z > 0.
	light: { number },
}

local TWO_PI = 2 * math.pi
local WOBBLE_BUCKETS = 64

--------------------------------------------------------------------------------
-- Deterministic RNG (same splat -> same shape on every client)
--------------------------------------------------------------------------------

local function hashSeed(a: number, b: number, c: number): number
	local h = bit32.bxor(
		(math.floor(a * 16) * 73856093) % 4294967296,
		(math.floor(b * 16) * 19349663) % 4294967296,
		(c * 83492791) % 4294967296
	)
	return bit32.band(h, 0x7fffffff)
end

local function makeRng(seed: number)
	local state = bit32.band(seed, 0x7fffffff)
	if state == 0 then
		state = 1
	end
	return function(): number
		-- xorshift32
		state = bit32.bxor(state, bit32.lshift(state, 13))
		state = bit32.bxor(state, bit32.rshift(state, 17))
		state = bit32.bxor(state, bit32.lshift(state, 5))
		return state / 4294967296
	end
end

--------------------------------------------------------------------------------
-- Stamping
--------------------------------------------------------------------------------

local function stampDisc(mask: buffer, w: number, h: number, cx: number, cy: number, r: number, team: number)
	local x0 = math.max(0, math.floor(cx - r))
	local x1 = math.min(w - 1, math.ceil(cx + r))
	local y0 = math.max(0, math.floor(cy - r))
	local y1 = math.min(h - 1, math.ceil(cy + r))
	local r2 = r * r
	for y = y0, y1 do
		local dy = y + 0.5 - cy
		local dy2 = dy * dy
		local row = y * w
		for x = x0, x1 do
			local dx = x + 0.5 - cx
			if dx * dx + dy2 <= r2 then
				buffer.writeu8(mask, row + x, team)
			end
		end
	end
end

-- Stamps one splat into the mask. (cx, cy) and r are in pixels.
-- Returns the touched pixel rect (x0, y0, x1, y1), unclipped, or nil if the
-- splat is entirely off the image.
function InkShader.stamp(
	mask: buffer,
	w: number,
	h: number,
	cx: number,
	cy: number,
	r: number,
	team: number,
	look: Look
): (number?, number?, number?, number?)
	r = math.max(r, 0.75)
	local wobble = if team == 0 then 0 else look.Wobble
	local rMax = r * (1 + wobble)
	local bx0, by0, bx1, by1 = cx - rMax, cy - rMax, cx + rMax, cy + rMax

	local rand = makeRng(hashSeed(cx, cy, team))

	-- Edge radius per angle, smoothly interpolated between buckets.
	local radii = table.create(WOBBLE_BUCKETS + 1)
	local phase = rand() * 100
	for i = 1, WOBBLE_BUCKETS do
		local a = (i - 1) / WOBBLE_BUCKETS * TWO_PI
		-- Two octaves: big lumps plus finer ripples.
		local ca, sa = math.cos(a), math.sin(a)
		local n = math.noise(ca * 1.2 + phase, sa * 1.2 + phase, 0.37) * 0.75
			+ math.noise(ca * 3.1 - phase, sa * 3.1 + phase, 1.71) * 0.35
		radii[i] = r * (1 + wobble * math.clamp(n * 2, -1, 1))
	end
	radii[WOBBLE_BUCKETS + 1] = radii[1]

	local x0 = math.max(0, math.floor(cx - rMax))
	local x1 = math.min(w - 1, math.ceil(cx + rMax))
	local y0 = math.max(0, math.floor(cy - rMax))
	local y1 = math.min(h - 1, math.ceil(cy + rMax))
	local rMax2 = rMax * rMax
	for y = y0, y1 do
		local dy = y + 0.5 - cy
		local dy2 = dy * dy
		local row = y * w
		for x = x0, x1 do
			local dx = x + 0.5 - cx
			local d2 = dx * dx + dy2
			if d2 <= rMax2 then
				local edge = r
				if wobble > 0 then
					local t = (math.atan2(dy, dx) / TWO_PI + 0.5) * WOBBLE_BUCKETS
					local i = math.floor(t)
					local f = t - i
					f = f * f * (3 - 2 * f) -- smoothstep: no corners between buckets
					i = i % WOBBLE_BUCKETS + 1
					edge = radii[i] + (radii[i + 1] - radii[i]) * f
				end
				if d2 <= edge * edge then
					buffer.writeu8(mask, row + x, team)
				end
			end
		end
	end

	-- Satellite droplets (visual only; ownership grid doesn't include them).
	if team ~= 0 and look.Droplets and r >= 4 then
		local count = 1 + math.floor(rand() * 3)
		for _ = 1, count do
			local a = rand() * TWO_PI
			local dist = r * (1.15 + rand() * 0.45)
			-- Min 2 px: smaller drops blur into faint specks.
			local dr = math.max(2, r * (0.08 + rand() * 0.12))
			local dx, dy = cx + math.cos(a) * dist, cy + math.sin(a) * dist
			stampDisc(mask, w, h, dx, dy, dr, team)
			bx0, by0 = math.min(bx0, dx - dr), math.min(by0, dy - dr)
			bx1, by1 = math.max(bx1, dx + dr), math.max(by1, dy + dr)
		end
	end

	bx0, by0, bx1, by1 = math.floor(bx0), math.floor(by0), math.ceil(bx1), math.ceil(by1)
	if bx1 < 0 or by1 < 0 or bx0 >= w or by0 >= h then
		return nil
	end
	return bx0, by0, bx1, by1
end

-- How far (pixels) a mask change can affect shaded pixels. Expand a stamp's
-- rect by this before shading it.
function InkShader.influenceRadius(look: Look): number
	return look.EdgeSoftness + 1 + look.ShadowPixels
end

--------------------------------------------------------------------------------
-- Shading
--------------------------------------------------------------------------------

-- Shades the inclusive pixel rect (rx0..rx1, ry0..ry1), which must lie inside
-- the image. Returns an RGBA buffer of (rx1-rx0+1) x (ry1-ry0+1) pixels, ready
-- for EditableImage:WritePixelsBuffer.
function InkShader.shade(
	mask: buffer,
	w: number,
	h: number,
	rx0: number,
	ry0: number,
	rx1: number,
	ry1: number,
	params: Params
): buffer
	local look = params.look
	local colors = params.colors
	local R = math.max(1, math.floor(look.EdgeSoftness))
	local S = math.max(0, math.floor(look.ShadowPixels))
	local M = R + 1 + S

	-- Teams present in the color table get an index 1..n.
	local teamIndex: { [number]: number } = {}
	local teamIds = {}
	for teamId in colors do
		table.insert(teamIds, teamId)
	end
	table.sort(teamIds)
	for k, teamId in teamIds do
		teamIndex[teamId] = k
	end
	local nTeams = #teamIds

	-- Summed-area table per team over the rect plus margin M.
	-- I[iy][ix] = number of team pixels in [ox, ox+ix) x [oy, oy+iy).
	local ox, oy = rx0 - M, ry0 - M
	local spanW = rx1 - rx0 + 1 + 2 * M
	local spanH = ry1 - ry0 + 1 + 2 * M
	local IW = spanW + 1
	local sat = table.create(nTeams)
	for k = 1, nTeams do
		sat[k] = buffer.create(IW * (spanH + 1) * 4)
	end
	local rowSum = table.create(nTeams, 0)

	for iy = 1, spanH do
		local y = oy + iy - 1
		local inY = y >= 0 and y < h
		local maskRow = y * w
		for k = 1, nTeams do
			rowSum[k] = 0
		end
		local here = iy * IW
		local above = (iy - 1) * IW
		for ix = 1, spanW do
			local x = ox + ix - 1
			if inY and x >= 0 and x < w then
				local k = teamIndex[buffer.readu8(mask, maskRow + x)]
				if k then
					rowSum[k] += 1
				end
			end
			for k = 1, nTeams do
				local s = sat[k]
				buffer.writeu32(s, (here + ix) * 4, buffer.readu32(s, (above + ix) * 4) + rowSum[k])
			end
		end
	end

	-- Blurred height per team, computed once per pixel over the rect plus a
	-- (1 + S) border (neighbors for the gradient, offset for the shadow).
	-- h[k][(y - ey0) * EW + (x - ex0)] = fraction of team-k pixels in the
	-- (2R+1)^2 box around (x, y).
	local span = 2 * R + 1
	local invArea = 1 / (span * span)
	local E = 1 + S
	local ex0, ey0 = rx0 - E, ry0 - E
	local EW = rx1 - rx0 + 1 + 2 * E
	local EH = ry1 - ry0 + 1 + 2 * E
	local heights = table.create(nTeams)
	for k = 1, nTeams do
		local s = sat[k]
		local hk = buffer.create(EW * EH * 4)
		heights[k] = hk
		for ey = 0, EH - 1 do
			-- SAT rows for the box around y = ey0 + ey.
			local ya = (ey0 + ey - R - oy) * IW
			local yb = ya + span * IW
			local xa0 = ex0 - R - ox
			local rowOut = ey * EW
			for ex = 0, EW - 1 do
				local xa = xa0 + ex
				local xb = xa + span
				local sum = buffer.readu32(s, (yb + xb) * 4)
					- buffer.readu32(s, (ya + xb) * 4)
					- buffer.readu32(s, (yb + xa) * 4)
					+ buffer.readu32(s, (ya + xa) * 4)
				buffer.writef32(hk, (rowOut + ex) * 4, sum * invArea)
			end
		end
	end

	-- Total ink coverage (all teams) at an index into the height buffers.
	local function coverageAt(i: number): number
		local total = 0
		for k = 1, nTeams do
			total += buffer.readf32(heights[k], i)
		end
		return total
	end

	-- Lighting constants.
	local lx, ly, lz = params.light[1], params.light[2], params.light[3]
	local hx, hy, hz = lx, ly, lz + 1 -- half vector with the view along the normal
	local hl = math.sqrt(hx * hx + hy * hy + hz * hz)
	hx, hy, hz = hx / hl, hy / hl, hz / hl
	local bump = look.Bump
	local specular = look.Specular * 255
	local shininess = look.Shininess
	local rimDarken = look.RimDarken
	local shadowAlpha = look.ShadowStrength * 255

	-- Shadow falls away from the light: a bare pixel is shadowed by ink that
	-- lies toward the light from it.
	local sx, sy = 0, 0
	local planar = math.sqrt(lx * lx + ly * ly)
	if planar > 0.05 then
		sx = math.round(lx / planar * S)
		sy = math.round(ly / planar * S)
	end
	local shadowOffset = (sy * EW + sx) * 4

	local outW = rx1 - rx0 + 1
	local out = buffer.create(outW * (ry1 - ry0 + 1) * 4)
	local rowStride = EW * 4

	for y = ry0, ry1 do
		local maskRow = y * w
		local outRow = (y - ry0) * outW
		local hRow = (y - ey0) * EW - ex0
		for x = rx0, rx1 do
			local o = (outRow + x - rx0) * 4
			local i = (hRow + x) * 4 -- byte offset of (x, y) in the height buffers
			local team = buffer.readu8(mask, maskRow + x)
			local k = teamIndex[team]
			if k then
				local hk = heights[k]
				local hc = buffer.readf32(hk, i)
				local gx = (buffer.readf32(hk, i + 4) - buffer.readf32(hk, i - 4)) * bump
				local gy = (buffer.readf32(hk, i + rowStride) - buffer.readf32(hk, i - rowStride)) * bump
				local g2 = gx * gx + gy * gy
				local inv = 1 / math.sqrt(g2 + 1)
				local nx, ny, nz = -gx * inv, -gy * inv, inv

				-- Diffuse, normalized so flat ink is exactly the team color.
				local ndl = nx * lx + ny * ly + nz * lz
				if ndl < 0 then
					ndl = 0
				end
				local light = (0.55 + 0.45 * ndl / lz) * (1 - rimDarken * (1 - hc))

				-- Highlight only on slopes, so flat ink doesn't turn white when the
				-- sun is overhead.
				local spec = 0
				if g2 > 0 then
					local ndh = nx * hx + ny * hy + nz * hz
					if ndh > 0 then
						spec = ndh ^ shininess * math.min(1, g2 * 3) * specular
					end
				end

				local c = colors[team]
				local a = (coverageAt(i) - 0.12) / 0.3
				buffer.writeu8(out, o, math.clamp(c[1] * light + spec, 0, 255) // 1)
				buffer.writeu8(out, o + 1, math.clamp(c[2] * light + spec, 0, 255) // 1)
				buffer.writeu8(out, o + 2, math.clamp(c[3] * light + spec, 0, 255) // 1)
				buffer.writeu8(out, o + 3, math.clamp(a, 0, 1) * 255 // 1)
			elseif shadowAlpha > 0 then
				-- Bare floor: soft contact shadow next to ink.
				local cast = coverageAt(i + shadowOffset)
				local near = coverageAt(i) * 0.6
				local shade = if cast > near then cast else near
				if shade > 0 then
					-- RGB stays 0 (black); only alpha is written.
					buffer.writeu8(out, o + 3, math.min(255, shade * shadowAlpha) // 1)
				end
			end
		end
	end
	return out
end

return InkShader
