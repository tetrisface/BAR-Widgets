-- The window in progress, between the engine's stats snapshots. The engine keeps every team's
-- running totals live; these functions add them to the stats of the complete windows without
-- going over every window again. They follow StatsEngine.ComputeWeightedStats ('laplace') and
-- write into the caller's tables, so a live update allocates nothing. Pure Lua: no Spring or GL.

local max, min = math.max, math.min

local Live = {}

-- A team's smoothed share of a window, as StatsEngine computes it.
local function laplaceShare(value, total, n, prior)
	local denom = total + n * prior
	return denom > 0 and (value + prior) / denom or 1 / n
end

--- Per stat, the sums over an ally group's complete windows that the window in progress adds to:
--- the share sums, each team's raw share summed over windows (time weighting divides each window
--- by its own total), and the smoothing prior.
--- @param perWindowRaw table teamID -> stat -> number[]
--- @param perWindowShares table teamID -> stat -> number[]
--- @param teamIDs number[] The ally group
--- @param keys string[]
--- @param windowCount number Complete windows
--- @return table frozen
function Live.Freeze(perWindowRaw, perWindowShares, teamIDs, keys, windowCount)
	local n = #teamIDs
	local stats = {}
	for _, key in ipairs(keys) do
		local rawTotal, weight = 0, 0
		local shareSum, rawShare = {}, {}
		for _, teamID in ipairs(teamIDs) do
			shareSum[teamID], rawShare[teamID] = 0, 0
		end
		for w = 1, windowCount do
			local total = 0
			for _, teamID in ipairs(teamIDs) do
				total = total + perWindowRaw[teamID][key][w]
			end
			local deflator = max(total, 1)
			rawTotal = rawTotal + total
			weight = weight + total / deflator
			for _, teamID in ipairs(teamIDs) do
				shareSum[teamID] = shareSum[teamID] + perWindowShares[teamID][key][w]
				rawShare[teamID] = rawShare[teamID] + perWindowRaw[teamID][key][w] / deflator
			end
		end
		stats[key] = {
			prior = windowCount * n > 0 and rawTotal / (windowCount * n) or 0,
			rawTotal = rawTotal, weight = weight, shareSum = shareSum, rawShare = rawShare,
		}
	end
	return { windowCount = windowCount, n = n, teamIDs = teamIDs, stats = stats }
end

--- The table's totals with the window in progress counting as `fraction` of a window: shares
--- averaged over the windows, and time weighted totals (the raw total split by each team's raw
--- share, averaged over the windows).
--- @param partial table teamID -> stat -> value so far in the window in progress
--- @param fraction number Elapsed share of the window in progress, 0..1
--- @param shares table teamID -> stat -> share (written)
--- @param deflated table teamID -> stat -> time weighted total (written)
function Live.Totals(frozen, partial, fraction, shares, deflated)
	local n, teamIDs = frozen.n, frozen.teamIDs
	local windows = frozen.windowCount + fraction
	for key, s in pairs(frozen.stats) do
		local total = 0
		for _, teamID in ipairs(teamIDs) do
			total = total + partial[teamID][key]
		end
		local deflator = max(total, 1)
		local rawTotal = s.rawTotal + total
		local weight = s.weight + fraction * total / deflator
		for _, teamID in ipairs(teamIDs) do
			local value = partial[teamID][key]
			local shareSum = s.shareSum[teamID] + fraction * laplaceShare(value, total, n, s.prior)
			shares[teamID][key] = windows > 0 and shareSum / windows or 1 / n
			deflated[teamID][key] = weight > 0 and rawTotal * (s.rawShare[teamID] + fraction * value / deflator) / weight or 0
		end
	end
end

--- The graph's live point for an ally group, written at index `at` of each per-window series. It
--- covers the last full window length up to now, so it compares with the complete windows and
--- starts on the last one's values.
--- @param trailing table teamID -> stat -> value over that span
function Live.Point(frozen, trailing, at, perWindowRaw, perWindowShares, perWindowDeflated)
	local n, teamIDs = frozen.n, frozen.teamIDs
	for key, s in pairs(frozen.stats) do
		local total = 0
		for _, teamID in ipairs(teamIDs) do
			total = total + trailing[teamID][key]
		end
		local deflator = max(total, 1)
		-- The complete windows' time weighting scale, so the point sits among them.
		local scale = s.weight > 0 and s.rawTotal / s.weight or 1
		for _, teamID in ipairs(teamIDs) do
			local value = trailing[teamID][key]
			perWindowRaw[teamID][key][at] = value
			perWindowShares[teamID][key][at] = laplaceShare(value, total, n, s.prior)
			perWindowDeflated[teamID][key][at] = value / deflator * scale
		end
	end
end

--- Cumulative values at `frame`, interpolated between the snapshots around it.
--- @param snapshots table[] Cumulative snapshots in frame order
--- @param out table stat -> value (written)
--- @return table out
function Live.CumulativeAt(snapshots, frame, keys, out)
	local count = #snapshots
	local j = count
	while j > 1 and snapshots[j].frame > frame do
		j = j - 1
	end
	local a, b = snapshots[j], snapshots[min(j + 1, count)]
	local span = b.frame - a.frame
	local t = span > 0 and max(0, min(1, (frame - a.frame) / span)) or 0
	for _, key in ipairs(keys) do
		local va = a[key] or 0
		out[key] = va + ((b[key] or 0) - va) * t
	end
	return out
end

return Live
