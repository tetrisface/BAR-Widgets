-- The graph's shapes as numbers: band edges or lines in 0..1 of the graph's height, sampled
-- smoothly between the stat windows. A shape can start at any gap, so the live end of the graph
-- rebuilds on its own with exactly the numbers a full build gives. Pure Lua: no Spring or GL.

local max, min = math.max, math.min

local GraphModel = {}

-- Binomial weights, a cheap stand-in for a Gaussian, by smoothing level.
local KERNELS = { [2] = { 1, 2, 1 }, [3] = { 1, 4, 6, 4, 1 } }

local function rawValue(team, w)
	return team.rawData and team.rawData[w] or team.data[w]
end

local function windowTotals(teams, w)
	local rawTotal, deflatedTotal = 0, 0
	for _, team in ipairs(teams) do
		rawTotal = rawTotal + max((team.rawData and team.rawData[w]) or 0, 0)
		deflatedTotal = deflatedTotal + max(team.data[w] or 0, 0)
	end
	return rawTotal, deflatedTotal
end

--- The value at the graph's top edge over windows `from`..`wc`: 1 for normalized, the tallest
--- stack for absolute, the largest value for overlay.
--- @param from number|nil First window (default 1)
--- @return number top
function GraphModel.Scale(teams, wc, mode, deflated, from)
	if mode == 'normalized' then
		return 1
	end
	local top = 0
	for w = from or 1, wc do
		if mode == 'overlay' then
			for _, team in ipairs(teams) do
				top = max(top, team.data[w] or 0)
			end
		else
			local rawTotal, deflatedTotal = windowTotals(teams, w)
			top = max(top, deflated and rawTotal or deflatedTotal)
		end
	end
	return top > 0 and top or 1
end

-- Heights in 0..1 of the graph for windows `from`..`to`: each team's thickness for the stacked
-- modes, its own height for overlay. Indexed by team, then window.
local function heights(teams, from, to, mode, deflated, top)
	local out = {}
	for t = 1, #teams do
		out[t] = {}
	end
	for w = from, to do
		if mode == 'overlay' then
			for t, team in ipairs(teams) do
				out[t][w] = (team.data[w] or 0) / top
			end
		elseif mode == 'normalized' then
			-- Raw values, not the time weighted ones: deflating makes every window's total the same,
			-- which would normalize into perfectly flat bands whatever really happened.
			local total = 0
			for _, team in ipairs(teams) do
				total = total + max(rawValue(team, w) or 0, 0)
			end
			total = max(total, 1)
			for t, team in ipairs(teams) do
				out[t][w] = (rawValue(team, w) or 0) / total
			end
		else
			-- Absolute: the stack's height is the raw activity. With time weighting on, the raw total
			-- is split by the time weighted shares.
			local rawTotal, deflatedTotal = windowTotals(teams, w)
			deflatedTotal = max(deflatedTotal, 1e-9)
			for t, team in ipairs(teams) do
				local v = max(team.data[w] or 0, 0)
				out[t][w] = deflated and (v / deflatedTotal * rawTotal / top) or (v / top)
			end
		end
	end
	return out
end

--- Per-window heights in 0..1 of the graph. Stacked modes give each team's thickness, overlay
--- gives each team's own height.
--- @param teams table[] { data = number[], rawData = number[]|nil }
--- @param wc number
--- @param mode string 'normalized' | 'absolute' | 'overlay'
--- @param deflated boolean Graph values are time weighted
--- @return number[][] heights By team, by window
--- @return number maxVal The value at the graph's top edge (1 for normalized)
function GraphModel.Heights(teams, wc, mode, deflated)
	local top = GraphModel.Scale(teams, wc, mode, deflated)
	return heights(teams, 1, wc, mode, deflated, top), top
end

--- Catmull-Rom samples through the knots, `steps` per gap, from gap `fromGap` on. The curve is
--- linear in the knot values, so stacked thicknesses smoothed one by one still add up to the
--- smoothed total.
--- @param knots number[]
--- @param wc number Knot count
--- @param steps number Samples per gap (1 = the knots only)
--- @param fromGap number|nil First gap (default 1)
--- @return number[] samples (wc - fromGap) * steps + 1 values
function GraphModel.Smooth(knots, wc, steps, fromGap)
	fromGap = fromGap or 1
	local out = {}
	if steps <= 1 then
		for w = fromGap, wc do
			out[#out + 1] = knots[w]
		end
		return out
	end
	local n = 0
	for w = fromGap, wc - 1 do
		local a, b, c, d = knots[max(1, w - 1)], knots[w], knots[w + 1], knots[min(wc, w + 2)]
		for s = 0, steps - 1 do
			local t = s / steps
			local t2, t3 = t * t, t * t * t
			n = n + 1
			out[n] = 0.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t2 + (3 * b - a - 3 * c + d) * t3)
		end
	end
	out[n + 1] = knots[wc]
	return out
