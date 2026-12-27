-- GL drawing helpers in panel coordinates: pixels from the panel's top-left corner, y growing
-- downwards. The caller translates to the panel's top-left corner on screen, so a point (x, y)
-- lands at GL (x, -y).
-- Text is queued and printed one face at a time by Flush, after the shapes, so it sits on top.

local glColor = gl.Color
local glRect = gl.Rect
local glBeginEnd = gl.BeginEnd
local glVertex = gl.Vertex
local glLineWidth = gl.LineWidth
local GL_QUADS = GL.QUADS
local GL_TRIANGLES = GL.TRIANGLES
local GL_TRIANGLE_FAN = GL.TRIANGLE_FAN
local GL_TRIANGLE_STRIP = GL.TRIANGLE_STRIP
local GL_LINES = GL.LINES
local GL_LINE_STRIP = GL.LINE_STRIP
local GL_LINE_LOOP = GL.LINE_LOOP

local cos, sin, pi, max, min, floor = math.cos, math.sin, math.pi, math.max, math.min, math.floor

local ARC_STEPS = 6

local Paint = {}

local function lerp(a, b, t)
	return a + (b - a) * t
end

local function setColor(c, alphaScale)
	glColor(c[1], c[2], c[3], (c[4] or 1) * (alphaScale or 1))
end

function Paint.Rect(x1, y1, x2, y2, c)
	setColor(c)
	glRect(x1, -y2, x2, -y1)
end

--- A small whole-pixel rectangle with its corner pixels cut, which reads as slightly rounded.
--- Unlike RoundRect it allocates nothing, so it suits shapes drawn every frame.
function Paint.Tag(x1, y1, x2, y2, c, alphaScale)
	setColor(c, alphaScale)
	glRect(x1 + 1, -y2, x2 - 1, -y1)
	glRect(x1, -(y2 - 1), x1 + 1, -(y1 + 1))
	glRect(x2 - 1, -(y2 - 1), x2, -(y1 + 1))
end

local function quadVertical(x1, y1, x2, y2, top, bottom)
	glColor(top[1], top[2], top[3], top[4] or 1)
	glVertex(x1, -y1)
	glVertex(x2, -y1)
	glColor(bottom[1], bottom[2], bottom[3], bottom[4] or 1)
	glVertex(x2, -y2)
	glVertex(x1, -y2)
end

--- A rectangle shading from `top` to `bottom`.
function Paint.VerticalGradient(x1, y1, x2, y2, top, bottom)
	glBeginEnd(GL_QUADS, quadVertical, x1, y1, x2, y2, top, bottom)
end

