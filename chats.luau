--!strict
-- The Chats board, part of the window half: one canvas with a column per chat state, plus the
-- Queued prompts. Cards glide between columns as Tern reports state changes; a click jumps to
-- the chat, head buttons steer it, its Issue badge opens the Issue on the Board, the dock
-- starts new work.
--
-- tern.kv, shared by every window:
--   `queue`:       { Task }                the Queued prompts, in order
--   `launched`:    { [pane]: {title, at} } chats this board started
--   `queueMax`:    number                  most chats working before the queue waits
--   `chatsLayout`: "list" | nil            columns side by side, or groups of rows
--   `leader`:      { key, at }             lease: the one window that dispatches and alerts

local ui = tern.ui
local ID = tern.plugin.id
local P = "linear-todo."
local NAME = "Chats board"
local ABOUT = "Every omp chat by state, plus the queued prompts. Click a card to jump to it; its head "
	.. "buttons reply, interrupt, peek or stop; its Issue badge opens the Issue on the Linear board."

type Task = { id: string, prompt: string, cwd: string }
-- The Issue a chat is about; `id` and `teamId` only when the Board has it cached.
export type Issue = { ident: string, id: string?, teamId: string?, title: string?, state: string?, stype: string? }

-- Set by the window half, which knows the links and the Board.
local M = {}
M.issues = function(_cx: WindowCx): { [number]: Issue }
	return {}
end
M.openIssue = function(_cx: WindowCx, _issue: Issue) end
M.openBoard = function(_cx: WindowCx) end

type Button = { label: string, act: string, icon: string?, variant: string? }

local PEEK: Button = { label = "Peek", act = "peek", icon = "eye" }
local STOP: Button = { label = "Stop", act = "stop" }
local FOLLOW = { { label = "Follow-up", act = "follow" }, PEEK, STOP }

local COLUMNS = {
	{ id = "working", label = "Working", tone = "accent", buttons = { { label = "Interrupt", act = "interrupt" }, PEEK, STOP } },
	{ id = "needs", label = "Needs you", tone = "warning", buttons = { { label = "Reply", act = "reply", variant = "primary" }, PEEK, STOP } },
	{ id = "done", label = "Done", tone = "success", buttons = FOLLOW },
	{ id = "idle", label = "Idle", tone = "muted", buttons = FOLLOW },
	{ id = "queue", label = "Queued", tone = "neutral", buttons = { { label = "Start now", act = "start" }, { label = "Remove", act = "remove" } } },
}
-- An Issue badge's tone by its State's type.
local STATE_TONE: { [string]: string } = { started = "accent", completed = "success", canceled = "muted", duplicate = "muted" }
-- Card status chips per column; failed turns override with "error".
local STATUS: { [string]: string } = { working = "running", done = "done" }

-- Turns that ended while you were elsewhere, by pane: "done" or "failed".
-- shortcut: kept in this window's VM only, so a reload forgets them; persist in tern.kv if that bites.
local finished: { [number]: string } = {}
local peek: { [number]: boolean } = {}
-- Queued prompts whose start failed, by id: dispatch skips them until Start now.
local failed: { [string]: boolean } = {}
local drawn: { [number]: string } = {}
-- Whether this window held the leader lease at its last tick.
local leading = false

local function str(v: any): string?
	return if type(v) == "string" and v ~= "" then v else nil
end

local function cut(s: string, n: number): string
	s = s:gsub("%s+", " ")
	return if #s > n then s:sub(1, n - 3) .. "…" else s
end

local function kvTable(key: string): any
	local v = tern.kv.get(key)
	return if type(v) == "table" then v else {}
end

local function maxWorking(): number
	local n = tern.kv.get(P .. "queueMax")
	return if type(n) == "number" then n else 3
end

local function listLayout(): boolean
	return tern.kv.get(P .. "chatsLayout") == "list"
end

local function columnOf(a: any): string
	if a.state == "waiting_input" then
		return "needs"
	elseif a.state == "working" then
		return "working"
	elseif finished[a.pane] then
		return "done"
	end
	return "idle"
end

