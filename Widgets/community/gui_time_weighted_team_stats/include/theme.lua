-- Look of the Time Weighted Team Stats panel: glass chrome that stays colourless so team colours
-- are the only colour, with one aqua accent for whatever is active.
-- Sizes are design pixels for a 1440 px tall view at ui_scale 1. The widget multiplies them by
-- its view scale and by the font scale of the area they belong to.

local function rgba(r, g, b, a)
	return { r / 255, g / 255, b / 255, a or 1 }
end

local function white(a)
	return { 1, 1, 1, a }
end

local Theme = {}

Theme.color = {
	accent = rgba(77, 240, 200),
	accentFill = rgba(77, 240, 200, 0.13),

	panelTop = rgba(26, 31, 40, 0.86), -- dense enough at the header for the title over bright ground
	panelBottom = rgba(12, 15, 21, 0.82),
	panelEdge = white(0.08),
	panelHighlight = white(0.13),

	title = rgba(244, 247, 250),
	control = rgba(174, 184, 196),
	controlHover = white(1),
	hoverFill = white(0.10),
	toggleOff = rgba(77, 87, 101),
	close = rgba(138, 148, 161),
	closeHover = rgba(255, 122, 110),

	stripFill = white(0.035),
	stripLine = white(0.09),
	tab = rgba(123, 134, 148),
	tabHover = rgba(207, 215, 223),
	tabOn = white(1),

	graphFill = { 0, 0, 0, 0.3 },
	grid = white(0.11),
	valueLine = white(0.24),
	shareLine = white(0.62),
	axisText = white(0.8),
	axisFill = { 0, 0, 0, 0.48 },
	crosshair = rgba(235, 245, 255, 0.62),

	view = rgba(138, 148, 161),
	viewHover = rgba(223, 229, 236),

	thead = rgba(116, 128, 141),
	name = white(1),
	value = rgba(170, 180, 190),
	valueOn = white(1),
	empty = rgba(123, 134, 148),

	menuShadow = { 0, 0, 0, 0.07 },
	menuFill = rgba(19, 23, 30, 0.97),
	menuEdge = white(0.10),
	menuCaption = rgba(183, 192, 203, 0.5),
	menuItem = rgba(183, 192, 203),
	menuItemOn = white(1),
	menuHint = rgba(183, 192, 203, 0.55),
	menuItemHover = white(0.09),

	graphDim = { 0, 0, 0, 0.5 }, -- over the bands but the hovered one

	scrollThumb = white(0.34),
	scrollThumbLit = white(0.62),

	grip = rgba(223, 231, 238, 0.85),
	gripShadow = { 0, 0, 0, 0.75 },
	outline = { 0, 0, 0, 0.8 },
}

-- Row background: the team colour fades out to a faint white over the row's width.
-- Each stop is { position, colourSource, alpha }; colourSource 'team' or 'white'.
Theme.wash = {
	{ 0, 'team', 0.36 },
	{ 0.42, 'team', 0.08 },
	{ 0.70, 'white', 0.028 },
	{ 1, 'white', 0.028 },
}
Theme.washHover = {
	{ 0, 'team', 0.60 },
	{ 0.55, 'team', 0.20 },
	{ 1, 'white', 0.08 },
}

-- `provisional` scales the bands' opacity before the first complete window, while they are flat.
-- feather: screen px over which a band or line edge fades out, its anti-aliasing.
Theme.band = { alpha = 0.95, provisional = 0.4, feather = 1 }
Theme.overlay = { fillAlpha = 0.2, lineLighten = 0.15, lineWidth = 1.6 }

-- The table's scrollbar shows for `hold` seconds after the cursor moved in the panel or the rows
-- scrolled, then fades out over `fade` seconds. A wheel notch scrolls `wheelRows` rows.
Theme.scroll = { hold = 1, fade = 0.25, wheelRows = 3 }

Theme.size = {
	corner = 4,
	lineHeight = 1.15,

	headerH = 31,
	headPadL = 10,
	headPadR = 6,
	headGap = 8,
	titleSize = 13,
	dropSize = 10,
	dropH = 20,
	dropPadX = 5,
	dropGap = 2,
	dropRadius = 6,
	chevW = 6,
	chevH = 3.5,
	chevGap = 4,
	toggle = 21,
	toggleGap = 2,
	icon = 11,

	tabsH = 26,
	tabSize = 10.5,
	underline = 2,
	underlineInset = 0.14,
	arrowW = 6,
	arrowH = 4,
	arrowGap = 3,

	emptyH = 36,
	emptySize = 11,

	graphMinH = 80,
	graphLabelSize = 10.5,
	axisPadX = 4,
	axisPadY = 1.5,
	gridDash = 2,
	gridGap = 3,

	viewsH = 20,
	viewSize = 10,
	theadH = 18,
	theadSize = 9,
	playerPadL = 12,
	rowH = 18,
	rowGap = 1,
	groupGap = 6,
	rowSize = 10.5,
	swatch = 4,
	namePadL = 8,
	nameGap = 8,
	rowPadR = 8,
	nameMinW = 98,
	effW = 40,
	resW = 58,

	scrollThumb = 3, -- the thumb's width
	scrollInset = 2,
	scrollMinThumb = 24,
	scrollHit = 12, -- width of the strip that takes the cursor for the scrollbar

	grip = 9,
	gripLine = 2,
	gripInset = 4,
	gripHit = 16,

	menuMinW = 178,
	menuRadius = 10,
	menuShadow = 4,
	menuGap = 5,
	menuPadX = 4,
	menuPadBottom = 5,
	captionSize = 8,
	captionPadTop = 8,
	captionPadBottom = 4,
	itemPadX = 8,
	itemPadY = 6,
	itemMark = 12,
	itemMarkGap = 6,
	itemLabelSize = 11,
	itemHintSize = 9,
	itemHintGap = 2,
	itemRadius = 6,
	settingsPad = 8,
	settingsRowGap = 4,
	settingsChipsW = 220,

	tagGap = 5, -- between the crosshair and the hovered band's tag
	tagValueGap = 6,
	tagDot = 3, -- radius of the dot where a hovered line crosses the crosshair
	hoverReach = 6, -- how far off a line still hovers it, in the Lines graph
}

return Theme
