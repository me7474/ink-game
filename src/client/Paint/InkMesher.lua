--!native
--!optimize 2
-- StarterPlayer/StarterPlayerScripts/Paint/InkMesher (ModuleScript)
--
-- Turns a per-sample team mask into 3D ink geometry for one chunk of a
-- surface. Pure math (no Instances), so it's tested outside Roblox.
--
-- How it works, for one team:
--   1. Box-blur the team's mask -> coverage f (0..1) at every sample node.
--   2. The ink outline is where f = 0.5 (marching squares, with linear
--      interpolation along cell edges, so outlines are smooth curves, not
--      stair steps).
--   3. Inside the outline, height rises from 0 at the edge to `Thickness`
--      where f = 1, with an ease-out profile: a rounded bead with a flat top.
--   4. Normals come from the slope of that height field, computed from the
--      global mask, so neighboring chunks shade seamlessly.
--   5. Runs of completely flat cells in a row are merged into one quad, so a
--      fully painted chunk costs ~2 triangles per row instead of 2 per cell.
--
-- Output coordinates are in studs on the surface: x = along u, z = along v
-- (both measured from the surface's u = 0 / v = 0 edge), y = height above it.
-- Triangles are wound so they face +y.

local InkMesher = {}

export type Options = {
	sizeU: number, -- surface size in studs
	sizeV: number,
	edgeSoftness: number, -- blur radius in samples
	thickness: number, -- studs
	studsPerTile: number, -- UV scale for material textures
	maxTriangles: number,
}

export type Geometry = {
	vertexCount: number,
	triangleCount: number,
	-- flat arrays, 3 numbers per vertex: x, y, z
	positions: { number },
	normals: { number },
	-- 2 numbers per vertex
	uvs: { number },
	-- 3 one-based vertex indices per triangle
	triangles: { number },
	truncated: boolean,
}

-- The blur makes blobs shrink (most for small ones), so stamp splats into the
-- mask slightly bigger. Measured at EdgeSoftness 1: +0.25 samples keeps splats
-- of 2+ samples within ~5% of their true area; smaller ones need up to +0.5.
function InkMesher.stampPadding(radiusSamples: number, edgeSoftness: number): number
	return (0.25 + 0.25 * math.clamp(2 - radiusSamples, 0, 1)) * edgeSoftness
end

local FLAT = 0.9999
local FLAT_GRADIENT = 1e-6

-- Builds geometry for `team` over cells [i0, i1) x [j0, j1) of a mask that is
-- w x h samples. Cell (i, j) spans sample nodes i..i+1 and j..j+1; node (i, j)
-- sits at the center of sample (i, j).
function InkMesher.buildChunk(
	mask: buffer,
	w: number,
	h: number,
	i0: number,
	j0: number,
	i1: number,
	j1: number,
	team: number,
	opts: Options
): Geometry
	local R = math.max(1, math.floor(opts.edgeSoftness))
	local span = 2 * R + 1
	local invArea = 1 / (span * span)
	local T = opts.thickness
	local du = opts.sizeU / w -- studs per sample
	local dv = opts.sizeV / h
	local invTile = 1 / opts.studsPerTile
	local maxTris = opts.maxTriangles

	-- Node range with a 1-node border (for central-difference gradients).
	local ni0, nj0 = i0 - 1, j0 - 1
	local NW = (i1 + 1) - ni0 + 1
	local NH = (j1 + 1) - nj0 + 1

	-- Summed-area table of the team mask over samples covering every node's box.
	local sx0, sy0 = ni0 - R, nj0 - R
	local SW = NW + 2 * R
	local SH = NH + 2 * R
	local IW = SW + 1
	local sat = buffer.create(IW * (SH + 1) * 4)
	for iy = 1, SH do
		local y = sy0 + iy - 1
		local inY = y >= 0 and y < h
		local row = y * w
		local rowSum = 0
		local here, above = iy * IW, (iy - 1) * IW
		for ix = 1, SW do
			local x = sx0 + ix - 1
			if inY and x >= 0 and x < w and buffer.readu8(mask, row + x) == team then
				rowSum += 1
			end
			buffer.writeu32(sat, (here + ix) * 4, buffer.readu32(sat, (above + ix) * 4) + rowSum)
		end
	end

	-- Coverage f per node.
	local f = buffer.create(NW * NH * 4)
	local anyInside = false
	for ny = 0, NH - 1 do
		local ya = ny * IW -- box for node row ny starts at SAT row ny (offset by R already)
		local yb = (ny + span) * IW
		for nx = 0, NW - 1 do
			local xa, xb = nx, nx + span
			local sum = buffer.readu32(sat, (yb + xb) * 4)
				- buffer.readu32(sat, (ya + xb) * 4)
				- buffer.readu32(sat, (yb + xa) * 4)
				+ buffer.readu32(sat, (ya + xa) * 4)
			local value = sum * invArea
			buffer.writef32(f, (ny * NW + nx) * 4, value)
			if value >= 0.5 then
				anyInside = true
			end
		end
	end

	local geo: Geometry = {
		vertexCount = 0,
		triangleCount = 0,
		positions = {},
		normals = {},
		uvs = {},
		triangles = {},
		truncated = false,
	}
	if not anyInside then
		return geo
	end

	local function fAt(i: number, j: number): number
		return buffer.readf32(f, ((j - nj0) * NW + (i - ni0)) * 4)
	end

	-- Height from coverage, and its derivative.
	local function heightOf(value: number): number
		local t = (value - 0.5) * 2
		if t <= 0 then
			return 0
		elseif t >= 1 then
			return T
		end
		local s = 1 - t
		return T * (1 - s * s)
	end
	local function slopeOf(value: number): number -- d height / d f
		local t = math.clamp((value - 0.5) * 2, 0, 1)
		return 4 * T * (1 - t)
	end

	-- Coverage gradient per stud at a node.
	local function gradAt(i: number, j: number): (number, number)
		return (fAt(i + 1, j) - fAt(i - 1, j)) / (2 * du), (fAt(i, j + 1) - fAt(i, j - 1)) / (2 * dv)
	end

	local positions, normals, uvs, tris = geo.positions, geo.normals, geo.uvs, geo.triangles
	local vertexCount = 0
	local triCount = 0

	local function emitVertex(x: number, y: number, z: number, nx: number, ny: number, nz: number): number
		vertexCount += 1
		local p = vertexCount * 3
		positions[p - 2], positions[p - 1], positions[p] = x, y, z
		local inv = 1 / math.sqrt(nx * nx + ny * ny + nz * nz)
		normals[p - 2], normals[p - 1], normals[p] = nx * inv, ny * inv, nz * inv
		local q = vertexCount * 2
		uvs[q - 1], uvs[q] = x * invTile, z * invTile
		return vertexCount
	end

	-- Dedup tables: one vertex per node, one per crossed edge.
	local nodeVert: { [number]: number } = {}
	local hEdgeVert: { [number]: number } = {} -- edge from node (i, j) to (i+1, j)
	local vEdgeVert: { [number]: number } = {} -- edge from node (i, j) to (i, j+1)

	local function nodeKey(i: number, j: number): number
		return (j - nj0) * NW + (i - ni0)
	end

	local function nodeVertex(i: number, j: number): number
		local key = nodeKey(i, j)
		local id = nodeVert[key]
		if id then
			return id
		end
		local value = fAt(i, j)
		local gu, gv = gradAt(i, j)
		local k = slopeOf(value)
		id = emitVertex((i + 0.5) * du, heightOf(value), (j + 0.5) * dv, -k * gu, 1, -k * gv)
		nodeVert[key] = id
		return id
	end

	-- Vertex where f crosses 0.5 between node A=(ia, ja) and B=(ib, jb).
	local function edgeVertex(map: { [number]: number }, ia: number, ja: number, ib: number, jb: number): number
		local key = nodeKey(ia, ja)
		local id = map[key]
		if id then
			return id
		end
		local fa, fb = fAt(ia, ja), fAt(ib, jb)
		local s = (0.5 - fa) / (fb - fa)
		local gua, gva = gradAt(ia, ja)
		local gub, gvb = gradAt(ib, jb)
		local gu = gua + (gub - gua) * s
		local gv = gva + (gvb - gva) * s
		local k = 4 * T -- slope at the very edge (t = 0)
		local x = (ia + 0.5 + (ib - ia) * s) * du
		local z = (ja + 0.5 + (jb - ja) * s) * dv
		id = emitVertex(x, 0, z, -k * gu, 1, -k * gv)
		map[key] = id
		return id
	end

	-- Adds a triangle facing +y (fixes winding from the positions).
	local function emitTriangle(a: number, b: number, c: number)
		if triCount >= maxTris then
			geo.truncated = true
			return
		end
		local ax, az = positions[a * 3 - 2], positions[a * 3]
		local e1x, e1z = positions[b * 3 - 2] - ax, positions[b * 3] - az
		local e2x, e2z = positions[c * 3 - 2] - ax, positions[c * 3] - az
		-- y component of (b - a) x (c - a)
		if e1z * e2x - e1x * e2z < 0 then
			b, c = c, b
		end
		triCount += 1
		local t = triCount * 3
		tris[t - 2], tris[t - 1], tris[t] = a, b, c
	end

	local cornerI = { 0, 1, 1, 0 }
	local cornerJ = { 0, 0, 1, 1 }
	local poly = table.create(8)
	local inside = table.create(4)

	-- Vertex on cell edge k (0 top, 1 right, 2 bottom, 3 left) of cell (i, j).
	local function cellEdgeVertex(i: number, j: number, k: number): number
		if k == 0 then
			return edgeVertex(hEdgeVert, i, j, i + 1, j)
		elseif k == 1 then
			return edgeVertex(vEdgeVert, i + 1, j, i + 1, j + 1)
		elseif k == 2 then
			return edgeVertex(hEdgeVert, i, j + 1, i + 1, j + 1)
		else
			return edgeVertex(vEdgeVert, i, j, i, j + 1)
		end
	end

	local function isFlatNode(i: number, j: number): boolean
		if fAt(i, j) < FLAT then
			return false
		end
		local gu, gv = gradAt(i, j)
		return math.abs(gu) < FLAT_GRADIENT and math.abs(gv) < FLAT_GRADIENT
	end

	for j = j0, j1 - 1 do
		local runStart: number? = nil
		local flatRight = isFlatNode(i0, j) and isFlatNode(i0, j + 1)

		for i = i0, i1 - 1 do
			local flatLeft = flatRight
			flatRight = isFlatNode(i + 1, j) and isFlatNode(i + 1, j + 1)

			if flatLeft and flatRight then
				-- Flat cell: extend the current run.
				if not runStart then
					runStart = i
				end
			else
				if runStart then
					local a, b = nodeVertex(runStart, j), nodeVertex(i, j)
					local c, d = nodeVertex(i, j + 1), nodeVertex(runStart, j + 1)
					emitTriangle(a, b, c)
					emitTriangle(a, c, d)
					runStart = nil
				end

				-- Marching squares for this cell.
				local count = 0
				local centerSum = 0
				for k = 1, 4 do
					local value = fAt(i + cornerI[k], j + cornerJ[k])
					centerSum += value
					local isIn = value >= 0.5
					inside[k] = isIn
					if isIn then
						count += 1
					end
				end

				if count == 4 then
					local a, b = nodeVertex(i, j), nodeVertex(i + 1, j)
					local c, d = nodeVertex(i + 1, j + 1), nodeVertex(i, j + 1)
					emitTriangle(a, b, c)
					emitTriangle(a, c, d)
				elseif count > 0 then
					local saddle = count == 2 and inside[1] == inside[3]
					if saddle and centerSum * 0.25 < 0.5 then
						-- Two separate blobs: a corner triangle around each inside corner.
						for k = 1, 4 do
							if inside[k] then
								local kPrev = (k + 2) % 4 -- edge before corner k (0-based edge index)
								emitTriangle(
									nodeVertex(i + cornerI[k], j + cornerJ[k]),
									cellEdgeVertex(i, j, k - 1),
									cellEdgeVertex(i, j, kPrev)
								)
							end
						end
					else
						-- Walk the cell boundary collecting the inside polygon.
						local n = 0
						for k = 1, 4 do
							if inside[k] then
								n += 1
								poly[n] = nodeVertex(i + cornerI[k], j + cornerJ[k])
							end
							local kNext = k % 4 + 1
							if inside[k] ~= inside[kNext] then
								n += 1
								poly[n] = cellEdgeVertex(i, j, k - 1)
							end
						end
						for m = 2, n - 1 do
							emitTriangle(poly[1], poly[m], poly[m + 1])
						end
					end
				end
			end
		end

		if runStart then
			local a, b = nodeVertex(runStart, j), nodeVertex(i1, j)
			local c, d = nodeVertex(i1, j + 1), nodeVertex(runStart, j + 1)
			emitTriangle(a, b, c)
			emitTriangle(a, c, d)
		end
	end

	geo.vertexCount = vertexCount
	geo.triangleCount = triCount
	return geo
end

return InkMesher