-- omp's own title once it names the chat, else the prompt the board started it with.
local function nameOf(a: any, launched: any): string
	local l = launched[tostring(a.pane)]
	local cwd = str(a.cwd)
	return str(a.title) or (l and l.title) or (cwd and cwd:match("([^/\\]+)[/\\]*$")) or ("agent " .. a.pane)
end

local function find(cx: WindowCx, pane: number): any
	for _, a in cx.agents:list() do
		if a.pane == pane then
			return a
		end
	end
	return nil
end

-- The card's head controls: a `row` child keyed `end`, which the card names by
-- id in its `end` prop. The canvas gives the view root keyed `board` the id `main.board`.
local function headButtons(buttons: { Button }, value: string, on: boolean?): Node
	local nodes: { Node } = {}
	for _, b in buttons do
		table.insert(nodes, ui.button(b.label, {
			size = "sm",
			icon = b.icon,
			variant = b.variant or "quiet",
			on = if b.act == "peek" then on else nil,
			actions = { click = b.act .. "=" .. value },
		}))
	end
	return ui.node("row", { key = "end", gap = "xs" }, nodes)
end

local function peekLines(cx: WindowCx, pane: number): { Node }
	local ok, messages = pcall(function()
		return cx.agents:transcript(pane, { last = 4 })
	end)
	if not ok then
		return { ui.text({ ui.span("No transcript", "muted") }) }
	end
	local out: { Node } = {}
	for _, m in messages do
		local text = str(m.text)
		if text then
			table.insert(out, ui.text({
				ui.span(if m.role == "user" then "you: " else "omp: ", "strong"),
				ui.span(cut(text, 300)),
			}))
		end
	end
	if #out == 0 then
		table.insert(out, ui.text({ ui.span("No messages yet", "muted") }))
	end
	return out
end

local function walk(n: any, visit: (any) -> ())
	visit(n)
	if type(n.c) == "table" then
		for _, child in n.c do
			walk(child, visit)
		end
	end
end

-- Subagent status chips; omp's tray card statuses.
local SUB_TONE: { [string]: string } = {
	running = "accent", queued = "neutral", done = "success", failed = "error", stopped = "muted",
}

type Progress = { phases: any, subs: { { name: string, status: string } } }

-- The chat's todo list and subagents, read from its omp dock: the `hud`
-- checklist above the composer and the tray's agent cards.
local function readProgress(cx: WindowCx, pane: number): Progress
	local subs: { { name: string, status: string } } = {}
	local phases: any = nil
	local ok, tree = pcall(function()
		return cx.session:surface(pane, { root = "dock", nodes = 500 })
	end)
	if not ok or type(tree) ~= "table" then
		return { subs = subs }
	end
	local function visit(n: any)
		local p = if type(n.p) == "table" then n.p else {}
		if n.k == "checklist" and type(p.phases) == "table" then
			-- Only the documented fields: the canvas rejects what it does not know.
			phases = {}
			for _, ph in p.phases do
				local items = {}
				for _, it in ph.items or {} do
					table.insert(items, { id = tostring(it.id), text = str(it.text) or "", status = str(it.status) or "pending" })
				end
				table.insert(phases, { id = str(ph.id) or "", title = str(ph.title), items = items })
			end
		elseif p.role == "omp.tray.card" and p.item == "agent" then
			local name = str(p.ref) or "subagent"
			walk(n, function(m: any)
				if type(m.p) == "table" and m.p.role == "omp.tray.name" and str(m.p.text) then
					name = m.p.text
				end
			end)
			table.insert(subs, { name = name, status = str(p.status) or "running" })
		end
	end
	for _, region in tree do
		if type(region) == "table" and region.k then
			walk(region, visit)
		end
	end
	return { phases = phases, subs = subs }
end

