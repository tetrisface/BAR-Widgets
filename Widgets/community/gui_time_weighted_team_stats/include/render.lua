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

local function drawRow(ctx, L, row, data, hovered, view, columns)
	local Paint, T, C, S = ctx.paint, ctx.theme, ctx.theme.color, ctx.theme.size
	local ts = L.ts
	local W = L.width
	local team = data.color
	local stops = hovered and T.washHover or T.wash
	local swatch = S.swatch * ts
	local r = row.y2 >= L.height and floor(S.corner * L.s + 0.5) or 0

	if r >= 1 then
		-- A row at the panel's bottom edge, the last one or one that scrolls under it, follows the
		-- panel's rounded corners.
		local bottom = L.height
		local y = max(row.y1, bottom - r)
		Paint.Wash(0, row.y1, W, y, 0, W, stops, team)
		Paint.Wash(r, y, W - r, bottom, 0, W, stops, team)
		Paint.BottomCorner(W - r, y, r, false, Paint.WashEnd(stops, team))
		Paint.Rect(0, row.y1, swatch, y, team)
		if swatch > r then
			Paint.Rect(r, y, swatch, bottom, team)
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

local function drawTableHead(ctx, L, view, hover, columns)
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
end

--- The table's rows that show. Apart from the panel, as the widget cuts them at their body's
--- edges and redraws them alone when they scroll.
--- @param view table As for Render.Panel
function Render.Rows(ctx, L, view, hover, columns)
	for _, row in ipairs(L.rows) do
		local data = view.rows[row.index]
		if data then
			local lit = hover == row or (view.graphTeam ~= nil and data.team_id == view.graphTeam)
			drawRow(ctx, L, row, data, lit, view, columns)
		end
	end
	ctx.paint.Flush(ctx.faces, FACE_ORDER, ctx.theme.color.outline)
end

--- The scrollbar's thumb, over the rows' right edge. Drawn straight every frame it shows, as it
--- fades: allocation free.
--- @param alpha number 0..1
--- @param lit boolean Under the cursor or dragged
function Render.ScrollThumb(ctx, L, alpha, lit)
	local C, S = ctx.theme.color, ctx.theme.size
	local bar = L.scrollbar
	local x2 = L.width - floor(S.scrollInset * L.s + 0.5)
	local width = max(2, floor(S.scrollThumb * L.s + 0.5))
	ctx.paint.Tag(x2 - width, bar.thumbY1, x2, bar.thumbY2, lit and C.scrollThumbLit or C.scrollThumb, alpha)
end

--- The panel: background, header, tabs, empty note and the table's head. Its rows, the graph and
--- the edge go on top.
--- @param view table hasData, emptyText, graphVisible, tableVisible, activeStat, sortKey,
---   sortAscending, viewMode, rows = { { team_id, name, color, values } }, graphTeam (the team
---   hovered in the graph, whose row lights up)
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
		drawTableHead(ctx, L, view, hover, columns)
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

local function AxisLabelHeight(ctx, gs)
	local S = ctx.theme.size
	return floor(S.graphLabelSize * gs * S.lineHeight + 2 * S.axisPadY * gs + 0.5)
end

--- A graph axis label on a dark tag, so it reads over any band colour. `ax` and `ay` pick the
--- anchor: 0 puts the tag's left or top edge at (x, y), 1 its right or bottom edge. With
--- `minX` and `maxX`, the tag slides to stay between them. Allocation free, as the crosshair
--- draws its labels every frame.
local function AxisLabel(ctx, gs, text, x, y, ax, ay, minX, maxX)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	local size = S.graphLabelSize * gs
	local padX = floor(S.axisPadX * gs + 0.5)
	local w = AxisLabelWidth(ctx, gs, text)
	local h = AxisLabelHeight(ctx, gs)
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

-- Scratch edges for the bands and their anti-aliasing strips. Paint reads them as it draws, so
-- one set serves every band and every rebuild without allocating.
local LO, UP, THICK, NX, NY, AX, AY, BX, BY, OX, OY = {}, {}, {}, {}, {}, {}, {}, {}, {}, {}, {}

