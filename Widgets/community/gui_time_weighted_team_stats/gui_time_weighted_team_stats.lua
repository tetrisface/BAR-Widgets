local widget = widget ---@type Widget
local WIDGET_NAME = 'Time Weighted Team Stats'
local STATS_PERIOD_FRAMES = 450 -- the engine's TeamStatistics::statsPeriod (15 s): one snapshot each
local LIVE_UPDATE_FRAMES = 30 -- the engine's TEAM_SLOWUPDATE_RATE: its running totals change this often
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


local glCreateList = gl.CreateList
local glCallList = gl.CallList
local glDeleteList = gl.DeleteList

local math_max = math.max
local math_min = math.min
local math_floor = math.floor
local string_format = string.format

--------------------------------------------------------------------------------
-- Modules (Layer A, the stats engine, is stats_engine.lua)
--------------------------------------------------------------------------------

local INCLUDE = 'LuaUI/Widgets/gui_time_weighted_team_stats/include/'
local StatsEngine = VFS.Include(INCLUDE .. 'stats_engine.lua')
local Live = VFS.Include(INCLUDE .. 'live.lua')
local Theme = VFS.Include(INCLUDE .. 'theme.lua')
local Controls = VFS.Include(INCLUDE .. 'controls.lua')
local Layout = VFS.Include(INCLUDE .. 'layout.lua')
local GraphModel = VFS.Include(INCLUDE .. 'graph_model.lua')
local Paint = VFS.Include(INCLUDE .. 'paint.lua')
local Render = VFS.Include(INCLUDE .. 'render.lua')

--------------------------------------------------------------------------------
-- Layer B: Data Collection (Spring API)
--------------------------------------------------------------------------------

local gaiaTeamID
-- Each team's frozen snapshots and their deltas, each fetched and computed once: a new snapshot only
-- fetches what froze since. The engine's last history entry is its running record, which the live
-- update reads instead.
local teamHistory = {} -- [teamID] = { snapshots = table[], deltas = table[] }

local function GetGaiaAllyTeamID()
	if not gaiaTeamID then
		return nil
	end
	return select(6, spGetTeamInfo(gaiaTeamID, false))
end

--- An ally team in the game whose stats are readable: a spectator's Player View reads only the
--- viewed ally team's, as players read only their own, until the game is over.
local function IsSelectableAllyTeam(allyID)
	if allyID == nil then
		return true
	end
	if allyID == GetGaiaAllyTeamID() then
		return false
	end
	local teams = spGetTeamList(allyID)
	return teams ~= nil and teams[1] ~= nil and spGetTeamStatsHistory(teams[1]) ~= nil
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

