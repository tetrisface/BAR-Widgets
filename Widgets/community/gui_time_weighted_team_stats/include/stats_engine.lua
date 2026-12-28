-- Layer A: the stats engine. Per-window deltas from the engine's cumulative snapshots, and
-- time weighted shares and totals over those windows. Pure Lua: no Spring or GL.

local math_max = math.max
local math_min = math.min
local math_floor = math.floor

local StatsEngine = {}

StatsEngine.STAT_KEYS = {
	'damageDealt', 'damageReceived',
	'metalProduced', 'metalUsed', 'metalExcess', 'metalSent', 'metalReceived',
	'energyProduced', 'energyUsed', 'energyExcess', 'energySent', 'energyReceived',
	'unitsProduced', 'unitsKilled', 'unitsDied',
}

StatsEngine.INDEX_WEIGHTS = {
	damageDealt = 0.20,
	metalProduced = 0.15,
	energyProduced = 0.10,
	metalExcess = 0.15,
	energyExcess = 0.10,
	metalSent = 0.10,
	energySent = 0.05,
	unitsKilled = 0.10,
	metalUsed = 0.05,
}

--- Compute the per-window delta between two consecutive cumulative snapshots.
--- @param prev table Cumulative stat snapshot with .frame field
--- @param curr table The next one
--- @return table delta Per-window delta table with .frame and .dt fields
function StatsEngine.ComputeDelta(prev, curr)
	local delta = { frame = curr.frame }
	delta.dt = curr.frame - prev.frame
	if delta.dt <= 0 then
		delta.dt = 1
	end
	for _, key in ipairs(StatsEngine.STAT_KEYS) do
		local val = (curr[key] or 0) - (prev[key] or 0)
		delta[key] = math_max(val, 0) -- clamp negative deltas (shouldn't happen but guard)
	end
	return delta
end

--- Aggregate consecutive deltas into larger windows.
--- @param deltas table[] Array of per-window delta tables
--- @param factor number Number of deltas to merge into one window
--- @return table[] aggregated Array of aggregated delta tables
function StatsEngine.AggregateDeltas(deltas, factor)
	if factor <= 1 then return deltas end
	local result = {}
	for i = 1, #deltas, factor do
		local merged = { frame = 0, dt = 0 }
		for _, key in ipairs(StatsEngine.STAT_KEYS) do
			merged[key] = 0
		end
		local count = 0
		for j = i, math_min(i + factor - 1, #deltas) do
			local d = deltas[j]
			merged.frame = d.frame -- use last frame in group
			merged.dt = merged.dt + d.dt
			for _, key in ipairs(StatsEngine.STAT_KEYS) do
				merged[key] = merged[key] + (d[key] or 0)
			end
			count = count + 1
		end
		if count > 0 then
			result[#result + 1] = merged
		end
	end
	return result
end

--- Smoothing modes for share computation.
--- 'laplace': Bayesian smoothing — adds a prior so low-activity windows pull toward 1/N.
--- 'relativistic': Weight each window's share contribution by its deflated magnitude.
---                  Low-activity windows contribute less. Uses deflation to keep early windows relevant.
StatsEngine.SMOOTHING_MODES = { 'laplace', 'relativistic' }

--- Compute weighted stats for all teams in an ally group.
--- @param allDeltas table<number, table[]> Map of teamID -> deltas array
--- @param smoothingMode string 'laplace' or 'relativistic'
--- @return table<number, table<string, number>> shares Map of teamID -> { statKey -> average_share }
--- @return table<number, table<string, number>> deflated Map of teamID -> { statKey -> deflated_total }
--- @return table<number, table<string, number[]>> perWindowShares Map of teamID -> { statKey -> share_per_window[] }
--- @return table<number, table<string, number[]>> perWindowRaw Map of teamID -> { statKey -> raw_delta_per_window[] }
--- @return table<number, table<string, number[]>> perWindowDeflated Map of teamID -> { statKey -> deflated_delta_per_window[] }
--- @return table<number, table<string, number>> efficiency Map of teamID -> { damagePerMetal, damagePerEnergy, damagePerResource }
function StatsEngine.ComputeWeightedStats(allDeltas, smoothingMode)
	smoothingMode = smoothingMode or 'laplace'

	local teamIDs = {}
	local windowCount = math.huge
	for teamID, deltas in pairs(allDeltas) do
		teamIDs[#teamIDs + 1] = teamID
		if #deltas < windowCount then
			windowCount = #deltas
		end
	end
	-- No complete window yet still gives each team its (empty) tables, for the window in progress.
	if windowCount == math.huge then
		return {}, {}, {}, {}, {}, {}
	end

	-- Initialize result tables
	local shares = {}
	local deflated = {}
	local perWindowShares = {}
	local perWindowRaw = {}
	local perWindowDeflated = {}
	for _, teamID in ipairs(teamIDs) do
		shares[teamID] = {}
		deflated[teamID] = {}
		perWindowShares[teamID] = {}
		perWindowRaw[teamID] = {}
		perWindowDeflated[teamID] = {}
		for _, key in ipairs(StatsEngine.STAT_KEYS) do
			shares[teamID][key] = 0
			deflated[teamID][key] = 0
			perWindowShares[teamID][key] = {}
			perWindowRaw[teamID][key] = {}
			perWindowDeflated[teamID][key] = {}
		end
	end

	local numPlayers = #teamIDs

	-- Compute per-window stats
	for _, statKey in ipairs(StatsEngine.STAT_KEYS) do
		-- Per-stat deflator: each stat is deflated by its own per-window total.
		-- This means every stat's deflated per-window sum is constant (= window-1 total),
		-- so player shares are truly inflation-adjusted for that specific stat.
		local statDeflators = {}
		for w = 1, windowCount do
			local total = 0
			for _, teamID in ipairs(teamIDs) do
				local val = allDeltas[teamID][w][statKey] or 0
				if val > 0 then total = total + val end
			end
			statDeflators[w] = math_max(total, 1)
		end
		local baseStatDeflator = statDeflators[1]

		-- First pass: compute totals needed for smoothing
		local totalAcrossAllWindows = 0
		for w = 1, windowCount do
			for _, teamID in ipairs(teamIDs) do
				local val = allDeltas[teamID][w][statKey] or 0
				if val > 0 then
					totalAcrossAllWindows = totalAcrossAllWindows + val
				end
			end
		end

		-- Laplace prior (used in 'laplace' mode)
		local priorDivisor = windowCount * numPlayers
		local prior = priorDivisor > 0 and (totalAcrossAllWindows / priorDivisor) or 0

		-- Relativistic: track total deflated weight for normalization
		local totalDeflatedWeight = 0

		for w = 1, windowCount do
			-- Sum across teams for this window
			local windowTotal = 0
			for _, teamID in ipairs(teamIDs) do
				local val = allDeltas[teamID][w][statKey] or 0
				if val > 0 then
					windowTotal = windowTotal + val
				end
			end

			local deflationRatio = baseStatDeflator / statDeflators[w]

			-- In relativistic mode, each window's weight is its deflated total
			-- This means early windows (boosted by deflation) contribute more,
			-- but tiny-activity windows still contribute proportionally little
			local windowDeflatedTotal = windowTotal * deflationRatio
			if smoothingMode == 'relativistic' then
				totalDeflatedWeight = totalDeflatedWeight + windowDeflatedTotal
			end

			for _, teamID in ipairs(teamIDs) do
				local val = allDeltas[teamID][w][statKey] or 0
				if val < 0 then
					val = 0
				end

				-- Compute share based on smoothing mode
				local share
				if smoothingMode == 'relativistic' then
					-- Raw share (no smoothing), will be magnitude-weighted below
					if windowTotal > 0 then
						share = val / windowTotal
					else
						share = 0
					end
					-- Weight this window's share by its deflated magnitude
					shares[teamID][statKey] = shares[teamID][statKey] + share * windowDeflatedTotal
				else
					-- Laplace-smoothed contribution share
					-- (val + prior) / (windowTotal + numPlayers * prior)
					-- When windowTotal >> prior: converges to val/windowTotal
					-- When windowTotal << prior: converges to 1/numPlayers
					local denom = windowTotal + numPlayers * prior
					share = denom > 0 and (val + prior) / denom or (1 / numPlayers)
					shares[teamID][statKey] = shares[teamID][statKey] + share
				end
				perWindowShares[teamID][statKey][w] = share

				-- Raw per-window
				perWindowRaw[teamID][statKey][w] = val

				-- Deflated value
				local deflatedVal = val * deflationRatio
				deflated[teamID][statKey] = deflated[teamID][statKey] + deflatedVal
				perWindowDeflated[teamID][statKey][w] = deflatedVal
			end
		end

		-- Normalize shares
		for _, teamID in ipairs(teamIDs) do
			if smoothingMode == 'relativistic' then
				-- Divide by total deflated weight (magnitude-weighted average)
				if totalDeflatedWeight > 0 then
					shares[teamID][statKey] = shares[teamID][statKey] / totalDeflatedWeight
				else
					shares[teamID][statKey] = 1 / numPlayers
				end
			else
				-- Simple average across windows (Laplace already smoothed per-window)
				shares[teamID][statKey] = windowCount > 0 and shares[teamID][statKey] / windowCount or 0
			end
		end
	end

	-- Rescale deflated totals so they're on a comparable magnitude to raw totals.
	-- Deflated values are in "window 1 units" which can be tiny late game.
	-- This preserves relative proportions between players while making numbers readable.
	for _, statKey in ipairs(StatsEngine.STAT_KEYS) do
		local totalRaw = 0
		local totalDefl = 0
		for _, teamID in ipairs(teamIDs) do
			local lastSnap = allDeltas[teamID]
			local rawSum = 0
			for w = 1, windowCount do
				rawSum = rawSum + (lastSnap[w][statKey] or 0)
			end
			totalRaw = totalRaw + rawSum
			totalDefl = totalDefl + deflated[teamID][statKey]
		end
		if totalDefl > 0 then
			local scale = totalRaw / totalDefl
			for _, teamID in ipairs(teamIDs) do
				deflated[teamID][statKey] = deflated[teamID][statKey] * scale
				local pw = perWindowDeflated[teamID][statKey]
				for w = 1, #pw do
					pw[w] = pw[w] * scale
				end
			end
		end
	end

	local efficiency = {}
	for _, teamID in ipairs(teamIDs) do
		efficiency[teamID] = StatsEngine.Efficiency(shares[teamID], numPlayers, {})
	end

	return shares, deflated, perWindowShares, perWindowRaw, perWindowDeflated, efficiency
end

-- Helper to safely divide, returning 0 on NaN/inf
local function safeDivide(a, b)
	if b <= 0 then
		return 0
	end
	local result = a / b
	if result ~= result or result == math.huge or result == -math.huge then
		return 0
	end
	return result
end

--- Damage dealt over damage received; 0 where either side is nothing to speak of.
function StatsEngine.DamageEfficiency(dealt, received)
	return (dealt > 0 and received >= 1) and dealt / received or 0
end

--- A stat's totals for an ally group as they stood after each complete window: raw, or time
--- weighted, which splits the group's raw total by each team's share averaged over the windows so
--- far. A plain sum of the time weighted windows would grow by the same amount in every window.
--- @param perWindowRaw table teamID -> stat -> number[]
--- @param teamIDs number[] The ally group
--- @param key string
--- @param windowCount number Complete windows
--- @param weighted boolean
--- @return table<number, number[]> totals By teamID, by window
function StatsEngine.RunningTotals(perWindowRaw, teamIDs, key, windowCount, weighted)
	local totals, sums = {}, {}
	for _, teamID in ipairs(teamIDs) do
		totals[teamID], sums[teamID] = {}, 0
	end
	local groupTotal, weight = 0, 0
	for w = 1, windowCount do
		local windowTotal = 0
		for _, teamID in ipairs(teamIDs) do
			windowTotal = windowTotal + perWindowRaw[teamID][key][w]
		end
		local deflator = weighted and math_max(windowTotal, 1) or 1
		groupTotal = groupTotal + windowTotal
		weight = weight + windowTotal / deflator
		local scale = weight > 0 and groupTotal / weight or 0
		for _, teamID in ipairs(teamIDs) do
			sums[teamID] = sums[teamID] + perWindowRaw[teamID][key][w] / deflator
			totals[teamID][w] = sums[teamID] * scale
		end
	end
	return totals
end

--- Inter-player efficiency: damage output relative to resource consumption.
--- "How much damage did you deal per unit of resources you consumed?"
--- @param shareRow table<string, number> A team's shares
--- @param numPlayers number Teams in the ally group
--- @param out table Written and returned: damagePerResource, damagePerMetal, damagePerEnergy
--- @return table out
function StatsEngine.Efficiency(shareRow, numPlayers, out)
	local dmgShare = shareRow.damageDealt or 0
	local metalShare = shareRow.metalUsed or (1 / numPlayers)
	local energyShare = shareRow.energyUsed or (1 / numPlayers)
	local resourceShare = (metalShare + energyShare) / 2

	-- Ratio of damage share to resource share
	-- > 1.0 means dealing more damage than your resource consumption would predict
	-- < 1.0 means consuming more resources than your damage output justifies
	out.damagePerResource = safeDivide(dmgShare, resourceShare)
	out.damagePerMetal = safeDivide(dmgShare, metalShare)
	out.damagePerEnergy = safeDivide(dmgShare, energyShare)
	return out
end

--- Compute a composite contribution index from a player's share row.
--- @param shareRow table<string, number> Map of statKey -> average_share
--- @return number index 0-100 contribution index
function StatsEngine.ComputeContributionIndex(shareRow)
	local index = 0
	local totalWeight = 0
	for statKey, weight in pairs(StatsEngine.INDEX_WEIGHTS) do
		local val = shareRow[statKey]
		-- Guard against NaN (NaN ~= NaN in Lua)
		if val and val == val then
			index = index + val * weight
			totalWeight = totalWeight + weight
		end
	end
	if totalWeight > 0 then
		index = index / totalWeight
	end
	-- Clamp to 0-100 range
	local result = math_floor(index * 100 + 0.5)
	if result ~= result then
		result = 0
	end
	return math_max(0, math_min(100, result))
end

return StatsEngine
