-- Tests for src/client/Paint/InkMesher.lua. Run with: tests/run.sh
-- With INK_MESH_DUMP = true, prints a mesh as JSON for tests/preview_mesh.py.

local InkMesher = require("./InkMesher")
local InkShader = require("./InkShader")

local passed, failed = 0, 0
local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then passed += 1 else failed += 1; print("FAIL " .. name .. ": " .. tostring(err)) end
end

local SPS = 4 -- samples per stud
local W, H = 96, 96 -- 24 x 24 stud surface
local opts = { sizeU = W / SPS, sizeV = H / SPS, edgeSoftness = 2, thickness = 0.12, studsPerTile = 4, maxTriangles = 19900 }
local plain = { Wobble = 0, Droplets = false }

local function disc(mask, cx, cy, r, team)
	InkShader.stamp(mask, W, H, cx, cy, r, team, plain)
end

local function upFacing(geo)
	local P, T = geo.positions, geo.triangles
	for t = 1, geo.triangleCount do
		local a, b, c = T[t * 3 - 2], T[t * 3 - 1], T[t * 3]
		local e1x, e1z = P[b * 3 - 2] - P[a * 3 - 2], P[b * 3] - P[a * 3]
		local e2x, e2z = P[c * 3 - 2] - P[a * 3 - 2], P[c * 3] - P[a * 3]
		if e1z * e2x - e1x * e2z < -1e-9 then return false end
	end
	return true
end

local function area(geo)
	local P, T, total = geo.positions, geo.triangles, 0
	for t = 1, geo.triangleCount do
		local a, b, c = T[t * 3 - 2], T[t * 3 - 1], T[t * 3]
		local e1x, e1z = P[b * 3 - 2] - P[a * 3 - 2], P[b * 3] - P[a * 3]
		local e2x, e2z = P[c * 3 - 2] - P[a * 3 - 2], P[c * 3] - P[a * 3]
		total += math.abs(e1z * e2x - e1x * e2z) / 2
	end
	return total
end

test("empty mask gives no geometry", function()
	local geo = InkMesher.buildChunk(buffer.create(W * H), W, H, 0, 0, W - 1, H - 1, 1, opts)
	assert(geo.triangleCount == 0 and geo.vertexCount == 0)
end)

test("disc: outline area matches the disc, triangles face up, normals unit", function()
	local mask = buffer.create(W * H)
	disc(mask, 48, 48, 24, 1) -- 6-stud radius
	local geo = InkMesher.buildChunk(mask, W, H, 0, 0, W - 1, H - 1, 1, opts)
	assert(geo.triangleCount > 0)
	assert(upFacing(geo), "a triangle faces down")
	local expected = math.pi * 6 * 6
	local got = area(geo)
	assert(math.abs(got - expected) / expected < 0.05, `area {got} vs {expected}`)
	for v = 1, geo.vertexCount do
		local nx, ny, nz = geo.normals[v * 3 - 2], geo.normals[v * 3 - 1], geo.normals[v * 3]
		assert(math.abs(nx * nx + ny * ny + nz * nz - 1) < 1e-6 and ny > 0, "bad normal")
		local y = geo.positions[v * 3 - 1]
		assert(y >= 0 and y <= opts.thickness + 1e-9, "height out of range")
	end
end)

test("disc: rim normals tilt outward, center is flat and at full thickness", function()
	local mask = buffer.create(W * H)
	disc(mask, 48, 48, 24, 1)
	local geo = InkMesher.buildChunk(mask, W, H, 0, 0, W - 1, H - 1, 1, opts)
	local cx, cz = 48 / SPS, 48 / SPS
	local outward, rimCount, top = 0, 0, 0
	for v = 1, geo.vertexCount do
		local x, y, z = geo.positions[v * 3 - 2], geo.positions[v * 3 - 1], geo.positions[v * 3]
		local nx, nz = geo.normals[v * 3 - 2], geo.normals[v * 3]
		if y == 0 then
			rimCount += 1
			if nx * (x - cx) + nz * (z - cz) > 0 then outward += 1 end
		end
		top = math.max(top, y) -- the flat middle is merged into long quads, so check the max
	end
	assert(rimCount > 20, "no outline vertices")
	assert(outward == rimCount, `{outward}/{rimCount} rim normals point outward`)
	assert(math.abs(top - opts.thickness) < 1e-9, "ink never reaches full thickness")
end)

test("flat interiors are merged into row runs", function()
	local mask = buffer.create(W * H)
	buffer.fill(mask, 0, 1)
	local geo = InkMesher.buildChunk(mask, W, H, 8, 8, 72, 72, 1, opts) -- deep inside: 64x64 cells
	-- Fully flat: one quad (2 triangles) per row instead of 2 per cell.
	assert(geo.triangleCount == 64 * 2, `got {geo.triangleCount}`)
end)

