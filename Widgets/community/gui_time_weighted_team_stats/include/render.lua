-- Draws the panel from its layout and view model. Every function draws in panel coordinates
-- (see paint.lua); the widget wraps the calls in display lists and translates them on screen.

local floor, max, min = math.floor, math.max, math.min

local Render = {}

local FACE_ORDER = { 'ui', 'strong', 'num', 'numStrong' }
local ELLIPSIS = '\226\128\166'

local function mix(c, target, t, alpha)
	return { c[1] + (target - c[1]) * t, c[2] + (target - c[2]) * t, c[3] + (target - c[3]) * t, alpha or 1 }
end

local function middle(r)
	return (r.y1 + r.y2) / 2
end

--- Text cut down with an ellipsis until it fits `maxWidth`.
local fitCache = {}
function Render.Fit(ctx, face, text, size, maxWidth)
	if ctx.measure(face, text, size) <= maxWidth then
		return text
	end
	local key = face .. '\0' .. text .. '\0' .. floor(size * 10) .. '\0' .. floor(maxWidth)
	local cached = fitCache[key]
	if cached then
		return cached
	end
	local low, high = 0, #text
	while low < high do
		local mid = floor((low + high + 1) / 2)
		if ctx.measure(face, text:sub(1, mid) .. ELLIPSIS, size) <= maxWidth then
			low = mid
		else
			high = mid - 1
		end
	end
	-- Never cut inside a multi-byte character.
	while low > 0 and text:byte(low + 1) and text:byte(low + 1) >= 128 and text:byte(low + 1) < 192 do
		low = low - 1
	end
	local fitted = text:sub(1, low) .. ELLIPSIS
	fitCache[key] = fitted
	return fitted
end

function Render.ClearFitCache()
	fitCache = {}
end

local function drawHeader(ctx, L, view, hover, openIndex)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	local hs = L.hs

	local t = L.title
	if t.text then
		Paint.Text('strong', t.text, t.x, t.y, t.size, C.title, 'vo')
	end

	for i, d in ipairs(L.drops) do
		local lit = hover == d or openIndex == i
		if lit then
			Paint.RoundRect(d.x1, d.y1, d.x2, d.y2, S.dropRadius * hs, C.hoverFill)
		end
		local c = lit and C.controlHover or C.control
		local cy = middle(d)
		Paint.Text('ui', d.label, d.textX, cy, d.textSize, c, 'vo')
		Paint.Arrow(d.chevX + S.chevW * hs / 2, cy + 0.5, S.chevW * hs, S.chevH * hs, true, c, 0.65)
	end

	local settings = L.settings
	if settings then
		local lit = hover == settings or openIndex == settings.index
		if lit then
			Paint.RoundRect(settings.x1, settings.y1, settings.x2, settings.y2, S.dropRadius * hs, C.hoverFill)
		end
		Paint.Icon('settings', (settings.x1 + settings.x2) / 2, middle(settings), S.icon * hs, lit and C.controlHover or C.control)
	end

	for _, tg in ipairs(L.toggles) do
		local hovered = hover == tg
		if hovered then
			Paint.RoundRect(tg.x1, tg.y1, tg.x2, tg.y2, S.dropRadius * hs, C.hoverFill)
		end
		local cx, cy = (tg.x1 + tg.x2) / 2, middle(tg)
		if tg.kind == 'close' then
			Paint.Icon('close', cx, cy, S.icon * hs, hovered and C.closeHover or C.close)
		else
			Paint.Icon(tg.id == 'graphVisible' and 'graph' or 'table', cx, cy, S.icon * hs, view[tg.id] and C.accent or C.toggleOff)
		end
	end
end

local function drawStrip(ctx, r)
	local Paint, C = ctx.paint, ctx.theme.color
	Paint.Rect(r.x1, r.y1, r.x2, r.y2, ctx.theme.color.stripFill)
	Paint.Rect(r.x1, r.y2 - 1, r.x2, r.y2, C.stripLine)
end

