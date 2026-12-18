-- Tests for src/client/Paint/InkShader.lua. Run with: tests/run.sh
-- Set INK_PREVIEW = true (run.sh does for `preview`) to dump the shaded image
-- as hex for tests/preview.py.

local InkShader = require("./InkShader")

local look = {
	EdgeSoftness = 3, Bump = 3, Specular = 1, Shininess = 16, RimDarken = 0.25,
	ShadowPixels = 2, ShadowStrength = 0.35, Wobble = 0.22, Droplets = true,
}
local colors = { [1] = { 236, 38, 143 }, [2] = { 0, 196, 170 } }
local light = { -0.35, -0.45, 0.82 }
local params = { look = look, colors = colors, light = light }

local passed, failed = 0, 0
local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then passed += 1 else failed += 1; print("FAIL " .. name .. ": " .. tostring(err)) end
end
local function px(buf, w, x, y)
	local o = (y * w + x) * 4
	return buffer.readu8(buf, o), buffer.readu8(buf, o + 1), buffer.readu8(buf, o + 2), buffer.readu8(buf, o + 3)
end

local W, H = 160, 120

test("flat ink interior is exactly the team color and opaque", function()
	local mask = buffer.create(W * H)
	InkShader.stamp(mask, W, H, 80, 60, 30, 1, look)
	local out = InkShader.shade(mask, W, H, 0, 0, W - 1, H - 1, params)
	local r, g, b, a = px(out, W, 80, 60)
	assert(r == 236 and g == 38 and b == 143 and a == 255, `got {r},{g},{b},{a}`)
end)

test("bare floor far from ink is fully transparent", function()
	local mask = buffer.create(W * H)
	InkShader.stamp(mask, W, H, 80, 60, 10, 1, look)
	local out = InkShader.shade(mask, W, H, 0, 0, W - 1, H - 1, params)
	local _, _, _, a = px(out, W, 2, 2)
	assert(a == 0)
end)

test("rim facing the light is brighter than the rim facing away", function()
	local mask = buffer.create(W * H)
	-- Plain circle (no wobble/droplets) so both rims are at known spots.
	local plain = table.clone(look); plain.Wobble = 0; plain.Droplets = false
	InkShader.stamp(mask, W, H, 80, 60, 30, 2, plain)
	local out = InkShader.shade(mask, W, H, 0, 0, W - 1, H - 1, { look = plain, colors = colors, light = light })
	-- Light comes from up-left (negative x and y), so the up-left rim is lit.
	local r1, g1, b1 = px(out, W, 80 - 21, 60 - 21)
	local r2, g2, b2 = px(out, W, 80 + 20, 60 + 20)
	assert(r1 + g1 + b1 > r2 + g2 + b2 + 30, `lit {r1 + g1 + b1} vs shaded {r2 + g2 + b2}`)
end)

test("drop shadow lands on the side away from the light", function()
	local mask = buffer.create(W * H)
	local plain = table.clone(look); plain.Wobble = 0; plain.Droplets = false
	InkShader.stamp(mask, W, H, 80, 60, 20, 1, plain)
	local out = InkShader.shade(mask, W, H, 0, 0, W - 1, H - 1, { look = plain, colors = colors, light = light })
	local _, _, _, aAway = px(out, W, 80 + 15, 60 + 15) -- just outside, away from light
	local _, _, _, aToward = px(out, W, 80 - 16, 60 - 16)
	assert(aAway > aToward, `away {aAway} vs toward {aToward}`)
end)

test("same splat gives the same shape every time (deterministic)", function()
	local m1, m2 = buffer.create(W * H), buffer.create(W * H)
	InkShader.stamp(m1, W, H, 70.3, 50.8, 18, 1, look)
	InkShader.stamp(m2, W, H, 70.3, 50.8, 18, 1, look)
	assert(buffer.tostring(m1) == buffer.tostring(m2))
end)

test("shading a sub-rect matches the same pixels of a full shade", function()
	local mask = buffer.create(W * H)
	InkShader.stamp(mask, W, H, 60, 50, 25, 1, look)
	InkShader.stamp(mask, W, H, 95, 70, 25, 2, look)
	local full = InkShader.shade(mask, W, H, 0, 0, W - 1, H - 1, params)
	local x0, y0, x1, y1 = 40, 30, 110, 90
	local part = InkShader.shade(mask, W, H, x0, y0, x1, y1, params)
	local pw = x1 - x0 + 1
	for y = y0, y1 do
		for x = x0, x1 do
			local a1, b1, c1, d1 = px(full, W, x, y)
			local a2, b2, c2, d2 = px(part, pw, x - x0, y - y0)
			assert(a1 == a2 and b1 == b2 and c1 == c2 and d1 == d2, `pixel {x},{y} differs`)
		end
	end
end)

test("stamp near the edge clips and returns a rect; fully off-image returns nil", function()
	local mask = buffer.create(W * H)
	local x0 = InkShader.stamp(mask, W, H, -2, -2, 6, 1, look)
	assert(x0 ~= nil)
	assert(InkShader.stamp(mask, W, H, -100, -100, 6, 1, look) == nil)
end)

test("erasing (team 0) removes ink", function()
	local mask = buffer.create(W * H)
	InkShader.stamp(mask, W, H, 80, 60, 20, 1, look)
	InkShader.stamp(mask, W, H, 80, 60, 30, 0, look)
	assert(buffer.readu8(mask, 60 * W + 80) == 0)
end)

-- Preview: a busy scene with both teams, shaded, dumped as hex rows.
if INK_PREVIEW then
	local PW, PH = 384, 256
	local mask = buffer.create(PW * PH)
	local seed = 7
	local function rnd() seed = (seed * 1103515245 + 12345) % 2147483648; return seed / 2147483648 end
	-- a magenta stroke, a teal stroke, and scattered splats
	for i = 0, 18 do InkShader.stamp(mask, PW, PH, 40 + i * 9, 70 + math.sin(i * 0.5) * 18, 22, 1, look) end
	for i = 0, 18 do InkShader.stamp(mask, PW, PH, 60 + i * 10, 170 + math.cos(i * 0.4) * 20, 20, 2, look) end
	for _ = 1, 14 do InkShader.stamp(mask, PW, PH, rnd() * PW, rnd() * PH, 8 + rnd() * 18, 1 + math.floor(rnd() * 2), look) end
	local out = InkShader.shade(mask, PW, PH, 0, 0, PW - 1, PH - 1, params)
	print(`PREVIEW {PW} {PH}`)
	local hex = {}
	for i = 0, PW * PH * 4 - 1 do hex[#hex + 1] = string.format("%02x", buffer.readu8(out, i)) end
	print(table.concat(hex))
end

print(`{passed} passed, {failed} failed`)
if failed > 0 then error("tests failed") end