-- The normals of edge (xs, ys) at its samples into (nx, ny), in screen px and pointing down the
-- screen. Each is lengthened by its miter, so a strip along them keeps its width round a bend (at
-- most doubled, at the sharpest).
-- @param geo table n, pxPerX (xs are in time units), g, span
local function normals(geo, xs, ys, nx, ny)
	local n, pxPerX = geo.n, geo.pxPerX
	for k = 1, n do
		local a, b = max(1, k - 1), min(n, k + 1)
		local x1, y1 = (xs[k] - xs[a]) * pxPerX, ys[k] - ys[a]
		local x2, y2 = (xs[b] - xs[k]) * pxPerX, ys[b] - ys[k]
		local l1, l2 = math.sqrt(x1 * x1 + y1 * y1), math.sqrt(x2 * x2 + y2 * y2)
		x1, y1 = l1 > 0 and x1 / l1 or 0, l1 > 0 and y1 / l1 or 0
		x2, y2 = l2 > 0 and x2 / l2 or 0, l2 > 0 and y2 / l2 or 0
		-- The tangent halves the bend; time runs right, so (-ty, tx) points down the screen.
		local tx, ty = x1 + x2, y1 + y2
		local t = math.sqrt(tx * tx + ty * ty)
		if t < 1e-9 then
			tx, ty, t = 1, 0, 1
		end
		local mx, my = -ty / t, tx / t
		local cos = l1 > 0 and (my * x1 - mx * y1) or (my * x2 - mx * y2)
		nx[k], ny[k] = mx / max(0.5, cos), my / max(0.5, cos)
	end
	return nx, ny
end

-- Edge (xs, ys) moved `by` px along its normals into (ox, oy), down the screen when positive, and
-- kept in the graph. With `thick`, a band's thickness at each sample, it moves no further than that.
local function along(geo, xs, ys, nx, ny, by, thick, ox, oy)
	local pxPerX, g, span = geo.pxPerX, geo.g, geo.span
	for k = 1, geo.n do
		local d = thick and (by < 0 and -1 or 1) * min(math.abs(by), thick[k]) or by
		ox[k] = min(span, max(0, xs[k] + d * nx[k] / pxPerX))
		oy[k] = min(g.y2, max(g.y1, ys[k] + d * ny[k]))
	end
	return ox, oy
end

--- A shape's bands or lines over its samples `first`..`last` (counted over the whole graph;
--- default: all the shape has). Horizontally they sit in time, in windows from the first knot:
--- the caller stretches them over the graph's width, so now stays at its right edge as the
--- window in progress grows, without rebuilding them. Edges fade out over a pixel, as the
--- engine has no GL smoothing (gone since 104.0).
--- @param shape table|nil From GraphModel.Build
--- @param info table colors (by band; alpha scales the opacity), overlay
--- @param only number|nil The one band to draw; nil: all
function Render.GraphBands(ctx, L, shape, info, first, last, only)
	if not shape then
		return
	end
	local Paint, T = ctx.paint, ctx.theme
	local g = L.graph
	local gh = g.y2 - g.y1
	local f = T.band.feather
	first = first or shape.firstSample
	last = last or shape.firstSample + shape.samples - 1
	local n = last - first + 1
	if n < 2 then
		return
	end
	local span = Render.GraphSpan(shape)
	local geo = { n = n, pxPerX = (g.x2 - g.x1) / span, g = g, span = span }
	local offset = first - shape.firstSample
	local xs = {}
	for k = 1, n do
		xs[k] = sampleTime(shape, first + k - 1)
	end
	local lo, up = LO, UP
	for b = only or 1, only or #shape.bands do
		local band, c = shape.bands[b], info.colors[b]
		for k = 1, n do
			lo[k] = g.y2 - band.lo[offset + k] * gh
			up[k] = g.y2 - band.up[offset + k] * gh
			THICK[k] = lo[k] - up[k]
		end
		if info.overlay then
			local fill = { c[1], c[2], c[3], T.overlay.fillAlpha * c[4] }
			Paint.Band(xs, lo, up, n, fill, fill)
			-- The line as a strip with a fading pixel either side, as wide overall as a GL line.
			local line = mix(c, 1, T.overlay.lineLighten, c[4])
			local clear = { line[1], line[2], line[3], 0 }
			local half = max(0, T.overlay.lineWidth * L.gs - f) / 2
			local nx, ny = normals(geo, xs, up, NX, NY)
			local ax, ay = along(geo, xs, up, nx, ny, -half, nil, AX, AY)
			local bx, by = along(geo, xs, up, nx, ny, half, nil, BX, BY)
			Paint.Ribbon(bx, by, ax, ay, n, line, line)
			local ox, oy = along(geo, xs, up, nx, ny, half + f, nil, OX, OY)
			Paint.Ribbon(ox, oy, bx, by, n, clear, line)
			ox, oy = along(geo, xs, up, nx, ny, -half - f, nil, OX, OY)
			Paint.Ribbon(ax, ay, ox, oy, n, line, clear)
		else
			local fill = { c[1], c[2], c[3], T.band.alpha * c[4] }
			local clear = { c[1], c[2], c[3], 0 }
			Paint.Band(xs, lo, up, n, fill, fill)
			-- Each band fades out over the one below, drawn before it; the top one, or one drawn
			-- alone, over what is above it too.
			if b > 1 then
				local nx, ny = normals(geo, xs, lo, NX, NY)
				local ox, oy = along(geo, xs, lo, nx, ny, f, THICK, OX, OY)
				Paint.Ribbon(ox, oy, xs, lo, n, clear, fill)
			end
			if b == #shape.bands or only then
				local nx, ny = normals(geo, xs, up, NX, NY)
				local ox, oy = along(geo, xs, up, nx, ny, -f, THICK, OX, OY)
				Paint.Ribbon(xs, up, ox, oy, n, fill, clear)
			end
		end
	end