-- The outline of a rounded rectangle, clockwise from the top-left corner's start. Corners set to
-- false stay square.
local function roundedOutline(x1, y1, x2, y2, r, tl, tr, br, bl)
	r = min(r, (x2 - x1) / 2, (y2 - y1) / 2)
	local points = {}
	local function corner(cx, cy, from, rounded, sx, sy)
		if not rounded or r <= 0 then
			points[#points + 1] = sx
			points[#points + 1] = sy
			return
		end
		for i = 0, ARC_STEPS do
			local a = from + (pi / 2) * i / ARC_STEPS
			points[#points + 1] = cx + cos(a) * r
			points[#points + 1] = cy + sin(a) * r
		end
	end
	-- Angles in screen terms (y down): pi is left, 3pi/2 is up.
	corner(x1 + r, y1 + r, pi, tl, x1, y1)
	corner(x2 - r, y1 + r, pi * 1.5, tr, x2, y1)
	corner(x2 - r, y2 - r, 0, br, x2, y2)
	corner(x1 + r, y2 - r, pi * 0.5, bl, x1, y2)
	return points
end

local function fanVertical(points, cx, cy, y1, y2, top, bottom)
	local h = max(y2 - y1, 1e-6)
	local function vertex(x, y)
		local t = (y - y1) / h
		glColor(lerp(top[1], bottom[1], t), lerp(top[2], bottom[2], t), lerp(top[3], bottom[3], t),
			lerp(top[4] or 1, bottom[4] or 1, t))
		glVertex(x, -y)
	end
	vertex(cx, cy)
	for i = 1, #points, 2 do
		vertex(points[i], points[i + 1])
	end
	vertex(points[1], points[2])
end

--- A rounded rectangle, plain or shading from `top` to `bottom`. Corner flags default to rounded.
function Paint.RoundRect(x1, y1, x2, y2, r, top, bottom, tl, tr, br, bl)
	if x2 <= x1 or y2 <= y1 then
		return
	end
	local points = roundedOutline(x1, y1, x2, y2, r, tl ~= false, tr ~= false, br ~= false, bl ~= false)
	glBeginEnd(GL_TRIANGLE_FAN, fanVertical, points, (x1 + x2) / 2, (y1 + y2) / 2, y1, y2, top, bottom or top)
end

local function loop(points)
	for i = 1, #points, 2 do
		glVertex(points[i], -points[i + 1])
	end
end

--- The one-pixel edge just inside a rounded rectangle.
function Paint.RoundOutline(x1, y1, x2, y2, r, c)
	setColor(c)
	glLineWidth(1)
	glBeginEnd(GL_LINE_LOOP, loop, roundedOutline(x1 + 0.5, y1 + 0.5, x2 - 0.5, y2 - 0.5, r, true, true, true, true))
end

local function segment(x1, y1, x2, y2)
	glVertex(x1, -y1)
	glVertex(x2, -y2)
end

function Paint.Line(x1, y1, x2, y2, c, width)
	setColor(c)
	glLineWidth(width or 1)
	glBeginEnd(GL_LINES, segment, x1, y1, x2, y2)
end

local function dashes(x1, y1, x2, y2, dash, gap)
	local horizontal = y1 == y2
	local length = horizontal and (x2 - x1) or (y2 - y1)
	local at = 0
	while at < length do
		local stop = min(at + dash, length)
		if horizontal then
			glVertex(x1 + at, -y1)
			glVertex(x1 + stop, -y1)
		else
			glVertex(x1, -(y1 + at))
			glVertex(x1, -(y1 + stop))
		end
		at = stop + gap
	end
end

--- A dashed horizontal or vertical line.
function Paint.DashedLine(x1, y1, x2, y2, dash, gap, c)
	setColor(c)
	glLineWidth(1)
	glBeginEnd(GL_LINES, dashes, x1, y1, x2, y2, dash, gap)
end

local function triangle(ax, ay, bx, by, cx, cy)
	glVertex(ax, -ay)
	glVertex(bx, -by)
	glVertex(cx, -cy)
end

--- A small triangle pointing down (`down` true) or up, centred on (cx, cy).
function Paint.Arrow(cx, cy, w, h, down, c, alphaScale)
	setColor(c, alphaScale)
	local top, bottom = cy - h / 2, cy + h / 2
	if down then
		glBeginEnd(GL_TRIANGLES, triangle, cx - w / 2, top, cx + w / 2, top, cx, bottom)
	else
		glBeginEnd(GL_TRIANGLES, triangle, cx - w / 2, bottom, cx + w / 2, bottom, cx, top)
	end
end

local function disc(cx, cy, r, steps)
	glVertex(cx, -cy)
	for i = 0, steps do
		local a = 2 * pi * i / steps
		glVertex(cx + cos(a) * r, -(cy + sin(a) * r))
	end
end

function Paint.Circle(cx, cy, r, c)
	setColor(c)
	glBeginEnd(GL_TRIANGLE_FAN, disc, cx, cy, r, 16)
end

local function quarter(cx, cy, r, from)
	glVertex(cx, -cy)
	for i = 0, ARC_STEPS do
		local a = from + (pi / 2) * i / ARC_STEPS
		glVertex(cx + cos(a) * r, -(cy + sin(a) * r))
	end
end

--- A quarter disc: the bottom-left (`left` true) or bottom-right corner of a rounded shape.
function Paint.BottomCorner(cx, cy, r, left, c)
	setColor(c)
	glBeginEnd(GL_TRIANGLE_FAN, quarter, cx, cy, r, left and pi * 0.5 or 0)
end

local function stopColor(stops, t, team, white)
	for i = 2, #stops do
		local a, b = stops[i - 1], stops[i]
		if t <= b[1] or i == #stops then
			local f = b[1] > a[1] and max(0, min(1, (t - a[1]) / (b[1] - a[1]))) or 0
			local ca = a[2] == 'team' and team or white
			local cb = b[2] == 'team' and team or white
			return lerp(ca[1], cb[1], f), lerp(ca[2], cb[2], f), lerp(ca[3], cb[3], f), lerp(a[3], b[3], f)
		end
	end
	return team[1], team[2], team[3], stops[1][3]
end

local WHITE = { 1, 1, 1 }

local function washQuads(x1, y1, x2, y2, fullX1, fullX2, stops, team)
	local width = fullX2 - fullX1
	local cuts = { x1 }
	for i = 1, #stops do
		local x = fullX1 + stops[i][1] * width
		if x > x1 and x < x2 then
			cuts[#cuts + 1] = x
		end
	end
	cuts[#cuts + 1] = x2
	for i = 1, #cuts - 1 do
		local ax, bx = cuts[i], cuts[i + 1]
		local r1, g1, b1, a1 = stopColor(stops, (ax - fullX1) / width, team, WHITE)
		local r2, g2, b2, a2 = stopColor(stops, (bx - fullX1) / width, team, WHITE)
		glColor(r1, g1, b1, a1)
		glVertex(ax, -y1)
		glVertex(ax, -y2)
		glColor(r2, g2, b2, a2)
		glVertex(bx, -y2)
		glVertex(bx, -y1)
	end
end

--- A row's team-colour wash between x1 and x2, with the stops placed along fullX1..fullX2.
--- @param stops table Theme.wash style stops
--- @param team number[] { r, g, b }
function Paint.Wash(x1, y1, x2, y2, fullX1, fullX2, stops, team)
	if x2 <= x1 then
		return
	end
	glBeginEnd(GL_QUADS, washQuads, x1, y1, x2, y2, fullX1, fullX2, stops, team)
end

--- The wash colour at the far right end, for a rounded bottom-right corner.
function Paint.WashEnd(stops, team)
	local r, g, b, a = stopColor(stops, 1, team, WHITE)
	return { r, g, b, a }
end

local function ribbon(ax, ay, bx, by, n, ca, cb)
	for i = 1, n do
		glColor(ca[1], ca[2], ca[3], ca[4])
		glVertex(ax[i], -ay[i])
		glColor(cb[1], cb[2], cb[3], cb[4])
		glVertex(bx[i], -by[i])
	end
end

--- A strip between edge a and edge b, each sampled at its own points; colours shade from `ca`
--- on edge a to `cb` on edge b.
function Paint.Ribbon(ax, ay, bx, by, n, ca, cb)
	glBeginEnd(GL_TRIANGLE_STRIP, ribbon, ax, ay, bx, by, n, ca, cb)
end

--- A band between two edges sampled at xs; colours shade from `bottom` (lower edge) to `top`.
function Paint.Band(xs, lo, hi, n, bottom, top)
	Paint.Ribbon(xs, lo, xs, hi, n, bottom, top)
end

-- Icons drawn in a 12 x 12 box scaled to `size`, centred on (cx, cy).
local function areaIcon(x, y, k)
	-- Three columns under the chart line: (1,7) (4,4) (6.5,6) (11,2), floor at 10.5.
	local tops = { 1, 7, 4, 4, 6.5, 6, 11, 2 }
	for i = 1, 5, 2 do
		local ax, ay, bx, by = tops[i], tops[i + 1], tops[i + 2], tops[i + 3]
		glVertex(x + ax * k, -(y + 10.5 * k))
		glVertex(x + ax * k, -(y + ay * k))
		glVertex(x + bx * k, -(y + by * k))
		glVertex(x + bx * k, -(y + 10.5 * k))
	end
end

local function quad(x1, y1, x2, y2)
	glVertex(x1, -y1)
	glVertex(x2, -y1)
	glVertex(x2, -y2)
	glVertex(x1, -y2)
end

-- A spreadsheet in whole pixels, centred in a `size` box: a filled header row over two rows of
-- three cells.
local function gridIcon(x, y, size)
	local line = max(1, floor(size / 11 + 0.5))
	local cell = max(1, floor((size - 4 * line) / 3))
	local head = cell + line
	local w, h = 4 * line + 3 * cell, head + 2 * (cell + line)
	local l, t = x + floor((size - w) / 2), y + floor((size - h) / 2)
	local r, b = l + w, t + h
	quad(l, t, r, t + head)
	quad(l, b - line, r, b)
	quad(l, t + head, l + line, b)
	quad(r - line, t + head, r, b)
	quad(l, t + head + cell, r, t + head + cell + line)
	for i = 1, 2 do
		local cx = l + i * (cell + line)
		quad(cx, t + head, cx + line, b)
	end
end

local SLIDER_KNOBS = { 0.2, 0.75, 0.45 }

-- Three sliders in whole pixels, each a line with its knob at a different place.
local function slidersIcon(x, y, size)
	local line = max(1, floor(size / 11 + 0.5))
	local knob = 3 * line
	local pitch = floor((size - knob) / 2)
	for i = 1, 3 do
		local top = y + (i - 1) * pitch
		quad(x, top + line, x + size, top + 2 * line)
		local kx = x + floor((size - knob) * SLIDER_KNOBS[i] + 0.5)
		quad(kx, top, kx + knob, top + knob)
	end
end

local function crossIcon(x, y, k)
	glVertex(x + 2.5 * k, -(y + 2.5 * k))
	glVertex(x + 9.5 * k, -(y + 9.5 * k))
	glVertex(x + 9.5 * k, -(y + 2.5 * k))
	glVertex(x + 2.5 * k, -(y + 9.5 * k))
end

--- One of the header icons: 'graph', 'table', 'settings' or 'close'.
function Paint.Icon(kind, cx, cy, size, c)
	local k = size / 12
	local x, y = floor(cx - size / 2 + 0.5), floor(cy - size / 2 + 0.5)
	setColor(c)
	if kind == 'graph' then
		glBeginEnd(GL_QUADS, areaIcon, x, y, k)
	elseif kind == 'table' then
		glBeginEnd(GL_QUADS, gridIcon, x, y, floor(size + 0.5))
	elseif kind == 'settings' then
		glBeginEnd(GL_QUADS, slidersIcon, x, y, floor(size + 0.5))
	else
		glLineWidth(max(1, 1.6 * k))
		glBeginEnd(GL_LINES, crossIcon, x, y, k)
	end
end

local function tick(x, y, w, h)
	glVertex(x, -(y + h * 0.55))
	glVertex(x + w * 0.38, -(y + h))
	glVertex(x + w, -y)
end

--- The tick marking a menu's selected option, in a w x h box at (x, y).
function Paint.Tick(x, y, w, h, c, width)
	setColor(c)
	glLineWidth(width or 1.5)
	glBeginEnd(GL_LINE_STRIP, tick, x, y, w, h)
end

local function grip(x2, y2, size, line)
	-- An L along the corner's right and bottom edges.
	glVertex(x2 - line, -(y2 - size))
	glVertex(x2, -(y2 - size))
	glVertex(x2, -y2)
	glVertex(x2 - line, -y2)
	glVertex(x2 - size, -(y2 - line))
	glVertex(x2 - line, -(y2 - line))
	glVertex(x2 - line, -y2)
	glVertex(x2 - size, -y2)
end

--- The resize grip in the corner ending at (x2, y2), with a dark edge so it reads over any colour.
function Paint.Grip(x2, y2, size, line, c, shadow)
	setColor(shadow)
	glBeginEnd(GL_QUADS, grip, x2 + 1, y2 + 1, size + 2, line + 2)
	setColor(c)
	glBeginEnd(GL_QUADS, grip, x2, y2, size, line)
end

--------------------------------------------------------------------------------
-- Text
--------------------------------------------------------------------------------

local FIELDS = 9
local queue = {}
local queued = 0

--- Queue text. `opts` are font Print options; the outline comes from Flush.
function Paint.Text(face, text, x, y, size, c, opts)
	local at = queued * FIELDS
	queue[at + 1] = face
	queue[at + 2] = text
	queue[at + 3] = x
	queue[at + 4] = -y
	queue[at + 5] = size
	queue[at + 6] = c
	queue[at + 7] = opts
	queued = queued + 1
end

--- Print the queued text, one face at a time, outlined in `outline`.
--- @param faces table<string, table> Fonts by face name
--- @param order string[] Face names in print order
function Paint.Flush(faces, order, outline)
	for _, name in ipairs(order) do
		local font = faces[name]
		local began = false
		for i = 0, queued - 1 do
			local at = i * FIELDS
			if queue[at + 1] == name then
				if not began then
					began = true
					font:Begin()
					font:SetOutlineColor(outline[1], outline[2], outline[3], outline[4])
				end
				local c = queue[at + 6]
				font:SetTextColor(c[1], c[2], c[3], c[4] or 1)
				font:Print(queue[at + 2], queue[at + 3], queue[at + 4], queue[at + 5], queue[at + 7])
			end
		end
		if began then
			font:End()
		end
	end
	for i = 1, queued * FIELDS do
		queue[i] = nil
	end
	queued = 0
end

return Paint
