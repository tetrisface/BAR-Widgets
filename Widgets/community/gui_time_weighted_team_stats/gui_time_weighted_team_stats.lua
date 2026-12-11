local widget = widget ---@type Widget
local WIDGET_NAME = 'Time Weighted Team Stats'
local STATS_UPDATE_FREQUENCY = 60 -- ~2 seconds
local LOBBY_OVERLAY_MESSAGE_PREFIX = 'LobbyOverlayActive'

function widget:GetInfo()
	return {
		name = WIDGET_NAME,
		desc = 'Time-weighted team statistics with inflation adjustment',
		author = 'tetrisface',
		date = '2026-03-21',
		license = 'GNU GPL, v2 or later',
		layer = 200,
		enabled = true,
		handler = true,
	}
end

--------------------------------------------------------------------------------
-- Localized Spring API
--------------------------------------------------------------------------------

local spGetTeamStatsHistory = Spring.GetTeamStatsHistory
local spGetAllyTeamList = Spring.GetAllyTeamList
local spGetTeamList = Spring.GetTeamList
local spGetTeamInfo = Spring.GetTeamInfo
local spGetTeamColor = Spring.GetTeamColor
local spGetPlayerInfo = Spring.GetPlayerInfo
local spGetGaiaTeamID = Spring.GetGaiaTeamID
local spIsGUIHidden = Spring.IsGUIHidden
local spGetConfigString = Spring.GetConfigString
local spSetConfigString = Spring.SetConfigString
local spGetViewGeometry = Spring.GetViewGeometry
local spGetMouseState = Spring.GetMouseState

local Utilities = (BAR and BAR.Utilities) or Spring.Utilities
local isRaptors = Utilities.Gametype.IsRaptors()
local isScavengers = Utilities.Gametype.IsScavengers()

local glCreateList = gl.CreateList
local glCallList = gl.CallList
local glDeleteList = gl.DeleteList

local math_max = math.max
local math_min = math.min
local math_floor = math.floor
local string_format = string.format

--------------------------------------------------------------------------------
-- Layer A: Stats Engine (pure math, no Spring API)
--------------------------------------------------------------------------------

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