end

-- Where the share lines' tags go: each hangs under its line, pushed down clear of the one above
-- where lines run close, then pulled up clear of the one below to stay in the graph.
-- @param shares table[] Bottom to top
local function shareTagTops(L, shares, drop, h, gap)
	local g = L.graph
	local gh = g.y2 - g.y1
	local tops = {}
	local below = -math.huge
	for k = #shares, 1, -1 do
		tops[k] = max(floor(g.y2 - shares[k].y * gh + drop + 0.5), below)
		below = tops[k] + h + gap
	end
	local limit = g.y2 - h
	for k = 1, #shares do
		tops[k] = min(tops[k], limit)
		limit = tops[k] - h - gap
	end
	return tops
end

--- What sits over the whole graph: the value lines with their scale, and the share lines with
--- their shares. A scale tag the share tags would cover gives way to them.
--- @param info table yLabels (4, bottom to top; nil: no scale)
--- @param shares table[]|nil { y (0..1 of the graph), label }, bottom to top
function Render.GraphFront(ctx, L, info, shares)
	local Paint, C = ctx.paint, ctx.theme.color
	local g = L.graph
	local gs = L.gs
	local gh = g.y2 - g.y1
	local pad, drop, gap = 5 * gs, 3 * gs, gs
	local h = AxisLabelHeight(ctx, gs)
	shares = shares or {}

	-- The lines sit over the bands, so the bands cannot hide them.
	if info.yLabels then
		for i = 1, 3 do
			local y = floor(g.y1 + gh * i / 4) + 0.5
			Paint.Line(g.x1, y, g.x2, y, C.valueLine)
		end
	end
	for _, share in ipairs(shares) do
		local y = floor(g.y2 - share.y * gh) + 0.5
		Paint.Line(g.x1, y, g.x2, y, C.shareLine)
	end

	local tops = shareTagTops(L, shares, drop, h, gap)
	if info.yLabels then
		for i = 1, 4 do
			local top = floor(g.y2 - gh * i / 4 + drop + 0.5)
			local covered = false
			for _, shareTop in ipairs(tops) do
				covered = covered or (top < shareTop + h + gap and shareTop < top + h + gap)
			end
			if not covered then
				AxisLabel(ctx, gs, info.yLabels[i], g.x1 + pad, top, 0, 0)
			end
		end
	end
	for k, share in ipairs(shares) do
		AxisLabel(ctx, gs, share.label, g.x1 + pad, tops[k], 0, 0)
	end
	Paint.Flush(ctx.faces, FACE_ORDER, C.outline)
