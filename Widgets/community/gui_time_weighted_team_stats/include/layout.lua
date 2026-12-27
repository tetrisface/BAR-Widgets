-- Where everything sits in the panel, and what the cursor is over. Pure Lua: no Spring or GL.
-- Coordinates are pixels from the panel's top-left corner, y growing downwards.
-- Text is measured through the `measure(face, text, size)` function the caller passes in.

local floor, max, min = math.floor, math.max, math.min

local function round(v)
	return floor(v + 0.5)
end

local function inside(r, x, y)
	return x >= r.x1 and x < r.x2 and y >= r.y1 and y < r.y2
end

local Layout = {}

Layout.inside = inside

local TableHeight

local TITLE = 'Time Weighted Team Stats'
local SHORT_TITLE = 'TWTS'
local MIN_ROWS = 3 -- rows a table too tall for the screen still shows, however low the panel sits

local function addTarget(L, target)
	local n = #L.targets + 1
	target.uid = n
	L.targets[n] = target
	return target
end

local function layoutHeader(L, spec, size, measure)
	local hs = L.hs
	local width = L.width
	local headerH = round(size.headerH * hs)
	local cy = headerH / 2
	L.header = { x1 = 0, y1 = 0, x2 = width, y2 = headerH }

	-- Toggles and close, right to left.
	local t = round(size.toggle * hs)
	local x = width - round(size.headPadR * hs)
	local ty1 = round(cy - t / 2)
	local toggles = {}
	for i, id in ipairs({ 'close', 'tableVisible', 'graphVisible' }) do
		local r = { kind = id == 'close' and 'close' or 'toggle', id = id, x1 = x - t, y1 = ty1, x2 = x, y2 = ty1 + t }
		toggles[4 - i] = r
		x = r.x1 - round(size.toggleGap * hs)
	end
	L.toggles = toggles

	-- Dropdown buttons, right to left, ending a gap before the toggles. When they do not all fit,
	-- they fold into one settings button, which opens like a dropdown with all of them inside.
	local right = toggles[1].x1 - round(size.headGap * hs)
	local titleX = round(size.headPadL * hs)
	local dropH = round(size.dropH * hs)
	local dy1 = round(cy - dropH / 2)
	local textSize = size.dropSize * hs
	local padX, chevW, chevGap = size.dropPadX * hs, size.chevW * hs, size.chevGap * hs
	local drops = {}
	x = right
	for i = #spec.dropdowns, 1, -1 do
		local d = spec.dropdowns[i]
		local label = d.options[d.selected].short
		local w = round(padX + measure('ui', label, textSize) + chevGap + chevW + padX)
		drops[i] = {
			kind = 'drop', index = i, id = d.id, label = label, textSize = textSize,
			x1 = x - w, y1 = dy1, x2 = x, y2 = dy1 + dropH,
			textX = x - w + padX, chevX = x - padX - chevW,
		}
		x = x - w - round(size.dropGap * hs)
	end
	if drops[1] and drops[1].x1 < titleX then
		drops = {}
		L.settings = { kind = 'drop', index = 'settings', id = 'settings', x1 = right - t, y1 = ty1, x2 = right, y2 = ty1 + t }
	end
	L.drops = drops

	-- The title shortens, then steps aside, when the panel is too narrow for it and the controls.
	local titleSize = size.titleSize * hs
	local room = (drops[1] or L.settings or toggles[1]).x1 - size.headGap * hs - titleX
	local text
	if measure('strong', TITLE, titleSize) <= room then
		text = TITLE
	elseif measure('strong', SHORT_TITLE, titleSize) <= room then
		text = SHORT_TITLE
	end
	L.title = { text = text, x = titleX, y = cy, size = titleSize }

	addTarget(L, L.header).kind = 'move'
	for _, d in ipairs(drops) do
		addTarget(L, d)
	end
	if L.settings then
		addTarget(L, L.settings)
	end
	for _, tg in ipairs(toggles) do
		addTarget(L, tg)
	end
	return headerH
end