-- A label with the sort arrow after it when the table sorts by `key`. `align` is 'center' or
-- 'right' (x is then the centre or the right edge).
local function labelWithArrow(ctx, view, face, label, key, x, cy, size, scale, color, align)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	local sorted = view.sortKey == key
	local textW = ctx.measure(face, label, size)
	local arrowW = sorted and (S.arrowGap + S.arrowW) * scale or 0
	local left = align == 'center' and (x - (textW + arrowW) / 2) or (x - textW - arrowW)
	Paint.Text(face, label, left, cy, size, color, 'vo')
	if sorted then
		Paint.Arrow(left + textW + (S.arrowGap + S.arrowW / 2) * scale, cy + 0.5, S.arrowW * scale, S.arrowH * scale,
			not view.sortAscending, C.accent)
	end
end

local function drawTabs(ctx, L, view, hover)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	local hs = L.hs
	drawStrip(ctx, L.tabs)
	local size = S.tabSize * hs
	for _, item in ipairs(L.tabs.items) do
		local active = view.activeStat == item.key
		local color = active and C.tabOn or (hover == item and C.tabHover or C.tab)
		labelWithArrow(ctx, view, 'ui', item.label, item.key, (item.x1 + item.x2) / 2, middle(item) - 0.5, size, hs, color, 'center')
		if active then
			local inset = (item.x2 - item.x1) * S.underlineInset
			Paint.Rect(item.x1 + inset, item.y2 - S.underline * hs, item.x2 - inset, item.y2, C.accent)
		end
	end
end

local function drawRow(ctx, L, row, data, hovered, last, view, columns)
	local Paint, T, C, S = ctx.paint, ctx.theme, ctx.theme.color, ctx.theme.size
	local ts = L.ts
	local W = L.width
	local team = data.color
	local stops = hovered and T.washHover or T.wash
	local swatch = S.swatch * ts
	local r = last and floor(S.corner * L.s + 0.5) or 0

	if r >= 1 then
		-- The last row is the panel's bottom edge, so it follows the panel's rounded corners.
		local y = row.y2 - r
		Paint.Wash(0, row.y1, W, y, 0, W, stops, team)
		Paint.Wash(r, y, W - r, row.y2, 0, W, stops, team)
		Paint.BottomCorner(W - r, y, r, false, Paint.WashEnd(stops, team))
		Paint.Rect(0, row.y1, swatch, y, team)
		if swatch > r then
			Paint.Rect(r, y, swatch, row.y2, team)
		end
		Paint.BottomCorner(r, y, r, true, team)
	else
		Paint.Wash(0, row.y1, W, row.y2, 0, W, stops, team)
		Paint.Rect(0, row.y1, swatch, row.y2, team)
	end

	local cy = middle(row)
	local size = S.rowSize * ts
	local nameX = swatch + S.namePadL * ts
	local firstValueLeft = L.cols[1].x2
	for c, column in ipairs(columns) do
		local text = data.values[c]
		if text and text ~= '' then
			local active = not column.info and column.key == view.activeStat
			local face = active and 'numStrong' or 'num'
			Paint.Text(face, text, L.cols[c].x2, cy, size, active and C.valueOn or C.value, 'rvo')
			if c == 1 then
				firstValueLeft = L.cols[1].x2 - ctx.measure(face, text, size)
			end
		end
	end
	-- A long name may run on into the first column, up to that row's right-aligned value.
	local name = Render.Fit(ctx, 'strong', data.name, size, firstValueLeft - S.nameGap * ts - nameX)
	Paint.Text('strong', name, nameX, cy, size, C.name, 'vo')
end