end

--- The crosshair's lines at (x, y), or only the upright one without `y`. Drawn straight, every
--- frame it shows, like its labels.
function Render.Crosshair(ctx, L, x, y)
	local Paint, C = ctx.paint, ctx.theme.color
	local g = L.graph
	local px = floor(x) + 0.5
	Paint.Line(px, g.y1, px, g.y2, C.crosshair)
	if y then
		local py = floor(y) + 0.5
		Paint.Line(g.x1, py, g.x2, py, C.crosshair)
	end
end

--- The crosshair's labels: the value at its height on the left edge (none without `value`), and
--- the time beside it on the bottom edge, left of the line when `timeLeft` (the side away from
--- the band's tag).
function Render.CrosshairLabels(ctx, L, x, y, value, time, timeLeft)
	local C = ctx.theme.color
	local g = L.graph
	local gs = L.gs
	local pad, gap = 5 * gs, 2 * gs
	local px, py = floor(x) + 0.5, floor(y) + 0.5
	if value then
		AxisLabel(ctx, gs, value, g.x1 + pad, py - gap, 0, 1)
	end
	AxisLabel(ctx, gs, time, timeLeft and px - gap or px + gap, g.y2 - 4 * gs, timeLeft and 1 or 0, 1, g.x1 + pad, g.x2 - pad)
	ctx.paint.Flush(ctx.faces, FACE_ORDER, C.outline)
end

--- Fit the hovered band's tag: its name cut to half the graph's width, and the tag's width.
--- @param tag table name, value
function Render.FitBandTag(ctx, L, tag)
	local S = ctx.theme.size
	local gs = L.gs
	local size = S.graphLabelSize * gs
	tag.name = Render.Fit(ctx, 'strong', tag.name, size, (L.graph.x2 - L.graph.x1) / 2)
	tag.width = floor(ctx.measure('strong', tag.name, size) + ctx.measure('num', tag.value, size)
		+ (2 * S.axisPadX + S.tagValueGap) * gs + 0.5)
end

--- The hovered band's tag at the crosshair `x`: its name and value beside the line, level with
--- the band's middle there, and on a Lines graph a dot where the line crosses. Right of the line
--- unless `left`, and above the crosshair's time when `overTime` (the time is on its side).
--- Allocation free, as it follows the crosshair every frame.
--- @param tag table name, value, color, width, lo and up (0..1 of the graph; equal on a line)
function Render.BandTag(ctx, L, x, tag, left, overTime)
	local Paint, C, S = ctx.paint, ctx.theme.color, ctx.theme.size
	local g, gs = L.graph, L.gs
	local gh = g.y2 - g.y1
	local top, low = floor(g.y2 - tag.up * gh + 0.5), floor(g.y2 - tag.lo * gh + 0.5)
	local px = floor(x)
	if top == low then
		local r = S.tagDot * gs
		Paint.Circle(px + 0.5, top, r + 1, C.outline)
		Paint.Circle(px + 0.5, top, r, tag.color)
	end

	local h = AxisLabelHeight(ctx, gs)
	local w = tag.width
	local gap = floor(S.tagGap * gs + 0.5)
	local x1 = left and px - gap - w or px + 1 + gap
	-- The time's tag sits on the bottom edge as CrosshairLabels places it.
	local bottom = overTime and g.y2 - 6 * gs - h or g.y2 - gs
	local y1 = floor(min(max((top + low - h) / 2, g.y1 + gs), bottom - h) + 0.5)
	Paint.Tag(x1, y1, x1 + w, y1 + h, C.axisFill)
	local size, padX = S.graphLabelSize * gs, floor(S.axisPadX * gs + 0.5)
	Paint.Text('strong', tag.name, x1 + padX, y1 + h / 2, size, C.name, 'vo')
	Paint.Text('num', tag.value, x1 + w - padX, y1 + h / 2, size, C.axisText, 'rvo')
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