test("adjacent chunks share identical border vertices", function()
	local mask = buffer.create(W * H)
	disc(mask, 48, 48, 30, 1)
	disc(mask, 30, 60, 14, 1)
	local left = InkMesher.buildChunk(mask, W, H, 0, 0, 48, H - 1, 1, opts)
	local right = InkMesher.buildChunk(mask, W, H, 48, 0, W - 1, H - 1, 1, opts)
	local borderX = (48 + 0.5) * opts.sizeU / W
	local function borderVerts(geo)
		local out = {}
		for v = 1, geo.vertexCount do
			if math.abs(geo.positions[v * 3 - 2] - borderX) < 1e-9 then
				local key = string.format("%.6f", geo.positions[v * 3])
				out[key] = string.format("%.6f %.6f %.6f %.6f", geo.positions[v * 3 - 1], geo.normals[v * 3 - 2], geo.normals[v * 3 - 1], geo.normals[v * 3])
			end
		end
		return out
	end
	local a, b = borderVerts(left), borderVerts(right)
	local n = 0
	for key, value in a do
		if b[key] then
			assert(b[key] == value, `border vertex at z={key} differs: {value} vs {b[key]}`)
			n += 1
		end
	end
	assert(n > 10, `only {n} shared border vertices`)
end)

test("two teams meet without a gap", function()
	local mask = buffer.create(W * H)
	for y = 0, H - 1 do
		for x = 0, W - 1 do
			buffer.writeu8(mask, y * W + x, if x < 48 then 1 else 2)
		end
	end
	local a = InkMesher.buildChunk(mask, W, H, 0, 0, W - 1, H - 1, 1, opts)
	local b = InkMesher.buildChunk(mask, W, H, 0, 0, W - 1, H - 1, 2, opts)
	local covered = area(a) + area(b)
	local total = (W - 1) * (H - 1) / (SPS * SPS)
	assert(math.abs(covered - total) / total < 0.01, `covered {covered} of {total}`)
end)

test("noisy mask stays under the triangle limit per 16-stud chunk", function()
	local w, h = 64 + 1, 64 + 1
	local mask = buffer.create(w * h)
	local seed = 3
	for i = 0, w * h - 1 do
		seed = (seed * 1103515245 + 12345) % 2147483648
		buffer.writeu8(mask, i, if seed % 3 == 0 then 1 else 0)
	end
	local o = table.clone(opts); o.sizeU = w / SPS; o.sizeV = h / SPS
	local geo = InkMesher.buildChunk(mask, w, h, 0, 0, w - 1, h - 1, 1, o)
	assert(not geo.truncated and geo.triangleCount < 19900, `{geo.triangleCount} triangles`)
	assert(geo.vertexCount < 60000)
end)

test("low poly (1 sample/stud): small splats still show and a 32-stud chunk stays small", function()
	local w, h = 33, 33 -- 32 x 32 studs at 1 sample per stud
	local o = { sizeU = w, sizeV = h, edgeSoftness = 1, thickness = 0.2, studsPerTile = 4, maxTriangles = 19900 }
	for _, r in { 1, 1.5, 3 } do -- smallest brush, smallest storm splat, default brush
		local mask = buffer.create(w * h)
		-- Stamped with the same padding MeshInk uses.
		InkShader.stamp(mask, w, h, 16.3, 15.7, r + InkMesher.stampPadding(r, 1), 1, plain)
		local geo = InkMesher.buildChunk(mask, w, h, 0, 0, w - 1, h - 1, 1, o)
		assert(geo.triangleCount > 0, `radius {r} splat vanished`)
		local expected = math.pi * r * r
		-- A 1-stud splat is only ~2 samples wide, so its size depends on where it
		-- lands relative to the samples; only require it to be roughly right.
		local tolerance = if r < 1.5 then 0.5 else 0.15
		assert(math.abs(area(geo) - expected) / expected < tolerance, `radius {r}: area {area(geo)} vs {expected}`)
	end
	local mask = buffer.create(w * h)
	local seed = 5
	for i = 0, w * h - 1 do
		seed = (seed * 1103515245 + 12345) % 2147483648
		buffer.writeu8(mask, i, if seed % 2 == 0 then 1 else 0)
	end
	local geo = InkMesher.buildChunk(mask, w, h, 0, 0, w - 1, h - 1, 1, o)
	assert(geo.triangleCount < 5000, `{geo.triangleCount} triangles for worst-case noise`)
end)

if INK_MESH_DUMP then
	local mask = buffer.create(W * H)
	local look = { Wobble = 0.22, Droplets = true }
	for i = 0, 7 do InkShader.stamp(mask, W, H, 14 + i * 7, 30 + math.sin(i * 0.8) * 6, 9, 1, look) end
	for i = 0, 6 do InkShader.stamp(mask, W, H, 20 + i * 8, 66 + math.cos(i * 0.7) * 6, 8, 2, look) end
	InkShader.stamp(mask, W, H, 78, 26, 10, 2, look)
	InkShader.stamp(mask, W, H, 70, 52, 7, 1, look)
	local out = {}
	local dumpOpts = table.clone(opts); dumpOpts.thickness = 0.2
	for _, team in { 1, 2 } do
		local geo = InkMesher.buildChunk(mask, W, H, 0, 0, W - 1, H - 1, team, dumpOpts)
		local p, n, t = {}, {}, {}
		for i = 1, geo.vertexCount * 3 do p[i] = string.format("%.4f", geo.positions[i]); n[i] = string.format("%.4f", geo.normals[i]) end
		for i = 1, geo.triangleCount * 3 do t[i] = tostring(geo.triangles[i]) end
		table.insert(out, `\{"team":{team},"p":[{table.concat(p, ",")}],"n":[{table.concat(n, ",")}],"t":[{table.concat(t, ",")}]\}`)
	end
	print(`MESHDUMP \{"size":[{opts.sizeU},{opts.sizeV}],"meshes":[{table.concat(out, ",")}]\}`)
end

print(`{passed} passed, {failed} failed`)
if failed > 0 then error("tests failed") end