local function drawTable(ctx, L, view, hover, columns)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	local ts = L.ts

	drawStrip(ctx, L.views)
	for _, item in ipairs(L.views.items) do
		local active = view.viewMode == item.mode
		if active then
			Paint.Rect(item.x1, item.y1, item.x2, item.y2 - 1, C.accentFill)
		end
		local color = active and C.accent or (hover == item and C.viewHover or C.view)
		Paint.Text('ui', item.label, (item.x1 + item.x2) / 2, middle(item) - 0.5, S.viewSize * ts, color, 'cvo')
	end

	local thead = L.thead
	local cy = middle(thead)
	local size = S.theadSize * ts
	Paint.Text('ui', 'Player', S.playerPadL * ts, cy, size, C.thead, 'vo')
	for c, column in ipairs(columns) do
		local col = L.cols[c]
		local color = C.thead
		if not column.info and column.key == view.activeStat then
			color = C.accent
		elseif hover == L.theadCells[c] then
			color = C.viewHover
		end
		labelWithArrow(ctx, view, 'ui', column.label, column.key, col.x2, cy, size, ts, color, 'right')
	end

	for i, row in ipairs(L.rows) do
		local data = view.rows[i]
		if data then
			drawRow(ctx, L, row, data, hover == row, i == #L.rows, view, columns)
		end
	end
end

--- The panel: background, header, tabs, empty note and table. The graph and the edge go on top.
--- @param view table hasData, emptyText, graphVisible, tableVisible, activeStat, sortKey,
---   sortAscending, viewMode, rows = { { name, color, values } }
--- @param hover table|nil The layout target under the cursor
--- @param openIndex number|nil The open dropdown
function Render.Panel(ctx, L, view, hover, openIndex, columns)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	Paint.RoundRect(0, 0, L.width, L.height, S.corner * L.s, C.panelTop, C.panelBottom)
	drawHeader(ctx, L, view, hover, openIndex)
	if L.tabs then
		drawTabs(ctx, L, view, hover)
	end
	if L.empty then
		Paint.Text('ui', view.emptyText, L.width / 2, middle(L.empty), S.emptySize * L.hs, C.empty, 'cvo')
	end
	if L.views then
		drawTable(ctx, L, view, hover, columns)
	end
	Paint.Flush(ctx.faces, FACE_ORDER, C.outline)
end

--- The panel's edge and the resize grip, drawn over everything else in the panel.
function Render.Over(ctx, L)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	local r = S.corner * L.s
	Paint.RoundOutline(0, 0, L.width, L.height, r, C.panelEdge)
	Paint.Rect(r, 1, L.width - r, 2, C.panelHighlight)
	local inset = floor(S.gripInset * L.s + 0.5)
	Paint.Grip(L.width - inset, L.height - inset, S.grip * L.s, max(1, floor(S.gripLine * L.s + 0.5)), C.grip, C.gripShadow)
end

--- The width of a graph axis label's tag.
local function AxisLabelWidth(ctx, gs, text)
	local S = ctx.theme.size
	return floor(ctx.measure('numStrong', text, S.graphLabelSize * gs) + 0.5) + 2 * floor(S.axisPadX * gs + 0.5)
end
Render.AxisLabelWidth = AxisLabelWidth

--- A graph axis label on a dark tag, so it reads over any band colour. `ax` and `ay` pick the
--- anchor: 0 puts the tag's left or top edge at (x, y), 1 its right or bottom edge. With
--- `minX` and `maxX`, the tag slides to stay between them. Allocation free, as the crosshair
--- draws its labels every frame.
local function AxisLabel(ctx, gs, text, x, y, ax, ay, minX, maxX)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	local size = S.graphLabelSize * gs
	local padX = floor(S.axisPadX * gs + 0.5)
	local w = AxisLabelWidth(ctx, gs, text)
	local h = floor(size * S.lineHeight + 2 * S.axisPadY * gs + 0.5)
	local x1, y1 = floor(x - ax * w + 0.5), floor(y - ay * h + 0.5)
	if minX then
		x1 = max(floor(minX), min(x1, floor(maxX) - w))
	end
	Paint.Tag(x1, y1, x1 + w, y1 + h, C.axisFill)
	Paint.Text('numStrong', text, x1 + padX, y1 + h / 2, size, C.axisText, 'vo')
end

-- Where sample `i` (counted over the whole graph) of a shape sits in time, in windows from the
-- first knot: knots sit a window apart, except the last, the live point, which sits only
-- `lastGap` of the way into its window.
local function sampleTime(shape, i)
	local pos = (i - 1) / shape.steps
	local lastStart = shape.gaps - 1
	if pos > lastStart then
		pos = lastStart + (pos - lastStart) * shape.lastGap
	end
	return pos
end

--- The time a shape spans, in windows: from its first knot to now.
function Render.GraphSpan(shape)
	return max(shape.gaps - 1 + shape.lastGap, 1e-3)
end

--- The graph's background and grid.
function Render.GraphBack(ctx, L)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	local g = L.graph
	local gw = g.x2 - g.x1
	Paint.Rect(g.x1, g.y1, g.x2, g.y2, C.graphFill)
	local dash, gap = max(1, S.gridDash * L.s), max(1, S.gridGap * L.s)
	for i = 1, 3 do
		local x = floor(g.x1 + gw * i / 4) + 0.5
		Paint.DashedLine(x, g.y1, x, g.y2, dash, gap, C.grid)
	end
end

--- A shape's bands or lines over its samples `first`..`last` (counted over the whole graph;
--- default: all the shape has). Horizontally they sit in time, in windows from the first knot:
--- the caller stretches them over the graph's width, so now stays at its right edge as the
--- window in progress grows, without rebuilding them.
--- @param shape table|nil From GraphModel.Build
--- @param info table colors (by band), overlay
function Render.GraphBands(ctx, L, shape, info, first, last)
	if not shape then
		return
	end
	local Paint, T = ctx.paint, ctx.theme
	local g = L.graph
	local gh = g.y2 - g.y1
	first = first or shape.firstSample
	last = last or shape.firstSample + shape.samples - 1
	local n = last - first + 1
	if n < 2 then
		return
	end
	local offset = first - shape.firstSample
	local xs = {}
	for k = 1, n do
		xs[k] = sampleTime(shape, first + k - 1)
	end
	for b, band in ipairs(shape.bands) do
		local c = info.colors[b]
		local lo, up = {}, {}
		for k = 1, n do
			lo[k] = g.y2 - band.lo[offset + k] * gh
			up[k] = g.y2 - band.up[offset + k] * gh
		end
		if info.overlay then
			local fill = { c[1], c[2], c[3], T.overlay.fillAlpha }
			Paint.Band(xs, lo, up, n, fill, fill)
			Paint.Polyline(xs, up, n, mix(c, 1, T.overlay.lineLighten), T.overlay.lineWidth * L.gs)
		else
			local fill = { c[1], c[2], c[3], T.band.alpha }
			Paint.Band(xs, lo, up, n, fill, fill)
		end
	end
