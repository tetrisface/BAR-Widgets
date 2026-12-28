**Time Weighted Team Stats** — team statistics adjusted for eco growth ("inflation"), so a player who dominated early game gets proper credit even when late-game numbers dwarf everything.

**Why time-weighting?**
Raw totals lie. In a long game the last 5 minutes of eco output can make the first 20 irrelevant by numbers alone. This widget deflates each stat window-by-window using that stat's own per-window team total as the divisor — so early damage, early metal production, and early support all count at fair weight relative to when they happened.

# **Core features**
- **Graph** with three modes — stacked absolute (bar height = raw activity, splits = time-weighted shares), stacked normalized (always 100%), and overlay (independent player lines)
- Graph values: time-weighted or raw, and per window or **cumulative** (the running total, ending on the table's figures)
- **Table** showing Kills, Damage, Metal, Energy, Metal excess, Energy excess, M sent, Damage efficiency, Damage efficiency per resource cost
- Three table views: **Raw** totals / **Share / %** / **Time Weighted** (inflation-adjusted)
- Ally team selector to isolate one team in the graph; separator between ally groups in grouped table mode
- Drag to move, resizable panel, configurable window aggregation (1x/2x/4x/8x — higher options only appear when there is enough data)
- Big lobbies: a table too long for the screen scrolls, with Shift + mouse wheel or the bar on its right edge
- Hover dropdowns for graph mode, values, grouping, team, window size and curve smoothness, each option explained; on a narrow panel they fold into one options menu
- **Live**: between the engine's 15-second snapshots, the table updates every second and the graph runs right up to now
- **Share lines**: in the normalized graph, a line marks each ally team's share right now, and the hovered player's share at the hovered time
- **Hover a band** to see whose it is: the other bands dim, the player's name and value sit on the band, and their table row lights up
- Drawn with plain OpenGL: no RmlUi needed