local function progressNodes(pr: Progress, full: boolean?): { Node }
	local out: { Node } = {}
	if pr.phases then
		table.insert(out, ui.node("checklist", { key = "todo", mode = if full then "full" else "hud", phases = pr.phases }))
	end
	local subs = pr.subs
	for i, s in subs do
		if i > 5 then
			table.insert(out, ui.text({ ui.span(string.format("+%d more", #subs - 5), "muted") }))
			break
		end
		table.insert(out, ui.node("row", { key = "sub" .. i, gap = "sm", role = "ltc-sub" }, {
			ui.text(s.name),
			ui.node("row", { grow = 1 }),
			ui.badge(s.status, SUB_TONE[s.status] or "neutral"),
		}))
	end
	return out
end

-- A chat's peek content, kept until its state or last message changes, so
-- transcripts and idle surfaces are read once per change; live chats re-read progress each draw.
type Look = { key: string, lines: { Node }, progress: Progress }
local looks: { [number]: Look } = {}

local function lookOf(cx: WindowCx, a: any, live: boolean): Look
	local key = tostring(a.state) .. "|" .. (str(a.last_message) or "")
	local l = looks[a.pane]
	if l == nil or l.key ~= key then
		l = { key = key, lines = peekLines(cx, a.pane), progress = readProgress(cx, a.pane) }
		looks[a.pane] = l
	elseif live then
		l.progress = readProgress(cx, a.pane)
	end
	return l
end

-- The chat's Issue: a badge that opens it on the Board, then its title.
local function issueRow(issue: Issue, pane: number): Node
	local badge = ui.badge(issue.ident .. (if issue.state then " · " .. issue.state else ""), STATE_TONE[issue.stype or ""] or "neutral")
	local p: { [string]: any } = badge.p or {}
	p.key = "badge"
	p.title = "Open " .. issue.ident .. " on the Linear board"
	p.actions = { click = "issue=" .. pane }
	badge.p = p
	return ui.node("row", { key = "issue", gap = "sm" }, { badge, ui.text({ ui.span(cut(issue.title or "", 80), "muted") }) })
end

-- `rows`: the List layout, where a card is its head and Issue until peeked.
local function card(cx: WindowCx, a: any, c: any, launched: any, issue: Issue?, rows: boolean): Node
	local key = "a" .. a.pane
	local failedTurn = finished[a.pane] == "failed"
	local peeked = peek[a.pane]
	local live = c.id == "working" or c.id == "needs"
	local l = lookOf(cx, a, live)
	local body: { Node } = { headButtons(c.buttons, tostring(a.pane), peeked) }
	if issue then
		table.insert(body, issueRow(issue, a.pane))
	end
	if peeked or (live and not rows) then
		for _, node in progressNodes(l.progress, peeked) do
			table.insert(body, node)
		end
	end
	local msg = str(a.last_message)
	if msg and (peeked or not rows) then
		table.insert(body, ui.text({ ui.span(cut(msg, 160), "muted") }))
	end
	-- Peek pins inline what the hovercard shows on hover.
	local shown = progressNodes(l.progress, true)
	if issue and issue.title then
		table.insert(shown, 1, ui.text({ ui.span(issue.ident .. " ", "strong"), ui.span(cut(issue.title, 120)) }))
	end
	for _, line in l.lines do
		table.insert(shown, line)
		if peeked then
			table.insert(body, line)
		end
	end
	return ui.node("card", {
		hovercard = ui.node("col", { gap = "sm", role = "ltc-peek" }, shown),
		key = key,
		motionKey = key,
		head = nameOf(a, launched),
		meta = if a.state == "exited" then "exited" else str(a.model),
		["end"] = "main.board." .. c.id .. "." .. key .. ".end",
		role = "ltc-card",
		tone = if failedTurn then "error" else c.tone,
		status = if failedTurn then "error" else STATUS[c.id],
		actions = { click = "go=" .. a.pane },
	}, body)
end

local function taskCard(t: Task, c: any): Node
	local key = "t" .. t.id
	return ui.node("card", {
		key = key,
		motionKey = key,
		head = cut(t.prompt, 60),
		["end"] = "main.board." .. c.id .. "." .. key .. ".end",
		role = "ltc-card",
		tone = if failed[t.id] then "error" else c.tone,
		status = if failed[t.id] then "error" else nil,
	}, {
		headButtons(c.buttons, t.id),
		ui.text({ ui.span(t.cwd, "muted") }),
	})
end

local function dock(): Node
	return ui.node("row", { role = "ltc-dock", gap = "sm" }, {
		ui.button("New chat", { icon = "plus", variant = "primary", actions = { click = "new" } }),
		ui.button("Broadcast", { actions = { click = "broadcast" } }),
		ui.button("Fan-out", { actions = { click = "fanout" } }),
		ui.button("Max " .. maxWorking(), { variant = "quiet", actions = { click = "max" } }),
		ui.node("row", { grow = 1 }),
		ui.button(if listLayout() then "Columns" else "List", { variant = "quiet", actions = { click = "layout" } }),
		ui.button("Issues", { variant = "quiet", actions = { click = "board" } }),
	})
end

local function build(cx: WindowCx): (Node, string)
	local launched = kvTable(P .. "launched")
	local rows = listLayout()
	local ok, found = pcall(M.issues, cx)
	local issues: { [number]: Issue } = if ok then found else {}
	local cols: { [string]: { Node } } = {}
	local byId: { [string]: any } = {}
	for _, c in COLUMNS do
		cols[c.id] = {}
		byId[c.id] = c
	end
	for _, a in cx.agents:list() do
		local col = columnOf(a)
		table.insert(cols[col], card(cx, a, byId[col], launched, issues[a.pane], rows))
	end
	for _, t in kvTable(P .. "queue") do
		table.insert(cols.queue, taskCard(t, byId.queue))
	end
	local needs = #cols.needs
	local children: { Node } = {}
	for _, c in COLUMNS do
		local cards = cols[c.id]
		local count = #cards
		if rows and count == 0 then
			continue
		end
		table.insert(cards, 1, ui.node("row", { key = "head", role = "ltc-head", gap = "sm" }, {
			ui.el("span", { class = "ltc-dot" }),
			ui.text(c.label),
			ui.node("row", { grow = 1 }),
			ui.badge(tostring(count), c.tone),
		}))
		table.insert(children, ui.node("col", if rows then { key = c.id, role = "ltc-col", tone = c.tone, gap = "xs" } else {
			key = c.id, role = "ltc-col", tone = c.tone,
			gap = "sm", grow = 1, basis = 0.2, min = { w = "22ch" },
		}, cards))
	end
	local title = if needs > 0 then string.format("Chats · %d need you", needs) else "Chats"
	return ui.node(if rows then "col" else "row", { key = "board", role = "lt-chats", gap = "md", align = "stretch", transition = "layout" }, children), title
end

local function owned(cx: WindowCx): { number }
	local panes: { number } = {}
	for _, c in cx.canvas:list() do
		if c.owner == ID then
			table.insert(panes, c.pane)
		end
	end
	return panes
end

local function refresh(cx: WindowCx)
	local panes = owned(cx)
	if #panes == 0 then
		return
	end
	local view, title = build(cx)
	local change = { title = title, about = ABOUT, view = view, dock = dock() }
	local text = tern.json.encode(change)
	for _, pane in panes do
		if drawn[pane] ~= text then
			cx.canvas:set(pane, change)
			drawn[pane] = text
		end
	end
end

local function safeRefresh(cx: WindowCx)
	local ok, err = pcall(refresh, cx)
	if not ok then
		tern.log.error("chats board refresh failed:", err)
	end
end

-- Runs `fn` and toasts what it raises (kv and agent calls can), then redraws.
local function guarded(cx: WindowCx, fn: () -> ())
	local ok, err = pcall(fn)
	if not ok then
		cx:toast("error", NAME, tostring(err))
	end
	safeRefresh(cx)
end

-- Starts a chat in a new tab and gives the focus back to where it was.
local function launch(cx: WindowCx, prompt: string, cwd: string, title: string): number
	local prev = cx.session:focused()
	local pane = cx.agents:start({ prompt = prompt, cwd = cwd, how = "tab" })
	assert(pane, "the chat did not start")
	local launched = kvTable(P .. "launched")
	launched[tostring(pane)] = { title = cut(title, 60), at = os.time() }
	tern.kv.set(P .. "launched", launched)
	if prev then
		cx.layout:focus(prev)
	end
	return pane
end

local function removeTask(id: string)
	local kept = {}
	for _, t in kvTable(P .. "queue") do
		if t.id ~= id then
			table.insert(kept, t)
		end
	end
	tern.kv.set(P .. "queue", kept)
end

local function addTasks(prompts: { string }, cwd: string)
	local queue = kvTable(P .. "queue")
	for _, p in prompts do
		table.insert(queue, { id = string.format("%x%05x", os.time(), math.random(0, 0xfffff)), prompt = p, cwd = cwd })
	end
	tern.kv.set(P .. "queue", queue)
end

local function startTask(cx: WindowCx, t: Task)
	local ok, err = pcall(launch, cx, t.prompt, t.cwd, t.prompt)
	if ok then
		failed[t.id] = nil
		removeTask(t.id)
	else
		failed[t.id] = true
		cx:toast("error", "Queued prompt did not start", tostring(err))
	end
end

-- Asks for a folder: the focused pane's, then every agent's; no question when only one is known.
local function chooseFolder(cx: WindowCx, after: (cx: WindowCx, cwd: string) -> ())
	local items: { PickItem } = {}
	local seen: { [string]: boolean } = {}
	local function add(cwd: string?, current: boolean?)
		if cwd and not seen[cwd] then
			seen[cwd] = true
			table.insert(items, { label = cwd, current = current, cwd = cwd })
		end
	end
	local focused = cx.session:focused()
	local info: any = if focused then cx.session:pane(focused) else nil
	add(info and str(info.cwd), true)
	for _, a in cx.agents:list() do
		add(str(a.cwd))
	end
	if #items == 1 then
		after(cx, items[1].cwd)
		return
	end
	if #items == 0 then
		cx:prompt({ placeholder = "Folder to work in", icon = "folder" }):next(function(cwd: string?, _err, cx2: WindowCx?)
			if cx2 and str(cwd) then
				guarded(cx2, function()
					after(cx2, cwd :: string)
				end)
			end
		end)
		return
	end
	cx:pick({ items = items, placeholder = "Folder to work in", icon = "folder" }):next(function(item: PickItem?, _err, cx2: WindowCx?)
		if cx2 and item then
			guarded(cx2, function()
				after(cx2, item.cwd)
			end)
		end
	end)
end

-- Asks for one line of text, then runs `after` with it and a fresh cx.
local function askText(cx: WindowCx, placeholder: string, after: (cx: WindowCx, text: string) -> ())
	cx:prompt({ placeholder = placeholder }):next(function(text: string?, _err, cx2: WindowCx?)
		if cx2 and str(text) then
			guarded(cx2, function()
				after(cx2, text :: string)
			end)
		end
	end)
end

-- `TASK: <prompt>` lines of a planner's reply, list markers and backticks allowed.
local function parseTasks(text: string): { string }
	local out: { string } = {}
	for line in text:gmatch("[^\r\n]+") do
		local t = line:match("^[%s%-%*`]*TASK:%s*(.-)[%s`]*$")
		if t and t ~= "" then
			table.insert(out, t)
		end
	end
	return out
end
assert(#parseTasks("TASK: a\nnope\n- `TASK: b`\nTASK:\n") == 2)

local function message(cx: WindowCx, value: string)
	local pane = tonumber(value) :: number
	local a = find(cx, pane)
	local name = if a then nameOf(a, kvTable(P .. "launched")) else "agent " .. value
	askText(cx, "Message " .. name, function(cx2, text)
		cx2.agents:ask(pane, text)
	end)
end

local function jump(cx: WindowCx, pane: number)
	local agent = find(cx, pane)
	if agent == nil then
		cx:toast("error", "That chat is gone")
		return
	end
	if agent.parked == true then
		if type(agent.session) == "number" then
			cx.sessions:switch(agent.session)
		end
		cx.layout:unpark(pane)
	end
	cx.layout:focus(pane)
	finished[pane] = nil
end

local ACTIONS: { [string]: (cx: WindowCx, value: string) -> () } = {
	go = function(cx, value)
		jump(cx, tonumber(value) :: number)
	end,
	reply = message,
	follow = message,
	interrupt = function(cx, value)
		cx.agents:interrupt(tonumber(value) :: number)
	end,
	peek = function(_cx, value)
		local pane = tonumber(value) :: number
		peek[pane] = if peek[pane] then nil else true
	end,
	stop = function(cx, value)
		local pane = tonumber(value) :: number
		local a = find(cx, pane)
		local name = if a then nameOf(a, kvTable(P .. "launched")) else "agent " .. value
		cx:pick({
			placeholder = "Stop " .. name .. "? It closes the chat.",
			icon = "stop",
			items = { { label = "Stop " .. name, stop = true }, { label = "Keep it" } },
		}):next(function(item: PickItem?, _err, cx2: WindowCx?)
			if cx2 and item and item.stop then
				guarded(cx2, function()
					cx2.agents:stop(pane)
				end)
			end
		end)
	end,
	issue = function(cx, value)
		local issue = M.issues(cx)[tonumber(value) :: number]
		if issue then
			M.openIssue(cx, issue)
		end
	end,
	layout = function()
		tern.kv.set(P .. "chatsLayout", if listLayout() then nil else "list")
	end,
	board = function(cx)
		M.openBoard(cx)
	end,
	start = function(cx, value)
		for _, t in kvTable(P .. "queue") do
			if t.id == value then
				startTask(cx, t)
			end
		end
	end,
	remove = function(_cx, value)
		failed[value] = nil
		removeTask(value)
	end,
	new = function(cx)
		askText(cx, "New chat: what should omp do?", function(cx2, prompt)
			chooseFolder(cx2, function(cx3, cwd)
				launch(cx3, prompt, cwd, prompt)
			end)
		end)
	end,
	broadcast = function(cx)
		askText(cx, "Message every idle chat", function(cx2, text)
			local sent = 0
			for _, a in cx2.agents:list() do
				if a.state == "idle" and pcall(cx2.agents.ask, cx2.agents, a.pane, text) then
					sent += 1
				end
			end
			cx2:toast("info", string.format("Sent to %d idle chat%s", sent, if sent == 1 then "" else "s"))
		end)
	end,
	fanout = function(cx)
		askText(cx, "Fan-out: the goal to split into prompts", function(cx2, goal)
			chooseFolder(cx2, function(cx3, cwd)
				local prompt = "Split this goal into independent tasks that separate omp chats can each do on their own in "
					.. cwd .. ". Reply with only lines of the form `TASK: <self-contained task prompt>`, one per task, "
					.. "and nothing else. Do not do the tasks yourself.\n\nGoal: " .. goal
				local pane = launch(cx3, prompt, cwd, "Plan: " .. goal)
				cx3.agents:wait(pane, { timeout = 900000 }):next(function(text: string?, err: string?, cx4: WindowCx?)
					local tasks = if text then parseTasks(text) else {}
					local ok, kvErr = pcall(addTasks, tasks, cwd)
					if cx4 then
						if err or not ok then
							cx4:toast("error", "Fan-out failed", tostring(err or kvErr))
						else
							cx4:toast("info", string.format("Fan-out queued %d prompt%s", #tasks, if #tasks == 1 then "" else "s"))
						end
						safeRefresh(cx4)
					end
				end)
			end)
		end)
	end,
	max = function(cx)
		cx:prompt({ placeholder = "Most chats working at once (1-20)", value = tostring(maxWorking()) })
			:next(function(text: string?, _err, cx2: WindowCx?)
				if cx2 and str(text) then
					guarded(cx2, function()
						local n = tonumber(text)
						assert(n and n == math.floor(n) and n >= 1 and n <= 20, "Max must be a whole number from 1 to 20")
						tern.kv.set(P .. "queueMax", n)
					end)
				end
			end)
	end,
}

-- `how` is "tab" (the board alone in its own tab) or "beside" (split next to the focused pane).
local function open(cx: WindowCx, how: How)
	local existing = owned(cx)[1]
	if existing then
		local tab = cx.session:tab_of(existing)
		local layout: any = if tab then cx.session:layout(tab) else nil
		-- Asked for its own tab while it shares one: move it out.
		if how == "tab" and layout and layout.root.split ~= nil then
			cx.layout:move_to_new_tab(existing)
		end
		cx.layout:focus(existing)
		return
	end
	local ok, view, title = pcall(build, cx)
	if not ok then
		cx:toast("error", NAME .. " did not open", tostring(view))
		return
	end
	local pane, err = cx.canvas:open({
		title = title,
		about = ABOUT,
		view = view,
		dock = dock(),
		how = how,
	})
	if pane == nil then
		cx:toast("error", NAME .. " did not open", err)
	end
end
M.open = open

tern.command({
	id = "chats",
	title = "Linear: open chats board",
	group = "Linear",
	icon = "kanban",
	run = function(cx: WindowCx)
		open(cx, "tab")
	end,
})

tern.command({
	id = "chats_beside",
	title = "Linear: open chats board beside",
	group = "Linear",
	icon = "kanban",
	run = function(cx: WindowCx)
		open(cx, "beside")
	end,
})

tern.on("canvas_action", function(ev: CanvasAction, cx: WindowCx): boolean?
	local act = ACTIONS[ev.act]
	if ev.owner ~= ID or act == nil then
		return false
	end
	guarded(cx, function()
		act(cx, ev.value or "")
	end)
	return true
end)

tern.on("agent_finished", function(ev: AgentFinishedEvent, cx: WindowCx)
	local result: any = ev.result
	if (result == "done" or result == "failed") and cx.session:focused() ~= ev.pane then
		finished[ev.pane] = result
	elseif result == "closed" then
		finished[ev.pane] = nil
	end
	safeRefresh(cx)
end)

tern.on("agent_state", function(ev: AgentStateEvent, cx: WindowCx)
	if ev.new == "working" or ev.new == "waiting_input" then
		finished[ev.pane] = nil
	end
	local id = "needs-" .. ev.pane
	if ev.new == "waiting_input" and leading and owned(cx)[1] then
		local ok, err = pcall(function()
			local a = find(cx, ev.pane)
			local title = (if a then nameOf(a, kvTable(P .. "launched")) else "omp") .. " needs you"
			local body = a and str(a.last_message)
			if not cx:notify({ title = title, body = body, id = id, pane = owned(cx)[1] }) then
				cx:toast("warning", title, body)
			end
		end)
		if not ok then
			tern.log.error("chats board alert failed:", err)
		end
	elseif ev.old == "waiting_input" then
		cx:remove_notification(id)
	end
	safeRefresh(cx)
end)

-- Looking at a finished chat moves it from Done to Idle.
tern.on("focus", function(ev: FocusEvent, cx: WindowCx)
	if finished[ev.pane] then
		finished[ev.pane] = nil
		safeRefresh(cx)
	end
end)

tern.on("pane_closed", function(ev: PaneEvent, cx: WindowCx)
	finished[ev.pane] = nil
	peek[ev.pane] = nil
	looks[ev.pane] = nil
	cx:remove_notification("needs-" .. ev.pane)
	safeRefresh(cx)
end)

-- Takes the leader lease when this window holds it or it went stale.
local function lease(cx: WindowCx): boolean
	local key = cx:window_key()
	local now = os.time()
	local l = kvTable(P .. "leader")
	if l.key ~= nil and l.key ~= key and type(l.at) == "number" and now - l.at <= 10 then
		return false
	end
	tern.kv.set(P .. "leader", { key = key, at = now })
	return true
end

-- Leader only: forgets launched chats long gone, then starts the next Queued
-- prompt while fewer than maxWorking chats are active.
local function dispatch(cx: WindowCx)
	local now = os.time()
	local list = cx.agents:list()
	local busy: { [number]: boolean } = {}
	local alive: { [number]: boolean } = {}
	local active = 0
	for _, a in list do
		alive[a.pane] = true
		if a.state == "working" or a.state == "waiting_input" then
			busy[a.pane] = true
			active += 1
		end
	end
	local launched = kvTable(P .. "launched")
	local pruned = false
	for key, l in launched do
		local pane = tonumber(key) :: number
		if not alive[pane] and now - l.at > 60 then
			launched[key] = nil
			pruned = true
		elseif now - l.at < 20 and not busy[pane] then
			active += 1
		end
	end
	if pruned then
		tern.kv.set(P .. "launched", launched)
	end
	if active >= maxWorking() then
		return
	end
	for _, t in kvTable(P .. "queue") do
		if not failed[t.id] then
			startTask(cx, t)
			return
		end
	end
end

local function tick(cx: WindowCx)
	leading = lease(cx)
	if leading then
		dispatch(cx)
	end
	refresh(cx)
end

-- Events move cards at once; the timer keeps last messages current and runs the queue.
local function loop(cx: WindowCx?)
	tern.timer(3000, loop)
	if cx then
		local ok, err = pcall(tick, cx)
		if not ok then
			tern.log.error("chats board tick failed:", err)
		end
	end
end
tern.timer(100, loop)

return M
