-- The graph's shapes as numbers: band edges or lines in 0..1 of the graph's height, sampled
-- smoothly between the stat windows. Pure Lua: no Spring or GL.

local max, min, floor = math.max, math.min, math.floor

local GraphModel = {}

--- Drop trailing windows whose total is far below the usual: the engine starts a window at the
--- current game time before it has stats, which would end the graph in a cliff.
--- @param teams table[] { data = number[] }
--- @param wc number Window count
--- @return number wc Windows worth drawing
function GraphModel.TrimTrailing(teams, wc)
	if wc <= 2 then
		return wc
	end
	local sampleEnd = max(1, floor(wc * 0.8))
	local avgTotal = 0
	for w = 1, sampleEnd do
		local t = 0
		for _, team in ipairs(teams) do
			t = t + max(team.data[w] or 0, 0)
		end
		avgTotal = avgTotal + t
	end
	avgTotal = avgTotal / sampleEnd
	local threshold = avgTotal * 0.3
	while wc > 2 do
		local t = 0
		for _, team in ipairs(teams) do
			t = t + max(team.data[wc] or 0, 0)
		end
		if t >= threshold then
			break
		end
		wc = wc - 1
	end
	return wc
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
	local heights = {}
	if mode == 'overlay' then
		local maxVal = 0
		for _, team in ipairs(teams) do
			for w = 1, wc do
				maxVal = max(maxVal, team.data[w] or 0)
			end
		end
		if maxVal <= 0 then
			maxVal = 1
		end
		for i, team in ipairs(teams) do
			local h = {}
			for w = 1, wc do
				h[w] = (team.data[w] or 0) / maxVal
			end
			heights[i] = h
		end
		return heights, maxVal
	end

	if mode == 'normalized' then
		-- Raw values, not the time weighted ones: deflating makes every window's total the same,
		-- which would normalize into perfectly flat bands whatever really happened.
		local windowTotals = {}
		for w = 1, wc do
			local total = 0
			for _, team in ipairs(teams) do
				local v = team.rawData and team.rawData[w] or team.data[w]
				total = total + max(v or 0, 0)
			end
			windowTotals[w] = max(total, 1)
		end
		for i, team in ipairs(teams) do
			local h = {}
			for w = 1, wc do
				local v = team.rawData and team.rawData[w] or team.data[w]
				h[w] = (v or 0) / windowTotals[w]
			end
			heights[i] = h
		end
		return heights, 1
	end

	-- Absolute: the stack's height is the raw activity. With time weighting on, the raw total is
	-- split by the time weighted shares.
	local rawTotals, deflatedTotals = {}, {}
	local maxTotal = 0
	for w = 1, wc do
		local rawTotal, deflatedTotal = 0, 0
		for _, team in ipairs(teams) do
			rawTotal = rawTotal + max((team.rawData and team.rawData[w]) or 0, 0)
			deflatedTotal = deflatedTotal + max(team.data[w] or 0, 0)
		end
		rawTotals[w] = rawTotal
		deflatedTotals[w] = max(deflatedTotal, 1e-9)
		maxTotal = max(maxTotal, deflated and rawTotal or deflatedTotal)
	end
	if maxTotal <= 0 then
		maxTotal = 1
	end
	for i, team in ipairs(teams) do
		local h = {}
		for w = 1, wc do
			local v = max(team.data[w] or 0, 0)
			h[w] = deflated and (v / deflatedTotals[w] * rawTotals[w] / maxTotal) or (v / maxTotal)
		end
		heights[i] = h
	end
	return heights, maxTotal
end

--- Catmull-Rom samples through the knots, `steps` per gap. The curve is linear in the knot
--- values, so stacked thicknesses smoothed one by one still add up to the smoothed total.
--- @param knots number[]
--- @param wc number Knot count
--- @param steps number Samples per gap (1 = the knots only)
--- @return number[] samples (wc - 1) * steps + 1 values
function GraphModel.Smooth(knots, wc, steps)
	local out = {}
	if steps <= 1 then
		for w = 1, wc do
			out[w] = knots[w]
		end
		return out
	end
	local n = 0
	for w = 1, wc - 1 do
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

-- Binomial weights, a cheap stand-in for a Gaussian, by smoothing level.
local KERNELS = { [2] = { 1, 2, 1 }, [3] = { 1, 4, 6, 4, 1 } }

--- Each value averaged with its neighbours by `kernel`'s weights, renormalised where the kernel
--- runs past either end. A window's weights are the same for every team, so stacks still add up.
--- @param values number[]
--- @param wc number
--- @param kernel number[] Odd length, symmetric
--- @return number[]
function GraphModel.Average(values, wc, kernel)
	local r = (#kernel - 1) / 2
	local out = {}
	for w = 1, wc do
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

--- The graph's shapes. Stacked modes give each team a band between `lo` and `up`; overlay gives
--- each team a line `up` with `lo` at zero. Values are 0..1 of the graph's height.
--- @param teams table[] Bottom to top for stacks, first to last for overlay
--- @param wc number Windows to draw (at least 2)
--- @param mode string
--- @param deflated boolean
--- @param steps number Samples per window gap
--- @param smoothing number 0 straight lines, 1 curves through every window, 2 and 3 curves
--- through each window averaged with its neighbours over 3 and 5 windows
--- @return table shape { samples, maxVal, bands = { { lo = number[], up = number[] } } }
function GraphModel.Build(teams, wc, mode, deflated, steps, smoothing)
	local heights, maxVal = GraphModel.Heights(teams, wc, mode, deflated)
	local kernel = KERNELS[smoothing]
	if kernel then
		for t = 1, #heights do
			heights[t] = GraphModel.Average(heights[t], wc, kernel)
		end
	end
	if smoothing == 0 then
		steps = 1
	end
	local samples = (wc - 1) * max(1, steps) + 1
	local bands = {}
	if mode == 'overlay' then
		local zero = {}
		for i = 1, samples do
			zero[i] = 0
		end
		for t = 1, #teams do
			local up = GraphModel.Smooth(heights[t], wc, steps)
			for i = 1, samples do
				up[i] = min(1, max(0, up[i]))
			end
			bands[t] = { lo = zero, up = up }
		end
		return { samples = samples, maxVal = maxVal, bands = bands }
	end

	local base = {}
	for i = 1, samples do
		base[i] = 0
	end
	for t = 1, #teams do
		local thickness = GraphModel.Smooth(heights[t], wc, steps)
		local up = {}
		for i = 1, samples do
			up[i] = min(1, base[i] + max(0, thickness[i]))
		end
		bands[t] = { lo = base, up = up }
		base = up
	end
	return { samples = samples, maxVal = maxVal, bands = bands }
end

return GraphModel