end

--- Each value from `from` on averaged with its neighbours by `kernel`'s weights, renormalised
--- where the kernel runs past either end. A window's weights are the same for every team, so
--- stacks still add up.
--- @param values number[] Needed from `from` minus the kernel's radius
--- @param wc number
--- @param kernel number[] Odd length, symmetric
--- @param from number|nil First window to average (default 1)
--- @return number[]
function GraphModel.Average(values, wc, kernel, from)
	local r = (#kernel - 1) / 2
	local out = {}
	for w = from or 1, wc do
		local sum, weight = 0, 0
		for k = max(1, w - r), min(wc, w + r) do
			local kw = kernel[k - w + r + 1]
			sum = sum + values[k] * kw
			weight = weight + kw
		end
		out[w] = sum / weight
	end
	return out
end

--- The first gap the last knot can bend: a straight segment depends on its two knots, a curve's
--- on one more either side, and smoothing reaches as far again as its kernel's radius.
--- @param wc number Knot count
--- @param smoothing number As for Build
--- @return number fromGap
function GraphModel.TailStart(wc, smoothing)
	local kernel = KERNELS[smoothing]
	local reach = (smoothing == 0 and 1 or 2) + (kernel and (#kernel - 1) / 2 or 0)
	return max(1, wc - reach)
end

--- The graph's shapes from gap `fromGap` on. Stacked modes give each team a band between `lo`
--- and `up`; overlay gives each team a line `up` with `lo` at zero. Values are 0..1 of the
--- graph's height; a shape that starts later holds the same samples a full one has there.
--- @param teams table[] Bottom to top for stacks, first to last for overlay
--- @param wc number Knots to draw (at least 2)
--- @param mode string
--- @param deflated boolean
--- @param steps number Samples per gap
--- @param smoothing number 0 straight lines, 1 curves through every window, 2 and 3 curves
--- through each window averaged with its neighbours over 3 and 5 windows
--- @param fromGap number|nil First gap (default 1)
--- @param top number|nil The value at the top edge (default GraphModel.Scale)
--- @param lastGap number|nil How far into the last gap its end knot sits, 0..1 (default 1)
--- @return table shape { samples, firstSample, steps, gaps, lastGap, maxVal, bands = { { lo, up } } }
function GraphModel.Build(teams, wc, mode, deflated, steps, smoothing, fromGap, top, lastGap)
	fromGap = fromGap or 1
	top = top or GraphModel.Scale(teams, wc, mode, deflated)
	if smoothing == 0 then
		steps = 1
	end
	steps = max(1, steps)
	local kernel = KERNELS[smoothing]
	local radius = kernel and (#kernel - 1) / 2 or 0
	-- A gap's curve reaches one knot back, and the knot's average `radius` knots further.
	local firstKnot = max(1, fromGap - 1)
	local knots = heights(teams, max(1, firstKnot - radius), wc, mode, deflated, top)
	if kernel then
		for t = 1, #knots do
			knots[t] = GraphModel.Average(knots[t], wc, kernel, firstKnot)
		end
	end

	local samples = (wc - fromGap) * steps + 1
	local shape = {
		samples = samples, firstSample = (fromGap - 1) * steps + 1, steps = steps, gaps = wc - 1,
		lastGap = lastGap or 1, maxVal = top, bands = {},
	}
	local bands = shape.bands
	if mode == 'overlay' then
		local zero = {}
		for i = 1, samples do
			zero[i] = 0
		end
		for t = 1, #teams do
			local up = GraphModel.Smooth(knots[t], wc, steps, fromGap)
			for i = 1, samples do
				up[i] = min(1, max(0, up[i]))
			end
			bands[t] = { lo = zero, up = up }
		end
		return shape
	end

	local base = {}
	for i = 1, samples do
		base[i] = 0
	end
	for t = 1, #teams do
		local thickness = GraphModel.Smooth(knots[t], wc, steps, fromGap)
		local up = {}
		for i = 1, samples do
			up[i] = min(1, base[i] + max(0, thickness[i]))
		end
		bands[t] = { lo = base, up = up }
		base = up
	end
	return shape
end

return GraphModel