local function layoutColumns(L, spec, size)
	local ts = L.ts
	local available = L.width - size.rowPadR * ts
	local fixed, statCount = 0, 0
	for _, column in ipairs(spec.columns) do
		if column.fixed then
			fixed = fixed + size[column.fixed] * ts
		else
			statCount = statCount + 1
		end
	end
	local rest = max(0, available - fixed)
	local fraction = rest / (statCount + 2)
	local nameW = min(rest, max(size.nameMinW * ts, 2 * fraction))
	local statW = statCount > 0 and (rest - nameW) / statCount or 0

	L.nameCol = { x1 = 0, x2 = round(nameW) }
	local cols = {}
	local x = nameW
	for i, column in ipairs(spec.columns) do
		local w = column.fixed and size[column.fixed] * ts or statW
		cols[i] = { x1 = round(x), x2 = round(x + w) }
		x = x + w
	end
	L.cols = cols
end

local function layoutTable(L, spec, size, y)
	local ts = L.ts
	local width = L.width

	local viewsH = round(size.viewsH * ts)
	local views = { x1 = 0, y1 = y, x2 = width, y2 = y + viewsH, items = {} }
	for i, view in ipairs(spec.views) do
		local item = { kind = 'view', mode = view.mode, label = view.label,
			x1 = round((i - 1) * width / #spec.views), y1 = y, x2 = round(i * width / #spec.views), y2 = y + viewsH }
		views.items[i] = item
		addTarget(L, item)
	end
	L.views = views
	y = y + viewsH

	local theadH = round(size.theadH * ts)
	L.thead = { x1 = 0, y1 = y, x2 = width, y2 = y + theadH }
	layoutColumns(L, spec, size)
	local cells = {}
	for i, column in ipairs(spec.columns) do
		local c = L.cols[i]
		if column.info then
			cells[i] = addTarget(L, { kind = 'info', key = column.key, info = column.info, title = column.label, x1 = c.x1, y1 = y, x2 = c.x2, y2 = y + theadH })
		else
			cells[i] = addTarget(L, { kind = 'stat', key = column.key, x1 = c.x1, y1 = y, x2 = c.x2, y2 = y + theadH })
		end
	end
	L.theadCells = cells
	y = y + theadH

	-- The rows' body ends at the screen's bottom edge when the rows do not all fit above it: they
	-- scroll in it.
	local rowH, rowGap = size.rowH * ts, size.rowGap * ts
	local full = TableHeight(spec, size, ts) - viewsH - theadH
	local bottom = round(y + full)
	local least = round(y + min(full, MIN_ROWS * (rowH + rowGap)))
	local body = {
		x1 = 0, y1 = y, x2 = width, y2 = max(least, min(bottom, floor(spec.maxBottom or bottom))),
		groupSizes = spec.groupSizes, rowH = rowH, rowGap = rowGap, groupGap = size.groupGap * ts,
	}
	body.scrollMax = bottom - body.y2
	L.body = body
	if body.scrollMax > 0 then
		-- The scrollbar's strip ends above the resize grip, which sits in the same corner.
		local s = L.s
		L.scrollbar = addTarget(L, {
			kind = 'scroll', minThumb = round(size.scrollMinThumb * s),
			x1 = width - round(size.scrollHit * s), y1 = y, x2 = width, y2 = max(y, body.y2 - round(size.gripHit * s)),
		})
	end
	Layout.Scroll(L, spec.scroll or 0)
	return body.y2
end

--- Place the table's rows, moved up by `scroll` pixels: at most as far as its body hides rows.
--- Only the rows that show are placed; `index` is a row's place in the whole list.
function Layout.Scroll(L, scroll)
	local body = L.body
	scroll = round(max(0, min(scroll, body.scrollMax)))
	body.scroll = scroll

	local rows = {}
	local index, y = 0, body.y1 - scroll
	for g, count in ipairs(body.groupSizes) do
		if g > 1 and count > 0 and index > 0 then
			y = y + body.groupGap
		end
		for i = 1, count do
			if i > 1 then
				y = y + body.rowGap
			end
			index = index + 1
			local y1, y2 = round(y), round(y + body.rowH)
			if y2 > body.y1 and y1 < body.y2 then
				rows[#rows + 1] = { kind = 'row', index = index, group = g, x1 = 0, y1 = y1, x2 = L.width, y2 = y2 }
			end
			y = y + body.rowH
		end
	end
	L.rows = rows

	-- The thumb is as long as the share of the rows that shows, and as far down as the scroll.
	local bar = L.scrollbar
	if bar then
		local track = bar.y2 - bar.y1
		local shown = body.y2 - body.y1
		local length = min(track, max(bar.minThumb, round(track * shown / (shown + body.scrollMax))))
		bar.thumbY1 = bar.y1 + round((track - length) * scroll / body.scrollMax)
		bar.thumbY2 = bar.thumbY1 + length
	end
end

--- The scroll that puts the top of the scrollbar's thumb at `y`.
function Layout.ThumbScroll(L, y)
	local bar = L.scrollbar
	local travel = bar.y2 - bar.y1 - (bar.thumbY2 - bar.thumbY1)
	return travel > 0 and (y - bar.y1) / travel * L.body.scrollMax or 0
end

--- Height of the views strip, the column header and the rows, as layoutTable places them.
TableHeight = function(spec, size, ts)
	local h, rows = round(size.viewsH * ts) + round(size.theadH * ts), 0
	for g, count in ipairs(spec.groupSizes) do
		if g > 1 and count > 0 and rows > 0 then
			h = h + size.groupGap * ts
		end
		for i = 1, count do
			if i > 1 then
				h = h + size.rowGap * ts
			end
			h = h + size.rowH * ts
			rows = rows + 1
		end
	end
	return h
end

--- Lay the panel out.
--- @param spec table width, heightRequest, scale, fontScales{header,graph,table}, hasData,
---   graphVisible, tableVisible, dropdowns, tabs, views, columns, groupSizes, maxBottom (the
---   lowest y the panel may reach, the screen's bottom edge; nil: no limit), scroll (of the
---   table's rows, in pixels)
--- @param size table Theme sizes
--- @param measure fun(face: string, text: string, size: number): number
--- @return table L
function Layout.Compute(spec, size, measure)
	local fs = spec.fontScales
	local L = {
		width = spec.width,
		s = spec.scale,
		hs = spec.scale * fs.header,
		gs = spec.scale * fs.graph,
		ts = spec.scale * fs.table,
		targets = {},
		rows = {},
		cols = {},
	}
	local grip = { kind = 'grip' }
	addTarget(L, grip) -- first, so it wins over the row under it

	local y = layoutHeader(L, spec, size, measure)

	if not spec.hasData then
		local emptyH = round(size.emptyH * L.hs)
		L.empty = { x1 = 0, y1 = y, x2 = L.width, y2 = y + emptyH }
		y = y + emptyH
	else
		local tabsH = round(size.tabsH * L.hs)
		local tabs = { x1 = 0, y1 = y, x2 = L.width, y2 = y + tabsH, items = {} }
		for i, tab in ipairs(spec.tabs) do
			local item = { kind = 'stat', key = tab.key, label = tab.label,
				x1 = round((i - 1) * L.width / #spec.tabs), y1 = y, x2 = round(i * L.width / #spec.tabs), y2 = y + tabsH }
			tabs.items[i] = item
			addTarget(L, item)
		end
		L.tabs = tabs
		y = y + tabsH
	end

	local graphShown = spec.hasData and spec.graphVisible
	local tableShown = spec.hasData and spec.tableVisible
	if graphShown then
		-- The graph is the one flexible part: it takes what the requested height leaves over, down
		-- to the screen's bottom edge.
		local tableH = tableShown and TableHeight(spec, size, L.ts) or 0
		local bottom = min(spec.heightRequest, spec.maxBottom or spec.heightRequest)
		local graphH = max(round(size.graphMinH * L.s), round(bottom - y - tableH))
		L.graph = addTarget(L, { kind = 'graph', x1 = 0, y1 = y, x2 = L.width, y2 = y + graphH })
		y = y + graphH
	end
	if tableShown then
		y = layoutTable(L, spec, size, y)
	end

	L.height = y
	L.heightIsExplicit = graphShown

	local hit = round(size.gripHit * L.s)
	grip.x1, grip.y1, grip.x2, grip.y2 = L.width - hit, y - hit, L.width, y
	L.grip = grip

	L.panel = addTarget(L, { kind = 'panel', x1 = 0, y1 = 0, x2 = L.width, y2 = y })
	return L
end

--- The target under a point: the grip first, then the controls, cells and rows, then the
--- header's free space (which moves the panel), then the panel itself.
--- @return table|nil target
function Layout.Hit(L, x, y)
	if not inside(L.panel, x, y) then
		return nil
	end
	local targets = L.targets
	for i = 1, #targets do
		local t = targets[i]
		if t.kind ~= 'move' and t.kind ~= 'panel' and inside(t, x, y) then
			return t
		end
	end
	-- A row counts only where its body shows it.
	if L.body and inside(L.body, x, y) then
		local rows = L.rows
		for i = 1, #rows do
			if inside(rows[i], x, y) then
				return rows[i]
			end
		end
	end
	if inside(L.header, x, y) then
		return L.header
	end
	return L.panel
end

-- A menu's top-left corner: under its button, or above it when there is no room below;
-- right-aligned with the button when it would leave the panel, but never past `minLeft` (the
-- screen's left edge). Also returns the bridge, the gap to the button as wide as the menu, so a
-- diagonal path to a far item keeps the menu open. It lies below the button row, so it never
-- hides a neighbouring button.
local function placeMenu(L, button, width, height, size, maxBottom, minLeft)
	local gap = round(size.menuGap * L.hs)
	local x1 = button.x1
	if x1 + width > L.width then
		x1 = max(minLeft or -math.huge, button.x2 - width)
	end
	local y1 = button.y2 + gap
	if y1 + height > maxBottom then
		y1 = button.y1 - gap - height
	end
	local bridgeX1, bridgeX2 = min(x1, button.x1), max(x1 + width, button.x2)
	local bridge = y1 > button.y2
		and { x1 = bridgeX1, y1 = button.y2, x2 = bridgeX2, y2 = y1 }
		or { x1 = bridgeX1, y1 = y1 + height, x2 = bridgeX2, y2 = button.y1 }
	return x1, y1, bridge
end

--- A dropdown's menu, placed by its button.
--- @param drop table The button from L.drops
--- @param dropdown table { id, caption, options, selected }
--- @param maxBottom number Lowest y the menu may reach
--- @param minLeft number|nil Leftmost x the menu may reach
--- @return table M
function Layout.Menu(L, drop, dropdown, size, measure, maxBottom, minLeft)
	local hs = L.hs
	local lineH = size.lineHeight
	local labelSize, hintSize, captionSize = size.itemLabelSize * hs, size.itemHintSize * hs, size.captionSize * hs
	local padX, itemPadX, itemPadY = size.menuPadX * hs, size.itemPadX * hs, size.itemPadY * hs
	local markW = (size.itemMark + size.itemMarkGap) * hs

	local textW = measure('ui', dropdown.caption:upper(), captionSize)
	for _, option in ipairs(dropdown.options) do
		textW = max(textW, measure('ui', option.label, labelSize) + markW)
		if option.hint then
			textW = max(textW, measure('ui', option.hint, hintSize) + markW)
		end
	end
	local width = round(max(size.menuMinW * hs, padX * 2 + itemPadX * 2 + textW))

	local captionH = (size.captionPadTop + size.captionPadBottom) * hs + captionSize * lineH
	local items = {}
	local y = captionH
	for i, option in ipairs(dropdown.options) do
		local h = itemPadY * 2 + labelSize * lineH
		if option.hint then
			h = h + size.itemHintGap * hs + hintSize * lineH
		end
		local labelY = y + itemPadY + labelSize * lineH / 2
		items[i] = {
			dropdownId = dropdown.id, option = option, selected = i == dropdown.selected,
			x1 = padX, y1 = round(y), x2 = width - padX, y2 = round(y + h),
			labelY = labelY, hintY = option.hint and (labelY + labelSize * lineH / 2 + size.itemHintGap * hs + hintSize * lineH / 2),
		}
		y = y + h
	end
	local height = round(y + size.menuPadBottom * hs)

	local x1, y1, bridge = placeMenu(L, drop, width, height, size, maxBottom, minLeft)
	for _, item in ipairs(items) do
		item.x1, item.x2 = x1 + item.x1, x1 + item.x2
		item.y1, item.y2 = y1 + item.y1, y1 + item.y2
		item.labelY = y1 + item.labelY
		item.hintY = item.hintY and y1 + item.hintY
	end
	return {
		drop = drop, dropdown = dropdown, items = items, bridge = bridge,
		x1 = x1, y1 = y1, x2 = x1 + width, y2 = y1 + height,
		caption = dropdown.caption:upper(), captionSize = captionSize,
		captionX = x1 + padX + itemPadX, captionY = y1 + size.captionPadTop * hs + captionSize * lineH / 2,
		labelSize = labelSize, hintSize = hintSize, markX = x1 + padX + itemPadX, textX = x1 + padX + itemPadX + markW,
	}
end

--- The settings button's menu: a row per dropdown, its caption and then its options as chips
--- that wrap within `settingsChipsW`. Holds, hit-tests and applies like a dropdown's menu.
--- @param button table L.settings
--- @param dropdowns table[] Controls.Dropdowns result
--- @param maxBottom number Lowest y the menu may reach
--- @param minLeft number|nil Leftmost x the menu may reach
--- @return table M With `rows` ({ caption, captionY }) and every chip in `items`
function Layout.Settings(L, button, dropdowns, size, measure, maxBottom, minLeft)
	local hs = L.hs
	local captionSize, chipSize = size.captionSize * hs, size.dropSize * hs
	local edge = round((size.menuPadX + size.itemPadX) * hs)
	local pad = round(size.settingsPad * hs)
	local chipPadX = size.dropPadX * hs
	local chipH = round(size.dropH * hs)
	local chipGap = round(size.dropGap * hs)
	local rowGap = round(size.settingsRowGap * hs)

	local captionW = 0
	for _, d in ipairs(dropdowns) do
		captionW = max(captionW, measure('ui', d.caption:upper(), captionSize))
	end
	local chipsX = round(edge + captionW + size.headGap * hs)
	local wrapX = chipsX + round(size.settingsChipsW * hs)

	local rows, items = {}, {}
	local right = chipsX
	local y = pad
	for i, d in ipairs(dropdowns) do
		rows[i] = { caption = d.caption:upper(), captionY = y + chipH / 2 }
		local x = chipsX
		for j, option in ipairs(d.options) do
			local w = round(chipPadX * 2 + measure('ui', option.short, chipSize))
			if x > chipsX and x + w > wrapX then
				x, y = chipsX, y + chipH + chipGap
			end
			items[#items + 1] = {
				dropdownId = d.id, option = option, selected = j == d.selected,
				x1 = x, y1 = y, x2 = x + w, y2 = y + chipH,
			}
			right = max(right, x + w)
			x = x + w + chipGap
		end
		y = y + chipH + rowGap
	end
	local width = right + edge
	local height = y - rowGap + pad

	local x1, y1, bridge = placeMenu(L, button, width, height, size, maxBottom, minLeft)
	for _, item in ipairs(items) do
		item.x1, item.x2 = x1 + item.x1, x1 + item.x2
		item.y1, item.y2 = y1 + item.y1, y1 + item.y2
	end
	for _, row in ipairs(rows) do
		row.captionY = y1 + row.captionY
	end
	return {
		drop = button, rows = rows, items = items, bridge = bridge,
		x1 = x1, y1 = y1, x2 = x1 + width, y2 = y1 + height,
		captionX = x1 + edge, captionSize = captionSize, chipSize = chipSize, chipPadX = chipPadX,
	}
end

--- Whether a point keeps a menu open: on the menu, its button, or the gap between them.
function Layout.MenuHolds(M, x, y)
	return inside(M, x, y) or inside(M.drop, x, y) or inside(M.bridge, x, y)
end

--- The menu item under a point, or nil.
function Layout.MenuItem(M, x, y)
	for _, item in ipairs(M.items) do
		if inside(item, x, y) then
			return item
		end
	end
	return nil
end

return Layout