end

--- What sits over the whole graph: the value lines and their labels.
--- @param info table yLabels (4, bottom to top)
function Render.GraphFront(ctx, L, info)
	local Paint, C = ctx.paint, ctx.theme.color
	local g = L.graph
	local gs = L.gs
	local gh = g.y2 - g.y1

	-- The value lines sit over the bands, so the bands cannot hide them.
	for i = 1, 3 do
		local y = floor(g.y1 + gh * i / 4) + 0.5
		Paint.Line(g.x1, y, g.x2, y, C.valueLine)
	end

	local pad = 5 * gs
	for i = 1, 4 do
		AxisLabel(ctx, gs, info.yLabels[i], g.x1 + pad, g.y2 - gh * i / 4 + 3 * gs, 0, 0)
	end
	Paint.Flush(ctx.faces, FACE_ORDER, C.outline)
end

--- The crosshair's lines at (x, y). Drawn straight, every frame it shows, like its labels.
function Render.Crosshair(ctx, L, x, y)
	local Paint, C = ctx.paint, ctx.theme.color
	local g = L.graph
	local px, py = floor(x) + 0.5, floor(y) + 0.5
	Paint.Line(px, g.y1, px, g.y2, C.crosshair)
	Paint.Line(g.x1, py, g.x2, py, C.crosshair)
end

--- The crosshair's labels: the value at its height on the left edge, and the time beside it on
--- the bottom edge, left of the line when `timeLeft` (the side away from the tooltip). Drawn over
--- the tooltip: near the graph's right edge the time only fits where the tooltip is.
function Render.CrosshairLabels(ctx, L, x, y, value, time, timeLeft)
	local C = ctx.theme.color
	local g = L.graph
	local gs = L.gs
	local pad, gap = 5 * gs, 2 * gs
	local px, py = floor(x) + 0.5, floor(y) + 0.5
	AxisLabel(ctx, gs, value, g.x1 + pad, py - gap, 0, 1)
	AxisLabel(ctx, gs, time, timeLeft and px - gap or px + gap, g.y2 - 4 * gs, timeLeft and 1 or 0, 1, g.x1 + pad, g.x2 - pad)
	ctx.paint.Flush(ctx.faces, FACE_ORDER, C.outline)
end

