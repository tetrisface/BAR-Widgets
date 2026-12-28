-- The header dropdowns and the stat selection rules. Pure Lua: no Spring or GL.

local Controls = {}

-- Stats with no table column of their own. They are ratios per player, and ratios do not add up,
-- so only the Lines graph offers them: a stack of them would mean nothing.
Controls.GRAPH_ONLY = { dmgEff = true, dmgPerRes = true }

Controls.AGGREGATION_LEVELS = { 1, 2, 4, 8 }

local GRAPH_MODE_OPTIONS = {
	{ value = 'normalized', short = 'Norm', label = 'Normalized', hint = 'Stack always fills 100%' },
	{ value = 'absolute', short = 'Abs', label = 'Absolute', hint = 'Stack height is raw activity' },
	{ value = 'overlay', short = 'Lines', label = 'Lines', hint = 'Each player on their own' },
}

local DEFLATION_OPTIONS = {
	{ value = true, short = 'Weighted', label = 'Time weighted', hint = 'Adjusted for eco growth' },
	{ value = false, short = 'Raw', label = 'Raw', hint = 'Plain values' },
}

local CUMULATIVE_OPTIONS = {
	{ value = false, short = 'Rate', label = 'Per window', hint = 'Each window on its own' },
	{ value = true, short = 'Total', label = 'Cumulative', hint = 'Everything so far, as in the table' },
}

local GROUPING_OPTIONS = {
	{ value = true, short = 'Group', label = 'Grouped', hint = 'Allies kept together' },
	{ value = false, short = 'Flat', label = 'Flat', hint = 'Everyone in one list' },
}

local CURVE_OPTIONS = {
	{ value = 0, short = 'Sharp', label = 'Sharp', hint = 'Straight lines between windows' },
	{ value = 1, short = 'Curved', label = 'Curved', hint = 'Rounded through every window' },
	{ value = 2, short = 'Smooth', label = 'Smooth', hint = 'Evens out short spikes' },
	{ value = 3, short = 'Smoother', label = 'Smoother', hint = 'Only the trend' },
}

local AGGREGATION_HINTS = { [1] = 'Finest steps', [8] = 'Coarsest steps' }

local function selectedIndex(options, value)
	for i = 1, #options do
		if options[i].value == value then
			return i
		end
	end
	return 1
end

local function dropdown(id, caption, options, value)
	return { id = id, caption = caption, options = options, selected = selectedIndex(options, value) }
end

-- Complete windows a size needs before the stats run at it: fewer leave the graph hardly a shape.
local MIN_WINDOWS = 4

local function hasShape(rawWindowCount, level)
	return rawWindowCount >= level * MIN_WINDOWS
end

--- The window size the stats run at: the chosen one once it has enough complete windows, until
--- then the largest smaller one that has, and the finest before any has. Early in a game the
--- graph steps up through the sizes instead of waiting for the chosen one.
--- @param rawWindowCount number Engine snapshot intervals before aggregation
--- @param chosen number
--- @return number size
function Controls.Aggregation(rawWindowCount, chosen)
	local size = Controls.AGGREGATION_LEVELS[1]
	for _, level in ipairs(Controls.AGGREGATION_LEVELS) do
		if level <= chosen and hasShape(rawWindowCount, level) then
			size = level
		end
	end
	return size
end