--- Compute per-window deltas from cumulative snapshots.
--- @param snapshots table[] Array of cumulative stat snapshots with .frame field
--- @return table[] deltas Array of per-window delta tables with .frame and .dt fields
function StatsEngine.ComputeDeltas(snapshots)
	local deltas = {}
	for i = 2, #snapshots do
		local prev = snapshots[i - 1]
		local curr = snapshots[i]
		local delta = { frame = curr.frame }
		delta.dt = curr.frame - prev.frame
		if delta.dt <= 0 then
			delta.dt = 1
		end
		for _, key in ipairs(StatsEngine.STAT_KEYS) do
			local val = (curr[key] or 0) - (prev[key] or 0)
			delta[key] = math_max(val, 0) -- clamp negative deltas (shouldn't happen but guard)
		end
		deltas[#deltas + 1] = delta
	end
	return deltas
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
	if windowCount == 0 or windowCount == math.huge then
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
				shares[teamID][statKey] = shares[teamID][statKey] / windowCount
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

	-- Compute inter-player efficiency: damage output relative to resource consumption
	-- "How much damage did you deal per unit of resources you consumed?"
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

	local efficiency = {}
	for _, teamID in ipairs(teamIDs) do
		local dmgShare = shares[teamID].damageDealt or 0
		local metalShare = shares[teamID].metalUsed or (1 / numPlayers)
		local energyShare = shares[teamID].energyUsed or (1 / numPlayers)
		local resourceShare = (metalShare + energyShare) / 2

		efficiency[teamID] = {
			-- Ratio of damage share to resource share
			-- > 1.0 means dealing more damage than your resource consumption would predict
			-- < 1.0 means consuming more resources than your damage output justifies
			damagePerResource = safeDivide(dmgShare, resourceShare),
			damagePerMetal = safeDivide(dmgShare, metalShare),
			damagePerEnergy = safeDivide(dmgShare, energyShare),
		}
	end

	return shares, deflated, perWindowShares, perWindowRaw, perWindowDeflated, efficiency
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

--------------------------------------------------------------------------------
-- Layer B: Data Collection (Spring API)
--------------------------------------------------------------------------------

local gaiaTeamID
local cachedSnapshotCounts = {} -- [teamID] = last known snapshot count

local function GetGaiaAllyTeamID()
	if not gaiaTeamID then
		return nil
	end
	return select(6, spGetTeamInfo(gaiaTeamID, false))
end

local function IsSelectableAllyTeam(allyID)
	if allyID == nil then
		return true
	end

	local gaiaAllyID = GetGaiaAllyTeamID()
	for _, liveAllyID in ipairs(spGetAllyTeamList()) do
		if liveAllyID == allyID and liveAllyID ~= gaiaAllyID then
			return true
		end
	end
	return false
end

local function HasSelectableAllyTeams()
	local gaiaAllyID = GetGaiaAllyTeamID()
	for _, liveAllyID in ipairs(spGetAllyTeamList()) do
		if liveAllyID ~= gaiaAllyID then
			return true
		end
	end
	return false
end

--- Collect all team stat snapshots grouped by allyTeam.
--- @return table<number, table<number, table[]>> allyTeamSnapshots Map of allyTeamID -> { teamID -> snapshots[] }
local function CollectAllTeamSnapshots()
	local result = {}
	local gaiaAllyID = GetGaiaAllyTeamID()

	for _, allyID in ipairs(spGetAllyTeamList()) do
		if allyID ~= gaiaAllyID then
			local teams = spGetTeamList(allyID)
			if teams then
				local allySnapshots = {}
				local hasData = false
				for _, teamID in ipairs(teams) do
					local range = spGetTeamStatsHistory(teamID)
					if range and range > 1 then
						local history = spGetTeamStatsHistory(teamID, 0, range)
						if history and #history > 1 then
							allySnapshots[teamID] = history
							hasData = true
						end
					end
				end
				if hasData then
					result[allyID] = allySnapshots
				end
			end
		end
	end
	return result
end

--- Check if new snapshot data is available.
--- @return boolean hasNew True if any team has new snapshots since last check
local function HasNewSnapshots()
	local hasNew = false
	local gaiaAllyID = GetGaiaAllyTeamID()

	for _, allyID in ipairs(spGetAllyTeamList()) do
		if allyID ~= gaiaAllyID then
			local teams = spGetTeamList(allyID)
			if teams then
				for _, teamID in ipairs(teams) do
					local range = spGetTeamStatsHistory(teamID)
					if range and range ~= (cachedSnapshotCounts[teamID] or 0) then
						cachedSnapshotCounts[teamID] = range
						hasNew = true
					end
				end
			end
		end
	end
	return hasNew
end

--- Get player name and color for a team.
--- @param teamID number
--- @return string name Player or AI name
--- @return number r Red component 0-1
--- @return number g Green component 0-1
--- @return number b Blue component 0-1
local function GetTeamPlayerInfo(teamID)
	local _, leader, isDead, isAI = spGetTeamInfo(teamID, false)
	local name = 'Unknown'
	if isAI then
		local aiName = Spring.GetGameRulesParam('ainame_' .. teamID)
		name = aiName or ('AI ' .. teamID)
	elseif leader then
		local playerName = spGetPlayerInfo(leader, false)
		name = playerName or ('Team ' .. teamID)
	end
	local r, g, b = spGetTeamColor(teamID)
	return name, r or 1, g or 1, b or 1
end

--------------------------------------------------------------------------------
-- Layer C: Widget Lifecycle & GL Panel
--------------------------------------------------------------------------------

local INCLUDE = 'LuaUI/Widgets/gui_time_weighted_team_stats/include/'
local Theme = VFS.Include(INCLUDE .. 'theme.lua')
local Controls = VFS.Include(INCLUDE .. 'controls.lua')
local Layout = VFS.Include(INCLUDE .. 'layout.lua')
local GraphModel = VFS.Include(INCLUDE .. 'graph_model.lua')
local Paint = VFS.Include(INCLUDE .. 'paint.lua')
local Render = VFS.Include(INCLUDE .. 'render.lua')

-- Widget state
local frameCounter = 0
local dataDirty = false
local graphDirty = false
local layoutDirty = true
local fontsDirty = true

-- UI state
local DEFAULT_VIEW_WIDTH = 2560
local DEFAULT_VIEW_HEIGHT = 1440
local DEFAULT_WIDGET_X = 1886
local DEFAULT_WIDGET_Y = 148
local DEFAULT_WIDGET_WIDTH = 668
local DEFAULT_WIDGET_HEIGHT = 608
local DEFAULT_RIGHT_MARGIN = DEFAULT_VIEW_WIDTH - DEFAULT_WIDGET_X - DEFAULT_WIDGET_WIDTH
local VIEWPORT_MARGIN = 8
local TITLE_BAR_HEIGHT = 25
local MIN_REACHABLE_HEADER_WIDTH = 120
local MIN_WIDGET_WIDTH = 200
local MIN_WIDGET_HEIGHT = 45

local widgetPosX = DEFAULT_WIDGET_X
local widgetPosY = DEFAULT_WIDGET_Y
local widgetWidth = DEFAULT_WIDGET_WIDTH
local widgetHeight = DEFAULT_WIDGET_HEIGHT
local tableVisible = false
local graphVisible = true
local viewMode = 'time_weighted' -- 'raw' | 'share' | 'time_weighted'
local activeStat = 'metalProduced'
local graphMode = 'normalized' -- 'absolute' | 'normalized' | 'overlay'
local graphDeflated = true
local smoothingMode = 'laplace' -- always laplace
local sortKey = 'metalProduced' -- nil = sort by contribution index, or a stat key string
local sortAscending = false
local groupByAlly = true
local selectedAllyTeam = nil -- nil = all ally teams shown, or a specific allyTeamID
local fontScale1 = 1.4  -- title bar + stat selector buttons
local fontScale2 = 1.2  -- graph labels, tooltips, guidelines
local fontScale3 = 1.3  -- table columns and cells
local windowAggregation = 8 -- merge N engine snapshots into one window
local curveSmoothing = 0 -- graph curves: 0 straight, 1 through every window, 2-3 averaged (GraphModel.Build)
local lobbyOverlayActive = false
local closedByUser = false -- X hides until the next game or LuaUI reload, without disabling the widget
local loadedPositionFromConfig = false
local loadedSizeFromConfig = false
local SELECTED_ALLY_TEAM_CONFIG_KEY = 'WeightedTeamStats_SelectedAllyTeam'
local SELECTED_ALLY_TEAM_ALL = 'all'
local SELECTED_ALLY_TEAM_MISSING = '__missing__'

local function ShouldHidePanel()
	return closedByUser or spIsGUIHidden() or lobbyOverlayActive
end

-- Cached computation results
local cachedShares = {}
local cachedDeflated = {}
local cachedPerWindowShares = {}
local cachedPerWindowRaw = {}
local cachedPerWindowDeflated = {}
local cachedRawTotals = {} -- [teamID][statKey] = cumulative raw total
local cachedEfficiency = {} -- [teamID] = { damagePerResource, damagePerMetal, damagePerEnergy }
local cachedPerWindowDmgPerRes = {} -- [teamID][w] = damageShare / resourceShare per window
local cachedPerWindowDmgEff = {}    -- [teamID][w] = damageDealt / damageReceived per window
local cachedAllyTeams = {} -- { { allyID=N, teamIDs={...} }, ... }
local cachedTeamInfo = {} -- [teamID] = { name=str, r=N, g=N, b=N }
local windowCount = 0
local windowFrames = {} -- frame numbers for X-axis

-- Graph shape
local graphShape -- GraphModel.Build result, nil while there is too little to draw
local graphMaxVal = 0 -- Y-axis max of the current shape, for the axis and crosshair labels
local graphWindowCount = 0 -- effective window count after trimming trailing sparse windows
local graphTeamsInDrawOrder = {} -- bottom-to-top for stacked graphs; first-to-last for overlay graphs

-- Number formatting
local function FormatSI(value)
	if value >= 1e9 then
		return string_format('%.1fG', value / 1e9)
	elseif value >= 1e6 then
		return string_format('%.1fM', value / 1e6)
	elseif value >= 1e3 then
		return string_format('%.1fk', value / 1e3)
	elseif value >= 100 then
		return string_format('%.0f', value)
	elseif value >= 10 then
		return string_format('%.1f', value)
	else
		return string_format('%.2f', value)
	end
end

-- Position persistence
local function ParseConfigPair(value)
	if not value or value == '' then
		return nil, nil
	end

	local a, b = value:match('^%s*(%-?%d+)%s*,%s*(%-?%d+)%s*$')
	if not a or not b then
		return nil, nil
	end

	return tonumber(a), tonumber(b)
end

local function GetDefaultLayout()
	local viewWidth, viewHeight = spGetViewGeometry()
	viewWidth = math_max(1, viewWidth or DEFAULT_VIEW_WIDTH)
	viewHeight = math_max(1, viewHeight or DEFAULT_VIEW_HEIGHT)

	local scale = math_min(viewWidth / DEFAULT_VIEW_WIDTH, viewHeight / DEFAULT_VIEW_HEIGHT, 1)
	local maxWidth = math_max(1, viewWidth - VIEWPORT_MARGIN * 2)
	local maxHeight = math_max(1, viewHeight - VIEWPORT_MARGIN * 2)
	local minWidth = math_min(MIN_WIDGET_WIDTH, maxWidth)
	local minHeight = math_min(MIN_WIDGET_HEIGHT, maxHeight)
	local width = math_floor(DEFAULT_WIDGET_WIDTH * scale + 0.5)
	local height = math_floor(DEFAULT_WIDGET_HEIGHT * scale + 0.5)

	width = math_min(math_max(width, minWidth), maxWidth)
	height = math_min(math_max(height, minHeight), maxHeight)

	local rightMargin = math_floor(DEFAULT_RIGHT_MARGIN * scale + 0.5)
	local x = viewWidth - width - rightMargin
	local y = math_floor(DEFAULT_WIDGET_Y * (viewHeight / DEFAULT_VIEW_HEIGHT) + 0.5)

	return x, y, width, height
end

local function LoadPosition()
	local configString = spGetConfigString('WeightedTeamStats_Position', '')
	if configString and configString ~= '' then
		local x, y = ParseConfigPair(configString)
		if x and y then
			widgetPosX = tonumber(x)
			widgetPosY = tonumber(y)
			loadedPositionFromConfig = true
			return
		end
	end

	local x, y = GetDefaultLayout()
	widgetPosX = x
	widgetPosY = y
end

local function SavePosition()
	spSetConfigString('WeightedTeamStats_Position', widgetPosX .. ',' .. widgetPosY)
end

local function LoadSize()
	local s = spGetConfigString('WeightedTeamStats_Size', '')
	if s and s ~= '' then
		local w, h = ParseConfigPair(s)
		if w and h and w > 0 and h > 0 then
			widgetWidth = tonumber(w)
			widgetHeight = tonumber(h)
			loadedSizeFromConfig = true
			return
		end
	end

	local _, _, w, h = GetDefaultLayout()
	widgetWidth = w
	widgetHeight = h
end

local function SaveSize()
	if widgetWidth and widgetHeight then
		spSetConfigString('WeightedTeamStats_Size', widgetWidth .. ',' .. widgetHeight)
	end
end

local function DecodeSelectedAllyTeamConfig(value)
	if value == SELECTED_ALLY_TEAM_MISSING then
		return nil, false
	end
	if value == nil or value == '' or value == SELECTED_ALLY_TEAM_ALL then
		return nil, true
	end
	return tonumber(value), true
end

local function EncodeSelectedAllyTeamConfig(allyID)
	if allyID == nil then
		return SELECTED_ALLY_TEAM_ALL
	end
	return tostring(allyID)
end

local function Clamp(value, minValue, maxValue)
	if value < minValue then
		return minValue, true
	end
	if value > maxValue then
		return maxValue, true
	end
	return value, false
end

local function ApplyLayoutDefaultsAndRecovery()
	local viewWidth, viewHeight = spGetViewGeometry()
	viewWidth = math_max(1, viewWidth or DEFAULT_VIEW_WIDTH)
	viewHeight = math_max(1, viewHeight or DEFAULT_VIEW_HEIGHT)

	local sizeChanged = false
	local _, defaultY, defaultWidth, defaultHeight = GetDefaultLayout()

	if not widgetWidth or widgetWidth <= 0 then
		widgetWidth = defaultWidth
		sizeChanged = true
	end
	if not widgetHeight or widgetHeight <= 0 then
		widgetHeight = defaultHeight
		sizeChanged = true
	end

	local correctedWidth
	widgetWidth, correctedWidth = Clamp(widgetWidth, MIN_WIDGET_WIDTH, math.huge)
	sizeChanged = sizeChanged or correctedWidth

	local correctedHeight
	widgetHeight, correctedHeight = Clamp(widgetHeight, MIN_WIDGET_HEIGHT, math.huge)
	sizeChanged = sizeChanged or correctedHeight

	if not loadedPositionFromConfig then
		local scale = math_min(viewWidth / DEFAULT_VIEW_WIDTH, viewHeight / DEFAULT_VIEW_HEIGHT, 1)
		local rightMargin = math_floor(DEFAULT_RIGHT_MARGIN * scale + 0.5)
		widgetPosX = viewWidth - widgetWidth - rightMargin
		widgetPosY = defaultY
	end

	local positionChanged = false
	local reachableHeaderWidth = math_min(MIN_REACHABLE_HEADER_WIDTH, math_max(1, viewWidth - VIEWPORT_MARGIN * 2))
	local minX = VIEWPORT_MARGIN
	local maxX = math_max(minX, viewWidth - VIEWPORT_MARGIN - reachableHeaderWidth)
	local maxY = math_max(VIEWPORT_MARGIN, viewHeight - VIEWPORT_MARGIN - TITLE_BAR_HEIGHT)

	local correctedX
	widgetPosX, correctedX = Clamp(widgetPosX, minX, maxX)
	positionChanged = positionChanged or correctedX

	local correctedY
	widgetPosY, correctedY = Clamp(widgetPosY, VIEWPORT_MARGIN, maxY)
	positionChanged = positionChanged or correctedY

	if loadedPositionFromConfig and positionChanged then
		SavePosition()
	end
	if loadedSizeFromConfig and sizeChanged then
		SaveSize()
	end
end

local function LoadUIState()
	viewMode = spGetConfigString('WeightedTeamStats_ViewMode', 'time_weighted')
	activeStat = spGetConfigString('WeightedTeamStats_ActiveStat', 'metalProduced')
	graphMode = spGetConfigString('WeightedTeamStats_GraphMode', 'normalized')
	graphDeflated = spGetConfigString('WeightedTeamStats_GraphDeflated', 'true') == 'true'
	tableVisible = spGetConfigString('WeightedTeamStats_TableVisible', 'false') == 'true'
	graphVisible = spGetConfigString('WeightedTeamStats_GraphVisible', 'true') == 'true'
	windowAggregation = tonumber(spGetConfigString('WeightedTeamStats_WindowAggregation', '8')) or 8
	curveSmoothing = tonumber(spGetConfigString('WeightedTeamStats_CurveSmoothing', '0')) or 0
	groupByAlly = spGetConfigString('WeightedTeamStats_GroupByAlly', 'true') == 'true'
	fontScale1 = tonumber(spGetConfigString('WeightedTeamStats_FontScale1', '1.4')) or 1.4
	fontScale2 = tonumber(spGetConfigString('WeightedTeamStats_FontScale2', '1.2')) or 1.2
	fontScale3 = tonumber(spGetConfigString('WeightedTeamStats_FontScale3', '1.3')) or 1.3
	local savedSortKey = spGetConfigString('WeightedTeamStats_SortKey', 'metalProduced')
	sortKey = savedSortKey ~= '' and savedSortKey or nil
	sortAscending = spGetConfigString('WeightedTeamStats_SortAscending', 'false') == 'true'
	local savedAllyTeamRaw = spGetConfigString(SELECTED_ALLY_TEAM_CONFIG_KEY, SELECTED_ALLY_TEAM_MISSING)
	local savedAllyTeam, hasSavedAllyTeam = DecodeSelectedAllyTeamConfig(savedAllyTeamRaw)
	selectedAllyTeam = savedAllyTeam
	if not hasSavedAllyTeam and (isRaptors or isScavengers) then
		selectedAllyTeam = 0 -- Team 1 (players)
	end
end

local function SaveUIState()
	spSetConfigString('WeightedTeamStats_ViewMode', viewMode)
	spSetConfigString('WeightedTeamStats_ActiveStat', activeStat)
	spSetConfigString('WeightedTeamStats_GraphMode', graphMode)
	spSetConfigString('WeightedTeamStats_GraphDeflated', tostring(graphDeflated))

	spSetConfigString('WeightedTeamStats_TableVisible', tostring(tableVisible))
	spSetConfigString('WeightedTeamStats_GraphVisible', tostring(graphVisible))
	spSetConfigString('WeightedTeamStats_WindowAggregation', tostring(windowAggregation))
	spSetConfigString('WeightedTeamStats_CurveSmoothing', tostring(curveSmoothing))
	spSetConfigString('WeightedTeamStats_GroupByAlly', tostring(groupByAlly))
	spSetConfigString('WeightedTeamStats_FontScale1', tostring(fontScale1))
	spSetConfigString('WeightedTeamStats_FontScale2', tostring(fontScale2))
	spSetConfigString('WeightedTeamStats_FontScale3', tostring(fontScale3))
	spSetConfigString('WeightedTeamStats_SortKey', sortKey or '')
	spSetConfigString('WeightedTeamStats_SortAscending', tostring(sortAscending))
	spSetConfigString(SELECTED_ALLY_TEAM_CONFIG_KEY, EncodeSelectedAllyTeamConfig(selectedAllyTeam))
end

--- Recompute all weighted stats from fresh snapshots.
local function RecomputeStats()
	local allSnapshots = CollectAllTeamSnapshots()

	local prevAllyTeams = cachedAllyTeams
	local prevTeamInfo = cachedTeamInfo

	cachedAllyTeams = {}
	cachedTeamInfo = {}

	local freshTeams = {} -- teamID -> allyID for teams seen in this pass

	for allyID, teamSnapshots in pairs(allSnapshots) do
		local teamIDs = {}
		local allDeltas = {}

		for teamID, snapshots in pairs(teamSnapshots) do
			teamIDs[#teamIDs + 1] = teamID
			freshTeams[teamID] = allyID
			allDeltas[teamID] = StatsEngine.AggregateDeltas(StatsEngine.ComputeDeltas(snapshots), windowAggregation)

			-- Cache team info, preserving the previously known name if the current lookup returns a fallback
			local name, r, g, b = GetTeamPlayerInfo(teamID)
			local prev = prevTeamInfo[teamID]
			if prev and prev.name and (name == 'Unknown' or name == ('Team ' .. teamID)) then
				name = prev.name
			end
			cachedTeamInfo[teamID] = { name = name, r = r, g = g, b = b }

			-- Cache raw totals from last snapshot
			local lastSnap = snapshots[#snapshots]
			cachedRawTotals[teamID] = {}
			for _, key in ipairs(StatsEngine.STAT_KEYS) do
				cachedRawTotals[teamID][key] = lastSnap[key] or 0
			end
		end

		cachedAllyTeams[#cachedAllyTeams + 1] = { allyID = allyID, teamIDs = teamIDs }

		local shares, deflated, perWindowShares, perWindowRaw, perWindowDeflated, efficiency =
			StatsEngine.ComputeWeightedStats(allDeltas, smoothingMode)

		table.mergeInPlace(cachedShares, shares)
		table.mergeInPlace(cachedEfficiency, efficiency)
		table.mergeInPlace(cachedDeflated, deflated)
		table.mergeInPlace(cachedPerWindowShares, perWindowShares)
		table.mergeInPlace(cachedPerWindowRaw, perWindowRaw)
		table.mergeInPlace(cachedPerWindowDeflated, perWindowDeflated)

		-- Extract window frames from first team's deltas
		if #teamIDs > 0 then
			local firstDeltas = allDeltas[teamIDs[1]]
			windowCount = #firstDeltas
			windowFrames = {}
			for w = 1, windowCount do
				windowFrames[w] = firstDeltas[w].frame
			end
		end
	end

	-- Re-add departed teams so their stats remain visible after they leave.
	-- cachedShares/cachedRawTotals etc. are per-teamID tables that persist across
	-- calls, so the data is still there — we just need to keep them in the ally group.
	-- Merge fresh team info (active teams) into prev, so fresh wins and departed fill gaps.
	table.mergeInPlace(prevTeamInfo, cachedTeamInfo)
	cachedTeamInfo = prevTeamInfo

	local allyGroupIndex = {}
	for i, allyInfo in ipairs(cachedAllyTeams) do
		allyGroupIndex[allyInfo.allyID] = i
	end
	for _, prevAllyInfo in ipairs(prevAllyTeams) do
		for _, teamID in ipairs(prevAllyInfo.teamIDs) do
			if not freshTeams[teamID] and cachedShares[teamID] then
				local allyID = prevAllyInfo.allyID
				local groupIdx = allyGroupIndex[allyID]
				if groupIdx then
					local tids = cachedAllyTeams[groupIdx].teamIDs
					tids[#tids + 1] = teamID
				else
					cachedAllyTeams[#cachedAllyTeams + 1] = { allyID = allyID, teamIDs = { teamID } }
					allyGroupIndex[allyID] = #cachedAllyTeams
				end
			end
		end
	end

	-- Compute per-window ratio stats from raw and share data.
	cachedPerWindowDmgPerRes = {}
	cachedPerWindowDmgEff = {}
	for _, allyInfo in ipairs(cachedAllyTeams) do
		for _, teamID in ipairs(allyInfo.teamIDs) do
			local pw = cachedPerWindowShares[teamID]
			local pwRaw = cachedPerWindowRaw[teamID]
			if pw then
				local dmgShares = pw.damageDealt or {}
				local metalShares = pw.metalUsed or {}
				local energyShares = pw.energyUsed or {}
				local dmgPerRes = {}
				for w = 1, #dmgShares do
					local dmg = dmgShares[w] or 0
					local res = ((metalShares[w] or 0) + (energyShares[w] or 0)) / 2
					dmgPerRes[w] = res > 0 and (dmg / res) or 0
				end
				cachedPerWindowDmgPerRes[teamID] = dmgPerRes
			end
			if pwRaw then
				local rawDealt = pwRaw.damageDealt or {}
				local rawRecv = pwRaw.damageReceived or {}
				local dmgEff = {}
				for w = 1, #rawDealt do
					local dealt = rawDealt[w] or 0
					local recv = rawRecv[w] or 0
					dmgEff[w] = (dealt > 0 and recv >= 1) and (dealt / recv) or 0
				end
				cachedPerWindowDmgEff[teamID] = dmgEff
			end
		end
	end
end

--- The table's stat columns; the stat tabs are these plus the graph-only ratio stats.
local STAT_COLUMN_DEFS = {
	{ key = 'unitsKilled', label = 'Kills' },
	{ key = 'damageDealt', label = 'Dmg' },
	{ key = 'metalProduced', label = 'Metal' },
	{ key = 'energyProduced', label = 'Energy' },
	{ key = 'metalExcess', label = 'M Exc' },
	{ key = 'energyExcess', label = 'E Exc' },
	{ key = 'metalSent', label = 'M Sent' },
}

local STAT_TABS = {}
local TABLE_COLUMNS = {}
for _, def in ipairs(STAT_COLUMN_DEFS) do
	STAT_TABS[#STAT_TABS + 1] = def
	TABLE_COLUMNS[#TABLE_COLUMNS + 1] = def
end
STAT_TABS[#STAT_TABS + 1] = { key = 'dmgEff', label = 'DmgEff' }
TABLE_COLUMNS[#TABLE_COLUMNS + 1] = { key = 'totalDmgEff', label = 'DmgEff', fixed = 'effW',
	info = 'Damage dealt / damage received. 100% = broke even, 200% = dealt twice what you received.' }
TABLE_COLUMNS[#TABLE_COLUMNS + 1] = { key = 'totalDmgPerRes', label = 'DmgPerRes', fixed = 'resW',
	info = 'Your damage share vs your resource consumption share. 100% = average, >100% = more damage per resource than the team average.' }

local TABLE_VIEWS = {
	{ mode = 'raw', label = 'Raw' },
	{ mode = 'share', label = 'Share / %' },
	{ mode = 'time_weighted', label = 'Time weighted' },
}

-- The table as shown: ally groups in display order, and the same rows flattened.
local tableGroups = {} -- { { id = allyID, players = { row... } } }
local tableRows = {}

--- Build the table rows from cached results.
local function BuildTableModel()
	local allyTeamsData = {}

	for _, allyInfo in ipairs(cachedAllyTeams) do
		local players = {}
		for _, teamID in ipairs(allyInfo.teamIDs) do
			local info = cachedTeamInfo[teamID]
			if info then
				local displayValues = {}
				for _, col in ipairs(STAT_COLUMN_DEFS) do
					local value
					if viewMode == 'share' then
						local s = cachedShares[teamID] and cachedShares[teamID][col.key] or 0
						if s ~= s or s == math.huge or s == -math.huge then s = 0 end
						value = string_format('%.1f%%', s * 100)
					elseif viewMode == 'time_weighted' then
						local d = cachedDeflated[teamID] and cachedDeflated[teamID][col.key] or 0
						value = FormatSI(d)
					else -- raw
						local r = cachedRawTotals[teamID] and cachedRawTotals[teamID][col.key] or 0
						value = FormatSI(r)
					end
					displayValues[#displayValues + 1] = value
				end

				local idx = cachedShares[teamID] and StatsEngine.ComputeContributionIndex(cachedShares[teamID]) or 0

				-- Damage Efficiency: (damage dealt / damage received) * 100
				-- Hide when either side is zero: 0% means no damage dealt (uninformative),
				-- and dmgRecv < 1 means essentially never hit (ratio would be astronomically large).
				local dmgDealt = cachedRawTotals[teamID] and cachedRawTotals[teamID].damageDealt or 0
				local dmgRecv = cachedRawTotals[teamID] and cachedRawTotals[teamID].damageReceived or 0
				local dmgEffDisplay = (dmgDealt <= 0 or dmgRecv < 1) and '' or string_format('%.0f%%', dmgDealt / dmgRecv * 100)

				-- DmgRes Efficiency: damage share / resource share ratio
				local eff = cachedEfficiency[teamID]
				local effValue = eff and eff.damagePerResource or 0
				if effValue ~= effValue or effValue == math.huge or effValue == -math.huge then effValue = 0 end
				local effDisplay = effValue <= 0 and '' or string_format('%.0f%%', effValue * 100)

				displayValues[#displayValues + 1] = dmgEffDisplay
				displayValues[#displayValues + 1] = effDisplay

				-- Compute sort value based on current sort key and view mode
				local sortValue
				if sortKey then
					if viewMode == 'share' then
						sortValue = cachedShares[teamID] and cachedShares[teamID][sortKey] or 0
					elseif viewMode == 'time_weighted' then
						sortValue = cachedDeflated[teamID] and cachedDeflated[teamID][sortKey] or 0
					else -- raw
						sortValue = cachedRawTotals[teamID] and cachedRawTotals[teamID][sortKey] or 0
					end
					if sortValue ~= sortValue then sortValue = 0 end -- NaN guard
				end

				players[#players + 1] = {
					team_id = teamID,
					name = info.name,
					color = { info.r, info.g, info.b },
					values = displayValues,
					contribution_index = idx,
					sort_value = sortValue,
				}
			end
		end

		-- Sort players
		if sortKey then
			if sortAscending then
				table.sort(players, function(a, b) return a.sort_value < b.sort_value end)
			else
				table.sort(players, function(a, b) return a.sort_value > b.sort_value end)
			end
		else
			table.sort(players, function(a, b) return a.contribution_index > b.contribution_index end)
		end

		allyTeamsData[#allyTeamsData + 1] = {
			id = allyInfo.allyID,
			players = players,
		}
	end

	-- Sort ally team groups by aggregate value
	if groupByAlly and #allyTeamsData > 1 then
		for _, at in ipairs(allyTeamsData) do
			local groupTotal = 0
			local groupIdx = 0
			for _, p in ipairs(at.players) do
				if sortKey then
					groupTotal = groupTotal + (p.sort_value or 0)
				end
				groupIdx = groupIdx + p.contribution_index
			end
			at.group_sort = sortKey and groupTotal or groupIdx
		end
		if sortKey and sortAscending then
			table.sort(allyTeamsData, function(a, b) return a.group_sort < b.group_sort end)
		else
			table.sort(allyTeamsData, function(a, b) return a.group_sort > b.group_sort end)
		end
	end

	-- Flat mode: merge all ally teams into one list
	if not groupByAlly then
		local allPlayers = {}
		for _, at in ipairs(allyTeamsData) do
			for _, p in ipairs(at.players) do
				allPlayers[#allPlayers + 1] = p
			end
		end
		-- Re-sort the merged list
		if sortKey then
			if sortAscending then
				table.sort(allPlayers, function(a, b) return a.sort_value < b.sort_value end)
			else
				table.sort(allPlayers, function(a, b) return a.sort_value > b.sort_value end)
			end
		else
			table.sort(allPlayers, function(a, b) return a.contribution_index > b.contribution_index end)
		end
		allyTeamsData = { { id = -1, players = allPlayers } }
	end

	-- nil = "All" is always valid. Validate specific ally teams against the live game list,
	-- not just cached stats, because spectators can see ally teams before their stats arrive.
	if selectedAllyTeam ~= nil then
		local found = false
		for _, allyInfo in ipairs(cachedAllyTeams) do
			if allyInfo.allyID == selectedAllyTeam then
				found = true
				break
			end
		end
		if not found and HasSelectableAllyTeams() and not IsSelectableAllyTeam(selectedAllyTeam) then
			selectedAllyTeam = nil
		end
	end

	local rows = {}
	for _, group in ipairs(allyTeamsData) do
		for _, p in ipairs(group.players) do
			rows[#rows + 1] = p
		end
	end
	tableGroups = allyTeamsData
	tableRows = rows
end

--- Teams for the graph in drawing order, with the series the active stat draws.
local function GraphTeams()
	local graphTeams = {}
	for _, allyInfo in ipairs(cachedAllyTeams) do
		if not selectedAllyTeam or allyInfo.allyID == selectedAllyTeam then
			for _, teamID in ipairs(allyInfo.teamIDs) do
				local info = cachedTeamInfo[teamID]
				local dataSource
				if activeStat == 'dmgPerRes' then
					dataSource = cachedPerWindowDmgPerRes[teamID]
				elseif activeStat == 'dmgEff' then
					dataSource = cachedPerWindowDmgEff[teamID]
				elseif graphDeflated then
					dataSource = cachedPerWindowDeflated[teamID] and cachedPerWindowDeflated[teamID][activeStat]
				else
					dataSource = cachedPerWindowRaw[teamID] and cachedPerWindowRaw[teamID][activeStat]
				end
				local isRatioStat = activeStat == 'dmgPerRes' or activeStat == 'dmgEff'
				if info and dataSource and #dataSource > 0 then
					graphTeams[#graphTeams + 1] = {
						teamID = teamID,
						r = info.r, g = info.g, b = info.b,
						data = dataSource,
						rawData = isRatioStat and dataSource
							or (cachedPerWindowRaw[teamID] and cachedPerWindowRaw[teamID][activeStat]),
					}
				end
			end
		end
	end

	for _, team in ipairs(graphTeams) do
		local total = 0
		for _, v in ipairs(team.data) do total = total + (v or 0) end
		team.cumulative = total
	end

	-- When grp mode is on, sort teams so each ally team's players are adjacent in the
	-- stack — makes it easy to see which team holds the advantage in normalized mode.
	if groupByAlly and #cachedAllyTeams > 1 and not selectedAllyTeam then
		local allyGroups = {}
		for _, allyInfo in ipairs(cachedAllyTeams) do
			local group = {}
			for _, team in ipairs(graphTeams) do
				for _, tid in ipairs(allyInfo.teamIDs) do
					if team.teamID == tid then group[#group + 1] = team; break end
				end
			end
			if #group > 0 then
				table.sort(group, function(a, b) return a.cumulative > b.cumulative end)
				local groupTotal = 0
				for _, t in ipairs(group) do groupTotal = groupTotal + t.cumulative end
				allyGroups[#allyGroups + 1] = { teams = group, total = groupTotal }
			end
		end
		table.sort(allyGroups, function(a, b) return a.total > b.total end)
		graphTeams = {}
		for _, ag in ipairs(allyGroups) do
			for _, t in ipairs(ag.teams) do graphTeams[#graphTeams + 1] = t end
		end
	else
		if sortKey and sortAscending then
			table.sort(graphTeams, function(a, b) return a.cumulative < b.cumulative end)
		else
			table.sort(graphTeams, function(a, b) return a.cumulative > b.cumulative end)
		end
	end
	return graphTeams
end

--- Rebuild the graph's shape from cached results.
local function BuildGraph()
	graphShape = nil
	graphTeamsInDrawOrder = {}

	if windowCount < 2 then
		return
	end
	local graphTeams = GraphTeams()
	if #graphTeams == 0 then
		return
	end

	local wc = GraphModel.TrimTrailing(graphTeams, math_min(windowCount, #graphTeams[1].data))
	graphWindowCount = wc
	if wc < 2 then
		return
	end
	graphTeamsInDrawOrder = graphTeams

	-- Smooth between windows while they are far enough apart for straight segments to show.
	local steps = math_max(1, math_min(6, math_floor(widgetWidth / (wc - 1) / 3)))
	graphShape = GraphModel.Build(graphTeams, wc, graphMode, graphDeflated, steps, curveSmoothing)
	graphMaxVal = graphShape.maxVal
end

--------------------------------------------------------------------------------
-- Fonts, layout and drawing
--------------------------------------------------------------------------------

local spGetConfigFloat = Spring.GetConfigFloat
local glPushMatrix = gl.PushMatrix
local glPopMatrix = gl.PopMatrix
local glTranslate = gl.Translate

local _, vsy = spGetViewGeometry()
local viewScale = 1

-- Faces: the interface's own (Poppins), a heavier one for names and the title, and the
-- numbers' (Exo 2) in two weights. Numbers 1 and 2 are the font handler's configured fonts.
local FACE_FILES = { ui = 1, strong = 'fonts/Poppins-Medium.otf', num = 'fonts/Exo2-Regular.otf', numStrong = 2 }
local FONT_DESIGN_SIZE = 13 -- the largest text in design pixels; smaller text scales this down
local FONT_HANDLER_BASE_SIZE = 34 -- gui_fonthandler's size for a getFont size of 1, at 1080p
local FONT_OUTLINE = 0.18 -- outline width as a share of the font size
local FONT_OUTLINE_STRENGTH = 1.4
local faces = {}
local ownedFonts = {} -- loaded here when the font handler is missing; deleted on shutdown

local function ViewScale()
	return (vsy / 1440) * spGetConfigFloat('ui_scale', 1)
end

local function LoadFont(file, px)
	if file ~= 1 and file ~= 2 and not VFS.FileExists(file) then
		file = 1
	end
	if WG.fonts and WG.fonts.getFont then
		local handlerScale = (vsy / 1080) * spGetConfigFloat('ui_scale', 1)
		local size = px / (FONT_HANDLER_BASE_SIZE * handlerScale)
		return (WG.fonts.getFont(file, size, size * FONT_OUTLINE, FONT_OUTLINE_STRENGTH))
	end
	local path = (file == 1 and 'fonts/Poppins-Regular.otf') or (file == 2 and 'fonts/Exo2-SemiBold.otf') or file
	local font = gl.LoadFont(path, math_floor(px + 0.5), math_max(1, math_floor(px * FONT_OUTLINE + 0.5)), FONT_OUTLINE_STRENGTH)
	ownedFonts[#ownedFonts + 1] = font
	return font
end

local function LoadFonts()
	for _, font in ipairs(ownedFonts) do
		gl.DeleteFont(font)
	end
	ownedFonts = {}
	local px = FONT_DESIGN_SIZE * viewScale * math_max(fontScale1, fontScale2, fontScale3)
	for face, file in pairs(FACE_FILES) do
		faces[face] = LoadFont(file, px)
	end
	Render.ClearFitCache()
end

local function Measure(face, text, size)
	return faces[face]:GetTextWidth(text) * size
end

local ctx = { theme = Theme, paint = Paint, faces = faces, measure = Measure }

local layout -- Layout.Compute result
local dropdowns = {} -- Controls.Dropdowns result, in step with layout.drops

-- Display lists, each rebuilt only when what it shows changes.
local panelList, overList, graphList, menuList, tipList
local panelStale, overStale, graphStale, menuStale, tipStale = true, true, true, true, true

-- What the cursor is over.
local hoverTarget -- a layout target
local openDrop -- index of the open dropdown
local openMenu -- Layout.Menu result
local menuHover -- menu item under the cursor
local graphHoverIndex -- window under the cursor in the graph
local crossX, crossY = 0, 0
local crossLabel, crossLabelY = '', nil
local crossTime = '' -- game time of the window under the crosshair
local tip -- { title, names, values, colors, width, height }
local drag -- { kind = 'move' | 'resize', ... }

local BLUR_NAME = 'time_weighted_team_stats'
local blurList
local blurShown = false
local blurStale = true

-- Hovering these changes how the panel looks.
local HOVER_DRAWN = { drop = true, toggle = true, close = true, stat = true, view = true, row = true, info = true }

local TOOLTIP_NAME = 'time_weighted_team_stats'
local TOGGLE_TIPS = {
	graphVisible = { [true] = 'Hide graph', [false] = 'Show graph' },
	tableVisible = { [true] = 'Hide table', [false] = 'Show table' },
}
local CLOSE_TIP = 'Hide until the next game'

local function ReplaceList(list, draw, ...)
	if list then
		glDeleteList(list)
	end
	return glCreateList(draw, ...)
end

local function CloseMenu()
	if openDrop then
		panelStale = true
	end
	openDrop, openMenu, menuHover = nil, nil, nil
end

--- @param index number|string A dropdown's index in layout.drops, or 'settings'
local function OpenMenu(index)
	-- The screen's bottom and left edges in panel coordinates.
	local maxBottom, minLeft = vsy - widgetPosY, -widgetPosX
	if index == 'settings' and layout.settings then
		openMenu = Layout.Settings(layout, layout.settings, dropdowns, Theme.size, Measure, maxBottom, minLeft)
	elseif layout.drops[index] then
		openMenu = Layout.Menu(layout, layout.drops[index], dropdowns[index], Theme.size, Measure, maxBottom, minLeft)
	else
		CloseMenu()
		return
	end
	openDrop = index
	menuHover = nil
	menuStale = true
	panelStale = true
end

local function RecomputeLayout()
	local allyIDs = {}
	for i, allyInfo in ipairs(cachedAllyTeams) do
		allyIDs[i] = allyInfo.allyID
	end
	dropdowns = Controls.Dropdowns({
		graphMode = graphMode,
		graphDeflated = graphDeflated,
		groupByAlly = groupByAlly,
		selectedAllyTeam = selectedAllyTeam,
		windowAggregation = windowAggregation,
		curveSmoothing = curveSmoothing,
	}, allyIDs, windowCount * windowAggregation)

	local groupSizes = {}
	for g, group in ipairs(tableGroups) do
		groupSizes[g] = #group.players
	end

	local previousWidth = layout and layout.width
	layout = Layout.Compute({
		width = widgetWidth,
		heightRequest = widgetHeight,
		scale = viewScale,
		fontScales = { header = fontScale1, graph = fontScale2, table = fontScale3 },
		hasData = windowCount > 0,
		graphVisible = graphVisible,
		tableVisible = tableVisible,
		dropdowns = dropdowns,
		tabs = STAT_TABS,
		views = TABLE_VIEWS,
		columns = TABLE_COLUMNS,
		groupSizes = groupSizes,
	}, Theme.size, Measure)
	if layout.width ~= previousWidth then
		graphDirty = true
	end

	hoverTarget = nil
	panelStale, overStale, graphStale, tipStale = true, true, true, true
	blurStale = true
	if openDrop then
		OpenMenu(openDrop)
	end
end

local function PanelView()
	return {
		hasData = windowCount > 0,
		emptyText = frameCounter > 0 and 'Collecting data...' or 'Starting...',
		graphVisible = graphVisible,
		tableVisible = tableVisible,
		activeStat = activeStat,
		sortKey = sortKey,
		sortAscending = sortAscending,
		viewMode = viewMode,
		rows = tableRows,
	}
end

local function GraphInfo()
	local colors = {}
	for i, team in ipairs(graphTeamsInDrawOrder) do
		colors[i] = { team.r, team.g, team.b, 1 }
	end
	local yLabels = {}
	for i = 1, 4 do
		yLabels[i] = graphMode == 'normalized' and ((i * 25) .. '%') or FormatSI(graphMaxVal * (i / 4))
	end
	return { colors = colors, overlay = graphMode == 'overlay', yLabels = yLabels }
end

--- The values in the graph's window `wIdx`, listed top to bottom as the bands are stacked.
local function BuildTip(wIdx)
	local names, values, colors = {}, {}, {}
	for i = #graphTeamsInDrawOrder, 1, -1 do
		local team = graphTeamsInDrawOrder[i]
		local info = cachedTeamInfo[team.teamID]
		local value = team.data and team.data[wIdx]
		if info and value ~= nil then
			names[#names + 1] = info.name
			values[#values + 1] = FormatSI(value)
			colors[#colors + 1] = { info.r, info.g, info.b, 1 }
		end
	end
	if #names == 0 then
		return nil
	end
	local result = { names = names, values = values, colors = colors }
	result.width, result.height = Render.TooltipSize(ctx, layout, result)
	return result
end

local function UpdateHover()
	if ShouldHidePanel() or not layout or drag then
		if hoverTarget or openDrop then
			hoverTarget = nil
			panelStale = true
		end
		CloseMenu()
		graphHoverIndex = nil
		return
	end

	local mx, my = spGetMouseState()
	local x, y = mx - widgetPosX, (vsy - my) - widgetPosY
	local target = Layout.Hit(layout, x, y)

	if target and target.kind == 'drop' then
		if target.index ~= openDrop then
			OpenMenu(target.index)
		end
	elseif openMenu and not Layout.MenuHolds(openMenu, x, y) then
		CloseMenu()
	end

	if openMenu then
		local item = Layout.MenuItem(openMenu, x, y)
		if item ~= menuHover then
			menuHover = item
			menuStale = true
		end
		if target ~= openMenu.drop and Layout.MenuHolds(openMenu, x, y) then
			target = nil -- the menu and the gap above it cover what is under them
		end
	end

	if target ~= hoverTarget then
		if (hoverTarget and HOVER_DRAWN[hoverTarget.kind]) or (target and HOVER_DRAWN[target.kind]) then
			panelStale = true
		end
		hoverTarget = target
	end

	if target and target.kind == 'graph' and graphShape then
		crossX, crossY = x, y
		local g = layout.graph
		local relX = (x - g.x1) / (g.x2 - g.x1)
		local wIdx = math_max(1, math_min(graphWindowCount, math_floor(relX * (graphWindowCount - 1) + 0.5) + 1))
		if wIdx ~= graphHoverIndex then
			graphHoverIndex = wIdx
			tipStale = true
		end
	else
		graphHoverIndex = nil
	end
end

local function DrawBlurShape(x, top, width, height, radius)
	glPushMatrix()
	glTranslate(x, top, 0)
	Paint.RoundRect(0, 0, width, height, radius, Theme.color.title)
	glPopMatrix()
end

--- Keep the guishader's blur behind the panel, and only while it shows.
local function UpdateBlur()
	local guishader = WG.guishader
	if not guishader then
		return
	end
	if ShouldHidePanel() or not layout then
		if blurShown then
			guishader.RemoveDlist(BLUR_NAME)
			blurShown = false
		end
		return
	end
	if blurStale or not blurShown then
		local previous = blurList
		blurList = glCreateList(DrawBlurShape, widgetPosX, vsy - widgetPosY, layout.width, layout.height, Theme.size.corner * layout.s)
		guishader.InsertDlist(blurList, BLUR_NAME, false, widget)
		if previous then
			glDeleteList(previous)
		end
		blurShown = true
		blurStale = false
	end
end

local function DrawGraphHover()
	local g = layout.graph
	local gs = layout.gs
	if crossLabelY ~= crossY then
		local relY = 1 - (crossY - g.y1) / (g.y2 - g.y1)
		crossLabel = graphMode == 'normalized' and string_format('%.0f%%', relY * 100)
			or (graphMaxVal > 0 and FormatSI(relY * graphMaxVal) or '0')
		crossLabelY = crossY
	end
	if tipStale then
		local seconds = (windowFrames[graphHoverIndex] or 0) / 30
		crossTime = string_format('%d:%02d', math_floor(seconds / 60), math_floor(seconds % 60))
		tip = BuildTip(graphHoverIndex)
		tipList = tip and ReplaceList(tipList, Render.Tooltip, ctx, layout, tip, tip.width, tip.height) or tipList
		tipStale = false
	end
	local offset = Theme.size.tipOffset * gs
	local tx = crossX + offset
	if tip and tx + tip.width > g.x2 then
		tx = crossX - tip.width - offset
	end
	Render.Crosshair(ctx, layout, crossX, crossY, crossLabel, crossTime, tx > crossX)

	if not tip then
		return
	end
	glPushMatrix()
	glTranslate(math_floor(tx), -math_floor(g.y1 + Theme.size.tipTop * gs), 0)
	glCallList(tipList)
	glPopMatrix()
end

local function ShowHoverTooltip()
	if not WG.tooltip then
		return
	end
	-- Settings chips show only short labels, so their hint comes as a tooltip.
	if menuHover and openMenu.rows and menuHover.option.hint then
		WG.tooltip.ShowTooltip(TOOLTIP_NAME, menuHover.option.hint, nil, nil, menuHover.option.label)
		return
	end
	if not hoverTarget then
		return
	end
	local kind = hoverTarget.kind
	if kind == 'info' then
		WG.tooltip.ShowTooltip(TOOLTIP_NAME, hoverTarget.info, nil, nil, hoverTarget.title)
	elseif kind == 'toggle' then
		local visible = hoverTarget.id == 'graphVisible' and graphVisible or tableVisible
		WG.tooltip.ShowTooltip(TOOLTIP_NAME, TOGGLE_TIPS[hoverTarget.id][visible])
	elseif kind == 'close' then
		WG.tooltip.ShowTooltip(TOOLTIP_NAME, CLOSE_TIP)
	end
end

--------------------------------------------------------------------------------
-- Actions
--------------------------------------------------------------------------------

local function ApplyOption(id, value)
	if id == 'graphMode' then
		graphMode = value
	elseif id == 'graphDeflated' then
		graphDeflated = value
	elseif id == 'groupByAlly' then
		groupByAlly = value
		dataDirty = true
	elseif id == 'selectedAllyTeam' then
		selectedAllyTeam = value or nil -- `false` is the "all teams" option
		dataDirty = true
	elseif id == 'windowAggregation' then
		windowAggregation = value
		RecomputeStats()
		dataDirty = true
	elseif id == 'curveSmoothing' then
		curveSmoothing = value
	end
	graphDirty = true
	layoutDirty = true
	SaveUIState()
end

local function Toggle(id)
	if id == 'graphVisible' then
		graphVisible = not graphVisible
	else
		tableVisible = not tableVisible
	end
	layoutDirty = true
	SaveUIState()
end

local function SetActiveStat(key)
	activeStat, sortKey, sortAscending = Controls.SelectStat(activeStat, sortKey, sortAscending, key)
	dataDirty = true
	graphDirty = true
	SaveUIState()
end

local function SetViewMode(mode)
	viewMode = mode
	dataDirty = true
	SaveUIState()
end

local function ClampFontScale(value)
	return math_max(0.5, math_min(2.0, value))
end

--------------------------------------------------------------------------------
-- Widget callbacks
--------------------------------------------------------------------------------

function widget:Initialize()
	gaiaTeamID = spGetGaiaTeamID()
	vsy = select(2, spGetViewGeometry())
	viewScale = ViewScale()

	LoadPosition()
	LoadSize()
	ApplyLayoutDefaultsAndRecovery()
	LoadUIState()

	-- Load data at once instead of waiting for the first STATS_UPDATE_FREQUENCY
	RecomputeStats()
	dataDirty = true
	graphDirty = true
	layoutDirty = true
	fontsDirty = true
end

function widget:ViewResize(_, newY)
	vsy = newY
	viewScale = ViewScale()
	ApplyLayoutDefaultsAndRecovery()
	fontsDirty = true
	layoutDirty = true
end

-- Dirty flags are processed here so the panel responds when paused or post-game (no GameFrame calls).
function widget:Update()
	if fontsDirty then
		LoadFonts()
		fontsDirty = false
		layoutDirty = true
	end
	if dataDirty then
		BuildTableModel()
		dataDirty = false
		layoutDirty = true
	end
	if layoutDirty then
		RecomputeLayout()
		layoutDirty = false
	end
	if graphDirty then
		BuildGraph()
		graphDirty = false
		graphStale, tipStale = true, true
	end
	UpdateHover()
	UpdateBlur()
end

function widget:PlayerChanged(playerID)
	dataDirty = true
end

function widget:GameFrame()
	frameCounter = frameCounter + 1
	if frameCounter == 1 then
		panelStale = true -- 'Starting...' becomes 'Collecting data...'
	end

	if frameCounter % STATS_UPDATE_FREQUENCY == 0 then
		if HasNewSnapshots() then
			RecomputeStats()
			dataDirty = true
			graphDirty = true
		end
	end
end

function widget:DrawScreen()
	if ShouldHidePanel() or not layout then
		return
	end

	if panelStale or not panelList then
		panelList = ReplaceList(panelList, Render.Panel, ctx, layout, PanelView(), hoverTarget, openDrop, TABLE_COLUMNS)
		panelStale = false
	end
	if overStale or not overList then
		overList = ReplaceList(overList, Render.Over, ctx, layout)
		overStale = false
	end
	if layout.graph and (graphStale or not graphList) then
		graphList = ReplaceList(graphList, Render.Graph, ctx, layout, graphShape, GraphInfo())
		graphStale = false
	end
	if openMenu and (menuStale or not menuList) then
		menuList = ReplaceList(menuList, Render.Menu, ctx, layout, openMenu, menuHover)
		menuStale = false
	end

	glPushMatrix()
	glTranslate(widgetPosX, vsy - widgetPosY, 0)
	glCallList(panelList)
	if layout.graph then
		glCallList(graphList)
	end
	glCallList(overList)
	if layout.graph and graphHoverIndex then
		DrawGraphHover()
	end
	if openMenu then
		glCallList(menuList)
	end
	glPopMatrix()

	if hoverTarget or openMenu then
		Spring.SetMouseCursor('cursornormal')
		ShowHoverTooltip()
	end
end

function widget:RecvLuaMsg(message)
	if message:sub(1, #LOBBY_OVERLAY_MESSAGE_PREFIX) ~= LOBBY_OVERLAY_MESSAGE_PREFIX then
		return
	end

	lobbyOverlayActive = message:sub(#LOBBY_OVERLAY_MESSAGE_PREFIX + 1, #LOBBY_OVERLAY_MESSAGE_PREFIX + 1) == '1'
end

function widget:Shutdown()
	for _, list in pairs({ panelList, overList, graphList, menuList, tipList }) do
		glDeleteList(list)
	end
	panelList, overList, graphList, menuList, tipList = nil, nil, nil, nil, nil

	if WG.guishader and blurShown then
		WG.guishader.RemoveDlist(BLUR_NAME)
	end
	if blurList then
		glDeleteList(blurList)
		blurList = nil
	end

	for _, font in ipairs(ownedFonts) do
		gl.DeleteFont(font)
	end
	ownedFonts = {}
end

--------------------------------------------------------------------------------
-- Mouse
--------------------------------------------------------------------------------

local function PanelPoint(mx, my)
	return mx - widgetPosX, (vsy - my) - widgetPosY
end

function widget:IsAbove(mx, my)
	if ShouldHidePanel() or not layout then
		return false
	end
	local x, y = PanelPoint(mx, my)
	return Layout.Hit(layout, x, y) ~= nil or (openMenu ~= nil and Layout.MenuHolds(openMenu, x, y))
end

function widget:MousePress(mx, my, button)
	if ShouldHidePanel() or not layout then
		return false
	end
	local x, y = PanelPoint(mx, my)

	if openMenu then
		local item = Layout.MenuItem(openMenu, x, y)
		if item then
			if button == 1 then
				ApplyOption(item.dropdownId, item.option.value)
			end
			return true
		end
		if Layout.MenuHolds(openMenu, x, y) then
			return true
		end
	end

	local target = Layout.Hit(layout, x, y)
	if not target then
		return false
	end
	if button ~= 1 then
		return true -- clicks on the panel never reach the world behind it
	end

	local kind = target.kind
	if kind == 'grip' then
		drag = { kind = 'resize', x = mx, y = my, width = widgetWidth, height = layout.height }
	elseif kind == 'move' then
		drag = { kind = 'move', x = x, y = y }
	elseif kind == 'toggle' then
		Toggle(target.id)
	elseif kind == 'close' then
		closedByUser = true
	elseif kind == 'stat' then
		SetActiveStat(target.key)
	elseif kind == 'view' then
		SetViewMode(target.mode)
	end
	return true
end

function widget:MouseMove(mx, my)
	if not drag then
		return
	end
	if drag.kind == 'move' then
		widgetPosX = math_floor(mx - drag.x)
		widgetPosY = math_floor((vsy - my) - drag.y)
		blurStale = true
		return
	end
	widgetWidth = math_max(MIN_WIDGET_WIDTH, math_floor(drag.width + mx - drag.x))
	-- Only the graph stretches, so the height follows the drag only while the graph shows.
	if graphVisible then
		widgetHeight = math_max(MIN_WIDGET_HEIGHT, math_floor(drag.height + drag.y - my))
	end
	layoutDirty = true
end

function widget:MouseRelease()
	if not drag then
		return false
	end
	drag = nil
	loadedPositionFromConfig = true
	loadedSizeFromConfig = true
	SavePosition()
	SaveSize()
	return true
end

function widget:MouseWheel(up)
	local _, ctrl = Spring.GetModKeyState()
	if not ctrl then return false end
	local mx, my = spGetMouseState()
	if not widget:IsAbove(mx, my) then return false end
	local x, y = PanelPoint(mx, my)

	local delta = up and 0.1 or -0.1
	if layout.views and y >= layout.views.y1 then
		fontScale3 = ClampFontScale(fontScale3 + delta)
	elseif layout.graph and Layout.inside(layout.graph, x, y) then
		fontScale2 = ClampFontScale(fontScale2 + delta)
	else
		fontScale1 = ClampFontScale(fontScale1 + delta)
	end

	fontsDirty = true
	SaveUIState()
	return true
end