--- The size of the window tooltip for these lines.
--- @param tip table names, values, colors
--- @return number width, number height
function Render.TooltipSize(ctx, L, tip)
	local S = ctx.theme.size
	local gs = L.gs
	local size = S.tipSize * gs
	local nameW, valueW = 0, 0
	for i = 1, #tip.names do
		nameW = max(nameW, ctx.measure('ui', tip.names[i], size))
		valueW = max(valueW, ctx.measure('num', tip.values[i], size))
	end
	local width = max(S.tipMinW * gs, (S.tipPadX * 2 + S.tipDot + S.tipDotGap + S.tipColGap) * gs + nameW + valueW)
	local height = (S.tipPadY * 2 + #tip.names * S.tipLineH) * gs
	return floor(width + 0.5), floor(height + 0.5)
end

--- The window tooltip with its top-left corner at (0, 0).
function Render.Tooltip(ctx, L, tip, width, height)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	local gs = L.gs
	Paint.RoundRect(0, 0, width, height, S.tipRadius * gs, C.tipFill)
	Paint.RoundOutline(0, 0, width, height, S.tipRadius * gs, C.tipEdge)
	local x, y = S.tipPadX * gs, S.tipPadY * gs
	local lineH, size = S.tipLineH * gs, S.tipSize * gs
	local dot = S.tipDot * gs
	for i = 1, #tip.names do
		local cy = y + lineH * (i - 0.5)
		Paint.Circle(x + dot / 2, cy, dot / 2, tip.colors[i])
		Paint.Text('ui', tip.names[i], x + dot + S.tipDotGap * gs, cy, size, C.tipName, 'vo')
		Paint.Text('num', tip.values[i], width - x, cy, size, C.tipValue, 'rvo')
	end
	Paint.Flush(ctx.faces, FACE_ORDER, C.outline)
end

-- The settings menu's rows: each dropdown's caption, then its options as chips.
local function drawSettings(ctx, L, M, hoverItem)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	for _, row in ipairs(M.rows) do
		Paint.Text('ui', row.caption, M.captionX, row.captionY, M.captionSize, C.menuCaption, 'vo')
	end
	for _, chip in ipairs(M.items) do
		local hovered = chip == hoverItem
		if chip.selected or hovered then
			Paint.RoundRect(chip.x1, chip.y1, chip.x2, chip.y2, S.dropRadius * L.hs, chip.selected and C.accentFill or C.menuItemHover)
		end
		local color = chip.selected and C.accent or (hovered and C.menuItemOn or C.menuItem)
		Paint.Text('ui', chip.option.short, chip.x1 + M.chipPadX, middle(chip), M.chipSize, color, 'vo')
	end
end

--- An open dropdown menu, or the settings menu (from Layout.Settings, with `rows`).
--- @param M table From Layout.Menu or Layout.Settings
--- @param hoverItem table|nil
function Render.Menu(ctx, L, M, hoverItem)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	local hs = L.hs
	local radius = S.menuRadius * hs
	-- A soft shadow: faint rings that stack darker towards the menu's edge.
	for i = S.menuShadow, 1, -1 do
		local e = i * hs
		Paint.RoundRect(M.x1 - e, M.y1 - e, M.x2 + e, M.y2 + e, radius + e, C.menuShadow)
	end
	Paint.RoundRect(M.x1, M.y1, M.x2, M.y2, radius, C.menuFill)
	Paint.RoundOutline(M.x1, M.y1, M.x2, M.y2, radius, C.menuEdge)
	if M.rows then
		drawSettings(ctx, L, M, hoverItem)
		Paint.Flush(ctx.faces, FACE_ORDER, C.outline)
		return
	end
	Paint.Text('ui', M.caption, M.captionX, M.captionY, M.captionSize, C.menuCaption, 'vo')
	for _, item in ipairs(M.items) do
		local hovered = item == hoverItem
		local selected = item.selected
		if hovered then
			Paint.RoundRect(item.x1, item.y1, item.x2, item.y2, S.itemRadius * hs, C.menuItemHover)
		end
		if selected then
			Paint.Tick(M.markX + 1 * hs, item.labelY - 3 * hs, 8 * hs, 6 * hs, C.accent, max(1, 1.5 * hs))
		end
		Paint.Text('ui', item.option.label, M.textX, item.labelY, M.labelSize, (hovered or selected) and C.menuItemOn or C.menuItem, 'vo')
		if item.option.hint then
			Paint.Text('ui', item.option.hint, M.textX, item.hintY, M.hintSize, C.menuHint, 'vo')
		end
	end
	Paint.Flush(ctx.faces, FACE_ORDER, C.outline)
end

Render.FACE_ORDER = FACE_ORDER
Render.mix = mix

return Render