--- A team's history, after fetching the snapshots frozen since the last call and their deltas.
--- @return table|nil history { snapshots, deltas }, nil while the team has no frozen snapshot
local function FetchHistory(teamID)
	local count = spGetTeamStatsHistory(teamID)
	if not count or count < 2 then
		return nil
	end
	local history = teamHistory[teamID]
	if not history then
		history = { snapshots = {}, deltas = {} }
		teamHistory[teamID] = history
	end
	local snapshots, deltas = history.snapshots, history.deltas
	local have = #snapshots
	if count - 1 > have then
		local fresh = spGetTeamStatsHistory(teamID, have + 1, count - 1)
		if fresh then
			for _, snapshot in ipairs(fresh) do
				snapshots[#snapshots + 1] = snapshot
			end
			for i = math_max(2, have + 1), #snapshots do
				deltas[i - 1] = StatsEngine.ComputeDelta(snapshots[i - 1], snapshots[i])
			end
		end
	end
	return history
end

--- Every team's history, grouped by ally team, fetching only what is new.
--- @return table<number, table<number, table>> allyHistories Map of allyTeamID -> { teamID -> history }
local function CollectTeamHistories()
	local result = {}
	local gaiaAllyID = GetGaiaAllyTeamID()

	for _, allyID in ipairs(spGetAllyTeamList()) do
		if allyID ~= gaiaAllyID then
			local teams = spGetTeamList(allyID)
			if teams then
				local allyHistories = {}
				local hasData = false
				for _, teamID in ipairs(teams) do
					local history = FetchHistory(teamID)
					if history then
						allyHistories[teamID] = history
						hasData = true
					end
				end
				if hasData then
					result[allyID] = allyHistories
				end
			end
		end
	end
	return result
end

--- Check if new snapshot data is available.
--- @return boolean hasNew True if any team has snapshots frozen since the last fetch
local function HasNewSnapshots()
	local gaiaAllyID = GetGaiaAllyTeamID()

	for _, allyID in ipairs(spGetAllyTeamList()) do
		if allyID ~= gaiaAllyID then
			local teams = spGetTeamList(allyID)
			if teams then
				for _, teamID in ipairs(teams) do
					local count = spGetTeamStatsHistory(teamID)
					local history = teamHistory[teamID]
					if count and count - 1 > (history and #history.snapshots or 0) then
						return true
					end
				end
			end
		end
	end
	return false
end

--- The engine's running totals for a team, the record its next snapshot freezes, written into
--- `out`. Number-only calls, so reading allocates nothing. Units produced are not among them.
--- @return boolean readable False where the stats history is not readable either
local function ReadLiveTotals(teamID, out)
	local mUsed, mProduced, mExcess, mReceived, mSent = Spring.GetTeamResourceStats(teamID, 'm')
	if not mUsed then
		return false
	end
	local eUsed, eProduced, eExcess, eReceived, eSent = Spring.GetTeamResourceStats(teamID, 'e')
	out.metalUsed, out.metalProduced, out.metalExcess, out.metalReceived, out.metalSent = mUsed, mProduced, mExcess, mReceived, mSent
	out.energyUsed, out.energyProduced, out.energyExcess, out.energyReceived, out.energySent = eUsed, eProduced, eExcess, eReceived, eSent
	out.damageDealt, out.damageReceived = Spring.GetTeamDamageStats(teamID)
	out.unitsKilled, out.unitsDied = Spring.GetTeamUnitStats(teamID)
	return true
end

--- The ally team the graph shows unless one was picked (see Controls.DefaultAllyTeam). Gadget-run
--- AI teams are the ones with a Lua AI.
local function DefaultAllyTeam()
	local gaiaAllyID = GetGaiaAllyTeamID()
	local allyTeams = {}
	for _, allyID in ipairs(spGetAllyTeamList()) do
		if allyID ~= gaiaAllyID then
			local teams = spGetTeamList(allyID) or {}
			local gadgetAI = #teams > 0
			for _, teamID in ipairs(teams) do
				local luaAI = Spring.GetTeamLuaAI(teamID)
				gadgetAI = gadgetAI and luaAI ~= nil and luaAI ~= ''
			end
			allyTeams[#allyTeams + 1] = { allyID = allyID, gadgetAI = gadgetAI }
		end
	end
	return Controls.DefaultAllyTeam(allyTeams)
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

-- Widget state
local frameCounter = 0
local dataDirty = false
local graphDirty = false
local liveDirty = false -- a live update changed the rows' values and moved the graph's live point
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
-- The graph's values as running totals instead of per window. `headroom` is the space above them
-- in the graph, for the live updates until the next snapshot to rise into without a full rebuild.
-- A table, as this chunk is close to Lua's limit of 200 locals.
local running = { on = false, headroom = 1.05 }
local smoothingMode = 'laplace' -- always laplace
local sortKey = 'metalProduced' -- nil = sort by contribution index, or a stat key string
local sortAscending = false
local groupByAlly = true
local selectedAllyTeam = nil -- nil = all ally teams shown, or a specific allyTeamID
local preferredAllyTeam = nil -- the user's own pick, the one saved; nil = all or none yet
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

local function ShouldHidePanel()
	return closedByUser or spIsGUIHidden() or lobbyOverlayActive
end

-- Cached computation results
local cache = {
	shares = {},
	deflated = {},
	perWindowShares = {},
	perWindowRaw = {},
	perWindowDeflated = {},
	rawTotals = {}, -- [teamID][statKey] = cumulative raw total
	efficiency = {}, -- [teamID] = { damagePerResource, damagePerMetal, damagePerEnergy }
	perWindowDmgPerRes = {}, -- [teamID][w] = damageShare / resourceShare per window
	perWindowDmgEff = {}, -- [teamID][w] = damageDealt / damageReceived per window
	allyTeams = {}, -- { { allyID=N, teamIDs={...} }, ... }
	teamInfo = {}, -- [teamID] = { name=str, r=N, g=N, b=N }
}
local windowCount = 0 -- complete windows; the per-window series hold the live point after them
local windowFrames = {} -- frame numbers for X-axis
local snapshotDeltaCount = 0 -- engine snapshot intervals before aggregation

-- The window in progress (see live.lua): the engine's running totals added between snapshots.
-- `window` is { startIndex, startFrame, length } once there are stats.
local inProgress = {
	fraction = 1, -- how far the window is, 0..1
	groups = {}, -- Live.Freeze result per ally group with stats
	snapshots = {}, -- [teamID] = cumulative snapshots, without the running record
	totals = {}, partial = {}, trailing = {}, -- [teamID][statKey], reused each update
	trailingStart = {}, -- [statKey], reused each update
}

-- Graph shape
local graphShape -- GraphModel.Build result, nil while there is too little to draw
local graphTail -- the shape from the first gap the live point bends, rebuilt on each live update
local graphMaxVal = 0 -- Y-axis max of the current shape, for the axis and crosshair labels
local graphWindowCount = 0 -- knots drawn: the complete windows and the live point
local graphTeamsInDrawOrder = {} -- bottom-to-top for stacked graphs; first-to-last for overlay graphs
local graphAllyGroups = {} -- { first, last } bands of each ally team, bottom to top, while allies are kept together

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
	if value == nil or value == '' or value == SELECTED_ALLY_TEAM_ALL then
		return nil
	end
	return tonumber(value)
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
	graphMode = spGetConfigString('WeightedTeamStats_GraphMode', 'normalized')
	-- Earlier versions stacked ratio stats, so a saved pair can be one the panel no longer offers.
	activeStat = Controls.StatForMode(spGetConfigString('WeightedTeamStats_ActiveStat', 'metalProduced'), graphMode)
	graphDeflated = spGetConfigString('WeightedTeamStats_GraphDeflated', 'true') == 'true'
	running.on = spGetConfigString('WeightedTeamStats_GraphCumulative', 'false') == 'true'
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
	preferredAllyTeam = DecodeSelectedAllyTeamConfig(spGetConfigString(SELECTED_ALLY_TEAM_CONFIG_KEY, SELECTED_ALLY_TEAM_ALL))
	-- The game's default stands in for "all" without being saved over it, so the next game still
	-- starts from the user's own pick.
	selectedAllyTeam = preferredAllyTeam or DefaultAllyTeam()
end

local function SaveUIState()
	spSetConfigString('WeightedTeamStats_ViewMode', viewMode)
	spSetConfigString('WeightedTeamStats_ActiveStat', activeStat)
	spSetConfigString('WeightedTeamStats_GraphMode', graphMode)
	spSetConfigString('WeightedTeamStats_GraphDeflated', tostring(graphDeflated))
	spSetConfigString('WeightedTeamStats_GraphCumulative', tostring(running.on))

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
	spSetConfigString(SELECTED_ALLY_TEAM_CONFIG_KEY, EncodeSelectedAllyTeamConfig(preferredAllyTeam))
end

--- The graph-only ratio stats of window `w`: damage share over resource share, and damage dealt
--- over damage received.
local function PerWindowRatios(teamID, w)
	local shares, raw = cache.perWindowShares[teamID], cache.perWindowRaw[teamID]
	local res = ((shares.metalUsed[w] or 0) + (shares.energyUsed[w] or 0)) / 2
	cache.perWindowDmgPerRes[teamID][w] = res > 0 and ((shares.damageDealt[w] or 0) / res) or 0
	cache.perWindowDmgEff[teamID][w] = StatsEngine.DamageEfficiency(raw.damageDealt[w] or 0, raw.damageReceived[w] or 0)
end

--- Add the window in progress from the engine's running totals: to the table's totals as the
--- elapsed share of a window, and to the graph as its live point, the last full window length up
--- to now. Writes into the caches in place, so it allocates nothing.
local function LiveTick()
	if not inProgress.window then
		return
	end
	local frame = Spring.GetGameFrame()
	local fraction = math_max(0, math_min(1, (frame - inProgress.window.startFrame) / inProgress.window.length))
	local keys = StatsEngine.STAT_KEYS
	for teamID, snapshots in pairs(inProgress.snapshots) do
		local live, last = inProgress.totals[teamID], snapshots[#snapshots]
		live.unitsProduced = last.unitsProduced or 0
		if not ReadLiveTotals(teamID, live) then
			for _, key in ipairs(keys) do
				live[key] = last[key] or 0
			end
		end
		local start = snapshots[inProgress.window.startIndex]
		Live.CumulativeAt(snapshots, frame - inProgress.window.length, keys, inProgress.trailingStart)
		local partial, trailing, raw = inProgress.partial[teamID], inProgress.trailing[teamID], cache.rawTotals[teamID]
		for _, key in ipairs(keys) do
			local value = live[key]
			partial[key] = math_max(value - (start[key] or 0), 0)
			trailing[key] = math_max(value - inProgress.trailingStart[key], 0)
			raw[key] = value
		end
	end
	-- Before the first complete window the graph starts at the window's start, level with the live
	-- point: two knots, so it draws from the first update.
	local first = windowCount + 1
	local at = math_max(first, 2)
	for _, group in ipairs(inProgress.groups) do
		Live.Totals(group, inProgress.partial, fraction, cache.shares, cache.deflated)
		for w = first, at do
			Live.Point(group, inProgress.trailing, w, cache.perWindowRaw, cache.perWindowShares, cache.perWindowDeflated)
		end
		for _, teamID in ipairs(group.teamIDs) do
			StatsEngine.Efficiency(cache.shares[teamID], group.n, cache.efficiency[teamID])
			for w = first, at do
				PerWindowRatios(teamID, w)
			end
		end
	end
	windowFrames[first] = inProgress.window.startFrame
	windowFrames[at] = frame
	inProgress.fraction = fraction
end

--- Recompute all weighted stats from fresh snapshots, over the complete windows; the window in
--- progress is added live.
local function RecomputeStats()
	local allHistories = CollectTeamHistories()

	local prevTeamInfo = cache.teamInfo

	cache.allyTeams = {}
	cache.teamInfo = {}
	inProgress.snapshots = {}
	inProgress.groups = {}
	inProgress.window = nil

	for allyID, teamHistories in pairs(allHistories) do
		local teamIDs = {}
		local allDeltas = {}

		for teamID, history in pairs(teamHistories) do
			teamIDs[#teamIDs + 1] = teamID

			local snapshots, deltas = history.snapshots, history.deltas
			inProgress.snapshots[teamID] = snapshots
			local size = Controls.Aggregation(#deltas, windowAggregation)
			-- Complete windows only. At 1x they are the cached deltas themselves, all complete.
			local complete = math_floor(#deltas / size)
			local windows = StatsEngine.AggregateDeltas(deltas, size)
			for w = #windows, complete + 1, -1 do
				windows[w] = nil
			end
			allDeltas[teamID] = windows
			snapshotDeltaCount = #deltas
			local startIndex = complete * size + 1
			inProgress.window = inProgress.window or {
				startIndex = startIndex,
				startFrame = snapshots[startIndex].frame,
				length = size * STATS_PERIOD_FRAMES,
			}

			-- Cache team info, preserving the previously known name if the current lookup returns a fallback
			local name, r, g, b = GetTeamPlayerInfo(teamID)
			local prev = prevTeamInfo[teamID]
			if prev and prev.name and (name == 'Unknown' or name == ('Team ' .. teamID)) then
				name = prev.name
			end
			cache.teamInfo[teamID] = { name = name, r = r, g = g, b = b }

			-- Raw totals start at the last snapshot; the live update keeps them current.
			local lastSnap = snapshots[#snapshots]
			cache.rawTotals[teamID] = {}
			for _, key in ipairs(StatsEngine.STAT_KEYS) do
				cache.rawTotals[teamID][key] = lastSnap[key] or 0
			end
			inProgress.totals[teamID] = inProgress.totals[teamID] or {}
			inProgress.partial[teamID] = inProgress.partial[teamID] or {}
			inProgress.trailing[teamID] = inProgress.trailing[teamID] or {}
		end

		cache.allyTeams[#cache.allyTeams + 1] = { allyID = allyID, teamIDs = teamIDs }

		local shares, deflated, perWindowShares, perWindowRaw, perWindowDeflated, efficiency =
			StatsEngine.ComputeWeightedStats(allDeltas, smoothingMode)

		table.mergeInPlace(cache.shares, shares)
		table.mergeInPlace(cache.efficiency, efficiency)
		table.mergeInPlace(cache.deflated, deflated)
		-- Replaced, not merged: after a step up to a larger window size the series are shorter, and a
		-- merge would keep the old ones' tail.
		for teamID in pairs(perWindowRaw) do
			cache.perWindowShares[teamID], cache.perWindowRaw[teamID], cache.perWindowDeflated[teamID] =
				perWindowShares[teamID], perWindowRaw[teamID], perWindowDeflated[teamID]
		end

		-- Extract window frames from first team's deltas
		if #teamIDs > 0 then
			local firstDeltas = allDeltas[teamIDs[1]]
			windowCount = #firstDeltas
			windowFrames = {}
			for w = 1, windowCount do
				windowFrames[w] = firstDeltas[w].frame
			end
			inProgress.groups[#inProgress.groups + 1] = Live.Freeze(perWindowRaw, perWindowShares, teamIDs, StatsEngine.STAT_KEYS, windowCount)
		end
	end

	-- Only teams whose stats are readable are shown: a frozen team beside live ones would skew
	-- every share. Their names are kept, so a name lookup that falls back can reuse them.
	table.mergeInPlace(prevTeamInfo, cache.teamInfo)
	cache.teamInfo = prevTeamInfo

	-- Compute per-window ratio stats from raw and share data.
	cache.perWindowDmgPerRes = {}
	cache.perWindowDmgEff = {}
	for _, allyInfo in ipairs(cache.allyTeams) do
		for _, teamID in ipairs(allyInfo.teamIDs) do
			local pw, pwRaw = cache.perWindowShares[teamID], cache.perWindowRaw[teamID]
			if pw and pwRaw then
				cache.perWindowDmgPerRes[teamID], cache.perWindowDmgEff[teamID] = {}, {}
				for w = 1, #pw.damageDealt do
					PerWindowRatios(teamID, w)
				end
			end
		end
	end

	LiveTick()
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

	for _, allyInfo in ipairs(cache.allyTeams) do
		local players = {}
		for _, teamID in ipairs(allyInfo.teamIDs) do
			local info = cache.teamInfo[teamID]
			if info then
				local displayValues = {}
				for _, col in ipairs(STAT_COLUMN_DEFS) do
					local value
					if viewMode == 'share' then
						local s = cache.shares[teamID] and cache.shares[teamID][col.key] or 0
						if s ~= s or s == math.huge or s == -math.huge then s = 0 end
						value = string_format('%.1f%%', s * 100)
					elseif viewMode == 'time_weighted' then
						local d = cache.deflated[teamID] and cache.deflated[teamID][col.key] or 0
						value = FormatSI(d)
					else -- raw
						local r = cache.rawTotals[teamID] and cache.rawTotals[teamID][col.key] or 0
						value = FormatSI(r)
					end
					displayValues[#displayValues + 1] = value
				end

				local idx = cache.shares[teamID] and StatsEngine.ComputeContributionIndex(cache.shares[teamID]) or 0

				-- Damage Efficiency: (damage dealt / damage received) * 100
				-- Hide when either side is zero: 0% means no damage dealt (uninformative),
				-- and dmgRecv < 1 means essentially never hit (ratio would be astronomically large).
				local dmgDealt = cache.rawTotals[teamID] and cache.rawTotals[teamID].damageDealt or 0
				local dmgRecv = cache.rawTotals[teamID] and cache.rawTotals[teamID].damageReceived or 0
				local dmgEffDisplay = (dmgDealt <= 0 or dmgRecv < 1) and '' or string_format('%.0f%%', dmgDealt / dmgRecv * 100)

				-- DmgRes Efficiency: damage share / resource share ratio
				local eff = cache.efficiency[teamID]
				local effValue = eff and eff.damagePerResource or 0
				if effValue ~= effValue or effValue == math.huge or effValue == -math.huge then effValue = 0 end
				local effDisplay = effValue <= 0 and '' or string_format('%.0f%%', effValue * 100)

				displayValues[#displayValues + 1] = dmgEffDisplay
				displayValues[#displayValues + 1] = effDisplay

				-- Compute sort value based on current sort key and view mode
				local sortValue
				if sortKey then
					if viewMode == 'share' then
						sortValue = cache.shares[teamID] and cache.shares[teamID][sortKey] or 0
					elseif viewMode == 'time_weighted' then
						sortValue = cache.deflated[teamID] and cache.deflated[teamID][sortKey] or 0
					else -- raw
						sortValue = cache.rawTotals[teamID] and cache.rawTotals[teamID][sortKey] or 0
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

	-- nil = "All" is always valid. Validate specific ally teams against the game's readable ones,
	-- not just cached stats, because spectators can see ally teams before their stats arrive.
	if selectedAllyTeam ~= nil then
		local found = false
		for _, allyInfo in ipairs(cache.allyTeams) do
			if allyInfo.allyID == selectedAllyTeam then
				found = true
				break
			end
		end
		if not found and HasSelectableAllyTeams() and not IsSelectableAllyTeam(selectedAllyTeam) then
			local default = DefaultAllyTeam()
			selectedAllyTeam = IsSelectableAllyTeam(default) and default or nil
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

--- End a team's running totals on the table's figure right now. The per-window live point reaches
--- a full window back, so adding that one would count part of the last window twice.
function running.EndAtNow(teamID, series)
	local raw = cache.rawTotals[teamID]
	local now
	if activeStat == 'dmgEff' then
		now = StatsEngine.DamageEfficiency(raw.damageDealt, raw.damageReceived)
	else
		now = (graphDeflated and cache.deflated[teamID] or raw)[activeStat]
	end
	-- Two knots before the first complete window, as in LiveTick.
	for w = windowCount + 1, math_max(windowCount + 1, 2) do
		series[w] = now
	end
end

--- The active stat's running totals for an ally group: after each complete window, and now.
--- @return table<number, number[]> series By teamID
function running.Series(teamIDs)
	local function totals(key, weighted)
		return StatsEngine.RunningTotals(cache.perWindowRaw, teamIDs, key, windowCount, weighted)
	end
	local series
	if activeStat == 'dmgEff' then
		local received = totals('damageReceived', false)
		series = totals('damageDealt', false)
		for teamID, dealt in pairs(series) do
			for w = 1, windowCount do
				dealt[w] = StatsEngine.DamageEfficiency(dealt[w], received[teamID][w])
			end
		end
	else
		series = totals(activeStat, graphDeflated)
	end
	for teamID, data in pairs(series) do
		running.EndAtNow(teamID, data)
	end
	return series
end

--- Teams for the graph in drawing order, with the series the active stat draws.
--- @return table[] teams
--- @return table[] groups { first, last } teams of each ally team, while allies are kept together
local function GraphTeams()
	local graphTeams, groups = {}, {}
	for _, allyInfo in ipairs(cache.allyTeams) do
		if not selectedAllyTeam or allyInfo.allyID == selectedAllyTeam then
			local totals = running.on and activeStat ~= 'dmgPerRes' and running.Series(allyInfo.teamIDs)
			for _, teamID in ipairs(allyInfo.teamIDs) do
				local info = cache.teamInfo[teamID]
				local dataSource
				if totals then
					dataSource = totals[teamID]
				elseif activeStat == 'dmgPerRes' then
					dataSource = cache.perWindowDmgPerRes[teamID]
				elseif activeStat == 'dmgEff' then
					dataSource = cache.perWindowDmgEff[teamID]
				elseif graphDeflated then
					dataSource = cache.perWindowDeflated[teamID] and cache.perWindowDeflated[teamID][activeStat]
				else
					dataSource = cache.perWindowRaw[teamID] and cache.perWindowRaw[teamID][activeStat]
				end
				local isRatioStat = activeStat == 'dmgPerRes' or activeStat == 'dmgEff'
				if info and dataSource and #dataSource > 0 then
					graphTeams[#graphTeams + 1] = {
						teamID = teamID,
						r = info.r, g = info.g, b = info.b,
						data = dataSource,
						running = totals and true,
						rawData = (isRatioStat or totals) and dataSource
							or (cache.perWindowRaw[teamID] and cache.perWindowRaw[teamID][activeStat]),
					}
				end
			end
		end
	end

	for _, team in ipairs(graphTeams) do
		local total = 0
		for w = team.running and #team.data or 1, #team.data do total = total + (team.data[w] or 0) end
		team.cumulative = total
	end

	-- When grp mode is on, sort teams so each ally team's players are adjacent in the
	-- stack — makes it easy to see which team holds the advantage in normalized mode.
	if groupByAlly and #cache.allyTeams > 1 and not selectedAllyTeam then
		local allyGroups = {}
		for _, allyInfo in ipairs(cache.allyTeams) do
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
			local first = #graphTeams + 1
			for _, t in ipairs(ag.teams) do graphTeams[#graphTeams + 1] = t end
			groups[#groups + 1] = { first = first, last = #graphTeams }
		end
	else
		if sortKey and sortAscending then
			table.sort(graphTeams, function(a, b) return a.cumulative < b.cumulative end)
		else
			table.sort(graphTeams, function(a, b) return a.cumulative > b.cumulative end)
		end
	end
	return graphTeams, groups
end

--- Rebuild the end of the graph the live point bends, with the rest of the graph's scale.
--- @return boolean fits False when the live point outgrew the graph's top edge: rebuild it all
local function BuildGraphTail()
	local wc = graphWindowCount
	for _, team in ipairs(graphTeamsInDrawOrder) do
		if team.running then
			running.EndAtNow(team.teamID, team.data)
		end
	end
	if GraphModel.Scale(graphTeamsInDrawOrder, wc, graphMode, graphDeflated, wc) > graphMaxVal then
		return false
	end
	graphTail = GraphModel.Build(graphTeamsInDrawOrder, wc, graphMode, graphDeflated, graphShape.steps,
		curveSmoothing, GraphModel.TailStart(wc, curveSmoothing), graphMaxVal, inProgress.window and inProgress.fraction or 1)
	return true
end

--- Rebuild the graph's shape from cached results: the complete windows, then the live point a
--- share of a gap after them.
local function BuildGraph()
	graphShape, graphTail = nil, nil
	graphTeamsInDrawOrder, graphAllyGroups = {}, {}

	local wc = inProgress.window and math_max(windowCount + 1, 2) or windowCount
	if wc < 2 then
		return
	end
	local graphTeams, groups = GraphTeams()
	if #graphTeams == 0 then
		return
	end
	graphWindowCount = wc
	graphTeamsInDrawOrder, graphAllyGroups = graphTeams, groups

	-- Smooth between windows while they are far enough apart for straight segments to show.
	local steps = math_max(1, math_min(6, math_floor(widgetWidth / (wc - 1) / 3)))
	local top = GraphModel.Scale(graphTeams, wc, graphMode, graphDeflated)
	if running.on and graphMode ~= 'normalized' then
		top = top * running.headroom
	end
	graphShape = GraphModel.Build(graphTeams, wc, graphMode, graphDeflated, steps, curveSmoothing, 1, top,
		inProgress.window and inProgress.fraction or 1)
	graphMaxVal = graphShape.maxVal
	BuildGraphTail()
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
local lists = {} -- display list ids by part: panel, over, graph, body, live, front, menu, tip
-- `graph` covers the graph's background and body; `live` its live end; `front` its value and
-- share lines.
local stale = { panel = true, over = true, graph = true, live = true, front = true, menu = true, tip = true }
local graphInfo -- GraphInfo() of the graph as built, shared by its body and its live end

-- What the cursor is over.
local hoverTarget -- a layout target
local openDrop -- index of the open dropdown
local openMenu -- Layout.Menu result
local menuHover -- menu item under the cursor
local graphHoverIndex -- window under the cursor in the graph
local graphHoverBand -- band (in draw order) under the cursor in the graph
local crossX, crossY = 0, 0
local crossLabel, crossLabelY = '', nil
local crossTime = '' -- game time of the window under the crosshair
local hoverTag -- the hovered band's tag, from BandTag
local drag -- { kind = 'move' | 'resize' | 'scroll', ... }
-- The table's scrollbar: seconds since the cursor moved in the panel or the rows scrolled, and
-- where the cursor was.
local scrollbar = { idle = math.huge, x = 0, y = 0 }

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
		stale.panel = true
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
	stale.menu = true
	stale.panel = true
end

local function RecomputeLayout()
	local allyIDs = {}
	for i, allyInfo in ipairs(cache.allyTeams) do
		allyIDs[i] = allyInfo.allyID
	end
	dropdowns = Controls.Dropdowns({
		graphMode = graphMode,
		graphDeflated = graphDeflated,
		graphCumulative = running.on,
		groupByAlly = groupByAlly,
		selectedAllyTeam = selectedAllyTeam,
		windowAggregation = windowAggregation,
		curveSmoothing = curveSmoothing,
	}, allyIDs, snapshotDeltaCount)

	local groupSizes = {}
	for g, group in ipairs(tableGroups) do
		groupSizes[g] = #group.players
	end

	local previousWidth = layout and layout.width
	layout = Layout.Compute({
		width = widgetWidth,
		heightRequest = widgetHeight,
		maxBottom = vsy - widgetPosY,
		scroll = layout and layout.body and layout.body.scroll,
		scale = viewScale,
		fontScales = { header = fontScale1, graph = fontScale2, table = fontScale3 },
		hasData = inProgress.window ~= nil,
		graphVisible = graphVisible,
		tableVisible = tableVisible,
		dropdowns = dropdowns,
		tabs = Controls.StatTabs(STAT_TABS, graphMode),
		views = TABLE_VIEWS,
		columns = TABLE_COLUMNS,
		groupSizes = groupSizes,
	}, Theme.size, Measure)
	if layout.width ~= previousWidth then
		graphDirty = true
	end

	hoverTarget = nil
	stale.panel, stale.over, stale.graph, stale.live, stale.tag = true, true, true, true, true
	blurStale = true
	if openDrop then
		OpenMenu(openDrop)
	end
end

local function PanelView()
	return {
		hasData = inProgress.window ~= nil,
		emptyText = frameCounter > 0 and 'Collecting data...' or 'Starting...',
		graphVisible = graphVisible,
		tableVisible = tableVisible,
		activeStat = activeStat,
		sortKey = sortKey,
		sortAscending = sortAscending,
		viewMode = viewMode,
		rows = tableRows,
		graphTeam = graphHoverBand and graphTeamsInDrawOrder[graphHoverBand] and graphTeamsInDrawOrder[graphHoverBand].teamID,
	}
end

local function GraphInfo()
	-- Faded until the first complete window: until then the bands are flat, the start of the game
	-- level with now.
	local alpha = windowCount > 0 and 1 or Theme.band.provisional
	local colors = {}
	for i, team in ipairs(graphTeamsInDrawOrder) do
		colors[i] = { team.r, team.g, team.b, alpha }
	end
	-- With more than two ally teams their share lines replace the scale: a level would read as a share.
	local yLabels
	if graphMode ~= 'normalized' or #graphAllyGroups <= 2 then
		yLabels = {}
		for i = 1, 4 do
			yLabels[i] = graphMode == 'normalized' and ((i * 25) .. '%') or FormatSI(graphMaxVal * (i / 4))
		end
	end
	return { colors = colors, overlay = graphMode == 'overlay', yLabels = yLabels }
end

--- The knot nearest a point `relX` (0..1) across the graph. The graph spans from its first knot
--- to now: knots sit a window apart, except the live point, which sits only its window's elapsed
--- share past the last one, at the right edge.
local function KnotAt(relX)
	local last = graphWindowCount - 2 -- where the last gap starts, in windows
	local fraction = graphTail and graphTail.lastGap or 1
	local pos = math_max(0, relX * (last + fraction))
	if pos <= last then
		return math_floor(pos + 0.5) + 1
	end
	return (pos - last) * 2 > fraction and graphWindowCount or graphWindowCount - 1
end

--- The share lines over the normalized graph, each a top edge labelled with the share under it:
--- each ally team's at now, plus the hovered player's at the hovered window. With two ally
--- teams only the bottom one's, as the top one's edge is the graph's top.
--- @return table[]|nil lines { y (0..1 of the graph), label }, bottom to top
local function ShareLines()
	if graphMode ~= 'normalized' or not graphTail then
		return nil
	end
	local lines = {}
	local function add(sample, first, last)
		local lo, up = GraphModel.EdgesAt(graphShape, graphTail, sample, first, last)
		lines[#lines + 1] = { y = up, label = string_format('%.0f%%', (up - lo) * 100) }
	end
	local groups = #graphAllyGroups
	local now = (graphWindowCount - 1) * graphTail.steps + 1
	for i = 1, groups > 2 and groups or (groups == 2 and 1 or 0) do
		add(now, graphAllyGroups[i].first, graphAllyGroups[i].last)
	end
	if graphHoverIndex and graphHoverBand then
		add((graphHoverIndex - 1) * graphTail.steps + 1, graphHoverBand, graphHoverBand)
		-- Their tags stack bottom to top.
		table.sort(lines, function(a, b) return a.y < b.y end)
	end
	return lines
end

--- The tag on band `band` in the graph's window `wIdx`: its player, the raw window value, and
--- where the band spans there (a Lines graph's line is a point).
local function BandTag(wIdx, band)
	local team = graphTeamsInDrawOrder[band]
	local info = team and cache.teamInfo[team.teamID]
	local value = team and team.data and team.data[wIdx]
	if not info or value == nil then
		return nil
	end
	local lo, up = GraphModel.EdgesAt(graphShape, graphTail, (wIdx - 1) * graphTail.steps + 1, band, band)
	local tag = {
		name = info.name,
		value = FormatSI(value),
		color = { info.r, info.g, info.b, 1 },
		lo = graphMode == 'overlay' and up or lo,
		up = up,
	}
	Render.FitBandTag(ctx, layout, tag)
	return tag
end

--- Hover window `wIdx` and band `band` of the graph; nil, nil when off it. The band's tag, the
--- share lines and the table's row follow them.
local function SetGraphHover(wIdx, band)
	if wIdx == graphHoverIndex and band == graphHoverBand then
		return
	end
	stale.tag = true
	stale.focus = stale.focus or band ~= graphHoverBand
	stale.front = stale.front or graphMode == 'normalized'
	stale.panel = stale.panel or (tableVisible and band ~= graphHoverBand)
	graphHoverIndex, graphHoverBand = wIdx, band
end

local function UpdateHover()
	if ShouldHidePanel() or not layout or drag then
		if hoverTarget or openDrop then
			hoverTarget = nil
			stale.panel = true
		end
		CloseMenu()
		SetGraphHover(nil, nil)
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
			stale.menu = true
		end
		if target ~= openMenu.drop and Layout.MenuHolds(openMenu, x, y) then
			target = nil -- the menu and the gap above it cover what is under them
		end
	end

	if target ~= hoverTarget then
		if (hoverTarget and HOVER_DRAWN[hoverTarget.kind]) or (target and HOVER_DRAWN[target.kind]) then
			stale.panel = true
		end
		hoverTarget = target
	end

	if target and target.kind == 'graph' and graphShape then
		local g = layout.graph
		local gh = g.y2 - g.y1
		local relX = (x - g.x1) / (g.x2 - g.x1)
		local span = Render.GraphSpan(graphTail)
		-- The band as drawn under the cursor, which between windows is not where either window has it.
		local sample = GraphModel.SampleAt(graphTail, relX * span)
		local band = GraphModel.BandAt(graphShape, graphTail, sample, (g.y2 - y) / gh,
			graphMode == 'overlay', Theme.size.hoverReach * layout.gs / gh)
		local knot = KnotAt(relX)
		-- The crosshair stands on the hovered window, where its band's span and share line are
		-- measured; the live point sits at now, the right edge.
		crossX, crossY = math_floor(g.x1 + (g.x2 - g.x1) * math_min(knot - 1, span) / span + 0.5), y
		SetGraphHover(knot, band)
	else
		SetGraphHover(nil, nil)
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
	-- In the normalized graph the hovered player's share line stands in for the crosshair's level.
	local level = graphMode ~= 'normalized'
	if level and crossLabelY ~= crossY then
		local relY = 1 - (crossY - g.y1) / (g.y2 - g.y1)
		crossLabel = graphMaxVal > 0 and FormatSI(relY * graphMaxVal) or '0'
		crossLabelY = crossY
	end
	if stale.tag then
		local seconds = (windowFrames[graphHoverIndex] or 0) / 30
		crossTime = string_format('%d:%02d', math_floor(seconds / 60), math_floor(seconds % 60))
		hoverTag = graphHoverBand and BandTag(graphHoverIndex, graphHoverBand)
		stale.tag = false
	end
	-- The band's tag goes right of the line unless it does not fit. The time goes on the other
	-- side if it fits there, else on the tag's side, under it.
	local gap, pad = 2 * gs, 5 * gs
	local timeW = Render.AxisLabelWidth(ctx, gs, crossTime)
	local tagRight = not hoverTag or crossX + 1 + Theme.size.tagGap * gs + hoverTag.width <= g.x2
	local timeLeft = tagRight
	if tagRight and crossX - gap - timeW < g.x1 + pad then
		timeLeft = false
	elseif not tagRight and crossX + gap + timeW > g.x2 - pad then
		timeLeft = true
	end
	Render.Crosshair(ctx, layout, crossX, level and crossY)
	if hoverTag then
		Render.BandTag(ctx, layout, crossX, hoverTag, not tagRight, timeLeft ~= tagRight)
	end
	Render.CrosshairLabels(ctx, layout, crossX, crossY, level and crossLabel, crossTime, timeLeft)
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
		activeStat = Controls.StatForMode(activeStat, value)
	elseif id == 'graphDeflated' then
		graphDeflated = value
	elseif id == 'graphCumulative' then
		running.on = value
	elseif id == 'groupByAlly' then
		groupByAlly = value
		dataDirty = true
	elseif id == 'selectedAllyTeam' then
		selectedAllyTeam = value or nil -- `false` is the "all teams" option
		preferredAllyTeam = selectedAllyTeam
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
	-- Live updates skip a hidden graph or table, so showing one again rebuilds it.
	if id == 'graphVisible' then
		graphVisible = not graphVisible
		graphDirty = graphDirty or graphVisible
	else
		tableVisible = not tableVisible
		dataDirty = dataDirty or tableVisible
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

--- Scroll the table's rows to `offset` pixels, as far as they go.
local function ScrollTo(offset)
	Layout.Scroll(layout, offset)
	scrollbar.idle = 0
	stale.rows = true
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

	-- Load data at once instead of waiting for the first live update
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
function widget:Update(dt)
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
		stale.graph, stale.live, stale.tag = true, true, true
	end
	if liveDirty then
		-- Between snapshots the rows stay the same: only their values and order change, and only
		-- the graph's live end moves.
		liveDirty = false
		if tableVisible then
			BuildTableModel()
			stale.panel = true
		end
		if graphVisible and graphShape then
			if BuildGraphTail() then
				stale.live = true
				stale.tag = stale.tag or (graphHoverIndex or 0) > windowCount -- a knot the live update moved
				stale.front = stale.front or graphMode == 'normalized' -- share lines at now
			else
				graphDirty = true -- a new top edge rescales every window: next frame
			end
		end
	end
	UpdateHover()
	UpdateBlur()

	-- The scrollbar shows while the cursor moves in the panel, rests on it or drags it. It starts
	-- to fade at once when the cursor leaves.
	if layout and layout.scrollbar then
		local mx, my = spGetMouseState()
		local moved = mx ~= scrollbar.x or my ~= scrollbar.y
		scrollbar.x, scrollbar.y = mx, my
		if (drag and drag.kind == 'scroll') or (hoverTarget and (moved or hoverTarget.kind == 'scroll')) then
			scrollbar.idle = 0
		else
			scrollbar.idle = math_max(scrollbar.idle + dt, hoverTarget and 0 or Theme.scroll.hold)
		end
	end
end

function widget:PlayerChanged(playerID)
	dataDirty = true
	-- Player View and the viewed team decide whose stats are readable: show those at once, and
	-- the user's own pick again once it is readable.
	if playerID == Spring.GetMyPlayerID() then
		selectedAllyTeam = preferredAllyTeam or DefaultAllyTeam()
		RecomputeStats()
		graphDirty = true
	end
end

function widget:GameFrame(frame)
	frameCounter = frameCounter + 1
	if frameCounter == 1 then
		stale.panel = true -- 'Starting...' becomes 'Collecting data...'
	end

	-- The engine refreshes its running totals, and takes its snapshots, after this callin: read
	-- them the frame after. At faster game speeds this reads less often, about once a second.
	local _, speed = Spring.GetGameSpeed()
	if frame % (LIVE_UPDATE_FRAMES * math_max(1, math_floor((speed or 1) + 0.5))) ~= 1 then
		return
	end
	if HasNewSnapshots() then
		RecomputeStats()
		dataDirty = true
		graphDirty = true
	elseif inProgress.window then
		LiveTick()
		liveDirty = true
	end
end

function widget:DrawScreen()
	if ShouldHidePanel() or not layout then
		return
	end

	if stale.panel or not lists.panel then
		lists.panel = ReplaceList(lists.panel, Render.Panel, ctx, layout, PanelView(), hoverTarget, openDrop, TABLE_COLUMNS)
		stale.panel = false
		stale.rows = true -- what changes the panel can change its rows
	end
	if layout.body and (stale.rows or not lists.rows) then
		lists.rows = ReplaceList(lists.rows, Render.Rows, ctx, layout, PanelView(), hoverTarget, TABLE_COLUMNS)
		stale.rows = false
	end
	if stale.over or not lists.over then
		lists.over = ReplaceList(lists.over, Render.Over, ctx, layout)
		stale.over = false
	end
	if layout.graph and (stale.graph or not lists.graph) then
		graphInfo = GraphInfo()
		lists.graph = ReplaceList(lists.graph, Render.GraphBack, ctx, layout)
		-- The body stops where the live end starts.
		lists.body = ReplaceList(lists.body, Render.GraphBands, ctx, layout, graphShape, graphInfo, 1, graphTail and graphTail.firstSample)
		stale.graph = false
		stale.front = true
		stale.focus = true
	end
	if layout.graph and (stale.front or not lists.front) then
		lists.front = ReplaceList(lists.front, Render.GraphFront, ctx, layout, graphInfo, ShareLines())
		stale.front = false
	end
	if layout.graph and (stale.live or not lists.live) then
		lists.live = ReplaceList(lists.live, Render.GraphBands, ctx, layout, graphTail, graphInfo)
		stale.live = false
		stale.focus = true
	end
	-- The hovered band again, drawn over the others dimmed.
	if layout.graph and graphHoverBand and stale.focus then
		lists.focusBody = ReplaceList(lists.focusBody, Render.GraphBands, ctx, layout, graphShape, graphInfo, 1, graphTail and graphTail.firstSample, graphHoverBand)
		lists.focusLive = ReplaceList(lists.focusLive, Render.GraphBands, ctx, layout, graphTail, graphInfo, nil, nil, graphHoverBand)
		stale.focus = false
	end
	if openMenu and (stale.menu or not lists.menu) then
		lists.menu = ReplaceList(lists.menu, Render.Menu, ctx, layout, openMenu, menuHover)
		stale.menu = false
	end

	glPushMatrix()
	glTranslate(widgetPosX, vsy - widgetPosY, 0)
	glCallList(lists.panel)
	local body, bar = layout.body, layout.scrollbar
	if body then
		-- Rows that scroll are cut at their body's edges.
		if bar then
			gl.Scissor(widgetPosX, vsy - widgetPosY - body.y2, layout.width, body.y2 - body.y1)
		end
		glCallList(lists.rows)
		if bar then
			gl.Scissor(false)
			local showFor = Theme.scroll.hold + Theme.scroll.fade
			if scrollbar.idle < showFor then
				Render.ScrollThumb(ctx, layout, math_min(1, (showFor - scrollbar.idle) / Theme.scroll.fade),
					hoverTarget == bar or (drag ~= nil and drag.kind == 'scroll'))
			end
		end
	end
	if layout.graph then
		glCallList(lists.graph)
		if graphTail then
			-- The bands sit in time; stretched over the graph's width, now stays at its right edge.
			local g = layout.graph
			local span = Render.GraphSpan(graphTail)
			glPushMatrix()
			glTranslate(g.x1, 0, 0)
			gl.Scale((g.x2 - g.x1) / span, 1, 1)
			glCallList(lists.body)
			glCallList(lists.live)
			if graphHoverBand then
				Paint.Rect(0, g.y1, span, g.y2, Theme.color.graphDim)
				glCallList(lists.focusBody)
				glCallList(lists.focusLive)
			end
			glPopMatrix()
		end
		glCallList(lists.front)
	end
	glCallList(lists.over)
	if layout.graph and graphHoverIndex then
		DrawGraphHover()
	end
	if openMenu then
		glCallList(lists.menu)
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
	for _, list in pairs(lists) do
		glDeleteList(list)
	end
	lists = {}
	teamHistory = {}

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
	elseif kind == 'scroll' then
		-- The thumb keeps its place under the cursor; pressed beside it, it first jumps there.
		local onThumb = y >= target.thumbY1 and y < target.thumbY2
		drag = { kind = 'scroll', grab = onThumb and y - target.thumbY1 or (target.thumbY2 - target.thumbY1) / 2 }
		if not onThumb then
			widget:MouseMove(mx, my)
		end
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
	if drag.kind == 'scroll' then
		-- A new layout can come during the drag, without a scrollbar when the rows then all fit.
		if layout.scrollbar then
			local _, y = PanelPoint(mx, my)
			ScrollTo(Layout.ThumbScroll(layout, y - drag.grab))
		end
		return
	end
	if drag.kind == 'move' then
		local top = math_floor((vsy - my) - drag.y)
		-- The panel ends at the screen's bottom edge: there, a move changes its layout.
		layoutDirty = layoutDirty or math_max(top, widgetPosY) + layout.height >= vsy
		widgetPosX = math_floor(mx - drag.x)
		widgetPosY = top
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
	local scrolled = drag.kind == 'scroll'
	drag = nil
	if scrolled then
		return true
	end
	loadedPositionFromConfig = true
	loadedSizeFromConfig = true
	SavePosition()
	SaveSize()
	return true
end

function widget:MouseWheel(up)
	local _, ctrl, _, shift = Spring.GetModKeyState()
	if not (ctrl or shift) then return false end
	local mx, my = spGetMouseState()
	if not widget:IsAbove(mx, my) then return false end
	local x, y = PanelPoint(mx, my)

	if not ctrl then
		-- Shift scrolls a table too tall for the screen.
		if not (layout.scrollbar and y >= layout.views.y1) then return false end
		local body = layout.body
		ScrollTo(body.scroll + (up and -1 or 1) * Theme.scroll.wheelRows * (body.rowH + body.rowGap))
		return true
	end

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