--- Window sizes worth offering: those the stats can run at already. The current size always
--- stays listed so the dropdown can show it.
--- @param rawWindowCount number Engine snapshot intervals before aggregation (0 = unknown yet)
--- @param current number
--- @return table[] options
function Controls.AggregationOptions(rawWindowCount, current)
	local options = {}
	for _, level in ipairs(Controls.AGGREGATION_LEVELS) do
		if rawWindowCount == 0 or hasShape(rawWindowCount, level) or level == current then
			options[#options + 1] = { value = level, short = level .. '\195\151', label = level .. '\195\151', hint = AGGREGATION_HINTS[level] }
		end
	end
	return options
end

--- The ally team the graph shows unless one was picked: against a gadget-run AI (raptors,
--- scavengers and the like) with no third side, the players', so the AI's unlimited economy does
--- not fill half the graph. Otherwise nil: all of them.
--- @param allyTeams table[] { allyID, gadgetAI } for each ally team but gaia's
--- @return number|nil allyID
function Controls.DefaultAllyTeam(allyTeams)
	if #allyTeams ~= 2 or allyTeams[1].gadgetAI == allyTeams[2].gadgetAI then
		return nil
	end
	return allyTeams[1].gadgetAI and allyTeams[2].allyID or allyTeams[1].allyID
end

--- "All teams" first, then each ally team in ID order.
--- @param allyIDs number[]
--- @return table[] options
function Controls.AllyTeamOptions(allyIDs)
	local sorted = {}
	for i = 1, #allyIDs do
		sorted[i] = allyIDs[i]
	end
	table.sort(sorted)
	local options = { { value = false, short = 'All', label = 'All teams', hint = 'Every ally team' } }
	for _, allyID in ipairs(sorted) do
		local name = 'Team ' .. (allyID + 1)
		options[#options + 1] = { value = allyID, short = name, label = name }
	end
	return options
end

--- The header dropdowns in display order. The ally team one only appears with two or more
--- ally teams to choose from.
--- @param state table graphMode, graphDeflated, graphCumulative, groupByAlly, selectedAllyTeam,
--- windowAggregation, curveSmoothing
--- @param allyIDs number[] Ally teams with stats
--- @param rawWindowCount number
--- @return table[] dropdowns { id, caption, options, selected }
function Controls.Dropdowns(state, allyIDs, rawWindowCount)
	local list = {
		dropdown('graphMode', 'Graph', GRAPH_MODE_OPTIONS, state.graphMode),
		dropdown('graphDeflated', 'Graph values', DEFLATION_OPTIONS, state.graphDeflated),
		dropdown('graphCumulative', 'Graph counts', CUMULATIVE_OPTIONS, state.graphCumulative),
		dropdown('groupByAlly', 'Order', GROUPING_OPTIONS, state.groupByAlly),
	}
	if #allyIDs > 1 then
		-- `false` stands for "all": nil cannot sit in an option's value field.
		list[#list + 1] = dropdown('selectedAllyTeam', 'Graph shows', Controls.AllyTeamOptions(allyIDs), state.selectedAllyTeam or false)
	end
	list[#list + 1] = dropdown('windowAggregation', 'Window size',
		Controls.AggregationOptions(rawWindowCount, state.windowAggregation), state.windowAggregation)
	list[#list + 1] = dropdown('curveSmoothing', 'Curves', CURVE_OPTIONS, state.curveSmoothing)
	return list
end

--- A stat clicked in the tabs or the table header. A new stat becomes active and sorts the table
--- descending by it. Clicking the active stat again cycles its sort: descending, ascending, off
--- (off sorts by contribution index). Graph-only stats have no column, so they never sort.
--- @return string activeStat
--- @return string|nil sortKey
--- @return boolean sortAscending
function Controls.SelectStat(activeStat, sortKey, sortAscending, key)
	local graphOnly = Controls.GRAPH_ONLY[key]
	if key ~= activeStat then
		if graphOnly then
			return key, sortKey, false
		end
		return key, key, false
	end
	if graphOnly then
		return activeStat, sortKey, sortAscending
	end
	if sortKey ~= key then
		return activeStat, key, false
	end
	if not sortAscending then
		return activeStat, key, true
	end
	return activeStat, nil, false
end

--- The stat tabs `graphMode` offers: the stacked modes drop the graph-only stats.
--- @param tabs table[] { key, label }
--- @return table[] tabs
function Controls.StatTabs(tabs, graphMode)
	if graphMode == 'overlay' then
		return tabs
	end
	local out = {}
	for _, tab in ipairs(tabs) do
		if not Controls.GRAPH_ONLY[tab.key] then
			out[#out + 1] = tab
		end
	end
	return out
end

--- The active stat in `graphMode`. In the stacked modes a graph-only stat gives way to damage
--- dealt, whose normalized split shows the ally teams' damage trade.
--- @return string activeStat
function Controls.StatForMode(activeStat, graphMode)
	if graphMode ~= 'overlay' and Controls.GRAPH_ONLY[activeStat] then
		return 'damageDealt'
	end
	return activeStat
end

return Controls
